package dev.comicsub.comicsub

import android.graphics.BitmapFactory
import com.google.mlkit.vision.common.InputImage
import com.google.mlkit.vision.text.TextRecognition
import com.google.mlkit.vision.text.latin.TextRecognizerOptions
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

/**
 * Offline on-device English OCR handler powered by Google ML Kit Text Recognition (Latin).
 * All recognition executes locally on-device with zero network calls.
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
                        val text = recognizeBytes(imageBytes)
                        result.success(text)
                    } catch (e: Exception) {
                        result.error("OCR_ERROR", e.message ?: "ML Kit OCR failed.", null)
                    }
                }
            }

            else -> result.notImplemented()
        }
    }

    private suspend fun recognizeBytes(bytes: ByteArray): String {
        val bitmap = withContext(Dispatchers.Default) {
            BitmapFactory.decodeByteArray(bytes, 0, bytes.size)
        } ?: return ""

        return try {
            val inputImage = InputImage.fromBitmap(bitmap, 0)
            suspendCancellableCoroutine { cont ->
                recognizer.process(inputImage)
                    .addOnSuccessListener { visionText ->
                        if (cont.isActive) cont.resume(visionText.text ?: "")
                    }
                    .addOnFailureListener { error ->
                        if (cont.isActive) cont.resumeWithException(error)
                    }
            }
        } finally {
            bitmap.recycle()
        }
    }

    fun close() {
        try {
            recognizer.close()
        } catch (_: Exception) {
            // Safe teardown.
        }
    }
}
