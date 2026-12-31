package dev.comicsub.comicsub

import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.os.ParcelFileDescriptor
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.zip.ZipFile

/**
 * Native streaming archive & PDF reader with Zip Slip and decompression-bomb
 * protection. Reads directly from original storage paths without duplicating
 * entire archives into app cache.
 */
class ArchiveChannelHandler(private val scope: CoroutineScope) :
    MethodChannel.MethodCallHandler {

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        scope.launch {
            try {
                when (call.method) {
                    "listCbzEntries" -> {
                        val path = call.argument<String>("path") ?: ""
                        val entries = withContext(Dispatchers.IO) { listCbzEntries(path) }
                        result.success(entries)
                    }

                    "readCbzEntry" -> {
                        val path = call.argument<String>("path") ?: ""
                        val entry = call.argument<String>("entry") ?: ""
                        val bytes = withContext(Dispatchers.IO) { readCbzEntry(path, entry) }
                        result.success(bytes)
                    }

                    "getPdfPageCount" -> {
                        val path = call.argument<String>("path") ?: ""
                        val count = withContext(Dispatchers.IO) { getPdfPageCount(path) }
                        result.success(count)
                    }

                    "renderPdfPage" -> {
                        val path = call.argument<String>("path") ?: ""
                        val pageIndex = call.argument<Int>("pageIndex") ?: 0
                        val maxDim = call.argument<Int>("maxDimension") ?: 2048
                        val png = withContext(Dispatchers.IO) {
                            renderPdfPage(path, pageIndex, maxDim.coerceIn(512, 3072))
                        }
                        result.success(png)
                    }

                    "listCbrEntries", "readCbrEntry" -> {
                        result.error(
                            "CBR_UNSUPPORTED",
                            "This RAR/CBR variant requires an optional native libunrar decoder. Convert to CBZ for full lossless speed.",
                            null,
                        )
                    }

                    else -> result.notImplemented()
                }
            } catch (e: SecurityException) {
                result.error("SECURITY_ERROR", e.message, null)
            } catch (e: Exception) {
                result.error("ARCHIVE_ERROR", e.message ?: "Archive operation failed.", null)
            }
        }
    }

    private fun listCbzEntries(path: String): List<String> {
        val file = File(path)
        if (!file.isFile) throw IllegalArgumentException("CBZ file not found.")

        ZipFile(file).use { zip ->
            val out = ArrayList<String>()
            var count = 0
            var totalUncompressed = 0L
            val entries = zip.entries()
            while (entries.hasMoreElements()) {
                val entry = entries.nextElement()
                count++
                if (count > MAX_ENTRIES) {
                    throw SecurityException("Archive entry count exceeds safety limit.")
                }
                if (entry.isDirectory) continue
                val name = entry.name
                if (!isSafeEntryPath(name)) continue
                if (!isImageEntry(name)) continue
                val size = entry.size
                if (size > MAX_SINGLE_ENTRY_BYTES) continue
                if (size > 0) {
                    totalUncompressed += size
                    if (totalUncompressed > MAX_TOTAL_BYTES) {
                        throw SecurityException("Archive uncompressed size exceeds safety limit.")
                    }
                }
                out.add(name)
            }
            return out
        }
    }

    private fun readCbzEntry(path: String, entryName: String): ByteArray {
        if (!isSafeEntryPath(entryName)) {
            throw SecurityException("Unsafe archive entry path blocked.")
        }
        val file = File(path)
        if (!file.isFile) throw IllegalArgumentException("CBZ file not found.")

        ZipFile(file).use { zip ->
            val entry = zip.getEntry(entryName)
                ?: throw IllegalArgumentException("Entry not found: $entryName")
            if (entry.size > MAX_SINGLE_ENTRY_BYTES) {
                throw SecurityException("Single page exceeds 40 MB safety limit.")
            }
            zip.getInputStream(entry).use { input ->
                val buffer = ByteArrayOutputStream()
                val chunk = ByteArray(16 * 1024)
                var total = 0L
                while (true) {
                    val read = input.read(chunk)
                    if (read <= 0) break
                    total += read
                    if (total > MAX_SINGLE_ENTRY_BYTES) {
                        throw SecurityException("Decompressed page exceeded 40 MB safety limit.")
                    }
                    buffer.write(chunk, 0, read)
                }
                return buffer.toByteArray()
            }
        }
    }

    private fun getPdfPageCount(path: String): Int {
        val file = File(path)
        if (!file.isFile) throw IllegalArgumentException("PDF file not found.")
        ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY).use { fd ->
            PdfRenderer(fd).use { renderer ->
                return renderer.pageCount
            }
        }
    }

    private fun renderPdfPage(path: String, pageIndex: Int, maxDim: Int): ByteArray {
        val file = File(path)
        if (!file.isFile) throw IllegalArgumentException("PDF file not found.")
        ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY).use { fd ->
            PdfRenderer(fd).use { renderer ->
                if (pageIndex < 0 || pageIndex >= renderer.pageCount) {
                    throw IndexOutOfBoundsException("Invalid PDF page index: $pageIndex")
                }
                renderer.openPage(pageIndex).use { page ->
                    val longest = maxOf(page.width, page.height).coerceAtLeast(1)
                    val scale = maxDim.toFloat() / longest.toFloat()
                    val width = (page.width * scale).toInt().coerceIn(64, maxDim)
                    val height = (page.height * scale).toInt().coerceIn(64, maxDim)

                    val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
                    try {
                        bitmap.eraseColor(Color.WHITE)
                        page.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                        val out = ByteArrayOutputStream()
                        bitmap.compress(Bitmap.CompressFormat.PNG, 92, out)
                        return out.toByteArray()
                    } finally {
                        bitmap.recycle()
                    }
                }
            }
        }
    }

    private fun isSafeEntryPath(rawPath: String): Boolean {
        if (rawPath.isEmpty() || rawPath.contains('\u0000')) return false
        val normalized = rawPath.replace('\\', '/')
        if (normalized.startsWith("/")) return false
        if (normalized.length >= 2 && normalized[1] == ':') return false
        return normalized.split('/').none { it == ".." }
    }

    private fun isImageEntry(name: String): Boolean {
        val lower = name.lowercase()
        if (lower.contains("__macosx/")) return false
        val base = lower.substringAfterLast('/')
        if (base.isEmpty() || base.startsWith(".")) return false
        return IMAGE_EXTENSIONS.any { lower.endsWith(it) }
    }

    companion object {
        private const val MAX_ENTRIES = 2000
        private const val MAX_SINGLE_ENTRY_BYTES = 40L * 1024L * 1024L
        private const val MAX_TOTAL_BYTES = 800L * 1024L * 1024L
        private val IMAGE_EXTENSIONS = setOf(".jpg", ".jpeg", ".png", ".webp")
    }
}
