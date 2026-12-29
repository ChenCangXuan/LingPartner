package com.dshpartner.dshpartner.share

import android.app.Activity
import android.content.ContentUris
import android.content.Context
import android.content.Intent
import android.database.Cursor
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.util.Base64
import android.util.Log
import com.dshpartner.dshpartner.phone.MediaDirectPathResolver
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import java.io.ByteArrayOutputStream
import java.io.File

/**
 * 纯 JVM 可测的 `DocumentsContract` / 外部存储文档 ID 原路径解析器。
 *
 * 仅在解析出的路径不含穿越段且真实可读时放行零拷贝直通，否则交由调用方回落临时流复制。
 */
object DocumentPathResolver {

    const val AUTH_EXTERNAL_STORAGE = "com.android.externalstorage.documents"
    const val AUTH_DOWNLOADS = "com.android.providers.downloads.documents"
    const val AUTH_MEDIA = "com.android.providers.media.documents"

    /**
     * 解析 `com.android.externalstorage.documents` 的 `documentId`（如 `primary:Download/a.pdf`、
     * `home:note.md` 或外置卷 `<volId>:DCIM/1.jpg`）。
     */
    fun parseExternalStorageDocumentId(
        docId: String?,
        primaryRoot: String = "/storage/emulated/0",
    ): String? {
        val raw = docId?.trim().orEmpty()
        if (raw.isEmpty()) return null
        val colon = raw.indexOf(':')
        if (colon <= 0) return null
        val volume = raw.substring(0, colon).trim()
        val rel = raw.substring(colon + 1).trimStart('/')
        if (hasPathTraversal(rel) || hasPathTraversal(volume)) return null
        val base = primaryRoot.trimEnd('/')
        return when {
            volume.equals("primary", ignoreCase = true) ->
                if (rel.isEmpty()) base else "$base/$rel"
            volume.equals("home", ignoreCase = true) ->
                if (rel.isEmpty()) "$base/Documents" else "$base/Documents/$rel"
            volume.matches(Regex("[A-Za-z0-9_-]{2,64}")) ->
                if (rel.isEmpty()) "/storage/$volume" else "/storage/$volume/$rel"
            else -> null
        }
    }

    /**
     * 解析 `com.android.providers.downloads.documents` 中的 `raw:<absPath>` 形态。
     */
    fun parseDownloadsRawDocumentId(docId: String?): String? {
        val raw = docId?.trim().orEmpty()
        if (!raw.startsWith("raw:")) return null
        val path = raw.removePrefix("raw:").trim()
        if (!path.startsWith("/") || hasPathTraversal(path)) return null
        return path
    }

    /**
     * 尝试从系统 `Uri` 解析真实可读的本机绝对路径（`File(path).isFile && File(path).canRead()`）。
     * 无法解析或无直读权限时返回 `null`。
     */
    @Suppress("DEPRECATION")
    fun resolveReadableDirectPath(context: Context, uri: Uri): String? {
        return try {
            val externalRoot = runCatching { Environment.getExternalStorageDirectory()?.absolutePath }
                .getOrNull() ?: "/storage/emulated/0"

            if (uri.scheme.equals("file", ignoreCase = true)) {
                val p = uri.path
                return takeIfReadable(p)
            }

            if (DocumentsContract.isDocumentUri(context, uri)) {
                val docId = DocumentsContract.getDocumentId(uri)
                when (uri.authority) {
                    AUTH_EXTERNAL_STORAGE -> {
                        val candidate = parseExternalStorageDocumentId(docId, externalRoot)
                        return takeIfReadable(candidate)
                    }
                    AUTH_DOWNLOADS -> {
                        parseDownloadsRawDocumentId(docId)?.let { rawPath ->
                            takeIfReadable(rawPath)?.let { return it }
                        }
                        val numericId = docId.removePrefix("msf:").toLongOrNull()
                        if (numericId != null) {
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                                val dlUri = ContentUris.withAppendedId(
                                    MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                                    numericId,
                                )
                                queryMediaStorePath(context, dlUri, externalRoot)?.let { return it }
                            }
                            val publicDlUri = ContentUris.withAppendedId(
                                Uri.parse("content://downloads/public_downloads"),
                                numericId,
                            )
                            queryMediaStorePath(context, publicDlUri, externalRoot)?.let { return it }
                        }
                    }
                    AUTH_MEDIA -> {
                        val parts = docId.split(':')
                        if (parts.size == 2) {
                            val id = parts[1].toLongOrNull()
                            if (id != null) {
                                val contentUri = when (parts[0]) {
                                    "image" -> ContentUris.withAppendedId(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, id)
                                    "video" -> ContentUris.withAppendedId(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, id)
                                    "audio" -> ContentUris.withAppendedId(MediaStore.Audio.Media.EXTERNAL_CONTENT_URI, id)
                                    "document" -> if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                                        ContentUris.withAppendedId(MediaStore.Downloads.EXTERNAL_CONTENT_URI, id)
                                    } else {
                                        null
                                    }
                                    else -> null
                                }
                                if (contentUri != null) {
                                    queryMediaStorePath(context, contentUri, externalRoot)?.let { return it }
                                }
                            }
                        }
                    }
                }
            }

