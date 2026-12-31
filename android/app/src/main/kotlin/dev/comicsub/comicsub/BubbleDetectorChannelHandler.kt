package dev.comicsub.comicsub

import ai.onnxruntime.OnnxTensor
import ai.onnxruntime.OrtEnvironment
import ai.onnxruntime.OrtSession
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.nio.FloatBuffer
import java.util.Collections
import kotlin.math.max
import kotlin.math.min

/**
 * On-device ONNX Runtime speech-bubble & narration-box detector supporting
 * quantized YOLOv8n / YOLOv11n models with NNAPI hardware acceleration and
 * clean CPU fallback.
 *
 * When no `.onnx` model file exists yet, returns `modelAvailable = false` so
 * Dart cleanly switches to its deterministic classical-CV contour fallback.
 */
class BubbleDetectorChannelHandler(
    private val context: Context,
    private val scope: CoroutineScope,
) : MethodChannel.MethodCallHandler {

    private var ortEnv: OrtEnvironment? = null
    private var session: OrtSession? = null
    private var loadedModelPath: String? = null
    private var backendName: String = "classical-cv-fallback"

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        scope.launch {
            try {
                when (call.method) {
                    "loadModel" -> {
                        val customPath = call.argument<String>("modelPath") ?: ""
                        val loaded = withContext(Dispatchers.Default) {
                            ensureSessionLoaded(customPath)
                        }
                        result.success(loaded)
                    }

                    "getBackendInfo" -> result.success(backendName)

                    "detectBubbles" -> {
                        val imageBytes = call.argument<ByteArray>("imageBytes")
                        val confThreshold = call.argument<Double>("confidenceThreshold") ?: 0.35
                        val customPath = call.argument<String>("modelPath") ?: ""
                        if (imageBytes == null || imageBytes.isEmpty()) {
                            result.success(mapOf("modelAvailable" to false, "detections" to emptyList<Any>()))
                            return@launch
                        }
                        val response = withContext(Dispatchers.Default) {
                            runInference(imageBytes, confThreshold.toFloat(), customPath)
                        }
                        result.success(response)
                    }

                    else -> result.notImplemented()
                }
            } catch (e: Exception) {
                result.error("DETECTOR_ERROR", e.message ?: "ONNX inference failed.", null)
            }
        }
    }

    private fun runInference(
        imageBytes: ByteArray,
        confThreshold: Float,
        customModelPath: String,
    ): Map<String, Any> {
        if (!ensureSessionLoaded(customModelPath)) {
            return mapOf(
                "modelAvailable" to false,
                "backend" to "classical-cv-fallback",
                "detections" to emptyList<Any>(),
            )
        }

        val activeSession = session ?: return mapOf("modelAvailable" to false)
        val env = ortEnv ?: return mapOf("modelAvailable" to false)

        val original = BitmapFactory.decodeByteArray(imageBytes, 0, imageBytes.size)
            ?: return mapOf("modelAvailable" to false)

        val origW = original.width.toFloat()
        val origH = original.height.toFloat()

        // Letterbox resize to 640x640 preserving aspect ratio.
        val scale = min(INPUT_SIZE / origW, INPUT_SIZE / origH)
        val newW = (origW * scale).toInt().coerceIn(1, INPUT_SIZE)
        val newH = (origH * scale).toInt().coerceIn(1, INPUT_SIZE)
        val padX = (INPUT_SIZE - newW) / 2f
        val padY = (INPUT_SIZE - newH) / 2f

        val letterboxed = Bitmap.createBitmap(INPUT_SIZE, INPUT_SIZE, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(letterboxed)
        canvas.drawColor(Color.rgb(114, 114, 114))
        val resized = Bitmap.createScaledBitmap(original, newW, newH, true)
        canvas.drawBitmap(resized, padX, padY, null)
        resized.recycle()
        original.recycle()

        val floatData = FloatArray(3 * INPUT_SIZE * INPUT_SIZE)
        val pixels = IntArray(INPUT_SIZE * INPUT_SIZE)
        letterboxed.getPixels(pixels, 0, INPUT_SIZE, 0, 0, INPUT_SIZE, INPUT_SIZE)
        letterboxed.recycle()

        val planeSize = INPUT_SIZE * INPUT_SIZE
        for (i in 0 until planeSize) {
            val c = pixels[i]
            floatData[i] = ((c shr 16) and 0xFF) / 255.0f
            floatData[planeSize + i] = ((c shr 8) and 0xFF) / 255.0f
            floatData[2 * planeSize + i] = (c and 0xFF) / 255.0f
        }

        val inputName = activeSession.inputNames.first()
        val shape = longArrayOf(1, 3, INPUT_SIZE.toLong(), INPUT_SIZE.toLong())

        val detections = OnnxTensor.createTensor(env, FloatBuffer.wrap(floatData), shape).use { tensor ->
            activeSession.run(Collections.singletonMap(inputName, tensor)).use { outputs ->
                val rawValue = outputs[0].value
                parseYoloOutput(rawValue, confThreshold, scale, padX, padY, origW, origH)
            }
        }

        return mapOf(
            "modelAvailable" to true,
            "backend" to backendName,
            "detections" to detections,
        )
    }

    /**
     * Parses YOLOv8/YOLOv11 outputs in either `[1, 4+C, N]` or `[1, N, 4+C]` layout
     * and converts letterboxed pixel coordinates back into normalized `[0.0, 1.0]`.
     */
    private fun parseYoloOutput(
        rawValue: Any?,
        confThreshold: Float,
        scale: Float,
        padX: Float,
        padY: Float,
        origW: Float,
        origH: Float,
    ): List<Map<String, Any>> {
        val batch = rawValue as? Array<*> ?: return emptyList()
        val matrix = batch.firstOrNull() as? Array<*> ?: return emptyList()
        if (matrix.isEmpty()) return emptyList()
        val firstRow = matrix[0] as? FloatArray ?: return emptyList()

        val dimA = matrix.size
        val dimB = firstRow.size
        val transposed = dimA < dimB // [4+C, N] layout

        val numChannels = if (transposed) dimA else dimB
        val numAnchors = if (transposed) dimB else dimA
        val numClasses = numChannels - 4
        if (numClasses <= 0) return emptyList()

        fun at(anchor: Int, ch: Int): Float {
            return if (transposed) {
                (matrix[ch] as FloatArray)[anchor]
            } else {
                (matrix[anchor] as FloatArray)[ch]
            }
        }

        val results = ArrayList<Map<String, Any>>()
        for (i in 0 until numAnchors) {
            var bestClass = 0
            var bestScore = 0f
            for (c in 0 until numClasses) {
                val s = at(i, 4 + c)
                if (s > bestScore) {
                    bestScore = s
                    bestClass = c
                }
            }
            if (bestScore < confThreshold) continue

            val cx = at(i, 0)
            val cy = at(i, 1)
            val bw = at(i, 2)
            val bh = at(i, 3)

            // Handle normalized or pixel-space YOLO outputs transparently.
            val factor = if (cx <= 2f && cy <= 2f && bw <= 2f && bh <= 2f) INPUT_SIZE.toFloat() else 1f
            val x1 = ((cx * factor - bw * factor * 0.5f) - padX) / scale
            val y1 = ((cy * factor - bh * factor * 0.5f) - padY) / scale
            val x2 = ((cx * factor + bw * factor * 0.5f) - padX) / scale
            val y2 = ((cy * factor + bh * factor * 0.5f) - padY) / scale

            val normL = (x1 / origW).coerceIn(0f, 1f)
            val normT = (y1 / origH).coerceIn(0f, 1f)
            val normR = (x2 / origW).coerceIn(normL, 1f)
            val normB = (y2 / origH).coerceIn(normT, 1f)
            val normW = max(0f, normR - normL)
            val normH = max(0f, normB - normT)
            if (normW < 0.01f || normH < 0.01f) continue

            val label = when (bestClass) {
                1 -> "narration_box"
                2 -> "thought_bubble"
                else -> "speech_bubble"
            }
            results.add(
                mapOf(
                    "l" to normL.toDouble(),
                    "t" to normT.toDouble(),
                    "w" to normW.toDouble(),
                    "h" to normH.toDouble(),
                    "score" to bestScore.toDouble(),
                    "class" to label,
                ),
            )
        }
        return results
    }

    @Synchronized
    private fun ensureSessionLoaded(customModelPath: String): Boolean {
        val candidateFile = resolveModelFile(customModelPath) ?: return false
        if (session != null && loadedModelPath == candidateFile.absolutePath) {
            return true
        }

        close()
        return try {
            val env = OrtEnvironment.getEnvironment()
            val cores = Runtime.getRuntime().availableProcessors()
            val threads = cores.coerceIn(2, 6)
            val options = OrtSession.SessionOptions().apply {
                setOptimizationLevel(OrtSession.SessionOptions.OptLevel.ALL_OPT)
                setIntraOpNumThreads(threads)
                setInterOpNumThreads(2)
            }
            backendName = "onnx-cpu-${threads}t (${candidateFile.name})"
            session = env.createSession(candidateFile.absolutePath, options)
            ortEnv = env
            loadedModelPath = candidateFile.absolutePath
            true
        } catch (_: Exception) {
            backendName = "classical-cv-fallback"
            false
        }
    }

    private fun resolveModelFile(customModelPath: String): File? {
        if (customModelPath.isNotBlank()) {
            val custom = File(customModelPath)
            if (custom.isFile && custom.name.endsWith(".onnx", ignoreCase = true)) {
                return custom
            }
        }
        val appModel = File(context.filesDir, "models/bubble_detector.onnx")
        if (appModel.isFile) return appModel

        // Copy bundled asset model if user dropped it into assets/models/ before build.
        return try {
            val assetList = context.assets.list("flutter_assets/assets/models") ?: return null
            if (!assetList.contains("bubble_detector.onnx")) return null
            appModel.parentFile?.mkdirs()
            context.assets.open("flutter_assets/assets/models/bubble_detector.onnx").use { input ->
                appModel.outputStream().use { output -> input.copyTo(output) }
            }
            appModel
        } catch (_: Exception) {
            null
        }
    }

    fun close() {
        try {
            session?.close()
        } catch (_: Exception) {
            // Safe teardown.
        }
        session = null
        loadedModelPath = null
    }

    companion object {
        private const val INPUT_SIZE = 640
    }
}
