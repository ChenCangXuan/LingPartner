package com.dshpartner.dshpartner.present

import android.content.Context
import android.os.SystemClock
import android.view.MotionEvent
import android.view.VelocityTracker
import android.view.ViewConfiguration
import android.util.Log
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.roundToInt

/** 触摸控制器向视图索取的运行态。 */
internal interface SpeakCardTouchHost {
    val scrollState: SpeakCardScrollState
    fun applyScroll()
    fun isInsideHitRegion(x: Float, y: Float): Boolean
    fun cardWidthPx(): Int
    fun currentTranslationX(): Float
    fun setDragTranslation(dx: Float, alpha: Float)
    fun springBack()
    fun swipeOut()
    fun isDismissingNow(): Boolean
    fun onFirstTouch()
    fun onTap()
}

/**
 * 说话卡的手势层（§4.4）：方向锁定、竖滑滚动、横滑收起、命中区拦截。
 *
 * 三条判定都放在纯 Kotlin 的 [SpeakCardScrollState] 里，这里只做事件编排：
 * 1. 按下先在命中区上过一道，三矩形之外直接不接（事件穿透给下层）；
 * 2. 移动超过 8dp 才锁方向，锁定前两边都不响应，避免竖滑误收起、横滑误滚动；
 * 3. 松手按「卡宽 25% 或快速甩动」决定收起还是弹回，竖滑一律按行高吸附。
 */
internal class SpeakCardTouchController(
    private val host: SpeakCardTouchHost,
    context: Context,
) {
    private val touchSlopPx: Float = ViewConfiguration.get(context).scaledTouchSlop.toFloat()
    private val flingVelocityPx: Float =
        ViewConfiguration.get(context).scaledMinimumFlingVelocity.toFloat() * 3f

    private var velocityTracker: VelocityTracker? = null
    private var downX = 0f
    private var downY = 0f
    private var downTimeMs = 0L
    private var lastY = 0f
    private var gesture = SpeakCardGesture.UNDECIDED

    /** 是否需要把这一串事件从子视图手里抢过来（只有横向才抢）。 */
    fun onInterceptTouchEvent(ev: MotionEvent): Boolean {
        return try {
            when (ev.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    beginGesture(ev)
                    velocityTracker?.recycle()
                    velocityTracker = VelocityTracker.obtain().also { it.addMovement(ev) }
                    false
                }
                MotionEvent.ACTION_MOVE -> {
                    velocityTracker?.addMovement(ev)
                    lockIfNeeded(ev)
                    gesture == SpeakCardGesture.HORIZONTAL
                }
                else -> false
            }
        } catch (error: Throwable) {
            Log.w(TAG, "onInterceptTouchEvent failed: " + error.javaClass.simpleName)
            false
        }
    }

    fun onTouchEvent(ev: MotionEvent): Boolean {
        return try {
            when (ev.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    beginGesture(ev)
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    velocityTracker?.addMovement(ev)
                    lockIfNeeded(ev)
                    handleMove(ev)
                    true
                }
                MotionEvent.ACTION_UP -> {
                    handleUp(ev)
                    true
                }
                MotionEvent.ACTION_CANCEL -> {
                    velocityTracker?.recycle()
                    velocityTracker = null
                    gesture = SpeakCardGesture.UNDECIDED
                    host.springBack()
                    true
                }
                else -> false
            }
        } catch (error: Throwable) {
            Log.w(TAG, "onTouchEvent failed: " + error.javaClass.simpleName)
            false
        }
    }

    /** 手势中途被打断（窗口收起、视图移除）时调用，避免残留拖动位移。 */
    fun cancel() {
        try {
            velocityTracker?.recycle()
        } catch (_: Throwable) {
        }
        velocityTracker = null
        gesture = SpeakCardGesture.UNDECIDED
    }

    private fun beginGesture(ev: MotionEvent) {
        downX = ev.x
        downY = ev.y
        lastY = ev.y
        downTimeMs = SystemClock.uptimeMillis()
        gesture = SpeakCardGesture.UNDECIDED
        host.onFirstTouch()
    }

    private fun lockIfNeeded(ev: MotionEvent) {
        if (gesture != SpeakCardGesture.UNDECIDED) return
        gesture = SpeakCardScrollState.lockDirection(
            dx = ev.x - downX,
            dy = ev.y - downY,
            slopPx = touchSlopPx * SpeakCardTokens.DIRECTION_LOCK_DP / 8f,
        )
    }

    private fun handleMove(ev: MotionEvent) {
        when (gesture) {
            SpeakCardGesture.VERTICAL -> {
                val dy = lastY - ev.y
                lastY = ev.y
                if (dy != 0f) {
                    host.scrollState.dragBy(dy.roundToInt())
                    host.applyScroll()
                }
            }
            SpeakCardGesture.HORIZONTAL -> {
                val dx = ev.x - downX
                val width = max(1f, host.cardWidthPx().toFloat())
                host.setDragTranslation(dx, (1f - abs(dx) / width * 0.45f).coerceIn(0.35f, 1f))
            }
            SpeakCardGesture.UNDECIDED -> Unit
        }
    }

    private fun handleUp(ev: MotionEvent) {
        velocityTracker?.addMovement(ev)
        velocityTracker?.computeCurrentVelocity(1000)
        val vx = velocityTracker?.xVelocity ?: 0f
        velocityTracker?.recycle()
        velocityTracker = null
        when (gesture) {
            SpeakCardGesture.HORIZONTAL -> {
                val dx = ev.x - downX
                val dismiss = SpeakCardScrollState.shouldDismissHorizontally(
                    dx = dx,
                    velocityX = vx,
                    cardWidthPx = host.cardWidthPx(),
                    flingVelocityPxPerSec = flingVelocityPx,
                )
                if (dismiss) host.swipeOut() else host.springBack()
            }
            SpeakCardGesture.VERTICAL -> {
                host.scrollState.snap()
                host.applyScroll()
            }
            SpeakCardGesture.UNDECIDED -> {
                val moved = abs(ev.x - downX) > touchSlopPx || abs(ev.y - downY) > touchSlopPx
                val hold = SystemClock.uptimeMillis() - downTimeMs
                if (SpeakCardScrollState.isBodyTap(hold, moved)) host.onTap()
            }
        }
        gesture = SpeakCardGesture.UNDECIDED
    }

    private companion object {
        const val TAG = "SpeakCardTouch"
    }
}
