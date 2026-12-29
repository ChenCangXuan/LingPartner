package com.dshpartner.dshpartner.present

import kotlin.math.abs
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * 跨应用持久边缘静态探头（tucked peek）的纯计算策略（V1.6-W2；纯 JVM 可测）。
 *
 * 与旧的「应用内 3 秒静置半贴边」不同：
 * - 只有用户主动拖入左右屏边并轻放时才进入 `tucked = true`；
 * - 抛掷甩边（THROW）或安全区纵向调整位置时保持完整动态形象（`tucked = false`）；
 * - 仅裁露经核准的实体边界，左右独立构图；非专用素材保留整张脸；
 * - 首次轻点恢复全态，不直接进快聊。拖离则交给原手势状态机。
 */
internal data class TuckedPeekPlacement(
    val side: Dock.Side,
    val mirrorHorizontal: Boolean,
    val scaledWidthPx: Int,
    val scaledHeightPx: Int,
    val visibleWidthPx: Int,
    val windowXPx: Int,
    val windowYPx: Int,
    val bitmapOffsetXPx: Int,
    val alpha: Float,
    val visibleArtWidthPx: Int = visibleWidthPx,
    val windowHeightPx: Int = scaledHeightPx,
    val bitmapOffsetYPx: Int = 0,
)

internal enum class PeekFraming(val exposed: Float) {
    FULL(1f), FISH_DESK(.68f), CAT_PROFILE(.68f),
}

internal object OverlayPeekPolicy {

    const val PEEK_SCALE = 0.65f
    const val PEEK_ALPHA = 0.80f
    const val EDGE_OVERPULL_DP = 14f
    const val EDGE_PULL_CANCEL_DP = 16f
    const val HORIZONTAL_ENTRY_DP = 24f

    /**
     * 拖拽过程中判断是否应进入边缘探头预览。
     *
     * 为避免用户在边缘上下拖动调整高度时误触发藏边：
     * - 向屏外拉超过 [EDGE_OVERPULL_DP]（14dp），或
     * - 从屏幕内侧明显横向拖向屏边（水平位移 > 24dp 且大于垂直位移）并贴到边缘，
     * 才会判定为“打算塞进边缘躲起来”。
     */
    fun previewSideDuringDrag(
        unclampedX: Float,
        clampedX: Float,
        dx: Float,
        dy: Float,
        screenWidthPx: Float,
        petWidthPx: Float,
        density: Float,
        currentlyPreviewing: Dock.Side?,
        leftInsetPx: Float = 0f,
        rightInsetPx: Float = 0f,
    ): Dock.Side? {
        val safeDensity = if (density > 0f) density else 1f
        val minX = leftInsetPx.coerceAtLeast(0f)
        val maxX = max(minX, screenWidthPx - rightInsetPx - petWidthPx)
        val overpullPx = EDGE_OVERPULL_DP * safeDensity
        val cancelPx = EDGE_PULL_CANCEL_DP * safeDensity
        val entryDxPx = HORIZONTAL_ENTRY_DP * safeDensity

        if (currentlyPreviewing == Dock.Side.LEFT) {
            return if (clampedX <= minX + cancelPx) Dock.Side.LEFT else null
        }
        if (currentlyPreviewing == Dock.Side.RIGHT) {
            return if (clampedX >= maxX - cancelPx) Dock.Side.RIGHT else null
        }

        val leftOverpulled = unclampedX <= minX - overpullPx
        val leftHorizontalEntry =
            clampedX <= minX + 2f * safeDensity &&
                dx <= -entryDxPx &&
                abs(dx) > abs(dy)
        if (leftOverpulled || leftHorizontalEntry) {
            return Dock.Side.LEFT
        }

        val rightOverpulled = unclampedX >= maxX + overpullPx
        val rightHorizontalEntry =
            clampedX >= maxX - 2f * safeDensity &&
                dx >= entryDxPx &&
                abs(dx) > abs(dy)
        if (rightOverpulled || rightHorizontalEntry) {
            return Dock.Side.RIGHT
        }

        return null
    }

    /** 决定本次手势结束后应持久化的 tucked 状态：抛掷永远不 tucked。 */
    fun resolveTuckedOnRelease(
        wasThrow: Boolean,
        previewSide: Dock.Side?,
        finalSide: Dock.Side,
    ): Boolean = !wasThrow && previewSide == finalSide

    /** 松手判定的纯结果：真实甩动由轨迹判出，动效开关只决定是否播放飞行。 */
    data class ReleaseDecision(
        val throwVector: OverlayMotion.ThrowVector?,
        val playThrow: Boolean,
        val tucked: Boolean,
    )

