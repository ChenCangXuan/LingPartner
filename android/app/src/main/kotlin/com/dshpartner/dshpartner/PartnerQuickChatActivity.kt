package com.dshpartner.dshpartner

import android.app.Activity
import android.app.KeyguardManager
import android.view.View
import com.dshpartner.dshpartner.present.QuickChatLauncher
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.view.WindowManager
import com.dshpartner.dshpartner.present.PresentBridge
import com.dshpartner.dshpartner.present.QuickChatWake
import com.dshpartner.dshpartner.present.QuickChatWakeState
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.android.FlutterActivityLaunchConfigs
import java.lang.ref.WeakReference

/**
 * 跨应用透明快聊载体（V1.6-W1 路线 B）。
 *
 * 与 [MainActivity] 共享同一枚常驻 `FlutterEngine`（[PartnerEngineHolder.ENGINE_ID]），
 * 以透明合成模式直接把 Flutter 唯一对话页 `PartnerConversationPage(mode: quickOverlay)`
 * 浮绘在任意第三方应用上方，关闭时立即销毁任务栈归还焦距，不进最近任务列表。
 */
class PartnerQuickChatActivity : FlutterActivity() {

    private val lifecycleGuard = QuickChatLifecycleGuard()
    private var wakeTicket: Long? = null
    private var wakeOpened = false
    private var overLock = false
    private val firstFrameTimeout = Runnable { finishCleanly() }

    @Suppress("DEPRECATION")
    private fun allowOnLock() {
        check(QuickChatLauncher.allowLocked(this))
        overLock = true
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        if (Build.VERSION.SDK_INT >= 27) {
            setShowWhenLocked(true)
            setTurnScreenOn(true)
        } else {
            window.addFlags(WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON)
        }
    }

    fun chatReady() {
        if (!overLock || isFinishing || isDestroyed) return
        if (!QuickChatLauncher.allowLocked(this)) return finishCleanly()
        window.decorView.apply {
            removeCallbacks(firstFrameTimeout)
            alpha = 1f
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_AUTO
        }
        window.clearFlags(WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE)
    }

    fun authenticateForExpansion(result: (Boolean) -> Unit) {
        if (QuickChatWake.unlocked(this)) return result(true)
        val guard = getSystemService(KeyguardManager::class.java) ?: return result(false)
        guard.requestDismissKeyguard(this, object : KeyguardManager.KeyguardDismissCallback() {
            override fun onDismissSucceeded() = result(!isFinishing && !isDestroyed)
            override fun onDismissCancelled() = result(false)
            override fun onDismissError() = result(false)
        })
    }

    override fun getCachedEngineId(): String {
        PartnerEngineHolder.ensure(applicationContext)
        return PartnerEngineHolder.ENGINE_ID
    }

    override fun getBackgroundMode(): FlutterActivityLaunchConfigs.BackgroundMode =
        FlutterActivityLaunchConfigs.BackgroundMode.transparent

    override fun shouldDestroyEngineWithHost(): Boolean = false

    override fun configureFlutterEngine(flutterEngine: io.flutter.embedding.engine.FlutterEngine) {
        // 插件已在 PartnerEngineHolder 创建唯一共享引擎时集中注册，此处保留默认兜底。
        super.configureFlutterEngine(flutterEngine)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        PartnerEngineHolder.ensure(applicationContext)
        activeInstance = WeakReference(this)
        super.onCreate(savedInstanceState)
        if (intent.getBooleanExtra(OVER_LOCK, false)) {
            if (!QuickChatLauncher.allowLocked(this)) return finishCleanly()
            // 共享引擎可能还保留原页面，等伙伴快聊首帧完成后才允许显示和交互。
            window.addFlags(WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE)
            window.decorView.apply {
                alpha = 0f
                importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
                postDelayed(firstFrameTimeout, 15000L)
            }
            allowOnLock()
        }
        if (intent.hasExtra(QuickChatWake.EXTRA)) {
            window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
            wakeTicket = intent.getLongExtra(QuickChatWake.EXTRA, -1L)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            window.addFlags(WindowManager.LayoutParams.FLAG_BLUR_BEHIND)
            val blurPx = (20f * resources.displayMetrics.density).toInt()
            window.attributes = window.attributes.apply {
                blurBehindRadius = blurPx
            }
        }
        if (wakeTicket == null) PresentBridge.shared?.notifyOpenQuickChat(external = true)
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        val id = wakeTicket ?: return
        if (!hasFocus || isFinishing || isDestroyed) return
        // 完整对话始终由系统锁屏遮挡。再次解锁只恢复原窗口，不重新打开编辑器。
        if (wakeOpened) return
        if (!QuickChatWake.unlocked(this) ||
            !QuickChatWake.valid(id, QuickChatWakeState.Step.UNLOCKED)
        ) {
            finishCleanly()
            return
        }
        wakeOpened = true
        PresentBridge.shared?.notifyOpenQuickChat(external = true)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        if (intent.getBooleanExtra(OVER_LOCK, false) && QuickChatLauncher.allowLocked(this)) {
            allowOnLock()
            return
        }
        // 按键与已有快聊碰到一起时保留当前编辑器，不重发打开事件。
        if (intent.hasExtra(QuickChatWake.EXTRA) || wakeTicket != null) return
        setIntent(intent)
        activeInstance = WeakReference(this)
        PresentBridge.shared?.notifyOpenQuickChat(external = true)
    }

