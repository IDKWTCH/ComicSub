package dev.comicsub.comicsub

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.ColorMatrix
import android.graphics.ColorMatrixColorFilter
import android.graphics.Paint
import com.google.mlkit.vision.common.InputImage
import com.google.mlkit.vision.text.TextRecognition
import com.google.mlkit.vision.text.latin.TextRecognizerOptions
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * High-speed offline on-device English OCR handler powered by Google ML Kit (Latin).
 *
 * `recognizePageBubbles` decodes the page bitmap ONCE, crops/upscales/enhances
 * every bubble natively using hardware-optimized Canvas + ColorMatrix (instead
 * of slow pure-Dart pixel loops and per-bubble PNG round-trips), and executes
 * ML Kit recognition concurrently with a bounded coroutine semaphore.
 */
class OcrChannelHandler(private val scope: CoroutineScope) :
    MethodChannel.MethodCallHandler {

    private val recognizer by lazy {
        TextRecognition.getClient(TextRecognizerOptions.DEFAULT_OPTIONS)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "isAvailable" -> result.success(true)

            "recognizeBytes" -> {
                val imageBytes = call.argument<ByteArray>("imageBytes")
                if (imageBytes == null || imageBytes.isEmpty()) {
                    result.success("")
                    return
                }
                scope.launch {
                    try {
                        val text = recognizeSingleBytes(imageBytes)
                        result.success(text)
                    } catch (e: Exception) {
                        result.error("OCR_ERROR", e.message ?: "ML Kit OCR failed.", null)
                    }
                }
            }

            "recognizePageBubbles" -> {
                val imageBytes = call.argument<ByteArray>("imageBytes")
                val rects = call.argument<List<Map<String, Double>>>("rects")
                if (imageBytes == null || imageBytes.isEmpty() || rects.isNullOrEmpty()) {
                    result.success(emptyList<String>())
                    return
                }
                scope.launch {
                    try {
                        val texts = recognizePageBubbles(imageBytes, rects)
                        result.success(texts)
                    } catch (e: Exception) {
                        result.error("OCR_BATCH_ERROR", e.message ?: "Batch OCR failed.", null)
                    }
                }
            }

            else -> result.notImplemented()
        }
    }

    private suspend fun recognizePageBubbles(
        pageBytes: ByteArray,
        rects: List<Map<String, Double>>,
    ): List<String> = withContext(Dispatchers.Default) {
        val pageBitmap = BitmapFactory.decodeByteArray(pageBytes, 0, pageBytes.size)
            ?: return@withContext List(rects.size) { "" }

        // Pre-build reusable grayscale + mild contrast ColorMatrix paint (zero per-pixel Dart loops!).
        val contrastPaint = Paint(Paint.FILTER_BITMAP_FLAG).apply {
            val saturation = ColorMatrix().apply { setSaturation(0f) }
            val c = 1.22f
            val t = (-0.5f * c + 0.5f) * 255f + 6f
            val contrast = ColorMatrix(
                floatArrayOf(
                    c, 0f, 0f, 0f, t,
                    0f, c, 0f, 0f, t,
                    0f, 0f, c, 0f, t,
                    0f, 0f, 0f, 1f, 0f,
                ),
            )
            saturation.postConcat(contrast)
            colorFilter = ColorMatrixColorFilter(saturation)
        }

        val semaphore = Semaphore(MAX_CONCURRENT_OCR)
        try {
            coroutineScope {
                rects.map { rect ->
                    async(Dispatchers.Default) {
                        val prepared = cropAndEnhance(pageBitmap, rect, contrastPaint)
                            ?: return@async ""
                        try {
                            semaphore.withPermit {
                                runMlKit(prepared)
                            }
                        } catch (_: Exception) {
                            ""
                        } finally {
                            prepared.recycle()
                        }
                    }
                }.awaitAll()
            }
        } finally {
            pageBitmap.recycle()
        }
    }

    private fun cropAndEnhance(
        page: Bitmap,
        rect: Map<String, Double>,
        paint: Paint,
    ): Bitmap? {
        val w = page.width
        val h = page.height
        if (w <= 4 || h <= 4) return null

        val l = (rect["l"] ?: 0.0).coerceIn(0.0, 1.0)
        val t = (rect["t"] ?: 0.0).coerceIn(0.0, 1.0)
        val rw = (rect["w"] ?: 0.0).coerceIn(0.0, 1.0 - l)
        val rh = (rect["h"] ?: 0.0).coerceIn(0.0, 1.0 - t)
        if (rw <= 0.002 || rh <= 0.002) return null

        val padW = rw * CROP_PADDING_RATIO
        val padH = rh * CROP_PADDING_RATIO
        val x0 = ((l - padW) * w).roundToInt().coerceIn(0, w - 1)
        val y0 = ((t - padH) * h).roundToInt().coerceIn(0, h - 1)
        val x1 = ((l + rw + padW) * w).roundToInt().coerceIn(x0 + 1, w)
        val y1 = ((t + rh + padH) * h).roundToInt().coerceIn(y0 + 1, h)

        val cropW = max(1, x1 - x0)
        val cropH = max(1, y1 - y0)
        val rawCrop = Bitmap.createBitmap(page, x0, y0, cropW, cropH)

        // Upscale tiny bubble text so ML Kit reads stylized comic fonts sharply.
        val scale = if (cropH < TARGET_MIN_HEIGHT_PX) {
            max(1.5f, TARGET_MIN_HEIGHT_PX.toFloat() / cropH.toFloat()).coerceAtMost(3.2f)
        } else {
            1.0f
        }
        val scaledW = min(1400, max(1, (cropW * scale).roundToInt()))
        val scaledH = min(1400, max(1, (cropH * scale).roundToInt()))

        val outW = scaledW + WHITE_MARGIN_PX * 2
        val outH = scaledH + WHITE_MARGIN_PX * 2
        val enhanced = Bitmap.createBitmap(outW, outH, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(enhanced)
        canvas.drawColor(Color.WHITE)

        val srcRect = android.graphics.Rect(0, 0, cropW, cropH)
        val dstRect = android.graphics.Rect(
            WHITE_MARGIN_PX,
            WHITE_MARGIN_PX,
            WHITE_MARGIN_PX + scaledW,
            WHITE_MARGIN_PX + scaledH,
        )
        canvas.drawBitmap(rawCrop, srcRect, dstRect, paint)
        rawCrop.recycle()
        return enhanced
    }

    private suspend fun recognizeSingleBytes(bytes: ByteArray): String {
        val bitmap = withContext(Dispatchers.Default) {
            BitmapFactory.decodeByteArray(bytes, 0, bytes.size)
        } ?: return ""
        return try {
            runMlKit(bitmap)
        } finally {
            bitmap.recycle()
        }
    }

    private suspend fun runMlKit(bitmap: Bitmap): String {
        val inputImage = InputImage.fromBitmap(bitmap, 0)
        return suspendCancellableCoroutine { cont ->
            recognizer.process(inputImage)
                .addOnSuccessListener { visionText ->
                    if (cont.isActive) cont.resume(visionText.text ?: "")
                }
                .addOnFailureListener { error ->
                    if (cont.isActive) cont.resumeWithException(error)
                }
        }
    }

    fun close() {
        try {
            recognizer.close()
        } catch (_: Exception) {
            // Safe teardown.
        }
    }

    companion object {
        private const val MAX_CONCURRENT_OCR = 4
        private const val CROP_PADDING_RATIO = 0.08
        private const val TARGET_MIN_HEIGHT_PX = 160
        private const val WHITE_MARGIN_PX = 14
    }
}
