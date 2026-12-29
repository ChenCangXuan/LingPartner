package com.dshpartner.dshpartner.present

import android.app.Activity
import android.app.KeyguardManager
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.WindowManager
import android.widget.TextView
import com.dshpartner.dshpartner.R
import com.dshpartner.dshpartner.present.QuickChatWakeState.Step

/** 不透明的原生解锁页。这里没有 Flutter、输入框、业务参数或锁屏操作。 */
class QuickChatUnlockActivity : Activity() {
    private var assistant = false
    private var ticket = -1L
    private var lit = false
    private var prompted = false
    private var unlockRetries = 0
    private var resumed = false
    private var delivered = false
    private val timeout = Runnable { close() }

    @Suppress("DEPRECATION")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        ticket = intent.getLongExtra(QuickChatWake.EXTRA, -1L)
        assistant = intent.getBooleanExtra(QuickChatLauncher.ASSIST, false)
        if (savedInstanceState != null) return close()
        if (assistant) {
            if (!QuickChatLauncher.selected(this)) return close()
        } else if (!QuickChatWake.valid(ticket, Step.PRESSED)) return close()
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        if (Build.VERSION.SDK_INT >= 27) {
            setShowWhenLocked(true)
            setTurnScreenOn(true)
        } else {
            window.addFlags(
                WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                    WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON,
            )
        }
        setContentView(TextView(this).apply {
            gravity = Gravity.CENTER
            textSize = 18f
            setText(R.string.quick_chat_unlock)
        })
        window.decorView.postDelayed(timeout, 8000L)
    }

    override fun onResume() {
        super.onResume()
        resumed = true
        advance()
    }

    override fun onPause() {
        resumed = false
        super.onPause()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) advance()
    }

    private val retry = Runnable { advance() }

    private fun advance() {
        if (delivered || isFinishing || isDestroyed || !resumed || !hasWindowFocus()) return
        val view = window.decorView
        view.removeCallbacks(retry)
        if (!lit) {
            if (!assistant && !QuickChatWake.valid(ticket, Step.PRESSED)) return close()
            if (getSystemService(PowerManager::class.java)?.isInteractive != true) {
                view.postDelayed(retry, 80L)
                return
            }
            if (!assistant && !QuickChatWake.lit(ticket)) return close()
            lit = true
            view.removeCallbacks(timeout)
            view.postDelayed(timeout, 30_000L)
            view.performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY)
        }
        if (!assistant && !QuickChatWake.valid(ticket, Step.LIT)) return close()
        val allowLocked = QuickChatLauncher.allowLocked(this) &&
            (assistant || QuickChatWake.acceptLockedOpen(ticket))
        if (allowLocked || QuickChatWake.unlocked(this)) {
            delivered = if (allowLocked || assistant) {
                runCatching {
                    com.dshpartner.dshpartner.PartnerQuickChatActivity.launch(this, overLock = allowLocked)
                }.isSuccess
            } else QuickChatWake.open(this, ticket)
            close()
            return
        }
        if (prompted) {
            if (unlockRetries > 0) {
                unlockRetries--
                view.postDelayed(retry, 80L)
            }
            return
        }
        prompted = true
        val guard = getSystemService(KeyguardManager::class.java) ?: return close()
        try {
            guard.requestDismissKeyguard(this, object : KeyguardManager.KeyguardDismissCallback() {
                override fun onDismissSucceeded() {
                    // 系统认证页可能先回调、后归还焦点。重新实读锁状态。
                    unlockRetries = 6
                    if (!isFinishing && !isDestroyed) view.post(retry)
                }
                override fun onDismissCancelled() = close()
                override fun onDismissError() = close()
            })
        } catch (_: RuntimeException) {
            close()
        }
    }

    private fun close() {
        if (!isFinishing && !isDestroyed) finishAndRemoveTask()
    }

    override fun onDestroy() {
        window.decorView.removeCallbacks(timeout)
        window.decorView.removeCallbacks(retry)
        if (!assistant && !delivered) QuickChatWake.fail(ticket)
        super.onDestroy()
    }
}
