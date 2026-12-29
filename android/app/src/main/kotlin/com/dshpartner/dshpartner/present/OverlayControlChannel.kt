package com.dshpartner.dshpartner.present

import android.content.Context
import android.content.Intent
import android.os.Handler
import android.os.Looper
import com.dshpartner.dshpartner.MainActivity
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * 悬浮窗三态的独立双向通道（§8.9.5；施工补充条款 R3/R6）。
 *
 * 刻意不复用 PresentBridge：W1 只动 Dart 侧桥接，本波次只动 Kotlin 侧，
 * 两条通道零交集，避免施工互相踩踏。Dart 侧约定同一通道名下的六个方法，
 * 外加 Kotlin 主动回推的 [CALLBACK_PRESENCE_CHANGED]。
 *
 * 快照参数严格五个键（R3）：mode(wireName)、untilEpochMs、allowTempPeekOnMessage、
 * tempPeekActive、visible。拿不到服务时返回 fail-closed 五键快照，绝不补第六个键。
 */
internal class OverlayControlChannel private constructor(
    private val messenger: BinaryMessenger,
    private val controller: Controller,
    private val appContext: Context?,
) {

    /** 原生侧控制面：由 PartnerHostService 实现，全部读写同一个 presenceState。 */
    interface Controller {
        fun snapshot(): Map<String, Any?>
        fun setPresence(mode: String, durationMinutes: Int?): Map<String, Any?>
        fun recall(): Map<String, Any?>
        fun setTempPeekOnMessage(enabled: Boolean): Map<String, Any?>
        /** 注册完成后回填通道实例，供 active 状态变化时主动回推（默认空实现）。 */
        fun openOverlaySettings()
        fun consumeOpenSettingsRequest(): Boolean
    }

    private val channel = MethodChannel(messenger, CHANNEL_NAME)
    private val mainHandler = Handler(Looper.getMainLooper())

    /** 打开设置页请求的一次性标记，Dart 消费后清零（R6）。 */
    @Volatile
    private var pendingOpenSettings = false

    init {
        channel.setMethodCallHandler { call: MethodCall, result: MethodChannel.Result ->
            dispatch(call, result)
        }
    }

    private fun dispatch(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                METHOD_SNAPSHOT -> result.success(controller.snapshot())
                METHOD_SET_PRESENCE -> {
                    val mode = call.argument<String>("mode")
                    val minutes = readDurationMinutes(call.arguments)
                    if (mode == null) {
                        result.error("invalid_arguments", "mode is required", null)
                    } else {
                        result.success(controller.setPresence(mode, minutes))
                    }
                }
                METHOD_RECALL -> result.success(controller.recall())
                METHOD_SET_TEMP_PEEK -> {
                    val enabled = call.argument<Boolean>("enabled")
                    if (enabled == null) {
                        result.error("invalid_arguments", "enabled is required", null)
                    } else {
                        result.success(controller.setTempPeekOnMessage(enabled))
                    }
                }
                METHOD_OPEN_SETTINGS -> {
                    // 置一次性标记并拉起设置页；Dart 下次 consume 时读走并清零（R6）。
                    pendingOpenSettings = true
                    // 快速通道：App 已在前台时 SINGLE_TOP 不会触发新的 onResume，
                    // 只靠「回到前台再 consume」永远等不到——直接把请求推给 Dart，
                    // 由它 consume 并推页。后台时这条推不一定送达，startActivity
                    // 之后的 onResume 仍会兜底；consume 清零保证最多生效一次。
                    pushOpenSettingsRequested()
                    startSettingsActivity()
                    result.success(null)
                }
                METHOD_CONSUME_OPEN_SETTINGS_REQUEST -> {
                    val pending = pendingOpenSettings
                    pendingOpenSettings = false
                    result.success(pending)
                }
                else -> result.notImplemented()
            }
        } catch (t: Throwable) {
            result.error("overlay_control_failed", t.message ?: "unknown", null)
        }
    }

    /** Dart 侧 durationMinutes 可能是 null / Double / Int，统一收敛为 Int?。 */
    private fun readDurationMinutes(arguments: Any?): Int? {
        val raw = (arguments as? Map<*, *>)?.get("durationMinutes") ?: return null
        return when (raw) {
            is Number -> raw.toInt()
            is String -> raw.toIntOrNull()
            else -> null
        }
    }

    /** 主线程主动回推 presenceChanged；参数结构与 snapshot 完全一致（R3）。 */
    fun pushPresenceChanged(snapshot: Map<String, Any?>, isSourceCurrent: () -> Boolean) {
        mainHandler.post {
            // A service can stop/restart while the cached engine stays alive.
            if (active !== this || !isSourceCurrent()) return@post
            try {
                channel.invokeMethod(CALLBACK_PRESENCE_CHANGED, snapshot)
            } catch (t: Throwable) {
                android.util.Log.w(TAG, "push presenceChanged failed: " + t.message)
            }
        }
    }

    /**
     * 原生侧入口（悬浮菜单「悬浮窗详细设置」）：与 Dart 调用同一条流程，
     * 置一次性标记、立刻推 Dart、再拉起前台。菜单路径不经过 Dart 调用，
     * 直接 startActivity 在 App 已在前台时不会产生新的 onResume，页面不会动。
     */
    fun requestOpenSettings() {
        pendingOpenSettings = true
        pushOpenSettingsRequested()
        startSettingsActivity()
    }

    /** 主线程把「从菜单点了设置」推给 Dart，不携带任何参数。 */
    private fun pushOpenSettingsRequested() {
        mainHandler.post {
            if (active !== this) return@post
            try {
                channel.invokeMethod(CALLBACK_OPEN_SETTINGS, null)
            } catch (t: Throwable) {
                android.util.Log.w(TAG, "push openSettingsRequested failed: " + t.message)
            }
        }
    }

    /** 拉起 MainActivity 设置页；R6 定案不改 MainActivity 本身。 */
    private fun startSettingsActivity() {
        val context = appContext ?: return
        try {
            context.startActivity(
                Intent(context, MainActivity::class.java).addFlags(
                    Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP,
                ),
            )
        } catch (t: Throwable) {
            android.util.Log.w(TAG, "open settings failed: " + t.message)
        }
    }

    fun destroy() {
        channel.setMethodCallHandler(null)
    }

    companion object {
        private const val TAG = "OverlayControlChannel"
        const val CHANNEL_NAME = "com.dshpartner/overlay_control"
        const val METHOD_SNAPSHOT = "snapshot"
        const val METHOD_SET_PRESENCE = "setPresence"
        const val METHOD_RECALL = "recall"
        const val METHOD_SET_TEMP_PEEK = "setTempPeekOnMessage"
        const val METHOD_OPEN_SETTINGS = "openOverlaySettings"
        const val METHOD_CONSUME_OPEN_SETTINGS_REQUEST = "consumeOpenSettingsRequest"
        const val CALLBACK_PRESENCE_CHANGED = "presenceChanged"

        @Volatile
        private var active: OverlayControlChannel? = null

        /** Engine owns registration. The service may start or restart after it. */
        fun forRegisteredEngine(): OverlayControlChannel? = active

        /** 常驻通知按钮之外的第二类主动推送：从菜单点「详细设置」。 */
        const val CALLBACK_OPEN_SETTINGS = "openSettingsRequested"

        /**
         * 注册入口：PartnerEngineHolder::registerShellChannels 唯一调用点。
         * controller 为 null 时装 fail-closed 空实现，保证六方法仍返回五键快照。
         */
        fun register(
            messenger: BinaryMessenger,
            controller: Controller?,
            appContext: Context? = null,
        ): OverlayControlChannel {
            active?.destroy()
            val effective = controller ?: FailClosedController(appContext)
            val created = OverlayControlChannel(messenger, effective, appContext)
            active = created
            return created
        }

        fun destroy() {
            active?.destroy()
            active = null
        }

        /** 拿不到服务时的保守实现：五键快照，状态只读不写（R3）。 */
        private class FailClosedController(private val appContext: Context?) : Controller {
            private fun closed(): Map<String, Any?> =
                OverlayPresencePolicy.failClosedSnapshot()

            override fun snapshot(): Map<String, Any?> = closed()
            override fun setPresence(mode: String, durationMinutes: Int?): Map<String, Any?> = closed()
            override fun recall(): Map<String, Any?> = closed()
            override fun setTempPeekOnMessage(enabled: Boolean): Map<String, Any?> = closed()
            override fun consumeOpenSettingsRequest(): Boolean = false
            override fun openOverlaySettings() {
                val context = appContext ?: return
                try {
                    context.startActivity(
                        Intent(context, MainActivity::class.java).addFlags(
                            Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP,
                        ),
                    )
                } catch (t: Throwable) {
                    android.util.Log.w(TAG, "open settings failed: " + t.message)
                }
            }
        }
    }
}
