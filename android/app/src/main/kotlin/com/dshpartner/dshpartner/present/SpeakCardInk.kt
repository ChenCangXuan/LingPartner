package com.dshpartner.dshpartner.present

import kotlin.math.max
import kotlin.math.min

/**
 * 立绘墨迹识别（契约 `08` §8.9.6「立绘几何」）。
 *
 * **纯 Kotlin、零 Android 依赖**：输入是一个按行优先打包的 alpha 通道
 * （`IntArray`，长度 `width * height`，取值 0..255），输出四个输入量：
 * 墨迹左缘、墨迹右缘、墨迹上缘、基线行。
 *
 * ## 为什么必须纯 Kotlin
 *
 * 这四个量决定立绘落位、破框区高度、命中区与名牌可用宽。它们是**几何契约**，
 * 一旦只能在设备上验证，换包、换帧、换密度都会静默漂移。把它抽成纯函数之后，
 * JVM 单测可以直接锁定 `dafeiyu-core` 的并集数值。
 *
 * ## 基线怎么识别
 *
 * 立绘与桌面 / 地面相接的那一行，在 alpha 通道上的特征是**整行不透明**（桌沿横贯整帧）。
 * 所以基线 = 自上而下第一条覆盖率 >= [FULL_ROW_RATIO] 的行；这一行必须落在墨迹顶**之下**，
 * 否则它就不是桌沿（顶行整行不透明是另一种画布排布）。没有这样的行时（全身立绘没有桌沿）
 * 基线退化为墨迹底（脚）。
 *
 * ## 识别不出「基线以上的墨迹」时
 *
 * 退回**整帧的真墨迹外接框**，绝不退化成「整帧当墨迹」。整帧当墨迹会把立绘缩成小不点
 * （真机实测：立绘只占画布六成宽，按帧宽定缩放后全身只有半张卡宽）。
 *
 * 资源包可以在清单里声明 `speakFigure.baselineY`（归一化 0..1）绕过识别；
 * 声明值优先，未声明时才走这里。
 */
internal object SpeakCardInk {

    /** 判「这一行是结构行（桌沿）」的覆盖率阈值。 */
    const val FULL_ROW_RATIO: Float = 0.98f

    /** alpha 超过此值才算墨迹；低于它的都是抗锯齿边缘。 */
    const val ALPHA_THRESHOLD: Int = 32

    /** 单帧四个输入量。 */
    data class FrameInk(
        val inkLeft: Int,
        val inkRight: Int,
        val inkTop: Int,
        val baseline: Int,
    )

    /** 一段行区间里的墨迹外接框；`bottom` 是最后一个有墨迹的行 + 1。 */
    data class RowBounds(
        val left: Int,
        val right: Int,
        val top: Int,
        val bottom: Int,
    )

    /**
     * 扫一帧。
     *
     * @param alpha 行优先 alpha 通道，长度必须是 `width * height`。
     * @param width 帧宽（像素）。
     * @param height 帧高（像素）。
     * @param declaredBaselineY 资源包声明的基线（归一化 0..1）；`null` 表示未声明、走识别。
     * @return 四个输入量；整帧全透明时返回 `null`（该帧不可播放）。
     */
    fun scanFrame(
        alpha: IntArray,
        width: Int,
        height: Int,
        declaredBaselineY: Float? = null,
        alphaThreshold: Int = ALPHA_THRESHOLD,
    ): FrameInk? {
        if (width <= 0 || height <= 0 || alpha.size < width * height) return null

        val whole = boundsInRows(alpha, width, height, 0, height, alphaThreshold) ?: return null

        val declared = declaredBaselineY
            ?.takeIf { it.isFinite() && it > 0f }
            ?.let { (it.coerceIn(0f, 1f) * height).toInt().coerceIn(1, height) }

        // 基线三级兜底：声明值 > 识别到的桌沿 > 墨迹底。
        // **不能退化成帧高**：全身立绘没有桌沿，帧底往往留一大片透明边，
        // 用帧底当基线会让脚悬在卡片上沿之上，立绘整幅上浮。
        val deskRow = detectBaseline(alpha, width, height, alphaThreshold)
        val baseline = (declared
            ?: deskRow?.takeIf { it > whole.top }
            ?: whole.bottom)
            .coerceIn(1, height)

        // 左右缘与上缘只统计基线以上：基线以下是桌沿 / 地面，横贯整帧，
        // 把它们算进来会让墨迹宽恒等于帧宽，S 直接算废。
        val above = boundsInRows(alpha, width, height, 0, baseline, alphaThreshold)
            ?: return FrameInk(whole.left, whole.right, whole.top, whole.bottom)
        return FrameInk(
            inkLeft = above.left,
            inkRight = above.right,
            inkTop = above.top,
            baseline = baseline,
        )
    }

