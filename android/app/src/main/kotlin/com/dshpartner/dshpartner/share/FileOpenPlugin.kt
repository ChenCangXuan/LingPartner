package com.dshpartner.dshpartner.share

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.provider.Settings
import android.util.Log
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/**
 * 原生文件打开、分享与保存到系统下载目录通道。
 *
 * 设计约束：
 * 1. 已位于 `cacheDir` / `filesDir` / `externalCacheDir` / `externalFilesDir`
 *    （与 `res/xml/file_paths.xml` 共享面一致）内的文件直接由 `FileProvider.getUriForFile`
 *    零拷贝直出，不做二次复制；
 * 2. 位于共享面之外的文件拷贝、目录打包与写入系统 `Downloads` 全部在后台 IO 线程执行，
 *    避免大文件阻塞 UI 主线程引发 ANR；
 * 3. 保留原中文文件名，仅为所有 `ACTION_VIEW` / `ACTION_SEND` 意图补齐 `Intent.clipData`
 *    与 `FLAG_GRANT_READ_URI_PERMISSION`；
 * 4. `.apk` 文件在缺少未知来源安装权限时引导进入系统 `REQUEST_INSTALL_PACKAGES` 授权页。
 */
class FileOpenPlugin : FlutterPlugin, MethodChannel.MethodCallHandler, ActivityAware {

