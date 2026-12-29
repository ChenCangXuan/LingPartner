package com.dshpartner.dshpartner.phone

import android.accessibilityservice.AccessibilityService
import android.content.Context
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.drawable.GradientDrawable
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.util.TypedValue
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.WindowManager
import android.widget.LinearLayout
import android.widget.TextView
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * 纯 JVM 可测的三形态操控浮条状态机。
 *
 * 三形态：
 * 1. `CAPSULE`：顶部紧凑迷你控制浮条（微光圆点 + 正在执行的动作简述 + 一键「急停」按钮，轻点展开）；
 * 2. `CARD`：展开控制卡（目标 App / 动作 + 暂停/继续 + 立即停止 + 收起）；
 * 3. `DOCKED_BALL`：贴边停靠球 + 边缘微光光束（滑至屏幕边缘自动吸附，长按 1s 紧急停止）。
 *
 * 与 `PartnerOverlayWindow`（伙伴宠物窗，`TYPE_APPLICATION_OVERLAY`）彻底分离，
 * 本浮条挂在无障碍服务的 `TYPE_ACCESSIBILITY_OVERLAY` 上。
 */
enum class OverlayForm(val wire: String) {
    CAPSULE("capsule"),
    CARD("card"),
    DOCKED_BALL("docked_ball"),
}

enum class DockSide(val wire: String) {
    LEFT("left"),
    RIGHT("right"),
}

data class OverlaySnapshot(
    val visible: Boolean = false,
    val form: OverlayForm = OverlayForm.CAPSULE,
    val dockSide: DockSide = DockSide.RIGHT,
    val appLabel: String = "",
    val actionLabel: String = "",
    val paused: Boolean = false,
    val emergencyStopped: Boolean = false,
    val hiddenForCapture: Boolean = false,
)

class ControlOverlayModel {

    private var state: OverlaySnapshot = OverlaySnapshot()
    private var captureHideDepth: Int = 0

    fun snapshot(): OverlaySnapshot = state

    fun show(appLabel: String, actionLabel: String, form: OverlayForm = OverlayForm.CAPSULE): OverlaySnapshot {
        state = state.copy(
            visible = true,
            form = form,
            appLabel = appLabel,
            actionLabel = actionLabel,
            emergencyStopped = false,
        )
        return state
    }

    fun hide(): OverlaySnapshot {
        state = state.copy(visible = false)
        return state
    }

    fun tapCapsule(): OverlaySnapshot {
        if (!state.visible) return state
        if (state.form == OverlayForm.CAPSULE) {
            state = state.copy(form = OverlayForm.CARD)
        }
        return state
    }

    fun collapseCard(): OverlaySnapshot {
        if (!state.visible) return state
        if (state.form == OverlayForm.CARD) {
            state = state.copy(form = OverlayForm.CAPSULE)
        }
        return state
    }

    fun onDragRelease(xPx: Int, screenWidthPx: Int, edgeThresholdPx: Int = DOCK_EDGE_THRESHOLD_PX): OverlaySnapshot {
        if (!state.visible || screenWidthPx <= 0) return state
        val nearLeft = xPx <= edgeThresholdPx
        val nearRight = xPx >= (screenWidthPx - edgeThresholdPx)
        state = when {
            nearLeft -> state.copy(form = OverlayForm.DOCKED_BALL, dockSide = DockSide.LEFT)
            nearRight -> state.copy(form = OverlayForm.DOCKED_BALL, dockSide = DockSide.RIGHT)
            state.form == OverlayForm.DOCKED_BALL -> state.copy(form = OverlayForm.CAPSULE)
            else -> state
        }
        return state
    }

    fun tapDockedBall(): OverlaySnapshot {
        if (!state.visible) return state
        if (state.form == OverlayForm.DOCKED_BALL) {
            state = state.copy(form = OverlayForm.CARD)
        }
        return state
    }

    fun togglePause(): OverlaySnapshot {
        if (!state.visible) return state
        state = state.copy(paused = !state.paused)
        return state
    }

