package com.dshpartner.dshpartner.present

import android.animation.Animator
import android.animation.AnimatorListenerAdapter
import android.animation.ValueAnimator
import android.content.Context
import android.os.Handler
import android.os.SystemClock
import android.view.Choreographer
import android.view.HapticFeedbackConstants
import android.view.MotionEvent
import android.view.ViewConfiguration
import android.view.WindowManager
import android.view.animation.PathInterpolator
import kotlin.math.abs
import kotlin.math.roundToInt

/**
 * 浮窗手势、拖拽状态机、边缘吸附与抛掷物理控制器。
 *
 * 严格保持三条不变量：
 * 1. 状态唯一真源是 [stateMachine]（无额外 dragging 布尔）；
 * 2. 位置写入全部经由 [Host.applyPosition] 单入口；
 * 3. 停靠位持久化只在 [finishSnap] 中按状态机 `writesPersistence` 触发。
 */
internal class OverlayGestureHandler(
    private val context: Context,
    private val mainHandler: Handler,
    private val host: Host,
) {
    internal interface Host {
        fun isTouchSuppressed(): Boolean
        fun playMotion(): Boolean = true
        fun onDockSettled(dock: Dock) = Unit
        fun layoutParams(): WindowManager.LayoutParams?
        fun geometry(): OverlayGeometry
        fun isTucked(): Boolean
        fun dragPeekPreviewSide(): Dock.Side?
        fun loadDock(): Dock
        fun saveDock(dock: Dock)
        fun applyPosition(xPx: Float, yPx: Float)
        fun clearTemporarilyUntucked()
        fun exitTuckedMode(persist: Boolean)
        fun enterTuckedMode(dock: Dock, geom: OverlayGeometry): Boolean
        fun updateDragPeekPreview(nextPreview: Dock.Side?)
        fun clearDragPreviewSide()
        fun clearDragPeekPreviewVisual()
        fun startDragAnimation()
        fun stopDragAnimation()
        fun openActionMenu(geom: OverlayGeometry, params: WindowManager.LayoutParams)
        fun performHapticFeedback(feedbackConstant: Int)
        fun onTap()
        fun onLongPress()
        fun onMoved(x: Int, y: Int)
    }

    private val stateMachine = OverlayDragStateMachine.Machine()

    /** 触摸起点（仅记录本手起点，不参与状态判定）。 */
    private var downRawX = 0f
    private var downRawY = 0f
    private var startX = 0
    private var startY = 0

    private var exceededSlop = false
    private var longPressFired = false
    private var longPressRunnable: Runnable? = null

    /** 本次手势起点的窗口几何；MOVE/UP 复用避免逐帧重测。 */
    private var gestureGeometry: OverlayGeometry? = null

    /** 手势轨迹（dp，保留最近 [OverlayMotion.SAMPLE_KEEP_MS] 毫秒）。 */
    private val trail = ArrayList<OverlayMotion.Sample>()

    /** 吸附动画（同一时刻最多一个）。 */
    private var snapAnimator: ValueAnimator? = null

    /** 抛掷物理状态（以独立字段推进，避免反读 params.x 造成 roundToInt 量化漂移）。 */
    private var throwVx = 0f
    private var throwVy = 0f
    private var throwStartMs = 0L
    private var lastFrameMs = 0L
    private var lastParamsX = 0
    private var lastParamsY = 0
    private var lastGeometry: OverlayGeometry? = null
    private var framePosted = false

    /** 阈值与长按时长均取自系统 [ViewConfiguration]，跟随无障碍设置联动。 */
    private val touchSlop: Int = ViewConfiguration.get(context).scaledTouchSlop
    private val longPressTimeoutMs: Long = ViewConfiguration.getLongPressTimeout().toLong()

    val state: OverlayState
        get() = stateMachine.state

    private var acceptsCurrentTouch = false

    fun interruptForContextChange() {
        acceptsCurrentTouch = false
        cancelLongPress()
        cancelMotion()
        stateMachine.interrupt()
        gestureGeometry = null
        exceededSlop = false
        longPressFired = false
        trail.clear()
        host.clearDragPeekPreviewVisual()
    }

    fun handleTouch(event: MotionEvent): Boolean {
        if (host.isTouchSuppressed()) return false
        val params = host.layoutParams() ?: return false
        if (event.actionMasked != MotionEvent.ACTION_DOWN && !acceptsCurrentTouch) return true
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                acceptsCurrentTouch = true
                onDown(event, params)
                return true
            }
            MotionEvent.ACTION_MOVE -> {
                onMove(event)
                return true
            }
            MotionEvent.ACTION_UP -> {
                acceptsCurrentTouch = false
                onUp(event, params)
                return true
            }
            MotionEvent.ACTION_CANCEL -> {
                acceptsCurrentTouch = false
                onCancel()
                return true
            }
        }
        return false
    }

    /** 先停位置驱动再读当前像素起点，避免接管瞬间跳帧。 */
    private fun onDown(event: MotionEvent, params: WindowManager.LayoutParams) {
        host.clearDragPreviewSide()
        cancelMotion()
        downRawX = event.rawX
        downRawY = event.rawY
        startX = params.x
        startY = params.y
        exceededSlop = false
        longPressFired = false
        trail.clear()
        recordSample(event)

        val geom = host.geometry()
        gestureGeometry = geom

        val wasResting = stateMachine.state == OverlayState.REST
        stateMachine.handle(OverlayEvent.DOWN, geom.vDeadDp)
        if (wasResting) scheduleLongPress()
    }

    private fun onMove(event: MotionEvent) {
        var geom = gestureGeometry ?: host.geometry().also { gestureGeometry = it }
        val dx = event.rawX - downRawX
        val dy = event.rawY - downRawY

        if (!exceededSlop && (abs(dx) > touchSlop || abs(dy) > touchSlop)) {
            exceededSlop = true
            cancelLongPress()
            if (host.isTucked()) {
                host.exitTuckedMode(persist = false)
                if (host.isTucked()) return
                // 收边图与展开图可能只有一张回退为首字，拖出后按真实窗口重新取边界。
                geom = host.geometry().also { gestureGeometry = it }
                host.layoutParams()?.let { newParams ->
                    startX = newParams.x
                    startY = newParams.y
                }
            }
            if (stateMachine.state == OverlayState.REST) {
                stateMachine.handle(OverlayEvent.DRAG_BEGAN, geom.vDeadDp)
            }
            if (stateMachine.state == OverlayState.DRAG) {
                host.startDragAnimation()
            }
        }

        if (stateMachine.state == OverlayState.DRAG && exceededSlop) {
            val unclampedX = startX + dx
            val clamped = OverlayDock.clampDrag(
                x = unclampedX,
                y = startY + dy,
                W = geom.widthPx,
                H = geom.heightPx,
                h = geom.petHeightPx,
                w = geom.petWidthPx,
                top = geom.topPx,
                bottom = geom.bottomPx,
                left = geom.leftPx,
                right = geom.rightPx,
            )
            host.applyPosition(clamped.x, clamped.y)
            val nextPreview = OverlayPeekPolicy.previewSideDuringDrag(
                unclampedX = unclampedX,
                clampedX = clamped.x,
                dx = dx,
                dy = dy,
                screenWidthPx = geom.widthPx,
                petWidthPx = geom.petWidthPx,
                density = geom.density,
                currentlyPreviewing = host.dragPeekPreviewSide(),
                leftInsetPx = geom.leftPx,
                rightInsetPx = geom.rightPx,
            )
            host.updateDragPeekPreview(nextPreview)
        }
        recordSample(event)
    }

    private fun onUp(event: MotionEvent, params: WindowManager.LayoutParams) {
        cancelLongPress()
        val geom = gestureGeometry ?: host.geometry()
        val previewSide = host.dragPeekPreviewSide()
        host.clearDragPeekPreviewVisual()
        recordSample(event)

        if (stateMachine.state != OverlayState.DRAG) {
            if (!longPressFired) {
                if (OverlayPeekPolicy.handlesTapByRestoringOnly(host.isTucked())) {
                    host.clearTemporarilyUntucked()
                    host.exitTuckedMode(persist = true)
                } else {
                    host.clearTemporarilyUntucked()
                    val curDock = host.loadDock()
                    if (curDock.tucked) {
                        host.saveDock(curDock.copy(tucked = false))
                    }
                    host.onTap()
                }
            }
            return
        }

        if (!exceededSlop) {
            val handledRestoreOnly = OverlayPeekPolicy.handlesTapByRestoringOnly(host.isTucked())
            if (!longPressFired) {
                if (handledRestoreOnly) {
                    host.clearTemporarilyUntucked()
                    host.exitTuckedMode(persist = true)
                } else {
                    host.clearTemporarilyUntucked()
                    host.onTap()
                }
            }
            stateMachine.handle(OverlayEvent.UP(0f), geom.vDeadDp)
            beginSnap(geom, tucked = false)
            return
        }

        val usableW = geom.widthDp
        val usableH = geom.heightDp
        val nowMs = SystemClock.uptimeMillis()
        val releaseVxDp = recentHorizontalVelocityDp(trail, nowMs)
        val predictedDock = OverlayDock.dockFor(
            x = params.x.toFloat(),
            y = params.y.toFloat(),
            vx = releaseVxDp * geom.density,
            W = geom.widthPx,
            H = geom.heightPx,
            h = geom.petHeightPx,
            w = geom.petWidthPx,
            top = geom.topPx,
            bottom = geom.bottomPx,
            left = geom.leftPx,
            right = geom.rightPx,
            flingThreshold = geom.flingThresholdDp * geom.density,
        )
        val decision = OverlayPeekPolicy.resolveRelease(
            trail = trail,
            nowMs = nowMs,
            usableWidth = usableW,
            usableHeight = usableH,
            motionAllowed = host.playMotion(),
            previewSide = previewSide,
            finalSide = predictedDock.side,
        )
        val vector = decision.throwVector
        if (vector == null || !decision.playThrow) {
            stateMachine.handle(OverlayEvent.UP(0f), geom.vDeadDp)
            beginSnap(geom, vxPx = releaseVxDp * geom.density, tucked = decision.tucked)
            return
        }

        stateMachine.handle(OverlayEvent.UP(vector.speed), geom.vDeadDp)
        if (stateMachine.state == OverlayState.THROW) {
            beginThrow(vector, params, geom)
        } else {
            beginSnap(geom, vxPx = releaseVxDp * geom.density, tucked = decision.tucked)
        }
    }

    /** 轨迹最近一段横向速度（dp/s，右为正）；停手超阈返回 0。 */
    private fun recentHorizontalVelocityDp(trail: List<OverlayMotion.Sample>, nowMs: Long): Float {
        if (trail.size < 2) return 0f
        val last = trail.last()
        if (nowMs - last.tMs > OverlayMotion.REST_PAUSE_MS) return 0f
        val windowStart = nowMs - OverlayMotion.SAMPLE_WINDOW_MS
        val window = trail.filter { it.tMs in windowStart..nowMs }
        if (window.size < 2) return 0f
        val first = window.first()
        val spanMs = last.tMs - first.tMs
        if (spanMs < OverlayMotion.MIN_SPAN_MS) return 0f
        val dxDp = last.x - first.x
        return dxDp / (spanMs / 1000f)
    }

    private fun onCancel() {
        cancelLongPress()
        host.clearDragPeekPreviewVisual()
        val geom = gestureGeometry ?: host.geometry()
        if (stateMachine.state == OverlayState.DRAG) {
            stateMachine.handle(OverlayEvent.CANCEL, geom.vDeadDp)
            beginSnap(geom)
        }
        exceededSlop = false
    }

    private fun recordSample(event: MotionEvent) {
        val density = context.resources.displayMetrics.density.takeIf { it > 0f } ?: 1f
        val now = SystemClock.uptimeMillis()
        trail.add(
            OverlayMotion.Sample(
                tMs = now,
                x = event.rawX / density,
                y = event.rawY / density,
            ),
        )
        val cutoff = now - OverlayMotion.SAMPLE_KEEP_MS
        while (trail.size > 2 && trail.first().tMs < cutoff) trail.removeAt(0)
    }

    private fun beginSnap(geom: OverlayGeometry, vxPx: Float = 0f, tucked: Boolean = false) {
        val params = host.layoutParams() ?: return
        val dock = OverlayDock.dockFor(
            x = params.x.toFloat(),
            y = params.y.toFloat(),
            vx = vxPx,
            W = geom.widthPx,
            H = geom.heightPx,
            h = geom.petHeightPx,
            w = geom.petWidthPx,
            top = geom.topPx,
            bottom = geom.bottomPx,
            left = geom.leftPx,
            right = geom.rightPx,
            flingThreshold = geom.flingThresholdDp * geom.density,
        ).copy(tucked = tucked).normalized()
        val target = OverlayDock.position(
            dock = dock,
            W = geom.widthPx,
            H = geom.heightPx,
            h = geom.petHeightPx,
            w = geom.petWidthPx,
            top = geom.topPx,
            bottom = geom.bottomPx,
            left = geom.leftPx,
            right = geom.rightPx,
        )
        val fromX = params.x.toFloat()
        val fromY = params.y.toFloat()

        cancelSnap()
        if (!host.playMotion()) {
            host.applyPosition(target.x, target.y)
            finishSnap(dock)
            return
        }
        val animator = ValueAnimator.ofFloat(0f, 1f).apply {
            duration = OverlayMotion.snapDurationMs()
            interpolator = newSnapInterpolator()
            addUpdateListener { anim ->
                val t = anim.animatedValue as Float
                host.applyPosition(
                    fromX + (target.x - fromX) * t,
                    fromY + (target.y - fromY) * t,
                )
            }
        }
        var cancelled = false
        animator.addListener(object : AnimatorListenerAdapter() {
            override fun onAnimationCancel(animation: Animator) {
                cancelled = true
            }

            override fun onAnimationEnd(animation: Animator) {
                if (snapAnimator === animation) snapAnimator = null
                if (!cancelled) finishSnap(dock)
            }
        })
        snapAnimator = animator
        animator.start()
    }

    private fun finishSnap(dock: Dock) {
        host.stopDragAnimation()
        val geom = host.geometry()
        val t = stateMachine.handle(OverlayEvent.SNAP_FINISHED, geom.vDeadDp)
        val params = host.layoutParams()
        val tucked = dock.tucked && host.enterTuckedMode(dock, geom)
        if (!tucked && params != null) {
            val target = OverlayDock.position(
                dock = dock,
                W = geom.widthPx,
                H = geom.heightPx,
                h = geom.petHeightPx,
                w = geom.petWidthPx,
                top = geom.topPx,
                bottom = geom.bottomPx,
                left = geom.leftPx,
                right = geom.rightPx,
            )
            host.applyPosition(target.x, target.y)
            host.onMoved(params.x, params.y)
        }
        val actual = dock.copy(tucked = tucked)
        if (t.writesPersistence) host.saveDock(actual)
        host.onDockSettled(actual)
    }

    private fun cancelSnap() {
        val animator = snapAnimator ?: return
        snapAnimator = null
        animator.cancel()
    }

    private fun newSnapInterpolator(): PathInterpolator {
        val c = OverlayMotion.snapCurveControlPoints()
        return PathInterpolator(c[0], c[1], c[2], c[3])
    }

    private fun beginThrow(
        vector: OverlayMotion.ThrowVector,
        params: WindowManager.LayoutParams,
        geom: OverlayGeometry,
    ) {
        throwVx = vector.vx
        throwVy = vector.vy
        throwStartMs = SystemClock.uptimeMillis()
        lastFrameMs = 0L
        lastGeometry = geom
        lastParamsX = params.x
        lastParamsY = params.y
        postFrame()
    }

    private fun postFrame() {
        if (framePosted) return
        framePosted = true
        Choreographer.getInstance().postFrameCallback(frameCallback)
    }

    private val frameCallback = object : Choreographer.FrameCallback {
        override fun doFrame(frameTimeNanos: Long) {
            framePosted = false
            onThrowFrame(frameTimeNanos / 1_000_000L)
        }
    }

    private fun onThrowFrame(frameMs: Long) {
        if (stateMachine.state != OverlayState.THROW) return
        val geom = lastGeometry ?: host.geometry().also { lastGeometry = it }

        val now = if (frameMs > 0L) frameMs else SystemClock.uptimeMillis()
        if (lastFrameMs == 0L) lastFrameMs = now
        val dt = ((now - lastFrameMs).coerceAtLeast(0L)) / 1000f
        lastFrameMs = now

        val density = geom.density
        val step = OverlayMotion.integrate(
            pos = PixelPosition((lastParamsX - geom.leftPx) / density, lastParamsY / density),
            vel = OverlayMotion.ThrowVector(throwVx, throwVy),
            dtRaw = dt,
            W = geom.widthDp,
            H = geom.heightDp,
            w = geom.petWidthPx / density,
            h = geom.petHeightPx / density,
            top = geom.topPx / density,
            bottom = geom.bottomPx / density,
        )
        val absoluteX = geom.leftPx + step.x * density
        host.applyPosition(absoluteX, step.y * density)
        lastParamsX = absoluteX.roundToInt()
        lastParamsY = (step.y * density).roundToInt()
        throwVx = step.vx
        throwVy = step.vy

        val timedOut = now - throwStartMs >= OverlayMotion.FLIGHT_DEADLINE_MS
        if (step.contacts || timedOut) {
            throwVx = 0f
            throwVy = 0f
            stateMachine.handle(OverlayEvent.THROW_ENDED, geom.vDeadDp)
            beginSnap(geom)
            return
        }

        stateMachine.handle(OverlayEvent.THROW_FRAME, geom.vDeadDp)
        postFrame()
    }

    /** 中断吸附动画与抛掷帧回调，不落位。 */
    fun cancelMotion() {
        cancelSnap()
        if (framePosted) {
            Choreographer.getInstance().removeFrameCallback(frameCallback)
            framePosted = false
        }
        throwVx = 0f
        throwVy = 0f
        lastGeometry = null
    }

    fun clickFromAccessibility() {
        if (host.isTouchSuppressed() || stateMachine.state != OverlayState.REST) return
        host.clearTemporarilyUntucked()
        if (host.isTucked()) host.exitTuckedMode(persist = true) else host.onTap()
    }

    fun menuFromAccessibility(): Boolean {
        if (host.isTouchSuppressed() || stateMachine.state != OverlayState.REST) return false
        val params = host.layoutParams() ?: return false
        host.openActionMenu(host.geometry(), params)
        return true
    }

    private fun scheduleLongPress() {
        val runnable = Runnable {
            longPressFired = true
            val geom = gestureGeometry ?: host.geometry()
            val params = host.layoutParams()
            if (params != null) host.openActionMenu(geom, params)
            host.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
            stateMachine.handle(OverlayEvent.LONG_PRESS, geom.vDeadDp)
            host.onLongPress()
        }
        longPressRunnable = runnable
        mainHandler.postDelayed(runnable, longPressTimeoutMs)
    }

    fun cancelLongPress() {
        longPressRunnable?.let { mainHandler.removeCallbacks(it) }
        longPressRunnable = null
    }

    fun destroy() {
        cancelLongPress()
        cancelMotion()
    }
}