            if (uri.scheme.equals("content", ignoreCase = true)) {
                queryMediaStorePath(context, uri, externalRoot)?.let { return it }
            }
            null
        } catch (_: Throwable) {
            null
        }
    }

    @Suppress("DEPRECATION")
    private fun queryMediaStorePath(context: Context, uri: Uri, externalRoot: String): String? {
        val cols = mutableListOf(
            MediaStore.MediaColumns.DATA,
            MediaStore.MediaColumns.DISPLAY_NAME,
        )
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            cols.add(MediaStore.MediaColumns.RELATIVE_PATH)
        }
        return runCatching {
            context.contentResolver.query(uri, cols.toTypedArray(), null, null, null)?.use { c ->
                if (!c.moveToFirst()) return@use null
                val dataIdx = c.getColumnIndex(MediaStore.MediaColumns.DATA)
                val nameIdx = c.getColumnIndex(MediaStore.MediaColumns.DISPLAY_NAME)
                val relIdx = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    c.getColumnIndex(MediaStore.MediaColumns.RELATIVE_PATH)
                } else {
                    -1
                }
                val dataPath = if (dataIdx >= 0 && !c.isNull(dataIdx)) c.getString(dataIdx) else null
                val displayName = if (nameIdx >= 0 && !c.isNull(nameIdx)) c.getString(nameIdx) else null
                val relPath = if (relIdx >= 0 && !c.isNull(relIdx)) c.getString(relIdx) else null
                MediaDirectPathResolver.resolveReadablePath(
                    dataPath = dataPath,
                    relativePath = relPath,
                    displayName = displayName,
                    externalRoot = externalRoot,
                )
            }
        }.getOrNull()
    }

    private fun takeIfReadable(path: String?): String? {
        val p = path?.trim().orEmpty()
        if (!p.startsWith("/") || hasPathTraversal(p)) return null
        return runCatching {
            val file = File(p)
            if (file.isFile && file.canRead()) file.absolutePath else null
        }.getOrNull()
    }

    private fun hasPathTraversal(path: String): Boolean =
        path.split('/', '\\').any { it == ".." }
}

/**
 * 系统文件/图片/包选择器插件（`dshpartner/documentPicker`）。
 *
 * 零拷贝原路径直通策略：
 * - 当 `MANAGE_EXTERNAL_STORAGE` 已授权或 `MediaStore.DATA` / `DocumentsContract` 解析出的
 *   原始路径满足 `File(path).canRead()` 时，直接返回原始绝对路径（`path` + `zeroCopy=true`），
 *   严禁拷贝进应用私有目录；
 * - 仅当 URI 无法直接以文件路径读取（如云端文档提供方或受限隔离区）时，按需回落临时流复制到
 *   `cacheDir/picked_temp/`（`zeroCopy=false`）。
 */
