package dev.comicsub.comicsub

import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.Matrix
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
import kotlin.math.min

/**
 * Native streaming archive & high-DPI tiled PDF reader with Zip Slip and
 * decompression-bomb protection.
 *
 * Uses Google Drive PDF Viewer-style width-scaled vector region rendering so
 * stitched tall manhwa PDF pages remain razor-sharp at every zoom level
 * without ever hitting Android GPU texture limits or OOM.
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

                    "getPdfPageSizes" -> {
                        val path = call.argument<String>("path") ?: ""
                        val sizes = withContext(Dispatchers.IO) { getPdfPageSizes(path) }
                        result.success(sizes)
                    }

                    "renderPdfPage" -> {
                        val path = call.argument<String>("path") ?: ""
                        val pageIndex = call.argument<Int>("pageIndex") ?: 0
                        val targetWidth = call.argument<Int>("targetWidth")
                            ?: call.argument<Int>("maxDimension")
                            ?: 1440
                        val jpeg = withContext(Dispatchers.IO) {
                            renderPdfPage(path, pageIndex, targetWidth.coerceIn(512, 2200))
                        }
                        result.success(jpeg)
                    }

                    "renderPdfRegion" -> {
                        val path = call.argument<String>("path") ?: ""
                        val pageIndex = call.argument<Int>("pageIndex") ?: 0
                        val targetWidth = (call.argument<Int>("targetWidth") ?: 1440).coerceIn(512, 2200)
                        val startYFraction = (call.argument<Double>("startY") ?: 0.0).coerceIn(0.0, 1.0)
                        val heightFraction = (call.argument<Double>("height") ?: 1.0).coerceIn(0.01, 1.0)
                        val jpeg = withContext(Dispatchers.IO) {
                            renderPdfRegion(path, pageIndex, targetWidth, startYFraction, heightFraction)
                        }
                        result.success(jpeg)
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

    private val pdfLock = Any()
    private var cachedPdfPath: String? = null
    private var cachedPdfFd: ParcelFileDescriptor? = null
    private var cachedPdfRenderer: PdfRenderer? = null

    private fun <T> withPdfRenderer(path: String, block: (PdfRenderer) -> T): T {
        synchronized(pdfLock) {
            if (cachedPdfPath != path || cachedPdfRenderer == null) {
                closePdfLocked()
                val file = File(path)
                if (!file.isFile) throw IllegalArgumentException("PDF file not found.")
                val fd = ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
                try {
                    val renderer = PdfRenderer(fd)
                    cachedPdfPath = path
                    cachedPdfFd = fd
                    cachedPdfRenderer = renderer
                } catch (e: Exception) {
                    fd.close()
                    throw e
                }
            }
            return block(cachedPdfRenderer!!)
        }
    }

    private fun closePdfLocked() {
        try {
            cachedPdfRenderer?.close()
        } catch (_: Exception) {
            // Safe teardown.
        }
        try {
            cachedPdfFd?.close()
        } catch (_: Exception) {
            // Safe teardown.
        }
        cachedPdfRenderer = null
        cachedPdfFd = null
        cachedPdfPath = null
    }

    fun close() {
        synchronized(pdfLock) {
            closePdfLocked()
        }
    }

    private fun getPdfPageCount(path: String): Int {
        return withPdfRenderer(path) { renderer -> renderer.pageCount }
    }

    /** Returns exact width/height metadata for every PDF page so the reader reserves exact scroll layout heights before decoding. */
    private fun getPdfPageSizes(path: String): List<Map<String, Int>> {
        return withPdfRenderer(path) { renderer ->
            val sizes = ArrayList<Map<String, Int>>(renderer.pageCount)
            for (i in 0 until renderer.pageCount) {
                renderer.openPage(i).use { page ->
                    sizes.add(mapOf("w" to page.width, "h" to page.height))
                }
            }
            sizes
        }
    }

    /**
     * Renders a PDF page scaled by WIDTH (never crushing tall stitched manhwa
     * pages to a blurry 136px sliver!). Caps bitmap memory safely at 3800px height.
     */
    private fun renderPdfPage(path: String, pageIndex: Int, targetWidth: Int): ByteArray {
        return withPdfRenderer(path) { renderer ->
            if (pageIndex < 0 || pageIndex >= renderer.pageCount) {
                throw IndexOutOfBoundsException("Invalid PDF page index: $pageIndex")
            }
            renderer.openPage(pageIndex).use { page ->
                val pw = page.width.coerceAtLeast(1).toFloat()
                val ph = page.height.coerceAtLeast(1).toFloat()
                val widthScale = targetWidth.toFloat() / pw
                val maxHeightScale = MAX_FULL_BITMAP_HEIGHT.toFloat() / ph
                val scale = min(widthScale, maxHeightScale)
                val width = (pw * scale).toInt().coerceIn(64, targetWidth)
                val height = (ph * scale).toInt().coerceIn(64, MAX_FULL_BITMAP_HEIGHT)

                val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
                try {
                    bitmap.eraseColor(Color.WHITE)
                    page.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                    val out = ByteArrayOutputStream()
                    bitmap.compress(Bitmap.CompressFormat.JPEG, 90, out)
                    out.toByteArray()
                } finally {
                    bitmap.recycle()
                }
            }
        }
    }

    /**
     * Vector-sharp tiled PDF region rendering (Drive PDF Viewer style).
     * Reuses the open PdfRenderer so scrolling through stitched tall strips stays smooth.
     */
    private fun renderPdfRegion(
        path: String,
        pageIndex: Int,
        targetWidth: Int,
        startYFraction: Double,
        heightFraction: Double,
    ): ByteArray {
        return withPdfRenderer(path) { renderer ->
            if (pageIndex < 0 || pageIndex >= renderer.pageCount) {
                throw IndexOutOfBoundsException("Invalid PDF page index: $pageIndex")
            }
            renderer.openPage(pageIndex).use { page ->
                val pw = page.width.coerceAtLeast(1).toFloat()
                val ph = page.height.coerceAtLeast(1).toFloat()
                val scale = targetWidth.toFloat() / pw

                val fullScaledH = ph * scale
                val startY = (startYFraction * fullScaledH).toFloat()
                val regionH = (heightFraction * fullScaledH).toInt().coerceIn(16, MAX_TILE_HEIGHT)

                val bitmap = Bitmap.createBitmap(targetWidth, regionH, Bitmap.Config.ARGB_8888)
                try {
                    bitmap.eraseColor(Color.WHITE)
                    val matrix = Matrix().apply {
                        setScale(scale, scale)
                        postTranslate(0f, -startY)
                    }
                    page.render(bitmap, null, matrix, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                    val out = ByteArrayOutputStream()
                    bitmap.compress(Bitmap.CompressFormat.JPEG, 90, out)
                    out.toByteArray()
                } finally {
                    bitmap.recycle()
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
        private const val MAX_FULL_BITMAP_HEIGHT = 3800
        private const val MAX_TILE_HEIGHT = 2800
        private val IMAGE_EXTENSIONS = setOf(".jpg", ".jpeg", ".png", ".webp")
    }
}
