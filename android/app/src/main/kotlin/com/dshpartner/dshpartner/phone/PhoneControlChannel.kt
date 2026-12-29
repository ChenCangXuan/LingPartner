package com.dshpartner.dshpartner.phone

import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import com.dshpartner.dshpartner.automation.AutomationEventBridge
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/**
 * 手机高级操控、后台虚拟屏幕与三档信任安全护栏通道（`dshpartner/phone_control`）。
 *
 * 职责涵盖：
 * - Shizuku/Sui 连接态与授权、零售版 Android 14/15 后台虚拟屏生命周期与视觉帧导出；
 * - 三档信任模式（`full_trust` / `smart_auto` / `strict_confirm`）透传与金融黑名单硬锁定；
 * - 确定性快轨自动化 Shell 执行接口；
 * - `ControlOverlay`「急停」按钮经主线程通道直连 Dart 侧触发 `PhoneWorkerRuntime.cancelAll()`
 *   并立即销毁虚拟屏；
 * - 随引擎通道同步注册/注销原生 7 类自动化事件监听桥 [AutomationEventBridge]。
 */
object PhoneControlChannel : MethodChannel.MethodCallHandler {

    const val CHANNEL = "dshpartner/phone_control"
    const val METHOD_ON_EMERGENCY_STOP = "onEmergencyStop"

    private const val TAG = "PhoneControlChannel"

    @Volatile
    private var channel: MethodChannel? = null

    @Volatile
    private var appContext: Context? = null

