package com.dshpartner.dshpartner.present

import android.app.KeyguardManager
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.os.UserManager
import android.view.WindowInsets
import com.dshpartner.dshpartner.PartnerQuickChatActivity
import com.dshpartner.dshpartner.present.QuickChatWakeState.Step
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/** 共享引擎、服务和解锁页都由主线程驱动。试按不传正文，不保存按键或草稿。 */
internal object QuickChatWake {
    const val EXTRA = "quick_chat_wake_ticket"
    private const val CHANNEL = "dshpartner/quick_chat_wake"
    private val main = Handler(Looper.getMainLooper())
    private lateinit var app: Context
    private lateinit var state: QuickChatWakeState
    private var service: QuickChatKeyService? = null
    private var inAppOpen = false
    private val now get() = SystemClock.elapsedRealtime()
    private val prefs get() = app.getSharedPreferences("quick_chat_wake", Context.MODE_PRIVATE)
    val listening get() = service != null && state.listening

    private fun init(context: Context) {
        if (::state.isInitialized) return
        app = context.applicationContext
        val seed = SystemClock.elapsedRealtimeNanos()
        state = try {
            QuickChatWakeState(
                verifiedOnDevice = prefs.getString("build", null) == Build.FINGERPRINT,
                requested = prefs.getBoolean("enabled", false),
                seed = seed,
            )
        } catch (_: RuntimeException) {
            QuickChatWakeState(seed = seed)
        }
    }

    private fun save() {
        prefs.edit()
            .putString("build", if (state.verified) Build.FINGERPRINT else null)
            .putBoolean("enabled", state.enabled)
            .apply()
    }

    private val timeout = Runnable {
        state.expire(now)
        refresh()
    }

    private fun refresh() {
        main.removeCallbacks(timeout)
        if (state.pending) main.postDelayed(timeout, (state.deadline - now).coerceAtLeast(1L))
        service?.refreshKeys()
    }

    fun connect(instance: QuickChatKeyService) {
        init(instance)
        service = instance
        state.expire(now)
        refresh()
    }

    fun disconnect(instance: QuickChatKeyService) {
        if (service !== instance) return
        service = null
        state.cancel()
        refresh()
    }

    fun unlocked(context: Context): Boolean = runCatching {
        val lock = context.getSystemService(KeyguardManager::class.java)
        lock != null && !lock.isKeyguardLocked && !lock.isDeviceLocked &&
            context.getSystemService(UserManager::class.java)?.isUserUnlocked == true &&
            context.getSystemService(PowerManager::class.java)?.isInteractive == true
    }.getOrDefault(false)

    fun screenOff() {
        state.expire(now)
        if (state.pending && state.step != Step.ARMED) fail(state.ticket)
    }

    fun acceptVolume(): Boolean {
        state.expire(now)
        if (!listening) {
            refresh()
            return false
        }
        state.heardVolume()
        return true
    }