    @Suppress("DEPRECATION")
    override fun startActivityForResult(intent: Intent, requestCode: Int, options: Bundle?) {
        lifecycleGuard.onStartActivityForResult()
        super.startActivityForResult(intent, requestCode, options)
    }

    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        lifecycleGuard.onActivityResultOrResume()
        super.onActivityResult(requestCode, resultCode, data)
    }

    override fun onResume() {
        super.onResume()
        lifecycleGuard.onActivityResultOrResume()
        activeInstance = WeakReference(this)
        if (wakeTicket == null) PresentBridge.shared?.notifyOpenQuickChat(external = true)
    }

    override fun onStop() {
        super.onStop()
        if (lifecycleGuard.shouldFinishOnStop(
                isChangingConfigurations, isFinishing, hiddenByLock = !QuickChatWake.unlocked(this),
            )
        ) {
            finishCleanly()
        }
    }

    override fun detachFromFlutterEngine() {
        super.detachFromFlutterEngine()
        if (!isFinishing && !isDestroyed) {
            finishCleanly()
        }
    }

    override fun onDestroy() {
        window.decorView.removeCallbacks(firstFrameTimeout)
        wakeTicket?.let { QuickChatWake.fail(it) }
        val ref = activeInstance?.get()
        if (ref === this) {
            activeInstance = null
        }
        if (isFinishing) {
            PresentBridge.shared?.notifyQuickChatClosed()
        }
        super.onDestroy()
    }

    @Suppress("DEPRECATION")
    private fun finishCleanly() {
        if (isFinishing || isDestroyed) return
        val ref = activeInstance?.get()
        if (ref === this) {
            activeInstance = null
        }
        finishAndRemoveTask()
        overridePendingTransition(0, 0)
    }

    companion object {
        @Volatile
        private var activeInstance: WeakReference<PartnerQuickChatActivity>? = null

        val isActive: Boolean
            get() = activeInstance?.get()?.let { !it.isFinishing && !it.isDestroyed } == true

        fun activeActivity(): PartnerQuickChatActivity? =
            activeInstance?.get()?.takeIf { !it.isFinishing && !it.isDestroyed }

        private const val OVER_LOCK = "quick_chat_on_lock"

        fun revokeLockAccess() {
            activeActivity()?.takeIf { it.overLock }?.finishCleanly()
        }

        fun launch(context: Context, wakeTicket: Long? = null, overLock: Boolean = false) {
            if (overLock) check(QuickChatLauncher.allowLocked(context) && wakeTicket == null)
            if (wakeTicket != null) {
                check(context is Activity && !isActive && QuickChatWake.unlocked(context))
                check(PartnerEngineHolder.ensure(context.applicationContext) != null)
                check(QuickChatWake.valid(wakeTicket, QuickChatWakeState.Step.UNLOCKED))
                check(QuickChatWake.unlocked(context))
            } else {
                PartnerEngineHolder.ensure(context.applicationContext)
            }
            val intent = Intent(context, PartnerQuickChatActivity::class.java).apply {
                if (overLock) putExtra(OVER_LOCK, true)
                if (wakeTicket != null) putExtra(QuickChatWake.EXTRA, wakeTicket)
                addFlags(
                    Intent.FLAG_ACTIVITY_NEW_TASK or
                        Intent.FLAG_ACTIVITY_SINGLE_TOP or
                        Intent.FLAG_ACTIVITY_NO_ANIMATION,
                )
            }
            if (context !is Activity && !overLock) {
                PresentBridge.shared?.notifyOpenQuickChat(external = true)
            }
            context.startActivity(intent)
        }

        fun dismissActive() {
            activeInstance?.get()?.let { activity ->
                activity.runOnUiThread {
                    if (!activity.isFinishing && !activity.isDestroyed) {
                        activity.finishCleanly()
                    }
                }
            }
        }
    }
}

internal class QuickChatLifecycleGuard {
    private var awaitingExternalResult: Boolean = false

    fun onStartActivityForResult() {
        awaitingExternalResult = true
    }

    fun onActivityResultOrResume() {
        awaitingExternalResult = false
    }

    fun shouldFinishOnStop(
        isChangingConfigurations: Boolean,
        isFinishing: Boolean,
        hiddenByLock: Boolean = false,
    ): Boolean = !hiddenByLock && !isChangingConfigurations && !isFinishing && !awaitingExternalResult
}