    private var channel: MethodChannel? = null
    private var appContext: Context? = null
    private var activity: Activity? = null
    private val mainHandler = Handler(Looper.getMainLooper())
    @Volatile
    private var ioExecutor: ExecutorService? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        appContext = binding.applicationContext
        ioExecutor = newIoExecutor()
        val created = MethodChannel(binding.binaryMessenger, CHANNEL)
        created.setMethodCallHandler(this)
        channel = created
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        appContext = null
        activity = null
        ioExecutor?.shutdownNow()
        ioExecutor = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding.activity
    }

    override fun onDetachedFromActivityForConfigChanges() {
        activity = null
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        activity = binding.activity
    }

    override fun onDetachedFromActivity() {
        activity = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "openFile" -> handleOpenFile(
                filePath = call.argument<String>("filePath") ?: call.argument<String>("path"),
                title = call.argument<String>("title"),
                result = result,
            )
            "openDirectory" -> runOnMain {
                result.success(
                    openDirectory(
                        call.argument<String>("path"),
                        call.argument<String>("title"),
                    ),
                )
            }
            "shareFile" -> handleShareFile(
                path = call.argument<String>("path") ?: call.argument<String>("filePath"),
                title = call.argument<String>("title"),
                mime = call.argument<String>("mime"),
                result = result,
            )
            "shareDirectory" -> handleShareDirectory(
                path = call.argument<String>("path"),
                title = call.argument<String>("title"),
                result = result,
            )
            "saveToDownloads" -> handleSaveToDownloads(
                filePath = call.argument<String>("filePath") ?: call.argument<String>("path"),
                fileName = call.argument<String>("fileName"),
                mime = call.argument<String>("mime"),
                result = result,
            )
            else -> runOnMain { result.notImplemented() }
        }
    }

    private fun handleOpenFile(
        filePath: String?,
        title: String?,
        result: MethodChannel.Result,
    ) {
        val context = foregroundContext()
        if (context == null) {
            replyOnMain(result, fail(CODE_NO_CONTEXT))
            return
        }
        if (filePath.isNullOrEmpty()) {
            replyOnMain(result, fail(CODE_ARG_MISSING))
            return
        }
        val providerRoots = collectProviderRoots(context)
        val cacheDir = context.cacheDir
        runOnIo(
            onFailure = { replyOnMain(result, fail(CODE_UNEXPECTED)) },
        ) {
            val source = File(filePath)
            if (!source.isAbsolute || !source.isFile || source.length() <= 0L) {
                replyOnMain(result, fail(CODE_FILE_INVALID))
                return@runOnIo
            }
            val mime = resolveMimeWithSystemFallback(source.name)
            if (mime == null) {
                replyOnMain(result, fail(CODE_NO_MIME))
                return@runOnIo
            }
            val prepared = try {
                prepareSharableFile(
                    source = source,
                    providerRoots = providerRoots,
                    cacheDir = cacheDir,
                )
            } catch (e: Exception) {
                Log.w(TAG, "$CODE_COPY_FAILED ex=${e.javaClass.simpleName}")
                replyOnMain(result, fail(CODE_COPY_FAILED, mime))
                return@runOnIo
            }
            if (prepared == null) {
                replyOnMain(result, fail(CODE_COPY_FAILED, mime))
                return@runOnIo
            }
            runOnMain {
                val activeCtx = foregroundContext()
                if (activeCtx == null) {
                    result.success(fail(CODE_NO_CONTEXT, mime))
                    return@runOnMain
                }
                result.success(
                    launchOpenFileIntent(
                        context = activeCtx,
                        file = prepared.file,
                        mime = mime,
                        title = title,
                        zeroCopy = prepared.zeroCopy,
                    ),
                )
            }
        }
    }

    private fun launchOpenFileIntent(
        context: Context,
        file: File,
        mime: String,
        title: String?,
        zeroCopy: Boolean,
    ): Map<String, Any?> {
        if (mime == MIME_APK && !context.packageManager.canRequestPackageInstalls()) {
            val opened = openInstallPermissionSettings(context)
            Log.i(TAG, "openFile apk install permission required settingsOpened=$opened")
            return buildMap {
                put("ok", false)
                put("code", CODE_INSTALL_PERMISSION_REQUIRED)
                put("mime", mime)
                put("permissionSettingsOpened", opened)
            }
        }

        val uri = try {
            FileProvider.getUriForFile(
                context,
                "${context.packageName}.$FILE_PROVIDER_SUFFIX",
                file,
            )
        } catch (e: IllegalArgumentException) {
            Log.w(TAG, "$CODE_PROVIDER ex=${e.javaClass.simpleName}")
            return fail(CODE_PROVIDER, mime)
        }

        val label = title?.trim().takeUnless { it.isNullOrEmpty() } ?: file.name
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, mime)
            clipData = ClipData.newUri(context.contentResolver, label, uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            if (activity == null) addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            putExtra(Intent.EXTRA_TITLE, label)
        }

        return try {
            context.startActivity(intent)
            Log.i(
                TAG,
                "openFile dispatched mime=$mime size=${file.length()} zeroCopy=$zeroCopy",
            )
            mapOf(
                "ok" to true,
                "code" to "ok",
                "mime" to mime,
                "zeroCopy" to zeroCopy,
            )
        } catch (e: ActivityNotFoundException) {
            Log.w(TAG, "$CODE_NO_HANDLER ex=${e.javaClass.simpleName}")
            fail(CODE_NO_HANDLER, mime)
        } catch (e: SecurityException) {
            Log.w(TAG, "$CODE_SECURITY ex=${e.javaClass.simpleName}")
            fail(CODE_SECURITY, mime)
        } catch (e: Exception) {
            Log.w(TAG, "$CODE_UNEXPECTED ex=${e.javaClass.simpleName}")
            fail(CODE_UNEXPECTED, mime)
        }
    }

    private fun openInstallPermissionSettings(context: Context): Boolean {
        val packageUri = Uri.parse("package:${context.packageName}")
        val flags = if (activity == null) Intent.FLAG_ACTIVITY_NEW_TASK else 0
        return try {
            context.startActivity(
                Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, packageUri).addFlags(flags),
            )
            true
        } catch (e: ActivityNotFoundException) {
            Log.i(TAG, "$CODE_SETTINGS_FALLBACK ex=${e.javaClass.simpleName}")
            try {
                context.startActivity(
                    Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, packageUri).addFlags(flags),
                )
                true
            } catch (e2: ActivityNotFoundException) {
                Log.w(TAG, "$CODE_SETTINGS_MISSING ex=${e2.javaClass.simpleName}")
                false
            }
        } catch (e: Exception) {
            Log.w(TAG, "$CODE_UNEXPECTED ex=${e.javaClass.simpleName}")
            false
        }
    }

    private fun openDirectory(path: String?, title: String?): Map<String, Any?> {
        val context = foregroundContext() ?: return fail(CODE_NO_CONTEXT)
        if (path.isNullOrEmpty()) return fail(CODE_ARG_MISSING)

        val dir = File(path)
        if (!dir.isAbsolute || !dir.isDirectory) return fail(CODE_NOT_DIRECTORY)

        val uri = try {
            FileProvider.getUriForFile(
                context,
                "${context.packageName}.$FILE_PROVIDER_SUFFIX",
                dir,
            )
        } catch (e: IllegalArgumentException) {
            Log.w(TAG, "$CODE_PROVIDER ex=${e.javaClass.simpleName}")
            return fail(CODE_PROVIDER)
        }

        val label = title?.trim().takeUnless { it.isNullOrEmpty() } ?: dir.name
        val candidates = listOf("resource/folder", "vnd.android.document/directory", WILDCARD_MIME)
        for (mime in candidates) {
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, mime)
                clipData = ClipData.newUri(context.contentResolver, label, uri)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                if (activity == null) addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                if (label.isNotEmpty()) putExtra(Intent.EXTRA_TITLE, label)
            }
            try {
                context.startActivity(intent)
                Log.i(TAG, "openDirectory dispatched mime=$mime")
                return mapOf("ok" to true, "code" to "ok", "mime" to mime)
            } catch (e: ActivityNotFoundException) {
                Log.w(TAG, "$CODE_NO_HANDLER mime=$mime")
            } catch (e: SecurityException) {
                Log.w(TAG, "$CODE_SECURITY ex=${e.javaClass.simpleName}")
                return fail(CODE_SECURITY)
            } catch (e: Exception) {
                Log.w(TAG, "$CODE_UNEXPECTED ex=${e.javaClass.simpleName}")
                return fail(CODE_UNEXPECTED)
            }
        }
        return fail(CODE_NO_HANDLER)
    }

    private fun handleShareFile(
        path: String?,
        title: String?,
        mime: String?,
        result: MethodChannel.Result,
    ) {
        val context = foregroundContext()
        if (context == null) {
            replyOnMain(result, fail(CODE_NO_CONTEXT))
            return
        }
        if (path.isNullOrEmpty()) {
            replyOnMain(result, fail(CODE_ARG_MISSING))
            return
        }
        val providerRoots = collectProviderRoots(context)
        val cacheDir = context.cacheDir
        runOnIo(
            onFailure = { replyOnMain(result, fail(CODE_UNEXPECTED)) },
        ) {
            val source = File(path)
            if (!source.isAbsolute || !source.isFile) {
                replyOnMain(result, fail(CODE_FILE_INVALID))
                return@runOnIo
            }
            val resolvedMime = when {
                !mime.isNullOrBlank() -> mime
                else -> resolveMimeWithSystemFallback(source.name) ?: WILDCARD_MIME
            }
            val prepared = try {
                prepareSharableFile(
                    source = source,
                    providerRoots = providerRoots,
                    cacheDir = cacheDir,
                )
            } catch (e: Exception) {
                Log.w(TAG, "$CODE_COPY_FAILED ex=${e.javaClass.simpleName}")
                replyOnMain(result, fail(CODE_COPY_FAILED, resolvedMime))
                return@runOnIo
            }
            if (prepared == null) {
                replyOnMain(result, fail(CODE_COPY_FAILED, resolvedMime))
                return@runOnIo
            }
            runOnMain {
                val activeCtx = foregroundContext()
                if (activeCtx == null) {
                    result.success(fail(CODE_NO_CONTEXT, resolvedMime))
                    return@runOnMain
                }
                result.success(
                    launchShareIntent(
                        context = activeCtx,
                        file = prepared.file,
                        mime = resolvedMime,
                        title = title,
                        chooserTitle = "分享",
                        zeroCopy = prepared.zeroCopy,
                    ),
                )
            }
        }
    }

    private fun handleShareDirectory(
        path: String?,
        title: String?,
        result: MethodChannel.Result,
    ) {
        val context = foregroundContext()
        if (context == null) {
            replyOnMain(result, fail(CODE_NO_CONTEXT))
            return
        }
        if (path.isNullOrEmpty()) {
            replyOnMain(result, fail(CODE_ARG_MISSING))
            return
        }
        val cacheDir = context.cacheDir
        runOnIo(
            onFailure = { replyOnMain(result, fail(CODE_UNEXPECTED, MIME_ZIP)) },
        ) {
            val dir = File(path)
            if (!dir.isAbsolute || !dir.isDirectory) {
                replyOnMain(result, fail(CODE_NOT_DIRECTORY))
                return@runOnIo
            }
            val zip = try {
                zipDirectory(cacheDir, dir)
            } catch (e: Exception) {
                Log.w(TAG, "$CODE_ZIP_FAILED ex=${e.javaClass.simpleName}")
                replyOnMain(result, fail(CODE_ZIP_FAILED))
                return@runOnIo
            }
            if (zip == null) {
                replyOnMain(result, fail(CODE_ZIP_FAILED))
                return@runOnIo
            }
            runOnMain {
                val activeCtx = foregroundContext()
                if (activeCtx == null) {
                    result.success(fail(CODE_NO_CONTEXT, MIME_ZIP))
                    return@runOnMain
                }
                result.success(
                    launchShareIntent(
                        context = activeCtx,
                        file = zip,
                        mime = MIME_ZIP,
                        title = title,
                        chooserTitle = "分享这个包",
                        zeroCopy = false,
                    ),
                )
            }
        }
    }

    private fun launchShareIntent(
        context: Context,
        file: File,
        mime: String,
        title: String?,
        chooserTitle: String,
        zeroCopy: Boolean,
    ): Map<String, Any?> {
        val uri = try {
            FileProvider.getUriForFile(
                context,
                "${context.packageName}.$FILE_PROVIDER_SUFFIX",
                file,
            )
        } catch (e: IllegalArgumentException) {
            Log.w(TAG, "$CODE_PROVIDER ex=${e.javaClass.simpleName}")
            return fail(CODE_PROVIDER, mime)
        }

        val label = title?.trim().takeUnless { it.isNullOrEmpty() } ?: file.name
        val send = Intent(Intent.ACTION_SEND).apply {
            type = mime
            putExtra(Intent.EXTRA_STREAM, uri)
            clipData = ClipData.newUri(context.contentResolver, label, uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            if (label.isNotEmpty()) putExtra(Intent.EXTRA_SUBJECT, label)
        }
        val chooser = Intent.createChooser(send, chooserTitle).apply {
            clipData = ClipData.newUri(context.contentResolver, label, uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            if (activity == null) addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        return try {
            context.startActivity(chooser)
            Log.i(
                TAG,
                "share dispatched mime=$mime size=${file.length()} zeroCopy=$zeroCopy",
            )
            mapOf("ok" to true, "code" to "ok", "mime" to mime, "zeroCopy" to zeroCopy)
        } catch (e: ActivityNotFoundException) {
            Log.w(TAG, "$CODE_SHARE_FAILED ex=${e.javaClass.simpleName}")
            fail(CODE_SHARE_FAILED, mime)
        } catch (e: SecurityException) {
            Log.w(TAG, "$CODE_SECURITY ex=${e.javaClass.simpleName}")
            fail(CODE_SECURITY, mime)
        } catch (e: Exception) {
            Log.w(TAG, "$CODE_UNEXPECTED ex=${e.javaClass.simpleName}")
            fail(CODE_UNEXPECTED, mime)
        }
    }

    private fun handleSaveToDownloads(
        filePath: String?,
        fileName: String?,
        mime: String?,
        result: MethodChannel.Result,
    ) {
        val context = foregroundContext()
        if (context == null) {
            replyOnMain(result, fail(CODE_NO_CONTEXT))
            return
        }
        if (filePath.isNullOrEmpty()) {
            replyOnMain(result, fail(CODE_ARG_MISSING))
            return
        }
        val resolverContext = context.applicationContext ?: context
        runOnIo(
            onFailure = { replyOnMain(result, fail(CODE_SAVE_FAILED)) },
        ) {
            val source = File(filePath)
            if (!source.isAbsolute || !source.isFile || source.length() <= 0L) {
                replyOnMain(result, fail(CODE_FILE_INVALID))
                return@runOnIo
            }
            val displayName = sanitizeDisplayFileName(
                fileName?.trim().takeUnless { it.isNullOrEmpty() } ?: source.name,
            )
            val resolvedMime = when {
                !mime.isNullOrBlank() -> mime
                else -> resolveMimeWithSystemFallback(displayName) ?: MIME_OCTET_STREAM
            }
            val outcome = try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    saveViaMediaStore(resolverContext, source, displayName, resolvedMime)
                } else {
                    saveViaLegacyDownloads(resolverContext, source, displayName, resolvedMime)
                }
            } catch (e: SecurityException) {
                Log.w(TAG, "$CODE_SECURITY ex=${e.javaClass.simpleName}")
                fail(CODE_SECURITY, resolvedMime)
            } catch (e: Exception) {
                Log.w(TAG, "$CODE_SAVE_FAILED ex=${e.javaClass.simpleName}")
                fail(CODE_SAVE_FAILED, resolvedMime)
            }
            replyOnMain(result, outcome)
        }
    }

    private fun saveViaMediaStore(
        context: Context,
        source: File,
        displayName: String,
        mime: String,
    ): Map<String, Any?> {
        val resolver = context.contentResolver
        val values = ContentValues().apply {
            put(MediaStore.Downloads.DISPLAY_NAME, displayName)
            put(MediaStore.Downloads.MIME_TYPE, mime)
            put(MediaStore.Downloads.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS)
            put(MediaStore.Downloads.IS_PENDING, 1)
        }
        val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
            ?: return fail(CODE_SAVE_FAILED, mime)
        try {
            val out = resolver.openOutputStream(uri)
                ?: throw IllegalStateException("openOutputStream returned null")
            out.use { os ->
                source.inputStream().buffered().use { input ->
                    input.copyTo(os, bufferSize = IO_BUFFER_BYTES)
                }
            }
            val doneValues = ContentValues().apply {
                put(MediaStore.Downloads.IS_PENDING, 0)
            }
            resolver.update(uri, doneValues, null, null)
            Log.i(TAG, "saveToDownloads mediaStore ok mime=$mime size=${source.length()}")
            return mapOf(
                "ok" to true,
                "code" to "ok",
                "fileName" to displayName,
                "mime" to mime,
                "uri" to uri.toString(),
            )
        } catch (e: Exception) {
            try {
                resolver.delete(uri, null, null)
            } catch (_: Exception) {
                // 清理半成品失败不覆盖主异常。
            }
            throw e
        }
    }

    private fun saveViaLegacyDownloads(
        context: Context,
        source: File,
        displayName: String,
        mime: String,
    ): Map<String, Any?> {
        val downloadsDir = context.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS)
            ?: File(context.filesDir, "downloads")
        val saved = copyFileToDirectory(source, downloadsDir, displayName)
            ?: return fail(CODE_SAVE_FAILED, mime)
        try {
            MediaScannerConnection.scanFile(
                context,
                arrayOf(saved.absolutePath),
                arrayOf(mime),
                null,
            )
        } catch (_: Exception) {
            // 媒体扫描失败不影响文件本身落盘成功。
        }
        Log.i(TAG, "saveToDownloads legacy ok mime=$mime size=${saved.length()}")
        return mapOf(
            "ok" to true,
            "code" to "ok",
            "fileName" to saved.name,
            "mime" to mime,
            "uri" to Uri.fromFile(saved).toString(),
        )
    }

    private fun collectProviderRoots(context: Context): List<File> = buildList {
        context.filesDir?.let { add(it) }
        context.cacheDir?.let { add(it) }
        context.getExternalFilesDir(null)?.let { add(it) }
        context.externalCacheDir?.let { add(it) }
    }

    private fun resolveMimeWithSystemFallback(fileName: String): String? {
        mimeOf(fileName)?.let { return it }
        val ext = fileName.substringAfterLast('.', "").lowercase()
        if (ext.isEmpty()) return null
        return try {
            MimeTypeMap.getSingleton()?.getMimeTypeFromExtension(ext)?.takeIf { it.isNotBlank() }
        } catch (_: Throwable) {
            null
        }
    }

    private fun fail(code: String, mime: String? = null): Map<String, Any?> = buildMap {
        put("ok", false)
        put("code", code)
        if (mime != null) put("mime", mime)
    }

    private fun foregroundContext(): Context? = activity ?: appContext

    private fun runOnMain(block: () -> Unit) {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            block()
        } else {
            mainHandler.post(block)
        }
    }

    private fun replyOnMain(result: MethodChannel.Result, payload: Map<String, Any?>) {
        runOnMain { result.success(payload) }
    }

    private fun runOnIo(onFailure: () -> Unit, block: () -> Unit) {
        val executor = ioExecutor ?: newIoExecutor().also { ioExecutor = it }
        try {
            executor.execute {
                try {
                    block()
                } catch (t: Throwable) {
                    Log.w(TAG, "$CODE_UNEXPECTED io ex=${t.javaClass.simpleName}")
                    onFailure()
                }
            }
        } catch (t: Throwable) {
            Log.w(TAG, "$CODE_UNEXPECTED dispatch ex=${t.javaClass.simpleName}")
            onFailure()
        }
    }

    private fun newIoExecutor(): ExecutorService = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "dsh-file-open-io").apply { isDaemon = true }
    }

    internal data class PreparedShareFile(
        val file: File,
        val zeroCopy: Boolean,
    )

    companion object {
        const val CHANNEL = "dshpartner/file_open"
        private const val TAG = "FileOpenPlugin"

        /** 与 AndroidManifest.xml 中 provider 的 authorities 后半段一致。 */
        private const val FILE_PROVIDER_SUFFIX = "fileProvider"

        private const val IO_BUFFER_BYTES = FileOpenHelpers.IO_BUFFER_BYTES

        const val MIME_ZIP = FileOpenHelpers.MIME_ZIP
        const val MIME_APK = FileOpenHelpers.MIME_APK
        const val MIME_OCTET_STREAM = FileOpenHelpers.MIME_OCTET_STREAM

        /**
         * 通配 MIME，拆串拼接以规避 Kotlin 可嵌套块注释陷阱。
         */
        private const val WILDCARD_MIME = "*" + "/" + "*"

        // 稳定错误码：日志里只出现码，不出现路径。
        const val CODE_NO_CONTEXT = "E_NO_CONTEXT"
        const val CODE_ARG_MISSING = "E_ARG_MISSING"
        const val CODE_FILE_INVALID = "E_FILE_INVALID"
        const val CODE_NO_MIME = "E_NO_MIME"
        const val CODE_COPY_FAILED = "E_COPY_FAILED"
        const val CODE_PROVIDER = "E_PROVIDER"
        const val CODE_NO_HANDLER = "E_NO_HANDLER"
        const val CODE_SECURITY = "E_SECURITY"
        const val CODE_UNEXPECTED = "E_UNEXPECTED"
        const val CODE_NOT_DIRECTORY = "E_NOT_DIRECTORY"
        const val CODE_ZIP_FAILED = "E_ZIP_FAILED"
        const val CODE_SHARE_FAILED = "E_SHARE_FAILED"
        const val CODE_SAVE_FAILED = "E_SAVE_FAILED"
        const val CODE_INSTALL_PERMISSION_REQUIRED = "E_INSTALL_PERMISSION_REQUIRED"
        private const val CODE_SETTINGS_FALLBACK = "E_SETTINGS_FALLBACK"
        private const val CODE_SETTINGS_MISSING = "E_SETTINGS_MISSING"

        internal fun isUnderAnyRoot(file: File, roots: List<File>): Boolean =
            FileOpenHelpers.isUnderAnyRoot(file, roots)

        internal fun sanitizeDisplayFileName(originalName: String): String =
            FileOpenHelpers.sanitizeDisplayFileName(originalName)

        internal fun prepareSharableFile(
            source: File,
            providerRoots: List<File>,
            cacheDir: File,
        ): PreparedShareFile? =
            FileOpenHelpers.prepareSharableFile(source, providerRoots, cacheDir)

        internal fun copyFileToDirectory(
            source: File,
            targetDir: File,
            displayName: String,
        ): File? =
            FileOpenHelpers.copyFileToDirectory(source, targetDir, displayName)

        internal fun resolveUniqueTargetFile(dir: File, fileName: String): File =
            FileOpenHelpers.resolveUniqueTargetFile(dir, fileName)

        internal fun zipDirectory(cacheDir: File, dir: File): File? =
            FileOpenHelpers.zipDirectory(cacheDir, dir)

        internal fun mimeOf(fileName: String): String? =
            FileOpenHelpers.mimeOf(fileName)

        /**
         * 接线入口：MainActivity.configureFlutterEngine 里调用
         * `FileOpenPlugin.register(flutterEngine)`。
         */
        fun register(engine: FlutterEngine) {
            engine.plugins.add(FileOpenPlugin())
        }
    }
}
