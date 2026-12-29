package com.dshpartner.dshpartner.observe

import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * 观察链路的跨进程桥（契约 `08` §8.1.1、§8.2、§8.7；V1、V9、V27、V29）。
 *
 * **方向纪律与 `PresentBridge` 同构**：Kotlin 只上报事实，Dart 决定一切。
 * - Kotlin → Dart：服务状态、能力快照、前台变化、采集结果、节点读取结果；
 * - Dart → Kotlin：请求采集一帧、请求读节点、设置观察总开关、设置排除项。
 *
 * **Kotlin 侧不做任何语义判断**（C7）：它不知道「这个画面重不重要」，
 * 也不知道「该不该打扰」。它只回答「取到了什么」与「能不能取」。
 *
 * ## 三个事实必须分开上报（§8.1.1 末段）
 *
 * > 不得把「无障碍已连接」当成「观察已开启」显示。服务连接、用户授权、
 * > 采样器在跑是三个不同事实，任一不成立都要分开显示。
 *
 * 所以本类**不提供**一个合并的 `isObserving` 字段：
 * - `serviceConnected` 由服务生命周期决定；
 * - `observationEnabled` 由用户开关决定（Dart 侧持久化后下发）；
 * - `samplerRunning` 由 Dart 侧的采样器决定并回报。
 */
object ObserveBridge {
    const val CHANNEL = "dshpartner/observe"

    // ---- Dart → Kotlin ----
    const val REQUEST_CAPTURE = "requestCapture"
    const val REQUEST_READ_NODES = "requestReadNodes"
    const val SET_OBSERVATION_ENABLED = "setObservationEnabled"
    const val GET_STATUS = "getStatus"

    /**
     * 主动读一次亮灭/锁屏事实（V9 的**恢复触发器**）。
     *
     * ## 为什么必须有这条主动入口
     *
     * 「灭屏停采」之后定时器被取消，此时唯一能让采样重启的是
     * `ACTION_SCREEN_ON` / `ACTION_USER_PRESENT` 广播。
     * 实测（API 35 模拟器，adb 上滑解锁）**`USER_PRESENT` 广播不会来**，
     * 于是解锁后 `keyguard` 粘在 true、采样永久停采——
     * 一个只在解锁路径上出现的死锁。
     *
     * 所以停采期间由 Dart 侧按低频轮询这条：广播负责及时，
     * 轮询负责「广播没来也能恢复」。
     */
    const val GET_SCREEN_FACTS = "getScreenFacts"

    const val OPEN_ACCESSIBILITY_SETTINGS = "openAccessibilitySettings"

    // ---- Kotlin → Dart ----
    const val ON_SERVICE_STATE = "onServiceState"
    const val ON_SCREEN_STATE = "onScreenState"
    const val ON_FOREGROUND_CHANGED = "onForegroundChanged"
    const val ON_CAPTURE_SUCCEEDED = "onCaptureSucceeded"
    const val ON_CAPTURE_FAILED = "onCaptureFailed"
    const val ON_CAPTURE_SKIPPED = "onCaptureSkipped"
    const val ON_CAPTURE_UNSUPPORTED = "onCaptureUnsupported"
    const val ON_NODES_READ = "onNodesRead"
    const val ON_NODES_UNAVAILABLE = "onNodesUnavailable"
    const val ON_SAMPLER_STATE = "onSamplerState"

    private val mainHandler = Handler(Looper.getMainLooper())

    private var channel: MethodChannel? = null

    /**
     * 应用上下文（用于启动系统设置页）。
     *
     * 由 [register] 的调用方在 `MainActivity` 里注入——**不持有 Activity 引用**，
     * 否则「悬浮伙伴跨 App 存在」这条前提会被一个泄漏的 Activity 拖死。
     */
    private var appContext: android.content.Context? = null

    /** 观察总开关（由 Dart 持久化后下发；**默认关**，§8.1.1）。 */
    var observationEnabled: Boolean = false
        private set

    /** 采样器是否在跑（由 Dart 回报）。 */
    var samplerRunning: Boolean = false
        private set

    @Volatile
    var shared: ObserveBridge? = null
        private set

    fun register(
        messenger: BinaryMessenger,
        context: android.content.Context,
    ) {
        val bridge = ObserveBridge
        appContext = context.applicationContext
        val ch = MethodChannel(messenger, CHANNEL)
        ch.setMethodCallHandler { call, result -> bridge.handle(call, result) }
        bridge.channel = ch
        shared = bridge
    }