    /** 长按满 1 秒触发紧急停止。 */
    fun onLongPressElapsed(elapsedMs: Long): OverlaySnapshot {
        if (elapsedMs >= LONG_PRESS_STOP_MS) {
            state = state.copy(
                visible = false,
                paused = false,
                emergencyStopped = true,
            )
        }
        return state
    }

    fun triggerEmergencyStop(): OverlaySnapshot = onLongPressElapsed(LONG_PRESS_STOP_MS)

    /** 截图前嵌套引用计数瞬隐，防止操控浮条进入 AI 视觉截图。 */
    fun beginCaptureHide(): OverlaySnapshot {
        captureHideDepth += 1
        state = state.copy(hiddenForCapture = true)
        return state
    }

    fun endCaptureHide(): OverlaySnapshot {
        captureHideDepth = (captureHideDepth - 1).coerceAtLeast(0)
        state = state.copy(hiddenForCapture = captureHideDepth > 0)
        return state
    }

    companion object {
        const val LONG_PRESS_STOP_MS: Long = 1_000L
        const val DOCK_EDGE_THRESHOLD_PX: Int = 48

        // MotionEvent.FLAG_WINDOW_IS_OBSCURED (0x1) | FLAG_WINDOW_IS_PARTIALLY_OBSCURED (0x2)
        const val FLAG_OBSCURED: Int = 0x1
        const val FLAG_PARTIALLY_OBSCURED: Int = 0x2

        /** 防点击劫持触控盾牌：任一遮挡位命中即拒收触摸。 */
        fun isTouchSafeFromTapjacking(motionEventFlags: Int): Boolean =
            (motionEventFlags and (FLAG_OBSCURED or FLAG_PARTIALLY_OBSCURED)) == 0
    }
}

/**
 * 挂载在 `A11yDriver`（`TYPE_ACCESSIBILITY_OVERLAY`）上的原生三形态操控浮条。
 *
 * 「急停」按钮（胶囊急停、展开卡立即停止、停靠球长按 1 秒）触发 [dispatchEmergencyStop]，
 * 立即销毁后台虚拟屏幕并经主线程通道直连 Dart 侧触发 `PhoneWorkerRuntime.cancelAll()`。
 */
