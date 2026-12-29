package com.dshpartner.dshpartner.present

/**
 * 只认同一设备的重叠短按。等两键都松开才触发，给系统保留长按快捷方式。
 * 时间来自 KeyEvent.eventTime，单次按键不跨亮灭、断连或开关切换。
 */
internal class QuickChatChord {
    private var firstAt = -1L
    private var firstKey = 0
    private var held = 0
    private var paired = false
    private var device = 0
    // 清除手势时仍保留时间记录，旧事件不能重新组成一次短按。
    private var latestAt = -1L
    private var triggeredAt = -1L

    fun reset() {
        firstAt = -1L
        held = 0
        paired = false
    }

    fun event(upKey: Boolean, down: Boolean, deviceId: Int, at: Long, invalid: Boolean): Boolean {
        val key = if (upKey) 1 else 2
        // 两键可以在同一毫秒一起按下或一起松开。第二次按下到第一次松开
        // 必须有正的重叠时间，同键重复、跨阶段同刻及时间倒退都作废。
        if (at <= latestAt) {
            val otherKey = if (down) !paired && held != 0 && held != key else paired && held == key
            if (at < latestAt || deviceId != device || !otherKey) {
                reset()
                return false
            }
        }
        latestAt = at
        if (invalid || (triggeredAt >= 0 && at - triggeredAt < 1000L)) {
            reset()
            return false
        }
        if (deviceId != device || at - firstAt !in 0L..420L) reset()
        if (down) {
            if (held == 0) {
                firstAt = at
                firstKey = key
                held = key
                device = deviceId
            } else if (!paired && firstKey != key && at - firstAt <= 170L) {
                paired = true
                held = 3
            } else {
                reset()
            }
            return false
        }
        if (!paired || (held and key) == 0) {
            reset()
            return false
        }
        held = held and key.inv()
        if (held != 0) return false
        reset()
        triggeredAt = at
        return true
    }
}

/** 单进程、主线程。只有按机型和系统版本保存的试按结果及显式选择能跨进程。 */
internal class QuickChatWakeState(
    verifiedOnDevice: Boolean = false,
    requested: Boolean = false,
    seed: Long = 0L,
) {
    enum class Step {
        IDLE, ARMED, PRESSED, LIT, UNLOCKED, FOCUSED, KEYBOARD, PASSED,
        NO_KEYS, NO_CHORD, NO_LIGHT, NO_UNLOCK, NO_CHAT, NO_KEYBOARD, NO_INPUT, CANCELLED
    }

    var verified = verifiedOnDevice
        private set
    var enabled = verified && requested
        private set
    var step = Step.IDLE
        private set
    var ticket = seed
        private set
    var deadline = 0L
        private set
    private var heardKey = false
    val pending get() = deadline != 0L
    val trying get() = pending && !enabled
    val listening get() = step == Step.ARMED || (enabled && !pending)

    fun start(now: Long, connected: Boolean, unlocked: Boolean): Boolean {
        if (pending || enabled || !connected || !unlocked) return false
        ticket++
        verified = false
        heardKey = false
        step = Step.ARMED
        deadline = now + 60_000L
        return true
    }

    fun setEnabled(value: Boolean, connected: Boolean, unlocked: Boolean): Boolean {
        if (value && (!verified || pending || !connected || !unlocked)) return false
        enabled = value
        finish(Step.IDLE)
        return true
    }

    fun heardVolume() {
        if (step == Step.ARMED) heardKey = true
    }

    fun press(now: Long, screenOff: Boolean): Long? {
        expire(now)
        if (!listening || !screenOff) return null
        ticket++
        step = Step.PRESSED
        deadline = now + 8_000L
        return ticket
    }

    fun lit(id: Long, now: Long, interactive: Boolean): Boolean {
        if (!matches(id, now, Step.PRESSED) || !interactive) return false
        step = Step.LIT
        deadline = now + 30_000L
        return true
    }

    fun unlock(id: Long, now: Long, unlocked: Boolean): Boolean {
        if (!matches(id, now, Step.LIT) || !unlocked) return false
        step = Step.UNLOCKED
        deadline = now + 12_000L
        return true
    }

    /** 已授权的锁屏快聊不代替首次试按。 */
    fun acceptLockedOpen(id: Long, now: Long): Boolean {
        if (!enabled || !matches(id, now, Step.LIT)) return false
        finish(Step.IDLE)
        return true
    }

    fun focused(id: Long, now: Long, unlocked: Boolean): Boolean {
        if (!matches(id, now, Step.UNLOCKED) || !unlocked) return false
        step = Step.FOCUSED
        deadline = now + 8_000L
        return true
    }

    fun keyboard(id: Long, now: Long, unlocked: Boolean): Boolean {
        if (!matches(id, now, Step.FOCUSED) || !unlocked) return false
        if (enabled) {
            // 日常唤起只确认键盘，是否继续输入由用户决定。
            finish(Step.IDLE)
        } else {
            step = Step.KEYBOARD
            deadline = now + 30_000L
        }
        return true
    }

    fun edited(id: Long, now: Long, unlocked: Boolean): Boolean {
        if (!matches(id, now, Step.KEYBOARD) || !unlocked) return false
        verified = true
        finish(Step.PASSED)
        return true
    }

    fun matches(id: Long, now: Long, expected: Step): Boolean {
        expire(now)
        return pending && ticket == id && step == expected
    }

    fun expire(now: Long) {
        if (pending && now >= deadline) fail(ticket)
    }

    fun fail(id: Long) {
        if (!pending || id != ticket) return
        finish(
            when (step) {
                Step.ARMED -> if (heardKey) Step.NO_CHORD else Step.NO_KEYS
                Step.PRESSED -> Step.NO_LIGHT
                Step.LIT -> Step.NO_UNLOCK
                Step.UNLOCKED -> Step.NO_CHAT
                Step.FOCUSED -> Step.NO_KEYBOARD
                Step.KEYBOARD -> Step.NO_INPUT
                else -> Step.CANCELLED
            },
        )
    }

    fun cancel() {
        if (pending) finish(Step.CANCELLED)
    }

    private fun finish(result: Step) {
        step = result
        deadline = 0L
    }
}
