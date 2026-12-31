package dev.comicsub.comicsub

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.DocumentsContract
import android.provider.OpenableColumns
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

class MainActivity : FlutterActivity() {

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    private lateinit var keystoreHelper: KeystoreHelper
    private lateinit var archiveHandler: ArchiveChannelHandler
    private lateinit var ocrHandler: OcrChannelHandler
    private lateinit var detectorHandler: BubbleDetectorChannelHandler
    private lateinit var storageChannel: MethodChannel

    private var pendingResult: MethodChannel.Result? = null
    private var pendingRequestCode: Int = 0
    private var initialExternalFilePath: String? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        keystoreHelper = KeystoreHelper(applicationContext)
        archiveHandler = ArchiveChannelHandler(scope)
        ocrHandler = OcrChannelHandler(scope)
        detectorHandler = BubbleDetectorChannelHandler(applicationContext, scope)

        val messenger = flutterEngine.dartExecutor.binaryMessenger

        // 1. Hardware-backed Android Keystore AES-256-GCM channel
        MethodChannel(messenger, KEYSTORE_CHANNEL).setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "isHardwareBacked" -> result.success(keystoreHelper.isHardwareBacked())
                    "putSecret" -> {
                        val alias = call.argument<String>("alias") ?: ""
                        val value = call.argument<String>("value") ?: ""
                        keystoreHelper.putSecret(alias, value)
                        result.success(null)
                    }
                    "getSecret" -> {
                        val alias = call.argument<String>("alias") ?: ""
                        result.success(keystoreHelper.getSecret(alias))
                    }
                    "deleteSecret" -> {
                        val alias = call.argument<String>("alias") ?: ""
                        keystoreHelper.deleteSecret(alias)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            } catch (e: Exception) {
                result.error("KEYSTORE_ERROR", e.message ?: "Keystore error", null)
            }
        }

        // 2. Storage, permissions, SAF pickers, external VIEW/SEND intents & cache cleanup
        storageChannel = MethodChannel(messenger, STORAGE_CHANNEL)
        storageChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "getAppFilesDir" -> result.success(filesDir.absolutePath)
                "getCacheDir" -> result.success(cacheDir.absolutePath)
                "getInitialIntentFile" -> {
                    val path = initialExternalFilePath
                    initialExternalFilePath = null
                    result.success(path)
                }
                "clearCache" -> {
                    scope.launch {
                        val freed = withContext(Dispatchers.IO) { clearDir(cacheDir) }
                        result.success(freed)
                    }
                }
                "hasStoragePermission" -> result.success(hasAllFilesPermission())
                "requestStoragePermission" -> requestAllFilesPermission(result)
                "pickComicFile" -> launchFilePicker(
                    mimeTypes = arrayOf(
                        "application/pdf",
                        "application/zip",
                        "application/x-cbz",
                        "application/x-cbr",
                        "application/vnd.comicbook+zip",
                        "application/vnd.comicbook-rar",
                        "application/octet-stream",
                    ),
                    requestCode = REQ_PICK_COMIC_FILE,
                    result = result,
                )
                "pickComicFolder" -> launchFolderPicker(result)
                "pickModelFile" -> launchFilePicker(
                    mimeTypes = arrayOf("application/octet-stream", "*/*"),
                    requestCode = REQ_PICK_MODEL_FILE,
                    result = result,
                )
                else -> result.notImplemented()
            }
        }

        // 3. Streaming Archive & High-DPI Tiled PDF Reader channel
        MethodChannel(messenger, ARCHIVE_CHANNEL).setMethodCallHandler(archiveHandler)

        // 4. Offline Google ML Kit Latin OCR channel
        MethodChannel(messenger, OCR_CHANNEL).setMethodCallHandler(ocrHandler)

        // 5. On-Device ONNX Runtime Bubble Detector channel
        MethodChannel(messenger, DETECTOR_CHANNEL).setMethodCallHandler(detectorHandler)

        // Capture cold-start VIEW/SEND intent (e.g., opened from Telegram or File Manager)
        captureExternalIntent(intent, notifyFlutter = false)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        captureExternalIntent(intent, notifyFlutter = true)
    }

    private fun captureExternalIntent(intent: Intent?, notifyFlutter: Boolean) {
        if (intent == null) return
        val uri: Uri? = when (intent.action) {
            Intent.ACTION_VIEW -> intent.data
            Intent.ACTION_SEND -> {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
                } else {
                    @Suppress("DEPRECATION")
                    intent.getParcelableExtra(Intent.EXTRA_STREAM)
                }
            }
            else -> null
        }
        if (uri == null) return

        scope.launch {
            val resolved = withContext(Dispatchers.IO) {
                resolveDirectOrStagedComicPath(uri, subDir = "external_opens")
            } ?: return@launch

            if (notifyFlutter && ::storageChannel.isInitialized) {
                storageChannel.invokeMethod("onExternalFileOpened", resolved)
            } else {
                initialExternalFilePath = resolved
            }
        }
    }

    override fun onDestroy() {
        archiveHandler.close()
        ocrHandler.close()
        detectorHandler.close()
        scope.cancel()
        super.onDestroy()
    }

    private fun hasAllFilesPermission(): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            Environment.isExternalStorageManager()
        } else {
            true
        }
    }

    private fun requestAllFilesPermission(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            if (Environment.isExternalStorageManager()) {
                result.success(true)
                return
            }
            if (pendingResult != null) {
                result.error("BUSY", "Another request is already active.", null)
                return
            }
            pendingResult = result
            pendingRequestCode = REQ_MANAGE_STORAGE
            val intent = Intent(
                Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION,
                Uri.parse("package:$packageName"),
            )
            try {
                @Suppress("DEPRECATION")
                startActivityForResult(intent, REQ_MANAGE_STORAGE)
            } catch (_: Exception) {
                val fallback = Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION)
                @Suppress("DEPRECATION")
                startActivityForResult(fallback, REQ_MANAGE_STORAGE)
            }
        } else {
            result.success(true)
        }
    }

    private fun launchFilePicker(
        mimeTypes: Array<String>,
        requestCode: Int,
        result: MethodChannel.Result,
    ) {
        if (pendingResult != null) {
            result.error("BUSY", "Another picker is already open.", null)
            return
        }
        pendingResult = result
        pendingRequestCode = requestCode
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
            putExtra(Intent.EXTRA_MIME_TYPES, mimeTypes)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
        }
        @Suppress("DEPRECATION")
        startActivityForResult(intent, requestCode)
    }

    private fun launchFolderPicker(result: MethodChannel.Result) {
        if (pendingResult != null) {
            result.error("BUSY", "Another picker is already open.", null)
            return
        }
        pendingResult = result
        pendingRequestCode = REQ_PICK_COMIC_FOLDER
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
        }
        @Suppress("DEPRECATION")
        startActivityForResult(intent, REQ_PICK_COMIC_FOLDER)
    }

    @Deprecated("Handled via Activity result callback for lightweight zero-plugin bridge.")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)

        val callback = pendingResult ?: return
        if (requestCode != pendingRequestCode) return
        pendingResult = null
        pendingRequestCode = 0

        if (requestCode == REQ_MANAGE_STORAGE) {
            callback.success(hasAllFilesPermission())
            return
        }

        if (resultCode != Activity.RESULT_OK || data?.data == null) {
            callback.success(null)
            return
        }

        val uri = data.data!!
        try {
            contentResolver.takePersistableUriPermission(
                uri,
                Intent.FLAG_GRANT_READ_URI_PERMISSION,
            )
        } catch (_: Exception) {
            // Some providers do not grant persistable permissions.
        }

        scope.launch {
            val resolved = withContext(Dispatchers.IO) {
                when (requestCode) {
                    REQ_PICK_COMIC_FOLDER -> resolveRealPathFromTreeUri(uri)
                    REQ_PICK_MODEL_FILE -> copyModelToAppFiles(uri)
                    else -> resolveDirectOrStagedComicPath(uri)
                }
            }
            callback.success(resolved)
        }
    }

    private fun resolveRealPathFromTreeUri(uri: Uri): String? {
        val docId = DocumentsContract.getTreeDocumentId(uri) ?: return null
        val parts = docId.split(":")
        if (parts.size == 2 && parts[0].equals("primary", ignoreCase = true)) {
            val candidate = File(Environment.getExternalStorageDirectory(), parts[1])
            if (candidate.isDirectory && candidate.canRead()) {
                return candidate.absolutePath
            }
        }
        return null
    }

    private fun resolveDirectOrStagedComicPath(
        uri: Uri,
        subDir: String = "saf_imports",
    ): String? {
        // Prefer direct original storage path (zero duplication into cache).
        if (uri.scheme == "file") {
            return uri.path
        }
        if (DocumentsContract.isDocumentUri(this, uri)) {
            val docId = DocumentsContract.getDocumentId(uri)
            val parts = docId.split(":")
            if (parts.size == 2 && parts[0].equals("primary", ignoreCase = true)) {
                val direct = File(Environment.getExternalStorageDirectory(), parts[1])
                if (direct.isFile && direct.canRead()) {
                    return direct.absolutePath
                }
            }
        }

        // Scoped storage / Telegram content provider fallback (with size guard).
        val mime = contentResolver.getType(uri) ?: ""
        val fallbackExt = when {
            mime.contains("pdf", ignoreCase = true) -> ".pdf"
            mime.contains("cbr", ignoreCase = true) || mime.contains("rar", ignoreCase = true) -> ".cbr"
            else -> ".cbz"
        }
        val rawName = queryDisplayName(uri) ?: "shared_comic$fallbackExt"
        val safeBase = rawName.replace(Regex("[^a-zA-Z0-9._-]"), "_").ifBlank { "shared_comic$fallbackExt" }
        val finalName = if (safeBase.contains('.')) safeBase else "$safeBase$fallbackExt"

        val destDir = File(cacheDir, subDir).apply { mkdirs() }
        val destFile = File(destDir, finalName)
        contentResolver.openInputStream(uri)?.use { input ->
            destFile.outputStream().use { output ->
                val buffer = ByteArray(16 * 1024)
                var total = 0L
                while (true) {
                    val read = input.read(buffer)
                    if (read <= 0) break
                    total += read
                    if (total > MAX_EXTERNAL_FILE_BYTES) {
                        output.close()
                        destFile.delete()
                        return null
                    }
                    output.write(buffer, 0, read)
                }
            }
        } ?: return null
        return destFile.absolutePath
    }

    private fun copyModelToAppFiles(uri: Uri): String? {
        val name = queryDisplayName(uri) ?: "bubble_detector.onnx"
        if (!name.endsWith(".onnx", ignoreCase = true)) {
            return null
        }
        val modelsDir = File(filesDir, "models").apply { mkdirs() }
        val dest = File(modelsDir, "bubble_detector.onnx")
        contentResolver.openInputStream(uri)?.use { input ->
            dest.outputStream().use { output -> input.copyTo(output) }
        } ?: return null
        return dest.absolutePath
    }

    private fun queryDisplayName(uri: Uri): String? {
        return try {
            contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
                ?.use { cursor ->
                    if (cursor.moveToFirst()) cursor.getString(0) else null
                }
        } catch (_: Exception) {
            null
        }
    }

    private fun clearDir(dir: File): Long {
        if (!dir.exists()) return 0L
        var freed = 0L
        dir.listFiles()?.forEach { child ->
            freed += if (child.isDirectory) {
                val nested = clearDir(child)
                child.delete()
                nested
            } else {
                val len = child.length()
                if (child.delete()) len else 0L
            }
        }
        return freed
    }

    companion object {
        private const val KEYSTORE_CHANNEL = "dev.comicsub/keystore"
        private const val STORAGE_CHANNEL = "dev.comicsub/storage"
        private const val ARCHIVE_CHANNEL = "dev.comicsub/archive"
        private const val OCR_CHANNEL = "dev.comicsub/ocr"
        private const val DETECTOR_CHANNEL = "dev.comicsub/detector"

        private const val MAX_EXTERNAL_FILE_BYTES = 250L * 1024L * 1024L // 250 MB

        private const val REQ_PICK_COMIC_FILE = 4101
        private const val REQ_PICK_COMIC_FOLDER = 4102
        private const val REQ_PICK_MODEL_FILE = 4103
        private const val REQ_MANAGE_STORAGE = 4104
    }
}