    /**
     * 行区间 `[fromRow, toRow)` 里的墨迹外接框；整段没有墨迹时返回 `null`。
     */
    fun boundsInRows(
        alpha: IntArray,
        width: Int,
        height: Int,
        fromRow: Int,
        toRow: Int,
        alphaThreshold: Int = ALPHA_THRESHOLD,
    ): RowBounds? {
        if (width <= 0 || height <= 0 || alpha.size < width * height) return null
        val start = fromRow.coerceIn(0, height)
        val end = toRow.coerceIn(start, height)
        var left = width
        var right = -1
        var top = -1
        var bottom = -1
        for (y in start until end) {
            val rowStart = y * width
            var rowLeft = -1
            var rowRight = -1
            for (x in 0 until width) {
                if (alpha[rowStart + x] > alphaThreshold) {
                    if (rowLeft < 0) rowLeft = x
                    rowRight = x
                }
            }
            if (rowLeft < 0) continue
            if (top < 0) top = y
            bottom = y + 1
            if (rowLeft < left) left = rowLeft
            if (rowRight > right) right = rowRight
        }
        if (top < 0 || right < 0) return null
        return RowBounds(left = left, right = right, top = top, bottom = bottom)
    }

    /**
     * 墨迹底行 + 1（基线兜底用的「脚」）。
     *
     * 全身立绘没有桌沿，基线只能取脚；取帧高会让脚悬空。
     */
    fun inkBottom(
        alpha: IntArray,
        width: Int,
        height: Int,
        alphaThreshold: Int = ALPHA_THRESHOLD,
    ): Int {
        if (width <= 0 || height <= 0 || alpha.size < width * height) return height
        for (y in height - 1 downTo 0) {
            val rowStart = y * width
            for (x in 0 until width) {
                if (alpha[rowStart + x] > alphaThreshold) return y + 1
            }
        }
        return height
    }

    /**
     * 识别基线：自上而下第一条覆盖率 >= [FULL_ROW_RATIO] 的行。
     *
     * 找不到（全身立绘、无桌沿）返回 `null`，调用方退化为墨迹底。
     */
    fun detectBaseline(
        alpha: IntArray,
        width: Int,
        height: Int,
        alphaThreshold: Int = ALPHA_THRESHOLD,
    ): Int? {
        if (width <= 0 || height <= 0 || alpha.size < width * height) return null
        val required = max(1, (width * FULL_ROW_RATIO).toInt())
        for (y in 0 until height) {
            val rowStart = y * width
            var count = 0
            for (x in 0 until width) {
                if (alpha[rowStart + x] > alphaThreshold) count++
            }
            if (count >= required) return y
        }
        return null
    }

    /**
     * 把多帧的四个输入量并成一份。
     *
     * 取**并集**：墨迹左缘取最小、墨迹右缘取最大、墨迹上缘取最小、**基线行取最小**
     * （基线行越小墨迹底越高，卡片上沿压在最高那条基线之上，每一帧的桌沿都被纸遮住）。
     *
     * @return 并集；空输入返回 `null`。
     */
    fun union(frames: List<FrameInk>): FrameInk? {
        if (frames.isEmpty()) return null
        var left = Int.MAX_VALUE
        var right = Int.MIN_VALUE
        var top = Int.MAX_VALUE
        var baseline = Int.MAX_VALUE
        for (frame in frames) {
            if (frame.inkLeft < left) left = frame.inkLeft
            if (frame.inkRight > right) right = frame.inkRight
            if (frame.inkTop < top) top = frame.inkTop
            if (frame.baseline < baseline) baseline = frame.baseline
        }
        return FrameInk(inkLeft = left, inkRight = right, inkTop = top, baseline = baseline)
    }

    /**
     * 把并集包装成几何层的输入量。
     *
     * @param sourceWidth / sourceHeight 帧的原始宽高（用于解码目标边长）。
     */
    fun toFigureInk(
        union: FrameInk,
        sourceWidth: Int,
        sourceHeight: Int,
    ): SpeakCardFigureInk = SpeakCardFigureInk(
        inkLeft = union.inkLeft,
        inkRight = min(union.inkRight, max(0, sourceWidth - 1)),
        inkTop = union.inkTop,
        baseline = union.baseline.coerceIn(1, max(1, sourceHeight)),
        sourceWidth = max(1, sourceWidth),
        sourceHeight = max(1, sourceHeight),
    )
}
