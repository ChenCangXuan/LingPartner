package com.dshpartner.dshpartner.install

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.util.Log
import androidx.core.content.FileProvider
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File

/**
 * APK 安装通道（契约 13.6.1 的最后一步：拉起系统安装）。
 *
 * Dart 侧 `UpdateService.install()` 只认这条通道，通道名与方法名已在包 00 计划 §3.4 钉死。
 */
class ApkInstallPlugin : FlutterPlugin, MethodChannel.MethodCallHandler, ActivityAware {

    private var channel: MethodChannel? = null
    private var appContext: Context? = null
    private var activity: Activity? = null

    // 通道回调本身在平台线程，仍显式收口到主线程：startActivity 只能在主线程发起，
    // 而 Dart 侧未来若换 TaskHandler 就会在别的线程打进来。
    private val mainHandler = Handler(Looper.getMainLooper())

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
        activity = null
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
        runOnMain {
            when (call.method) {
                "canRequestInstall" -> result.success(canRequestInstall())
                // Dart 侧签名是 Future<void>：跳转本身就是全部动作，授权结果要回前台后
                // 再查 canRequestInstall，这里回任何值都会被当成语义承诺。
                "requestInstallPermission" -> {
                    requestInstallPermission()
                    result.success(null)
                }
                "installApk" -> result.success(installApk(call.argument<String>("filePath")))
                else -> result.notImplemented()
            }
        }
    }

    private fun canRequestInstall(): Boolean {
        val context = foregroundContext() ?: return false
        // minSdk 26 起该 API 恒存在，不需要版本分支。
        return context.packageManager.canRequestPackageInstalls()
    }

    private fun requestInstallPermission() {
        val context = foregroundContext() ?: run {
            Log.w(TAG, "$CODE_NO_CONTEXT")
            return
        }
        val packageUri = Uri.parse("package:${context.packageName}")
        try {
            context.startActivity(
                Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, packageUri)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            )
        } catch (e: ActivityNotFoundException) {
            // 部分厂商 ROM 没实现按包管理的未知来源页，退回应用详情页；两处都没有才记失败码。
            Log.i(TAG, "$CODE_SETTINGS_FALLBACK ex=${e.javaClass.simpleName}")
            try {
                context.startActivity(
                    Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, packageUri)
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                )
            } catch (e2: ActivityNotFoundException) {
                Log.w(TAG, "$CODE_SETTINGS_MISSING ex=${e2.javaClass.simpleName}")
            }
        }
    }

    private fun installApk(filePath: String?): Boolean {
        val context = foregroundContext() ?: run {
            Log.w(TAG, "$CODE_FAIL $CODE_NO_CONTEXT")
            return false
        }
        if (filePath.isNullOrEmpty()) {
            Log.w(TAG, "$CODE_FAIL $CODE_ARG_MISSING")
            return false
        }
        val file = File(filePath)
        // 只判可安装性，不打印路径：日志会经 adb pull 出到开发机，路径里有用户名与设备信息。
        if (!file.isAbsolute || !file.isFile || file.length() <= 0L) {
            Log.w(TAG, "$CODE_FAIL $CODE_FILE_INVALID exists=${file.isFile}")
            return false
        }
        // V1.6-W6：先走同签名 + versionCode 严格递增校验；校验拒绝一律阻断，
        // 校验通过且 Shizuku 已授权时走静默自更新，否则回落系统安装器常规确认。
        when (val silent = com.dshpartner.dshpartner.phone.SelfUpdateShizuku.trySilentInstall(context, file)) {
            is com.dshpartner.dshpartner.phone.SelfUpdateInstallResult.InstalledSilently -> {
                Log.i(TAG, "installApk completed via shizuku size=${file.length()}")
                return true
            }
            is com.dshpartner.dshpartner.phone.SelfUpdateInstallResult.Rejected -> {
                Log.w(TAG, "$CODE_FAIL E_SELF_UPDATE_${silent.code.name}")
                return false
            }
            com.dshpartner.dshpartner.phone.SelfUpdateInstallResult.FallbackToSystemInstaller -> Unit
        }
        val uri = try {
            FileProvider.getUriForFile(context, "${context.packageName}.$FILE_PROVIDER_SUFFIX", file)
        } catch (e: IllegalArgumentException) {
            // 文件不在 file_paths.xml 配置的目录下：这是配置与落盘目录不一致，不是运行时故障。
            Log.w(TAG, "$CODE_FAIL $CODE_PROVIDER ex=${e.javaClass.simpleName}")
            return false
        }
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, MIME_APK)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        return try {
            val preGranted = context.packageManager.canRequestPackageInstalls()
            context.startActivity(intent)
            Log.i(TAG, "installApk dispatched size=${file.length()} preGranted=$preGranted")
            true
        } catch (e: ActivityNotFoundException) {
            Log.w(TAG, "$CODE_FAIL $CODE_ACTIVITY_NOT_FOUND ex=${e.javaClass.simpleName}")
            false
        } catch (e: SecurityException) {
            Log.w(TAG, "$CODE_FAIL $CODE_SECURITY ex=${e.javaClass.simpleName}")
            false
        } catch (e: Exception) {
            Log.w(TAG, "$CODE_FAIL $CODE_UNEXPECTED ex=${e.javaClass.simpleName}")
            false
        }
    }

    // 有 Activity 时用 Activity 起 intent：设置页与安装器落在任务栈里，行为与用户手点一致。
    private fun foregroundContext(): Context? = activity ?: appContext

    private fun runOnMain(block: () -> Unit) {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            block()
        } else {
            mainHandler.post(block)
        }
    }

    companion object {
        const val CHANNEL = "dshpartner/apk_install"
        private const val TAG = "ApkInstallPlugin"

        /** 与 AndroidManifest.xml 里 provider 的 authorities 后半段一致，改一处必须改两处。 */
        private const val FILE_PROVIDER_SUFFIX = "fileProvider"

        private const val MIME_APK = "application/vnd.android.package-archive"

        // 稳定错误码：日志里只出现码，不出现路径。
        private const val CODE_FAIL = "installApk failed"
        private const val CODE_NO_CONTEXT = "E_NO_CONTEXT"
        private const val CODE_ARG_MISSING = "E_ARG_MISSING"
        private const val CODE_FILE_INVALID = "E_FILE_INVALID"
        private const val CODE_PROVIDER = "E_PROVIDER"
        private const val CODE_ACTIVITY_NOT_FOUND = "E_ACTIVITY_NOT_FOUND"
        private const val CODE_SECURITY = "E_SECURITY"
        private const val CODE_UNEXPECTED = "E_UNEXPECTED"
        private const val CODE_SETTINGS_FALLBACK = "E_SETTINGS_FALLBACK"
        private const val CODE_SETTINGS_MISSING = "E_SETTINGS_MISSING"

        /**
         * Lead 接线入口：MainActivity.configureFlutterEngine 里加一行
         * `ApkInstallPlugin.register(flutterEngine)`。
         */
        fun register(engine: FlutterEngine) {
            engine.plugins.add(ApkInstallPlugin())
        }
    }
}