    private val main = Handler(Looper.getMainLooper())
    private val executor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "dsh-phone-control").apply { isDaemon = true }
    }

    fun register(messenger: BinaryMessenger, context: Context) {
        try {
            val app = context.applicationContext
            appContext = app
            ShizukuBridge.init(app)
            val created = MethodChannel(messenger, CHANNEL)
            created.setMethodCallHandler(this)
            channel = created
            // 同步注册原生 7 类自动化事件监听桥（com.dshpartner.dshpartner/automation_events）
            AutomationEventBridge.register(messenger, app)
        } catch (error: Throwable) {
            Log.w(TAG, "register failed type=${error.javaClass.simpleName}")
        }
    }

    fun unregister() {
        try {
            channel?.setMethodCallHandler(null)
            channel = null
            AutomationEventBridge.unregister()
            appContext = null
        } catch (error: Throwable) {
            Log.w(TAG, "unregister failed type=${error.javaClass.simpleName}")
        }
    }

    /**
     * 由顶部迷你控制浮条 [ControlOverlay] 的「急停」按钮触发：
     * 1. 立即销毁后台虚拟屏幕并释放 `ImageReader` / Surface；
     * 2. 通过主线程 `Handler(Looper.getMainLooper()).post` 向 Dart 派发 `onEmergencyStop`，
     *    触发 `PhoneWorkerRuntime.cancelAll()`。
     */
    fun notifyEmergencyStop(reason: String = "control_overlay") {
        val ctx = appContext
        val previousDisplayId = PrivilegedDisplayClient.activeDisplayId
        executor.execute {
            try {
                PrivilegedDisplayClient.destroyVirtualDisplay(ctx)
            } catch (error: Throwable) {
                Log.w(TAG, "emergency destroy display failed type=${error.javaClass.simpleName}")
            }
        }
        val payload = mapOf(
            "source" to "control_overlay",
            "reason" to reason,
            "previousDisplayId" to previousDisplayId,
            "virtualDisplayDestroyed" to true,
            "timestampMs" to System.currentTimeMillis(),
        )
        main.post {
            try {
                channel?.invokeMethod(METHOD_ON_EMERGENCY_STOP, payload)
            } catch (error: Throwable) {
                Log.w(TAG, "emergency notify control channel failed type=${error.javaClass.simpleName}")
            }
            try {
                val carrierMessenger = PhoneCarrierChannel.messenger
                if (carrierMessenger != null) {
                    MethodChannel(carrierMessenger, PhoneCarrierChannel.CHANNEL)
                        .invokeMethod(METHOD_ON_EMERGENCY_STOP, payload)
                }
            } catch (error: Throwable) {
                Log.w(TAG, "emergency notify carrier channel failed type=${error.javaClass.simpleName}")
            }
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            val context = appContext ?: run {
                result.success(mapOf("ok" to false, "code" to "no_context"))
                return
            }
            val args = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()
            when (call.method) {
                "status" -> executor.execute {
                    val payload = runCatching { buildStatus(context) }.getOrElse {
                        mapOf("ok" to false, "code" to it.javaClass.simpleName)
                    }
                    main.post { result.success(payload) }
                }
                "requestShizukuPermission" -> {
                    ShizukuBridge.requestPermission(context) { granted ->
                        val payload = runCatching {
                            buildStatus(context) + mapOf("requested" to true, "granted" to granted)
                        }.getOrElse {
                            mapOf("ok" to false, "requested" to true, "granted" to granted)
                        }
                        main.post { result.success(payload) }
                    }
                }
                "grantSecureSettings" -> executor.execute {
                    val payload = runCatching {
                        val granted = ShizukuBridge.grantWriteSecureSettings(context)
                        buildStatus(context) + mapOf("granted" to granted)
                    }.getOrElse {
                        mapOf("ok" to false, "granted" to false, "code" to it.javaClass.simpleName)
                    }
                    main.post { result.success(payload) }
                }
                "keepA11yNow" -> executor.execute {
                    val payload = runCatching {
                        val ensured = A11yKeeper.ensureEnabled(context)
                        buildStatus(context) + mapOf("ensured" to ensured)
                    }.getOrElse {
                        mapOf("ok" to false, "ensured" to false, "code" to it.javaClass.simpleName)
                    }
                    main.post { result.success(payload) }
                }
                "updatePolicy", "setTrustMode" -> executor.execute {
                    val payload = runCatching {
                        val trustModeRaw = (args["trustMode"] as? String)
                            ?: (args["mode"] as? String)
                        val policyRaw = args["policy"] as? String
                        val financeLocked = args["financeGuardLocked"] as? Boolean
                        val socialConfirm = args["socialPerActionConfirm"] as? Boolean
                        val shellEnabled = args["androidShellEnabled"] as? Boolean
                        val parsedTrust = trustModeRaw?.let { TrustMode.parse(it) }
                            ?: policyRaw?.takeIf {
                                it.equals("full_trust", ignoreCase = true) ||
                                    it.equals("smart_auto", ignoreCase = true) ||
                                    it.equals("strict_confirm", ignoreCase = true)
                            }?.let { TrustMode.parse(it) }
                        val parsedPolicy = policyRaw?.let { ConfirmPolicy.parse(it) }
                        SafetyPolicyStore.update(
                            context = context,
                            policy = parsedPolicy,
                            trustMode = parsedTrust,
                            financeGuardLocked = financeLocked,
                            socialPerActionConfirm = socialConfirm,
                            androidShellEnabled = shellEnabled,
                        )
                        buildStatus(context)
                    }.getOrElse {
                        mapOf("ok" to false, "code" to it.javaClass.simpleName)
                    }
                    main.post { result.success(payload) }
                }
                "ensureVirtualDisplay" -> executor.execute {
                    val payload = runCatching {
                        val displayId = PrivilegedDisplayClient.ensureVirtualDisplay(context)
                        buildStatus(context) + mapOf("displayId" to displayId)
                    }.getOrElse { error ->
                        failureMap(error)
                    }
                    main.post { result.success(payload) }
                }
                "captureVirtualDisplay" -> executor.execute {
                    val payload = runCatching {
                        val frame = PrivilegedDisplayClient.captureVirtualDisplayFrame(context)
                            ?: throw PhoneFailure.capabilityLost(
                                "virtual_display",
                                "当前无法从后台虚拟屏抓取有效画面，请确认虚拟屏已启动并渲染内容。",
                            )
                        mapOf(
                            "ok" to true,
                            "displayId" to frame.displayId,
                            "path" to frame.filePath,
                            "imagePath" to frame.filePath,
                            "imageBase64" to frame.pngBase64,
                            "width" to frame.width,
                            "height" to frame.height,
                            "imageWidth" to frame.width,
                            "imageHeight" to frame.height,
                        )
                    }.getOrElse { error ->
                        failureMap(error)
                    }
                    main.post { result.success(payload) }
                }
                "destroyVirtualDisplay", "emergencyStop" -> executor.execute {
                    val payload = runCatching {
                        val destroyed = PrivilegedDisplayClient.destroyVirtualDisplay(context)
                        runCatching { A11yDriver.activeOverlay()?.hide() }
                        buildStatus(context) + mapOf("destroyed" to destroyed)
                    }.getOrElse { error ->
                        failureMap(error)
                    }
                    main.post { result.success(payload) }
                }
                "executeFastTrackShell" -> executor.execute {
                    val payload = runCatching {
                        val command = args["command"] as? String
                        val timeoutMs = (args["timeoutMs"] as? Number)?.toLong()
                        val res = ShellShizukuBackend.executeFastTrack(context, command, timeoutMs)
                        mapOf("ok" to true) + res
                    }.getOrElse { error ->
                        failureMap(error)
                    }
                    main.post { result.success(payload) }
                }
                "previewOverlay" -> {
                    val formRaw = (args["form"] as? String)?.trim()?.lowercase() ?: "capsule"
                    val appLabel = (args["appLabel"] as? String)?.takeIf { it.isNotBlank() } ?: "演示任务"
                    val actionLabel = (args["actionLabel"] as? String)?.takeIf { it.isNotBlank() } ?: "正在观察当前步骤"
                    val overlay = A11yDriver.activeOverlay()
                    if (overlay == null) {
                        result.success(mapOf("ok" to false, "reason" to "a11y_not_connected"))
                        return
                    }
                    when (formRaw) {
                        "hide" -> overlay.hide()
                        "card" -> overlay.show(appLabel, actionLabel, OverlayForm.CARD)
                        "docked", "docked_ball" -> overlay.show(appLabel, actionLabel, OverlayForm.DOCKED_BALL)
                        else -> overlay.show(appLabel, actionLabel, OverlayForm.CAPSULE)
                    }
                    result.success(mapOf("ok" to true, "form" to formRaw))
                }
                "previewShellConfirm" -> executor.execute {
                    val payload = runCatching {
                        val command = (args["command"] as? String)?.takeIf { it.isNotBlank() }
                            ?: "getprop ro.build.version.release"
                        val timeoutMs = (args["timeoutMs"] as? Number)?.toLong()
                            ?: ShellCommandValidator.DEFAULT_TIMEOUT_MS
                        val accepted = ConfirmationDialogHost.confirmShell(
                            context = context,
                            command = command,
                            uid = ShellShizukuBackend.SHELL_UID,
                            timeoutMs = timeoutMs,
                        )
                        mapOf("ok" to true, "accepted" to accepted)
                    }.getOrElse { error ->
                        failureMap(error)
                    }
                    main.post { result.success(payload) }
                }
                else -> result.notImplemented()
            }
        } catch (error: Throwable) {
            Log.w(TAG, "onMethodCall failed type=${error.javaClass.simpleName}")
            result.success(mapOf("ok" to false, "code" to error.javaClass.simpleName))
        }
    }

    private fun failureMap(error: Throwable): Map<String, Any?> = when (error) {
        is PhoneFailure -> buildMap {
            put("ok", false)
            put("code", error.code)
            if (error.hint != null) put("hint", error.hint)
        }
        else -> mapOf(
            "ok" to false,
            "code" to "carrier_error:${error.javaClass.simpleName}",
        )
    }

    private fun buildStatus(context: Context): Map<String, Any?> {
        val policy = SafetyPolicyStore.snapshot(context)
        val shizukuInstalled = ShizukuBridge.isShizukuInstalled(context)
        val shizukuAlive = ShizukuBridge.isBinderAlive()
        val shizukuGranted = ShizukuBridge.hasPermission()
        val overlaySnap = A11yDriver.activeOverlay()?.snapshot() ?: OverlaySnapshot()
        return mapOf(
            "ok" to true,
            "shizukuInstalled" to shizukuInstalled,
            "shizukuAlive" to shizukuAlive,
            "shizukuGranted" to shizukuGranted,
            "isSui" to ShizukuBridge.isSui(),
            "writeSecureSettings" to ShizukuBridge.hasWriteSecureSettings(context),
            "a11yDriverConnected" to A11yDriver.connected,
            "sdkInt" to Build.VERSION.SDK_INT,
            "virtualDisplaySupported" to VirtualDisplayPolicy.isSdkSupported(Build.VERSION.SDK_INT),
            "virtualDisplayActive" to (PrivilegedDisplayClient.activeDisplayId != null),
            "activeDisplayId" to PrivilegedDisplayClient.activeDisplayId,
            "displayId" to PrivilegedDisplayClient.activeDisplayId,
            "virtualDisplayId" to PrivilegedDisplayClient.activeDisplayId,
            "virtualDisplayFlags" to VirtualDisplayPolicy.retailVirtualDisplayFlags(),
            "policy" to policy.policy.wire,
            "trustMode" to policy.effectiveTrustMode.wire,
            "financeGuardLocked" to true,
            "socialPerActionConfirm" to policy.socialPerActionConfirm,
            "androidShellEnabled" to policy.androidShellEnabled,
            "overlayVisible" to overlaySnap.visible,
            "overlayForm" to overlaySnap.form.wire,
        )
    }
}
