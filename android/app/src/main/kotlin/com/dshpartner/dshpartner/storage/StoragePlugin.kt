package com.dshpartner.dshpartner.storage

import android.app.Activity
import android.content.Context
import android.media.MediaScannerConnection
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * 存储通道：把 [StorageAccess] 的能力暴露给 Dart，供 AppLogger 决定日志落点。
 *
 * Dart 侧只需三个问题：有没有权限、能不能要、公共目录到底能用哪个。
 * 第三个答案必须由原生实测给出，不能让 Dart 自己拼路径试写——拼出来的路径
 * 与 `adb pull` 的字面量对不上就会白拉一次空目录。
 */
class StoragePlugin : FlutterPlugin, MethodChannel.MethodCallHandler, ActivityAware {

    private var channel: MethodChannel? = null
    private var appContext: Context? = null
    private var activity: Activity? = null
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
        // 三个方法都可能弹窗或跳设置，全部收口主线程后再执行。
        runOnMain {
            val context = foregroundContext()
            if (context == null) {
                replyUnavailable(result, call.method)
                return@runOnMain
            }
            when (call.method) {
                "isGranted" -> result.success(StorageAccess.isLegacyStorageGranted(context))
                "requestAccess" -> result.success(StorageAccess.requestLegacyStorage(context))
                // 返回 null 表示公共目录不可用，Dart 侧据此回落 <filesDir>/logs/。
                "publicLogDir" -> result.success(
                    StorageAccess.ensurePublicLogDir(context)?.absolutePath
                )
                "scanMediaFile" -> {
                    val path = call.argument<String>("path")
                    if (path.isNullOrBlank()) {
                        result.success(false)
                    } else {
                        MediaScannerConnection.scanFile(
                            context.applicationContext,
                            arrayOf(path),
                            null,
                            null
                        )
                        result.success(true)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun replyUnavailable(result: MethodChannel.Result, method: String) {
        when (method) {
            "isGranted" -> result.success(false)
            "requestAccess" -> result.success(false)
            "publicLogDir" -> result.success(null)
            else -> result.notImplemented()
        }
    }

    private fun foregroundContext(): Context? = activity ?: appContext

    private fun runOnMain(block: () -> Unit) {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            block()
        } else {
            mainHandler.post(block)
        }
    }

    companion object {
        const val CHANNEL = "dshpartner/storage"

        /**
         * Lead 接线入口：MainActivity.configureFlutterEngine 里加一行
         * `StoragePlugin.register(flutterEngine)`。
         */
        fun register(engine: FlutterEngine) {
            engine.plugins.add(StoragePlugin())
        }
    }
}
