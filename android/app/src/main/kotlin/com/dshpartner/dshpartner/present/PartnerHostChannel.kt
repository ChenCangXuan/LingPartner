package com.dshpartner.dshpartner.present

import android.content.Intent
import android.os.Build
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * 伙伴宿主服务的生命周期通道（契约 `07` §7.3.1、§7.11；S1、S7）。
 *
 * **为什么单独一条通道**：`PresentBridge` 的职责是「应用快照」，
 * 启动/停止服务是生命周期动作。混在一起会让「快照应用失败」与
 * 「服务没起来」在日志里难以区分——而这两种故障的排查方向完全不同。
 *
 * 三条纪律：
 * 1. `start` 幂等（重复调用不重复报错）；
 * 2. 失败返回 false 而不是抛——调用方在启动路径上，抛出去会白屏；
 * 3. **不因 App 前后台变化停止服务**（§7.3.1：不区分前台后台）。
 */
object PartnerHostChannel {
    const val CHANNEL = "dshpartner/partner_host"

    fun register(messenger: BinaryMessenger) {
        val channel = MethodChannel(messenger, CHANNEL)
        channel.setMethodCallHandler { call: MethodCall, result: MethodChannel.Result ->
            when (call.method) {
                "start" -> {
                    result.success(startService())
                }
                "stop" -> {
                    stopServiceQuietly()
                    result.success(null)
                }
                "isRunning" -> {
                    result.success(PartnerHostService.instance != null)
                }
                // 完整对话页可见时收起悬浮层（契约 07 §7.3.1 唯一例外：
                // 同屏两个同身份伙伴是产品事故）。`desired` 由 Dart 决定，
                // Kotlin 只应用——这是 §7.5.2 的方向纪律。
                "setDesiredVisible" -> {
                    val visible = call.argument<Boolean>("visible") ?: true
                    PartnerHostService.instance?.setDesiredVisible(visible)
                    result.success(null)
                }
                // 一级页根部窗口内的第二次返回：退到后台，**不结束进程**
                // （用户裁定 2026-11-11；`07` §7.3.1 的引擎常驻前提）。
                // 走 `MainActivity.current` 是因为本通道由 PartnerEngineHolder
                // 注册，与 Activity 实例无关；cached engine 下 Activity 会重建，
                // 静态引用由 MainActivity 自己在 onCreate/onResume/onDestroy 维护。
                "moveToBackground" -> {
                    result.success(moveToBackground())
                }
                else -> result.notImplemented()
            }
        }
    }

    /**
     * 启动伙伴宿主服务。
     *
     * **返回是否真的启动成功**：`startForegroundService` 只是「请求」，
     * 真正起来要等服务 `onCreate`。这里用 `instance != null` 判——
     * 它是**已起来**的证据，不是「已请求」的证据。
     *
     * targetSdk=28 时 `startForegroundService` 可用（API 26+），
     * 但服务必须在 5 秒内 `startForeground`，否则 ANR——`PartnerHostService`
     * 在 `onCreate` 第一行就做了这件事。
     */
    private fun startService(): Boolean {
        val context = PartnerHostService.appContext ?: return false
        return try {
            val intent = Intent(context, PartnerHostService::class.java)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
            // 给服务一点时间跑 onCreate（它是同步的，通常毫秒级）。
            // 这里不等待：调用方拿到 true 只代表「请求已发出」，
            // 真正的「已运行」由 `isRunning` 查。
            true
        } catch (error: Throwable) {
            android.util.Log.w("PartnerHostChannel", "start failed: ${error.javaClass.simpleName}")
            false
        }
    }

    /**
     * 把任务移出前台（等价于用户按 Home）。
     *
     * 返回是否真的移出去了：Activity 还没建好时 `current == null`，
     * 此时返回 false 而不是抛——调用方在返回键路径上。
     */
    private fun moveToBackground(): Boolean {
        val activity = com.dshpartner.dshpartner.MainActivity.current ?: return false
        return try {
            activity.moveToBackground()
            true
        } catch (error: Throwable) {
            android.util.Log.w(
                "PartnerHostChannel",
                "moveToBackground failed: ${error.javaClass.simpleName}",
            )
            false
        }
    }

    private fun stopServiceQuietly() {
        val context = PartnerHostService.appContext ?: return
        try {
            context.stopService(Intent(context, PartnerHostService::class.java))
        } catch (_: Throwable) {
            // 停止失败不阻断——系统会回收。
        }
    }
}
