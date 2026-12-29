package com.dshpartner.dshpartner.present

import kotlin.math.abs
import kotlin.math.max

internal enum class SpeakCardGesture { UNDECIDED, VERTICAL, HORIZONTAL }

/**
 * 滚动状态（行网格模型）。
 *
 * 正文里有段落间距与引用块内距，行高并不均匀，所以不能用「行高 x 行数」当停靠网格。
 * 这里拿实际排版的每一行上下沿：停靠位只落在「某一行的行顶」或「末尾」上，
 * 静止时视口上沿永远在行间空白里；视口下沿如果切到某一行，那一行露出来的一截
 * 由 [bottomCutPx] 交给底部渐隐盖掉——所以静止时看不到半截字。
 */
internal class SpeakCardScrollState(
    private val lineTops: IntArray,
    private val lineBottoms: IntArray,
    private val viewportHeightPx: Int,
    private val contentHeightPx: Int,
    private val endPadPx: Int,
    private val minThumbPx: Int = 1,
    private val scrollbarVerticalInsetPx: Int = 0,
) {

    var offset: Int = 0
        private set

    val contentFits: Boolean = contentHeightPx <= viewportHeightPx
    val maxScroll: Int =
        if (contentFits) 0 else max(0, contentHeightPx + endPadPx - viewportHeightPx)
    val showsScrollbar: Boolean get() = !contentFits

    /** Laid-out rows limited by the host's row cap; independent of scroll position. */
    fun visibleRowCount(maxRows: Int): Int = minOf(lineTops.size, maxRows.coerceAtLeast(0))
    val isAtStart: Boolean get() = offset <= 0
    val isAtEnd: Boolean get() = offset >= maxScroll

    fun dragBy(deltaPx: Int): Int {
        offset = (offset + deltaPx).coerceIn(0, maxScroll)
        return offset
    }

    fun scrollTo(value: Int): Int {
        offset = value.coerceIn(0, maxScroll)
        return offset
    }

    /** 松手后吸附到最近的行顶（末尾位也在候选里）。 */
    fun snap(): Int {
        offset = snapTarget(offset)
        return offset
    }

    fun snapTarget(raw: Int): Int {
        if (contentFits) return 0
        val clamped = raw.coerceIn(0, maxScroll)
        var best = 0
        var bestDistance = Int.MAX_VALUE
        for (top in lineTops) {
            val distance = abs(top - clamped)
            if (distance < bestDistance) {
                bestDistance = distance
                best = top
            }
        }
        val endDistance = abs(maxScroll - clamped)
        if (endDistance < bestDistance) best = maxScroll
        return best.coerceIn(0, maxScroll)
    }

    /** 视口下沿切到的那一行露出来的高度（像素）；没切到任何行时为 0。 */
    fun bottomCutPx(): Int {
        val edge = offset + viewportHeightPx
        for (i in lineTops.indices) {
            val top = lineTops[i]
            if (top < edge && lineBottoms[i] > edge) return edge - top
        }
        return 0
    }

    /** 视口上沿切到的那一行露出来的高度（像素）；吸附后恒为 0。 */
    fun topCutPx(): Int {
        val edge = offset
        for (i in lineTops.indices) {
            if (lineTops[i] < edge && lineBottoms[i] > edge) return lineBottoms[i] - edge
        }
        return 0
    }

    fun showsTopFade(): Boolean = offset > 0

    fun showsBottomFade(): Boolean = !contentFits && (bottomCutPx() > 0 || offset < maxScroll)

    fun thumbHeightPx(): Int {
        val total = contentHeightPx + endPadPx
        val track = max(1, viewportHeightPx - scrollbarVerticalInsetPx * 2)
        if (total <= 0) return track
        val natural = (track.toLong() * viewportHeightPx / total).toInt()
        return max(minThumbPx, natural).coerceAtMost(track)
    }

    fun thumbTopPx(): Int {
        val track = max(1, viewportHeightPx - scrollbarVerticalInsetPx * 2)
        val travel = max(1, track - thumbHeightPx())
        return scrollbarVerticalInsetPx + (travel.toLong() * offset / max(1, maxScroll)).toInt()
    }

    companion object {

        fun lockDirection(dx: Float, dy: Float, slopPx: Float): SpeakCardGesture {
            if (abs(dx) <= slopPx && abs(dy) <= slopPx) return SpeakCardGesture.UNDECIDED
            return if (abs(dx) > abs(dy)) SpeakCardGesture.HORIZONTAL else SpeakCardGesture.VERTICAL
        }

        fun shouldDismissHorizontally(
            dx: Float,
            velocityX: Float,
            cardWidthPx: Int,
            flingVelocityPxPerSec: Float,
        ): Boolean {
            val width = max(1, cardWidthPx).toFloat()
            if (abs(dx) / width >= SpeakCardTokens.SWIPE_DISMISS_RATIO) return true
            val flung = abs(velocityX) >= flingVelocityPxPerSec &&
                velocityX * dx > 0f &&
                abs(dx) / width >= SpeakCardTokens.SWIPE_FLING_MIN_RATIO
            return flung
        }

        fun isBodyTap(holdMs: Long, moved: Boolean): Boolean =
            !moved && holdMs <= SpeakCardTokens.BODY_TAP_MAX_MS
    }
}