    /** 真实甩动优先于收边判定；关闭动效时仍识别甩动，但不播放抛掷、不收边。 */
    fun resolveRelease(
        trail: List<OverlayMotion.Sample>,
        nowMs: Long,
        usableWidth: Float,
        usableHeight: Float,
        motionAllowed: Boolean,
        previewSide: Dock.Side?,
        finalSide: Dock.Side,
    ): ReleaseDecision {
        val vector = OverlayMotion.throwVelocity(trail, nowMs, usableWidth, usableHeight)
        return ReleaseDecision(
            throwVector = vector,
            playThrow = motionAllowed && vector != null,
            tucked = resolveTuckedOnRelease(vector != null, previewSide, finalSide),
        )
    }

    /**
     * 从透明裁切实体边界框（[bboxWidth] x [bboxHeight]）反解 tucked 窗口与位图位置。
     *
     * 露出比例只按实体算。窗口独立保留系统返回手势之外的最小 48dp 点击区。
     */
    fun computePlacement(
        side: Dock.Side,
        yFraction: Float,
        screenWidthPx: Float,
        screenHeightPx: Float,
        topInsetPx: Float,
        bottomInsetPx: Float,
        fullPetHeightPx: Float,
        bboxWidth: Int,
        bboxHeight: Int,
        leftInsetPx: Int = 0,
        rightInsetPx: Int = 0,
        touchLeftInsetPx: Int = leftInsetPx,
        touchRightInsetPx: Int = rightInsetPx,
        density: Float = 1f,
        framing: PeekFraming,
    ): TuckedPeekPlacement {
        val safeBboxW = max(1, bboxWidth)
        val safeBboxH = max(1, bboxHeight)
        val minTouchPx = (48 * density.coerceAtLeast(0.1f)).roundToInt().coerceAtLeast(1)
        val availableW = (screenWidthPx.roundToInt() - leftInsetPx - rightInsetPx).coerceAtLeast(1)
        val availableH = (screenHeightPx - topInsetPx - bottomInsetPx).roundToInt().coerceAtLeast(1)
        // The figure itself stays at 65%; the 48dp touch floor only grows the window.
        val targetH = (fullPetHeightPx * PEEK_SCALE).roundToInt().coerceAtLeast(1).coerceAtMost(availableH)
        val artWidthLimit = fullPetHeightPx.roundToInt().coerceIn(1, availableW)
        val scale = minOf(targetH.toFloat() / safeBboxH, artWidthLimit.toFloat() / safeBboxW)
        val scaledW = (safeBboxW * scale).roundToInt().coerceAtLeast(1)
        val artHeight = (safeBboxH * scale).roundToInt().coerceAtLeast(1)
        val windowHeight = max(minTouchPx, artHeight).coerceAtMost(availableH)
        val visibleArtW = (scaledW * framing.exposed).roundToInt().coerceAtLeast(1)
        val gestureSpace = if (side == Dock.Side.LEFT) touchLeftInsetPx - leftInsetPx else touchRightInsetPx - rightInsetPx
        val visibleW = max(visibleArtW, minTouchPx + gestureSpace.coerceAtLeast(0)).coerceAtMost(availableW)
        val minY = topInsetPx
        val maxY = max(minY, screenHeightPx - bottomInsetPx - windowHeight.toFloat())
        val y = (minY + yFraction.coerceIn(0f, 1f) * (maxY - minY)).coerceIn(minY, maxY).roundToInt()

        val mirror = framing == PeekFraming.FISH_DESK && side == Dock.Side.RIGHT
        // 收起态右侧贴边与正常态、气泡卡、菜单共用同一口径（横屏不出屏）。
        val windowX = OverlayDock.horizontalPosition(side, screenWidthPx.roundToInt(), visibleW, leftInsetPx, rightInsetPx)
        val bitmapOffsetX = if (side == Dock.Side.LEFT) visibleArtW - scaledW else visibleW - visibleArtW
        return TuckedPeekPlacement(
            side = side,
            mirrorHorizontal = mirror,
            scaledWidthPx = scaledW,
            scaledHeightPx = artHeight,
            visibleWidthPx = visibleW,
            windowXPx = windowX,
            windowYPx = y,
            bitmapOffsetXPx = bitmapOffsetX,
            alpha = PEEK_ALPHA,
            visibleArtWidthPx = visibleArtW,
            windowHeightPx = windowHeight,
            bitmapOffsetYPx = (windowHeight - artHeight) / 2,
        )
    }

    /** Tucked 态点击策略：首次轻点恢复动态全态（不直接打开快聊）。 */
    fun handlesTapByRestoringOnly(tucked: Boolean): Boolean = tucked
}
