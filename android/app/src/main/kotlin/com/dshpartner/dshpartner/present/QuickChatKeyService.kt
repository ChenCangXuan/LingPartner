package com.dshpartner.dshpartner.present

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.AccessibilityServiceInfo
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Build
import android.os.PowerManager
import android.os.SystemClock
import android.view.KeyEvent
import android.view.accessibility.AccessibilityEvent

/** 不参与观察和手机操控。系统只在息屏期间收到本服务的按键订阅请求。 */
class QuickChatKeyService : AccessibilityService() {
    private val chord = QuickChatChord()
    private var registered = false
    private val screen = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            chord.reset()
            if (intent.action == Intent.ACTION_SCREEN_OFF) QuickChatWake.screenOff()
            refreshKeys()
        }
    }

    override fun onServiceConnected() {
        super.onServiceConnected()
        if (!registered) {
            val filter = IntentFilter(Intent.ACTION_SCREEN_OFF).apply { addAction(Intent.ACTION_SCREEN_ON) }
            if (Build.VERSION.SDK_INT >= 33) {
                registerReceiver(screen, filter, RECEIVER_NOT_EXPORTED)
            } else {
                registerReceiver(screen, filter)
            }
            registered = true
        }
        QuickChatWake.connect(this)
    }

    private fun off(): Boolean = getSystemService(PowerManager::class.java)?.isInteractive == false

    internal fun refreshKeys() {
        val info = serviceInfo ?: return
        val flag = AccessibilityServiceInfo.FLAG_REQUEST_FILTER_KEY_EVENTS
        val request = QuickChatWake.listening && off()
        if (!request) chord.reset()
        val flags = if (request) info.flags or flag else info.flags and flag.inv()
        if (flags != info.flags) {
            info.flags = flags
            try {
                serviceInfo = info
            } catch (_: RuntimeException) {
                // 服务解绑或系统拒绝变更时，试按不能得到有效事件。
                chord.reset()
            }
        }
    }

    override fun onKeyEvent(event: KeyEvent): Boolean {
        val up = when (event.keyCode) {
            KeyEvent.KEYCODE_VOLUME_UP -> true
            KeyEvent.KEYCODE_VOLUME_DOWN -> false
            else -> return false
        }
        if (!QuickChatWake.listening || !off() ||
            event.deviceId < 0 || event.device?.isVirtual == true ||
            (Build.VERSION.SDK_INT >= 29 && event.device?.isExternal == true) ||
            SystemClock.uptimeMillis() - event.eventTime !in 0L..1000L
        ) {
            chord.reset()
            return false
        }
        if (!QuickChatWake.acceptVolume()) return false
        if (chord.event(
                upKey = up,
                down = event.action == KeyEvent.ACTION_DOWN,
                deviceId = event.deviceId,
                at = event.eventTime,
                invalid = event.isCanceled || event.repeatCount != 0 || event.isLongPress ||
                    event.action !in KeyEvent.ACTION_DOWN..KeyEvent.ACTION_UP,
            )
        ) {
            QuickChatWake.press(this)
        }
        // 上下行都放行，单键、组合键与系统快捷方式一律由系统照常处理。
        return false
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {}
    override fun onInterrupt() = chord.reset()

    private fun disconnect() {
        chord.reset()
        QuickChatWake.disconnect(this)
        if (registered) {
            unregisterReceiver(screen)
            registered = false
        }
    }

    override fun onUnbind(intent: Intent): Boolean {
        disconnect()
        return super.onUnbind(intent)
    }

    override fun onDestroy() {
        disconnect()
        super.onDestroy()
    }
}