    fun unregister() {
        channel?.setMethodCallHandler(null)
        channel = null
        appContext = null
        shared = null
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            REQUEST_CAPTURE -> {
                val requestId = call.argument<String>("requestId")
                if (requestId == null) {
                    result.success(mapOf("ok" to false, "code" to "missing-request-id"))
                    return
                }
                val service = PartnerAccessibilityService.instance
                if (service == null) {
                    // **服务没连上时如实失败**，不假装成功。
                    result.success(
                        mapOf("ok" to false, "code" to "service-not-connected"),
                    )
                    return
                }
                result.success(mapOf("ok" to true, "requestId" to requestId))
                // 异步采集：先回 ack，结果经 `onCaptureSucceeded/Failed` 上报。
                service.captureDisplay(requestId)
            }
            REQUEST_READ_NODES -> {
                val requestId = call.argument<String>("requestId")
                if (requestId == null) {
                    result.success(mapOf("ok" to false, "code" to "missing-request-id"))
                    return
                }
                val service = PartnerAccessibilityService.instance
                if (service == null) {
                    result.success(
                        mapOf("ok" to false, "code" to "service-not-connected"),
                    )
                    return
                }
                result.success(mapOf("ok" to true, "requestId" to requestId))
                service.readNodes(requestId)
            }
            SET_OBSERVATION_ENABLED -> {
                observationEnabled = call.argument<Boolean>("enabled") ?: false
                Log.i(TAG, "observation enabled=$observationEnabled")
                result.success(null)
            }
            SET_SAMPLER_RUNNING -> {
                samplerRunning = call.argument<Boolean>("running") ?: false
                Log.i(TAG, "sampler running=$samplerRunning")
                result.success(null)
            }
            GET_SCREEN_FACTS -> {
                val service = PartnerAccessibilityService.instance
                if (service == null) {
                    // 服务没连上：**如实说不知道**，不让 Dart 据此猜。
                    result.success(mapOf("ok" to false, "code" to "service-not-connected"))
                    return
                }
                result.success(service.readScreenFacts())
            }
            GET_STATUS -> {
                // **三个事实分列**，不给合并的 isObserving（§8.1.1）。
                val service = PartnerAccessibilityService.instance
                val cap = service?.capability ?: CaptureCapabilitySnapshot.unknown()
                result.success(
                    mapOf(
                        "serviceConnected" to (service != null && service.isConnected),
                        "observationEnabled" to observationEnabled,
                        "samplerRunning" to samplerRunning,
                        "capability" to mapOf(
                            "pixelChannel" to cap.pixelChannel,
                            "canReadNodeText" to cap.canReadNodeText,
                            "canReadForegroundPackage" to cap.canReadForegroundPackage,
                            "secureJudgement" to cap.secureJudgement,
                            "sdkInt" to cap.sdkInt,
                        ),
                    ),
                )
            }
            OPEN_ACCESSIBILITY_SETTINGS -> {
                // 直达授权入口（`00` §0.4：权限是前提不是降级路径）。
                // 用应用上下文启动系统设置页——这里刻意不依赖服务实例，
                // 因为「服务没连上」正是用户需要点这个入口的时刻。
                val context = appContext
                if (context == null) {
                    result.success(mapOf("ok" to false, "code" to "no-context"))
                    return
                }
                val activity = com.dshpartner.dshpartner.MainActivity.current
                val component = android.content.ComponentName(
                    context,
                    PartnerAccessibilityService::class.java,
                )
                val highlighted = com.dshpartner.dshpartner.secure.VendorPermissionPages
                    .highlightIntent(android.provider.Settings.ACTION_ACCESSIBILITY_SETTINGS, component)
                val opened = com.dshpartner.dshpartner.secure.VendorPermissionPages
                    .launchIntent(context, activity, highlighted) ||
                    com.dshpartner.dshpartner.secure.VendorPermissionPages.launchIntent(
                        context,
                        activity,
                        android.content.Intent(android.provider.Settings.ACTION_ACCESSIBILITY_SETTINGS),
                    )
                result.success(
                    if (opened) mapOf("ok" to true)
                    else mapOf("ok" to false, "code" to "AccessibilitySettingsUnavailable"),
                )
            }
            else -> result.notImplemented()
        }
    }

    // -------------------------------------------------------------------------
    // Kotlin → Dart
    // -------------------------------------------------------------------------

    fun onServiceState(connected: Boolean, capability: CaptureCapabilitySnapshot) {
        mainHandler.post {
            channel?.invokeMethod(
                ON_SERVICE_STATE,
                mapOf(
                    "connected" to connected,
                    "at" to nowIso(),
                    "capability" to mapOf(
                        "pixelChannel" to capability.pixelChannel,
                        "canReadNodeText" to capability.canReadNodeText,
                        "canReadForegroundPackage" to capability.canReadForegroundPackage,
                        "secureJudgement" to capability.secureJudgement,
                        "sdkInt" to capability.sdkInt,
                    ),
                ),
            )
        }
    }

    fun onForegroundChanged(packageName: String?, activity: String?) {
        if (packageName == null) return
        mainHandler.post {
            channel?.invokeMethod(
                ON_FOREGROUND_CHANGED,
                mapOf(
                    "packageName" to packageName,
                    "activity" to activity,
                    "at" to nowIso(),
                ),
            )
        }
    }

    /**
     * 亮灭/锁屏状态变化（§8.2.4、§8.6.4；V9）。
     *
     * **这一条消息是「灭屏立即停采」的唯一信号来源**。首版没有它，
     * 于是 Dart 侧的 `_screenOn` 永远是 true、采样器永远当屏幕亮着——
     * 「灭屏零截图」这条判据从未被执行过（2026-11-04 补）。
     *
     * 两个事实分列上报，不合并成一个 `usable`：亮屏但锁屏、灭屏但未锁，
     * 用户看到的原因不同，Dart 侧要记的事件也不同。
     */
    fun onScreenState(interactive: Boolean, keyguardLocked: Boolean) {
        mainHandler.post {
            channel?.invokeMethod(
                ON_SCREEN_STATE,
                mapOf(
                    "interactive" to interactive,
                    "keyguardLocked" to keyguardLocked,
                    "at" to nowIso(),
                ),
            )
        }
    }

    /**
     * 采集被**主动跳过**（灭屏/锁屏），不是失败。
     *
     * 与 `onCaptureFailed` 分开的理由：跳过是**预期行为**，
     * 混进失败流会让 Dart 侧的退避逻辑把「用户锁屏了」当成「系统在节流」，
     * 于是锁屏期间周期被越拉越长，解锁后很久才恢复采样。
     */
    fun onCaptureSkipped(requestId: String, reason: String) {
        mainHandler.post {
            channel?.invokeMethod(
                ON_CAPTURE_SKIPPED,
                mapOf("requestId" to requestId, "reason" to reason, "at" to nowIso()),
            )
        }
    }

    fun onCaptureSucceeded(
        requestId: String,
        jpegBytes: ByteArray,
        timestampMillis: Long,
        width: Int,
        height: Int,
        pixelUsable: Boolean,
        secureState: String,
    ) {
        mainHandler.post {
            channel?.invokeMethod(
                ON_CAPTURE_SUCCEEDED,
                mapOf(
                    "requestId" to requestId,
                    "bytes" to jpegBytes,
                    "timestampMillis" to timestampMillis,
                    "width" to width,
                    "height" to height,
                    // **全黑帧只记「无可用像素」**（§8.6.3、V26）。
                    "pixelUsable" to pixelUsable,
                    // **secure 状态如实上报**（§8.6.4 三值闭集）。
                    // 它决定这一帧能不能做内容判断——不给它，
                    // Dart 侧只能记 unknown，攒窗永远攒不满。
                    "secureState" to secureState,
                ),
            )
        }
    }

    fun onCaptureFailed(requestId: String, errorCode: Int, detail: String?) {
        mainHandler.post {
            channel?.invokeMethod(
                ON_CAPTURE_FAILED,
                mapOf(
                    "requestId" to requestId,
                    "errorCode" to errorCode,
                    if (detail != null) "detail" to detail else "detail" to null,
                ),
            )
        }
    }

    fun onCaptureUnsupported(requestId: String, reason: String, sdkInt: Int) {
        mainHandler.post {
            channel?.invokeMethod(
                ON_CAPTURE_UNSUPPORTED,
                mapOf(
                    "requestId" to requestId,
                    "reason" to reason,
                    "sdkInt" to sdkInt,
                ),
            )
        }
    }

    fun onNodesRead(
        requestId: String,
        redactionFlags: Int,
        redactedNodeCount: Int,
        kept: List<Map<String, Any?>>,
    ) {
        mainHandler.post {
            channel?.invokeMethod(
                ON_NODES_READ,
                mapOf(
                    "requestId" to requestId,
                    "redactionFlags" to redactionFlags,
                    "redactedNodeCount" to redactedNodeCount,
                    "kept" to kept,
                ),
            )
        }
    }

    fun onNodesUnavailable(requestId: String, reason: String) {
        mainHandler.post {
            channel?.invokeMethod(
                ON_NODES_UNAVAILABLE,
                mapOf("requestId" to requestId, "reason" to reason),
            )
        }
    }

    private fun nowIso(): String = java.time.Instant.now().toString()

    private const val TAG = "ObserveBridge"
    private const val SET_SAMPLER_RUNNING = "setSamplerRunning"
}