    fun press(instance: QuickChatKeyService) {
        if (service !== instance || inAppOpen || PartnerQuickChatActivity.isActive) return
        val id = state.press(now, app.getSystemService(PowerManager::class.java)?.isInteractive == false)
            ?: return refresh()
        refresh()
        try {
            instance.startActivity(
                Intent(instance, QuickChatUnlockActivity::class.java)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_NO_ANIMATION)
                    .putExtra(EXTRA, id),
            )
        } catch (_: RuntimeException) {
            fail(id)
        }
    }

    fun valid(id: Long, step: Step): Boolean =
        service != null && state.matches(id, now, step)

    fun lit(id: Long): Boolean {
        if (service == null || !state.lit(
                id, now, app.getSystemService(PowerManager::class.java)?.isInteractive == true,
            )
        ) return false
        refresh()
        return true
    }

    fun acceptLockedOpen(id: Long): Boolean {
        if (service == null || !state.acceptLockedOpen(id, now)) return false
        refresh()
        return true
    }

    fun open(activity: QuickChatUnlockActivity, id: Long): Boolean {
        if (service == null || inAppOpen || PartnerQuickChatActivity.isActive ||
            !state.unlock(id, now, unlocked(activity))
        ) return false
        refresh()
        return try {
            PartnerQuickChatActivity.launch(activity, wakeTicket = id)
            true
        } catch (_: RuntimeException) {
            fail(id)
            false
        }
    }

    fun fail(id: Long) {
        if (!::state.isInitialized) return
        state.fail(id)
        refresh()
    }

    private fun status(): Map<String, Any> = mapOf(
        "assistantAvailable" to QuickChatLauncher.available(app),
        "assistantSelected" to QuickChatLauncher.selected(app),
        "allowLocked" to QuickChatLauncher.allowLocked(app),
        "connected" to (service != null),
        "verified" to state.verified,
        "enabled" to state.enabled,
        "step" to state.step.name,
        "remainingMs" to (state.deadline - now).coerceAtLeast(0L),
    )

    private fun focused(): Long? {
        val host = PartnerQuickChatActivity.activeActivity() ?: return null
        val id = host.intent.getLongExtra(EXTRA, -1L)
        if (id < 0L || !host.hasWindowFocus()) return null
        val accepted = state.focused(id, now, unlocked(host))
        refresh()
        return if (accepted) id else null
    }

    private fun report(id: Long, edited: Boolean): Boolean {
        val host = PartnerQuickChatActivity.activeActivity() ?: return false
        if (host.intent.getLongExtra(EXTRA, -1L) != id || !host.hasWindowFocus()) return false
        // 输入法动画的第一帧可能尚未标记可见，在输入确认时再核对系统读数。
        if (edited && Build.VERSION.SDK_INT >= 30 &&
            host.window.decorView.rootWindowInsets?.isVisible(WindowInsets.Type.ime()) != true
        ) return false
        val accepted = if (edited) {
            state.edited(id, now, unlocked(host))
        } else {
            state.keyboard(id, now, unlocked(host))
        }
        if (accepted && edited) save()
        refresh()
        // keyboard 的返回值告诉快聊是否还要等待输入。正式唤起到此结束。
        return accepted && (edited || state.trying)
    }

    fun register(messenger: BinaryMessenger, context: Context) {
        inAppOpen = false
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            try {
                init(context)
                state.expire(now)
                when (call.method) {
                    "inAppOpen" -> {
                        inAppOpen = call.arguments == true
                        result.success(null)
                        return@setMethodCallHandler
                    }
                    "chatReady" -> {
                        PartnerQuickChatActivity.activeActivity()?.chatReady()
                        result.success(null)
                        return@setMethodCallHandler
                    }
                    "unlockForExpansion" -> {
                        val host = PartnerQuickChatActivity.activeActivity()
                        if (host == null) result.success(false)
                        else host.authenticateForExpansion { result.success(it) }
                        return@setMethodCallHandler
                    }
                    "focused" -> {
                        result.success(focused())
                        return@setMethodCallHandler
                    }
                    "keyboard", "edited" -> {
                        val id = (call.arguments as? Number)?.toLong()
                        result.success(id != null && report(id, call.method == "edited"))
                        return@setMethodCallHandler
                    }
                    "read" -> Unit
                    "openAssistant", "openPower", "openSettings" ->
                        QuickChatLauncher.settings(app, call.method)
                    "setLocked" -> {
                        check(unlocked(app))
                        val allow = call.arguments as? Boolean ?: error("missing value")
                        prefs.edit().putBoolean(QuickChatLauncher.ALLOW_LOCKED, allow).apply()
                        if (!allow) PartnerQuickChatActivity.revokeLockAccess()
                    }
                    "startTrial" -> {
                        check(state.start(now, service != null, unlocked(app)))
                        save()
                    }
                    "cancelTrial" -> if (state.trying) state.cancel()
                    "setEnabled" -> {
                        val value = call.arguments as? Boolean ?: error("missing value")
                        check(state.setEnabled(value, service != null, unlocked(app)))
                        save()
                    }
                    else -> {
                        result.notImplemented()
                        return@setMethodCallHandler
                    }
                }
                refresh()
                result.success(status())
            } catch (_: RuntimeException) {
                result.error("unavailable", null, null)
            }
        }
    }
}