class ControlOverlay(
    private val service: AccessibilityService,
    private val onEmergencyStop: () -> Unit = {
        PhoneControlChannel.notifyEmergencyStop("control_overlay")
    },
) {
    private val mainHandler = Handler(Looper.getMainLooper())
    private val windowManager = service.getSystemService(Context.WINDOW_SERVICE) as WindowManager
    private val model = ControlOverlayModel()

    private var rootView: View? = null
    private var beamView: View? = null
    private var layoutParams: WindowManager.LayoutParams? = null
    private var beamParams: WindowManager.LayoutParams? = null

    fun snapshot(): OverlaySnapshot = model.snapshot()

    fun show(appLabel: String, actionLabel: String, form: OverlayForm = OverlayForm.CAPSULE) {
        mainHandler.post {
            try {
                model.show(appLabel, actionLabel, form)
                renderOnMain()
            } catch (error: Throwable) {
                Log.w(TAG, "overlay show failed type=${error.javaClass.simpleName}")
            }
        }
    }

    fun hide() {
        mainHandler.post {
            try {
                model.hide()
                detachViewsOnMain()
            } catch (error: Throwable) {
                Log.w(TAG, "overlay hide failed type=${error.javaClass.simpleName}")
            }
        }
    }

    fun destroy() {
        mainHandler.post {
            try {
                model.hide()
                detachViewsOnMain()
            } catch (error: Throwable) {
                Log.w(TAG, "overlay destroy failed type=${error.javaClass.simpleName}")
            }
        }
    }

    /**
     * 截图前避让准备，配合 [restoreAfterCapture] 或直接使用 [withHiddenForCapture]。
     */
    fun prepareForCapture() {
        val needHide = model.snapshot().visible
        if (!needHide) return
        val hideLatch = CountDownLatch(1)
        mainHandler.post {
            try {
                model.beginCaptureHide()
                rootView?.visibility = View.INVISIBLE
                beamView?.visibility = View.INVISIBLE
                val anchor = rootView
                if (anchor != null) {
                    anchor.postOnAnimation { hideLatch.countDown() }
                } else {
                    hideLatch.countDown()
                }
            } catch (_: Throwable) {
                hideLatch.countDown()
            }
        }
        hideLatch.await(80, TimeUnit.MILLISECONDS)
    }

    fun restoreAfterCapture() {
        mainHandler.post {
            try {
                val snap = model.endCaptureHide()
                if (snap.visible && !snap.hiddenForCapture) {
                    rootView?.visibility = View.VISIBLE
                    beamView?.visibility = if (snap.form == OverlayForm.DOCKED_BALL) View.VISIBLE else View.GONE
                }
            } catch (error: Throwable) {
                Log.w(TAG, "overlay restore failed type=${error.javaClass.simpleName}")
            }
        }
    }

    /**
     * 截图前自动瞬隐恢复：hide -> 同步一帧 -> capture -> restore。
     */
    fun <T> withHiddenForCapture(capture: () -> T): T {
        val needHide = model.snapshot().visible
        if (!needHide) return capture()
        prepareForCapture()
        return try {
            capture()
        } finally {
            restoreAfterCapture()
        }
    }

    private fun dispatchEmergencyStop() {
        try {
            model.triggerEmergencyStop()
            detachViewsOnMain()
            onEmergencyStop()
        } catch (error: Throwable) {
            Log.w(TAG, "emergency stop failed type=${error.javaClass.simpleName}")
        }
    }

    private fun renderOnMain() {
        try {
            val snap = model.snapshot()
            if (!snap.visible) {
                detachViewsOnMain()
                return
            }
            detachViewsOnMain()

            val density = service.resources.displayMetrics.density
            val screenWidth = service.resources.displayMetrics.widthPixels

            val view = when (snap.form) {
                OverlayForm.CAPSULE -> buildCapsuleView(snap, density, screenWidth)
                OverlayForm.CARD -> buildCardView(snap, density)
                OverlayForm.DOCKED_BALL -> buildDockedBallView(snap, density, screenWidth)
            }
            view.filterTouchesWhenObscured = true

            val params = WindowManager.LayoutParams(
                WindowManager.LayoutParams.WRAP_CONTENT,
                WindowManager.LayoutParams.WRAP_CONTENT,
                WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                    WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
                PixelFormat.TRANSLUCENT,
            ).apply {
                gravity = when {
                    snap.form == OverlayForm.DOCKED_BALL && snap.dockSide == DockSide.LEFT ->
                        Gravity.TOP or Gravity.START
                    snap.form == OverlayForm.DOCKED_BALL && snap.dockSide == DockSide.RIGHT ->
                        Gravity.TOP or Gravity.END
                    else -> Gravity.TOP or Gravity.CENTER_HORIZONTAL
                }
                x = if (snap.form == OverlayForm.DOCKED_BALL) (8 * density).toInt() else 0
                y = (96 * density).toInt()
            }

            windowManager.addView(view, params)
            rootView = view
            layoutParams = params
            if (snap.form == OverlayForm.DOCKED_BALL) {
                attachEdgeBeamOnMain(snap.dockSide, density)
            }
        } catch (error: Throwable) {
            Log.w(TAG, "overlay attach failed type=${error.javaClass.simpleName}")
        }
    }

    private fun attachEdgeBeamOnMain(side: DockSide, density: Float) {
        try {
            val beam = View(service).apply {
                background = GradientDrawable().apply {
                    setColor(Color.argb(120, 72, 138, 255))
                    cornerRadius = 4 * density
                }
                filterTouchesWhenObscured = true
            }
            val params = WindowManager.LayoutParams(
                (4 * density).toInt().coerceAtLeast(4),
                (180 * density).toInt(),
                WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                    WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or
                    WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
                PixelFormat.TRANSLUCENT,
            ).apply {
                gravity = Gravity.TOP or if (side == DockSide.LEFT) Gravity.START else Gravity.END
                y = (72 * density).toInt()
            }
            windowManager.addView(beam, params)
            beamView = beam
            beamParams = params
        } catch (error: Throwable) {
            Log.w(TAG, "edge beam attach failed type=${error.javaClass.simpleName}")
        }
    }

    private fun detachViewsOnMain() {
        rootView?.let { v -> runCatching { windowManager.removeViewImmediate(v) } }
        beamView?.let { v -> runCatching { windowManager.removeViewImmediate(v) } }
        rootView = null
        beamView = null
        layoutParams = null
        beamParams = null
    }

    private fun buildCapsuleView(snap: OverlaySnapshot, density: Float, screenWidth: Int): View {
        val container = LinearLayout(service).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding((14 * density).toInt(), (6 * density).toInt(), (8 * density).toInt(), (6 * density).toInt())
            background = GradientDrawable().apply {
                setColor(Color.argb(235, 24, 28, 36))
                cornerRadius = 24 * density
                setStroke((1 * density).toInt(), Color.argb(90, 120, 175, 255))
            }
        }
        val dot = View(service).apply {
            background = GradientDrawable().apply {
                shape = GradientDrawable.OVAL
                setColor(if (snap.paused) Color.rgb(245, 166, 35) else Color.rgb(72, 199, 142))
            }
        }
        container.addView(dot, LinearLayout.LayoutParams((8 * density).toInt(), (8 * density).toInt()))
        val label = TextView(service).apply {
            text = snap.actionLabel.ifBlank { "操控运行中" }
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            setPadding((8 * density).toInt(), 0, (4 * density).toInt(), 0)
        }
        container.addView(label)

        // 顶部迷你控制浮条直接提供一键「急停」按钮
        val stopPill = pillButton("急停", Color.rgb(214, 69, 69), density) {
            dispatchEmergencyStop()
        }
        container.addView(stopPill)

        attachDragAndTap(container, screenWidth) {
            model.tapCapsule()
            renderOnMain()
        }
        return container
    }

    private fun buildCardView(snap: OverlaySnapshot, density: Float): View {
        val card = LinearLayout(service).apply {
            orientation = LinearLayout.VERTICAL
            setPadding((16 * density).toInt(), (12 * density).toInt(), (16 * density).toInt(), (12 * density).toInt())
            background = GradientDrawable().apply {
                setColor(Color.argb(242, 24, 28, 36))
                cornerRadius = 18 * density
                setStroke((1 * density).toInt(), Color.argb(100, 120, 175, 255))
            }
        }
        val title = TextView(service).apply {
            text = snap.appLabel.ifBlank { "手机操控中" }
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
        }
        val sub = TextView(service).apply {
            text = if (snap.paused) "已暂停 · ${snap.actionLabel}" else snap.actionLabel.ifBlank { "正在执行步骤" }
            setTextColor(Color.argb(200, 210, 220, 235))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            setPadding(0, (4 * density).toInt(), 0, (10 * density).toInt())
        }
        val actions = LinearLayout(service).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.END
        }
        actions.addView(
            pillButton(if (snap.paused) "继续" else "暂停", Color.rgb(58, 72, 96), density) {
                model.togglePause()
                renderOnMain()
            },
        )
        actions.addView(
            pillButton("收起", Color.rgb(58, 72, 96), density) {
                model.collapseCard()
                renderOnMain()
            },
        )
        actions.addView(
            pillButton("立即停止", Color.rgb(214, 69, 69), density) {
                dispatchEmergencyStop()
            },
        )
        card.addView(title)
        card.addView(sub)
        card.addView(actions)
        return card
    }

    private fun buildDockedBallView(snap: OverlaySnapshot, density: Float, screenWidth: Int): View {
        val ball = TextView(service).apply {
            text = if (snap.paused) "停" else "控"
            gravity = Gravity.CENTER
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            background = GradientDrawable().apply {
                shape = GradientDrawable.OVAL
                setColor(Color.argb(220, 32, 42, 62))
                setStroke((2 * density).toInt(), Color.argb(180, 72, 138, 255))
            }
            minimumWidth = (44 * density).toInt()
            minimumHeight = (44 * density).toInt()
        }
        var downAt = 0L
        val longStopFired = AtomicBoolean(false)
        val stopRunnable = Runnable {
            try {
                longStopFired.set(true)
                dispatchEmergencyStop()
            } catch (error: Throwable) {
                Log.w(TAG, "long press stop failed type=${error.javaClass.simpleName}")
            }
        }
        ball.setOnTouchListener { _, event ->
            try {
                if (!ControlOverlayModel.isTouchSafeFromTapjacking(event.flags)) return@setOnTouchListener true
                when (event.actionMasked) {
                    MotionEvent.ACTION_DOWN -> {
                        downAt = System.currentTimeMillis()
                        longStopFired.set(false)
                        mainHandler.postDelayed(stopRunnable, ControlOverlayModel.LONG_PRESS_STOP_MS)
                        true
                    }
                    MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                        mainHandler.removeCallbacks(stopRunnable)
                        val elapsed = System.currentTimeMillis() - downAt
                        if (!longStopFired.get() && elapsed < ControlOverlayModel.LONG_PRESS_STOP_MS) {
                            model.tapDockedBall()
                            renderOnMain()
                        }
                        true
                    }
                    else -> false
                }
            } catch (error: Throwable) {
                Log.w(TAG, "docked ball touch failed type=${error.javaClass.simpleName}")
                false
            }
        }
        return ball
    }

    private fun pillButton(label: String, bgColor: Int, density: Float, onClick: () -> Unit): View {
        return TextView(service).apply {
            text = label
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12f)
            setPadding((10 * density).toInt(), (5 * density).toInt(), (10 * density).toInt(), (5 * density).toInt())
            background = GradientDrawable().apply {
                setColor(bgColor)
                cornerRadius = 14 * density
            }
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                marginStart = (8 * density).toInt()
            }
            filterTouchesWhenObscured = true
            setOnClickListener {
                try {
                    onClick()
                } catch (error: Throwable) {
                    Log.w(TAG, "pill click failed type=${error.javaClass.simpleName}")
                }
            }
        }
    }

    private fun attachDragAndTap(view: View, screenWidth: Int, onTap: () -> Unit) {
        var downX = 0f
        var downY = 0f
        var moved = false
        view.setOnTouchListener { _, event ->
            try {
                if (!ControlOverlayModel.isTouchSafeFromTapjacking(event.flags)) return@setOnTouchListener true
                val lp = layoutParams ?: return@setOnTouchListener false
                when (event.actionMasked) {
                    MotionEvent.ACTION_DOWN -> {
                        downX = event.rawX
                        downY = event.rawY
                        moved = false
                        true
                    }
                    MotionEvent.ACTION_MOVE -> {
                        val dx = event.rawX - downX
                        val dy = event.rawY - downY
                        if (kotlin.math.abs(dx) > 12f || kotlin.math.abs(dy) > 12f) {
                            moved = true
                            lp.gravity = Gravity.TOP or Gravity.START
                            lp.x = event.rawX.toInt().coerceIn(0, (screenWidth - 40).coerceAtLeast(0))
                            lp.y = event.rawY.toInt().coerceAtLeast(48)
                            runCatching { windowManager.updateViewLayout(view, lp) }
                        }
                        true
                    }
                    MotionEvent.ACTION_UP -> {
                        if (!moved) {
                            onTap()
                        } else {
                            val before = model.snapshot().form
                            val after = model.onDragRelease(event.rawX.toInt(), screenWidth).form
                            if (before != after) {
                                renderOnMain()
                            }
                        }
                        true
                    }
                    else -> false
                }
            } catch (error: Throwable) {
                Log.w(TAG, "capsule touch failed type=${error.javaClass.simpleName}")
                false
            }
        }
    }

    companion object {
        private const val TAG = "ControlOverlay"
    }
}