class DocumentPickerPlugin :
    FlutterPlugin,
    MethodChannel.MethodCallHandler,
    ActivityAware,
    PluginRegistry.ActivityResultListener {

    private var channel: MethodChannel? = null
    private var appContext: Context? = null
    private var activity: Activity? = null
    private var binding: ActivityPluginBinding? = null
    private var pending: MethodChannel.Result? = null

    private var pendingMode: String = MODE_FILE
    private var pendingIncludeBytes: Boolean = false

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        appContext = binding.applicationContext
        val created = MethodChannel(binding.binaryMessenger, CHANNEL)
        created.setMethodCallHandler(this)
        channel = created
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        appContext = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding.activity
        this.binding = binding
        binding.addActivityResultListener(this)
    }

    override fun onDetachedFromActivityForConfigChanges() {
        binding?.removeActivityResultListener(this)
        activity = null
        binding = null
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        onAttachedToActivity(binding)
    }

    override fun onDetachedFromActivity() {
        binding?.removeActivityResultListener(this)
        activity = null
        binding = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            val args = call.arguments as? Map<*, *>
            val preferPath = args?.get("preferPath") as? Boolean == true
            val includeBytesArg = args?.get("includeBytes") as? Boolean
            // 兼容旧版 DocumentPickerChannel.pickFile/pickImage（未传 args 时仍回传 dataBase64，但可读外部路径绝不拷入私有缓存目录）；
            // 显式传 preferPath=true / includeBytes=false 或调用 pickFilePath/pickImagePath 时纯零拷贝返回原路径不读字节。
            val defaultIncludeBytes = !preferPath && (includeBytesArg ?: true)
            when (call.method) {
                "pickFile" -> {
                    val mime = (args?.get("mimeType") as? String)?.takeIf { it.isNotBlank() } ?: "*/*"
                    pickFile(result, mime, includeBytes = defaultIncludeBytes)
                }
                "pickImage" -> pickFile(result, "image/*", includeBytes = defaultIncludeBytes)
                "pickFilePath" -> {
                    val mime = (args?.get("mimeType") as? String)?.takeIf { it.isNotBlank() } ?: "*/*"
                    pickFile(result, mime, includeBytes = false)
                }
                "pickImagePath" -> pickFile(result, "image/*", includeBytes = false)
                "pickBundleZip" -> pickZipDocument(result, MODE_BUNDLE_ZIP)
                "pickPetZip" -> pickZipDocument(result, MODE_PET_ZIP)
                "resolvePath" -> {
                    val ctx = appContext ?: activity
                    val rawUri = (args?.get("uri") as? String)?.trim().orEmpty()
                    if (ctx == null || rawUri.isEmpty()) {
                        result.success(mapOf("ok" to false, "path" to null, "zeroCopy" to false))
                    } else {
                        val resolved = DocumentPathResolver.resolveReadableDirectPath(ctx, Uri.parse(rawUri))
                        result.success(
                            mapOf(
                                "ok" to (resolved != null),
                                "path" to resolved,
                                "zeroCopy" to (resolved != null),
                            ),
                        )
                    }
                }
                else -> result.notImplemented()
            }
        } catch (error: Throwable) {
            Log.w(TAG, "onMethodCall failed ex=${error.javaClass.simpleName}")
            result.success(mapOf("ok" to false, "code" to CODE_READ_FAILED))
        }
    }

    private fun pickZipDocument(result: MethodChannel.Result, mode: String) {
        val host = activity
        if (host == null) {
            result.success(mapOf("ok" to false, "code" to CODE_NO_ACTIVITY))
            return
        }
        if (pending != null) {
            result.success(mapOf("ok" to false, "code" to CODE_BUSY))
            return
        }
        pending = result
        pendingMode = mode
        pendingIncludeBytes = false
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "*/*"
            putExtra(
                Intent.EXTRA_MIME_TYPES,
                arrayOf("application/zip", "application/x-zip-compressed", "application/octet-stream"),
            )
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
        }
        try {
            host.startActivityForResult(intent, REQUEST_CODE)
        } catch (e: Throwable) {
            pending = null
            pendingMode = MODE_FILE
            Log.w(TAG, "$CODE_NO_ACTIVITY ex=${e.javaClass.simpleName}")
            result.success(mapOf("ok" to false, "code" to CODE_NO_ACTIVITY))
        }
    }

    private fun stageBundleZip(
        context: Context,
        uri: Uri,
        name: String,
        overwrite: Boolean = false,
    ): String? {
        val inbox = File(context.filesDir, INBOX_DIR)
        if (!inbox.exists() && !inbox.mkdirs()) return null
        val safe = name.replace(Regex("[^A-Za-z0-9._-]"), "_").take(96)
        val fileName = if (overwrite) {
            "pet_${System.currentTimeMillis()}_${if (safe.isEmpty()) "pack.zip" else safe}"
        } else {
            if (safe.isEmpty()) "bundle.zip" else safe
        }
        val target = File(inbox, fileName)
        if (!overwrite && target.exists() && target.length() > 0L) return target.absolutePath
        val stream = context.contentResolver.openInputStream(uri) ?: return null
        val tmp = File(inbox, "${target.name}.part")
        stream.use { input ->
            tmp.outputStream().buffered().use { output -> input.copyTo(output) }
        }
        if (target.exists()) target.delete()
        return if (tmp.renameTo(target)) target.absolutePath else null
    }

    private fun stageTempCopy(context: Context, uri: Uri, name: String): File? {
        val tempDir = File(context.cacheDir, TEMP_PICK_DIR)
        if (!tempDir.exists() && !tempDir.mkdirs()) return null
        pruneStaleTempFiles(tempDir)
        val safe = name.replace(Regex("[^A-Za-z0-9._-]"), "_").take(80).ifEmpty { "picked_file" }
        val target = File(tempDir, "${System.currentTimeMillis()}_$safe")
        val tmp = File(tempDir, "${target.name}.part")
        val stream = context.contentResolver.openInputStream(uri) ?: return null
        var total = 0L
        stream.use { input ->
            tmp.outputStream().buffered().use { output ->
                val buf = ByteArray(64 * 1024)
                while (true) {
                    val n = input.read(buf)
                    if (n <= 0) break
                    total += n
                    if (total > MAX_TEMP_COPY_BYTES) {
                        tmp.delete()
                        return null
                    }
                    output.write(buf, 0, n)
                }
            }
        }
        if (total <= 0L) {
            tmp.delete()
            return null
        }
        return if (tmp.renameTo(target)) target else {
            tmp.delete()
            null
        }
    }

    private fun pruneStaleTempFiles(dir: File) {
        runCatching {
            val cutoff = System.currentTimeMillis() - TEMP_TTL_MS
            dir.listFiles()?.forEach { file ->
                if (file.isFile && file.lastModified() < cutoff) {
                    file.delete()
                }
            }
        }
    }

    private fun pickFile(
        result: MethodChannel.Result,
        mimeType: String = "*/*",
        includeBytes: Boolean = false,
    ) {
        val host = activity
        if (host == null) {
            result.success(mapOf("ok" to false, "code" to CODE_NO_ACTIVITY))
            return
        }
        if (pending != null) {
            result.success(mapOf("ok" to false, "code" to CODE_BUSY))
            return
        }
        pending = result
        pendingMode = MODE_FILE
        pendingIncludeBytes = includeBytes
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = mimeType
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
        }
        try {
            host.startActivityForResult(intent, REQUEST_CODE)
        } catch (e: Throwable) {
            pending = null
            pendingIncludeBytes = false
            Log.w(TAG, "$CODE_NO_ACTIVITY ex=${e.javaClass.simpleName}")
            result.success(mapOf("ok" to false, "code" to CODE_NO_ACTIVITY))
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQUEST_CODE) return false
        val reply = pending ?: return true
        val mode = pendingMode
        val includeBytes = pendingIncludeBytes
        pending = null
        pendingMode = MODE_FILE
        pendingIncludeBytes = false
        try {
            if (resultCode != Activity.RESULT_OK || data?.data == null) {
                reply.success(mapOf("ok" to false, "code" to CODE_CANCELLED))
                return true
            }
            val uri = data.data!!
            val context = appContext ?: activity
            if (context == null) {
                reply.success(mapOf("ok" to false, "code" to CODE_NO_ACTIVITY))
                return true
            }
            try {
                context.contentResolver.takePersistableUriPermission(
                    uri,
                    Intent.FLAG_GRANT_READ_URI_PERMISSION,
                )
            } catch (e: Throwable) {
                Log.w(TAG, "persist_failed ex=${e.javaClass.simpleName}")
            }

            val meta = queryMeta(context, uri)
            val directPath = DocumentPathResolver.resolveReadableDirectPath(context, uri)

            if (mode == MODE_BUNDLE_ZIP || mode == MODE_PET_ZIP) {
                if (directPath != null) {
                    Log.i(TAG, "picked zip zeroCopy=true mode=$mode")
                    reply.success(
                        mapOf(
                            "ok" to true,
                            "code" to "ok",
                            "name" to meta.first,
                            "uri" to uri.toString(),
                            "path" to directPath,
                            "zeroCopy" to true,
                        ),
                    )
                    return true
                }
                val staged = stageBundleZip(
                    context,
                    uri,
                    meta.first,
                    overwrite = (mode == MODE_PET_ZIP),
                )
                if (staged == null) {
                    reply.success(mapOf("ok" to false, "code" to CODE_COPY_FAILED))
                    return true
                }
                Log.i(TAG, "picked zip zeroCopy=false mode=$mode")
                reply.success(
                    mapOf(
                        "ok" to true,
                        "code" to "ok",
                        "name" to meta.first,
                        "uri" to uri.toString(),
                        "path" to staged,
                        "zeroCopy" to false,
                    ),
                )
                return true
            }

            // 零拷贝原路径直通：可读外部原路径直接返回，不再强制拷入私有缓存目录。
            if (directPath != null) {
                val file = File(directPath)
                val size = file.length()
                if (size <= 0L) {
                    reply.success(mapOf("ok" to false, "code" to CODE_EMPTY))
                    return true
                }
                val payload = linkedMapOf<String, Any?>(
                    "ok" to true,
                    "code" to "ok",
                    "name" to meta.first,
                    "mime" to meta.second,
                    "uri" to uri.toString(),
                    "path" to directPath,
                    "size" to size,
                    "zeroCopy" to true,
                )
                if (includeBytes) {
                    if (size > MAX_BYTES) {
                        reply.success(mapOf("ok" to false, "code" to CODE_TOO_LARGE))
                        return true
                    }
                    payload["dataBase64"] = Base64.encodeToString(file.readBytes(), Base64.NO_WRAP)
                }
                Log.i(TAG, "picked zeroCopy=true size=$size mime=${meta.second}")
                reply.success(payload)
                return true
            }

            // 无法直读原路径时按需回落临时流复制。
            val tempFile = stageTempCopy(context, uri, meta.first)
            if (tempFile == null) {
                // 若是超限或空文件，按需检查流读取报错码
                val probe = context.contentResolver.openInputStream(uri)?.use { readCapped(it, MAX_BYTES) }
                val errCode = when {
                    probe == null -> CODE_TOO_LARGE
                    probe.isEmpty() -> CODE_EMPTY
                    else -> CODE_READ_FAILED
                }
                reply.success(mapOf("ok" to false, "code" to errCode))
                return true
            }
            val size = tempFile.length()
            val payload = linkedMapOf<String, Any?>(
                "ok" to true,
                "code" to "ok",
                "name" to meta.first,
                "mime" to meta.second,
                "uri" to uri.toString(),
                "path" to tempFile.absolutePath,
                "size" to size,
                "zeroCopy" to false,
            )
            if (includeBytes) {
                if (size > MAX_BYTES) {
                    runCatching { tempFile.delete() }
                    reply.success(mapOf("ok" to false, "code" to CODE_TOO_LARGE))
                    return true
                }
                payload["dataBase64"] = Base64.encodeToString(tempFile.readBytes(), Base64.NO_WRAP)
            }
            Log.i(TAG, "picked zeroCopy=false size=$size mime=${meta.second}")
            reply.success(payload)
            return true
        } catch (e: Throwable) {
            Log.w(TAG, "$CODE_READ_FAILED ex=${e.javaClass.simpleName}")
            reply.success(mapOf("ok" to false, "code" to CODE_READ_FAILED))
            return true
        }
    }

    private fun queryMeta(context: Context, uri: Uri): Pair<String, String> {
        var name = uri.lastPathSegment?.substringAfterLast('/') ?: "file"
        var cursor: Cursor? = null
        try {
            cursor = context.contentResolver.query(uri, null, null, null, null)
            if (cursor != null && cursor.moveToFirst()) {
                val idx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (idx >= 0) {
                    val v = cursor.getString(idx)
                    if (!v.isNullOrBlank()) name = v
                }
            }
        } catch (e: Throwable) {
            Log.w(TAG, "query_failed ex=${e.javaClass.simpleName}")
        } finally {
            cursor?.close()
        }
        val mime = runCatching { context.contentResolver.getType(uri) }.getOrNull() ?: ""
        return Pair(name, mime)
    }

    private fun readCapped(stream: java.io.InputStream, cap: Int): ByteArray? {
        val out = ByteArrayOutputStream()
        val buf = ByteArray(64 * 1024)
        var total = 0
        while (true) {
            val n = stream.read(buf)
            if (n <= 0) break
            total += n
            if (total > cap) return null
            out.write(buf, 0, n)
        }
        return out.toByteArray()
    }

    companion object {
        const val CHANNEL = "dshpartner/documentPicker"
        private const val TAG = "DocPicker"
        private const val REQUEST_CODE = 0x0D0C
        private const val MAX_BYTES = 32 * 1024 * 1024
        private const val MAX_TEMP_COPY_BYTES = 256L * 1024L * 1024L
        private const val TEMP_TTL_MS = 24L * 60L * 60L * 1000L

        private const val INBOX_DIR = "inbox"
        private const val TEMP_PICK_DIR = "picked_temp"

        private const val MODE_FILE = "file"
        private const val MODE_BUNDLE_ZIP = "bundle_zip"
        private const val MODE_PET_ZIP = "pet_zip"

        const val CODE_CANCELLED = "cancelled"
        const val CODE_NO_ACTIVITY = "no_activity"
        const val CODE_BUSY = "busy"
        const val CODE_READ_FAILED = "read_failed"
        const val CODE_TOO_LARGE = "too_large"
        const val CODE_EMPTY = "empty"
        const val CODE_COPY_FAILED = "copy_failed"

        fun register(engine: FlutterEngine) {
            engine.plugins.add(DocumentPickerPlugin())
        }
    }
}
