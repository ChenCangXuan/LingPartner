package com.dshpartner.dshpartner.present

import kotlin.math.ceil
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * 伙伴说话卡三宿主（契约 `08` §8.9.6）的纯几何：尺寸档位、立绘落位、命中区与消失时长。
 * 不依赖 `android.graphics`，可在 JVM 单测里直接跑。
 *
 * 构图口径来自用户定稿图：立绘半身在卡片左上角入卡、头部破出卡片上沿；卡片左上因此让出
 * 一个「台阶」——低边托住立绘下沿，S 形曲线升到主上沿；名字与眉题排在主上沿那一行；
 * 正文、引用块、分隔线、日程胶囊、胶囊按钮自上而下。
 */
internal enum class SpeakCardHost { IN_APP, OVERLAY, WAKE }

/** 立绘可见盒（dp）：宽决定缩放，高决定最多露出多少。 */
internal data class SpeakCardFigureBox(val widthDp: Float, val heightDp: Float)

/** 立绘墨迹的四个输入量（源图像素）。 */
internal data class SpeakCardFigureInk(
    val sourceWidth: Int,
    val sourceHeight: Int,
    val inkLeft: Int,
    val inkRight: Int,
    val inkTop: Int,
    val baseline: Int,
) {
    val inkWidth: Int get() = (inkRight - inkLeft + 1).coerceAtLeast(1)
    val inkHeight: Int get() = (baseline - inkTop).coerceAtLeast(1)

    companion object {
        /** 识别不出墨迹时的兜底：整帧当墨迹。 */
        fun fullFrame(width: Int, height: Int): SpeakCardFigureInk = SpeakCardFigureInk(
            sourceWidth = max(1, width),
            sourceHeight = max(1, height),
            inkLeft = 0,
            inkRight = max(0, width - 1),
            inkTop = 0,
            baseline = max(1, height),
        )
    }
}

/**
 * 立绘落位。坐标系：卡片左上角为原点，y 向下；窗口顶在 y = -zoneDp。
 *
 * 立绘画在卡片之前，下沿被台阶低边齐平裁掉，所以 `inkBottomDp` 恒等于台阶深度。
 */
internal data class SpeakCardFigurePlacement(
    val scale: Float,
    val visibleWidthDp: Float,
    val visibleHeightDp: Float,
    val zoneDp: Int,
    val decodeTargetPx: Int,
    val frameWidthDp: Float,
    val frameHeightDp: Float,
    val frameLeftDp: Float,
    val frameTopDp: Float,
    val inkLeftDp: Float,
    val inkTopDp: Float,
    val inkRightDp: Float,
    val inkBottomDp: Float,
)

/** 命中区矩形（dp，卡片坐标系）。纯数据，避免几何层依赖 `android.graphics.Rect`。 */
internal data class SpeakCardRect(
    val left: Float,
    val top: Float,
    val right: Float,
    val bottom: Float,
) {
    val width: Float get() = right - left
    val height: Float get() = bottom - top

    fun contains(x: Float, y: Float): Boolean = x >= left && x <= right && y >= top && y <= bottom

    companion object {
        fun ofSize(width: Float, height: Float): SpeakCardRect =
            SpeakCardRect(0f, 0f, width, height)
    }
}

/**
 * 一张卡片的全部静态尺寸。正文视口高不在这里——它由实际排版决定（见 [SpeakCardGeometry.cardHeightDp]）。
 * 三宿主的差异只体现在这张表里，绘制代码不分叉。
 */
internal data class SpeakCardMetrics(
    val host: SpeakCardHost,
    val cardWidthDp: Float,
    val cardRadiusDp: Float,
    val padXDp: Float,
    val notchDepthDp: Float,
    val notchFloorDp: Float,
    val notchRiseDp: Float,
    val headerLeftDp: Float,
    val bodyWidthDp: Float,
    val bodyTextSizeSp: Float,
    val bodyLineHeightDp: Float,
    val maxRows: Int,
    val showsScrollbar: Boolean,
    val figureBox: SpeakCardFigureBox,
    val figureLeftDp: Float,
    val hasChip: Boolean,
    val hasHintRow: Boolean,
    val actionCount: Int,
    val isLandscape: Boolean,
    val actionHeightDp: Float = SpeakCardTokens.ACTION_TOUCH_HEIGHT_DP,
    val hintHeightDp: Float = SpeakCardTokens.HINT_ROW_DP,
    val chipHeightDp: Float = SpeakCardTokens.CHIP_HEIGHT_DP,
) {
    val hasActions: Boolean get() = actionCount > 0
}

/** SpeakCardTheme.metrics 的原生镜像（dp / sp）；跨端契约测试校验。 */
internal object SpeakCardTokens {
    const val SCREEN_MARGIN_DP = 16f
    const val CARD_MAX_WIDTH_PORTRAIT_DP = 420f
    const val CARD_MAX_WIDTH_LANDSCAPE_DP = 400f
    const val NARROW_CARD_DP = 312f
    const val CARD_RADIUS_DP = 24f
    const val CARD_STROKE_DP = 1f
    /** 窗口底部给投影留的余量；卡片本身不占这段。 */
    const val WINDOW_SHADOW_BOTTOM_DP = 12f

    const val PAD_X_DP = 18f
    const val PAD_X_NARROW_DP = 16f

    /** 台阶深度：立绘下沿（裁切线）到主上沿的距离。 */
    const val NOTCH_DEPTH_DP = 30f
    const val NOTCH_FLOOR_DP = 98f
    const val NOTCH_RISE_DP = 48f
    const val NOTCH_FLOOR_NARROW_DP = 84f
    const val NOTCH_RISE_NARROW_DP = 32f
    const val NOTCH_FLOOR_WAKE_DP = 112f
    const val NOTCH_RISE_WAKE_DP = 48f
    const val NOTCH_FLOOR_LANDSCAPE_DP = 78f
    const val NOTCH_RISE_LANDSCAPE_DP = 32f

    const val FIGURE_LEFT_DP = 14f
    const val FIGURE_LEFT_COMPACT_DP = 10f
    const val FIGURE_BOX_W_DP = 108f
    const val FIGURE_BOX_H_DP = 112f
    const val FIGURE_BOX_NARROW_W_DP = 92f
    const val FIGURE_BOX_NARROW_H_DP = 98f
    const val FIGURE_BOX_WAKE_W_DP = 124f
    const val FIGURE_BOX_WAKE_H_DP = 128f
    const val FIGURE_BOX_LANDSCAPE_W_DP = 84f
    const val FIGURE_BOX_LANDSCAPE_H_DP = 88f
    const val FIGURE_ZONE_PAD_DP = 4f

    const val LEAD_TEXT_SP = 18f
    const val WAKE_FACT_TEXT_SP = 15f
    const val QUOTE_MARK_DP = 12f
    const val ACTION_PAD_Y_DP = 6f
    const val ACTION_EDGE_DP = 4f
    const val NAME_TEXT_SP = 14f
    const val EYEBROW_TEXT_SP = 12f
    const val HEADER_NAME_MAX_RATIO = 0.5f
    const val HEADER_GAP_DP = 8f
    const val BODY_TOP_GAP_DP = 12f

    const val BODY_TEXT_SP = 16f
    const val WAKE_BODY_TEXT_SP = 18f
    /** 字体自带行距相对字号的经验比值，只用于预算行数；实际行距以排版量出的为准。 */
    const val LINE_PITCH_RATIO = 1.47f
    const val MAX_ROWS = 8
    const val WAKE_MAX_ROWS = 5
    const val LANDSCAPE_MAX_ROWS = 4
    const val PARAGRAPH_GAP_DP = 10f
    const val QUOTE_PAD_X_DP = 12f
    const val QUOTE_TEXT_SP = 14f
    const val QUOTE_TEXT_INSET_DP = 32f
    const val QUOTE_PAD_Y_DP = 10f
    const val QUOTE_RADIUS_DP = 16f
    const val QUOTE_GAP_DP = 12f
    const val SCROLL_SLOT_DP = 8.5f
    const val SCROLL_END_PAD_DP = 6f

    const val DIVIDER_TOP_DP = 14f
    const val DIVIDER_BOTTOM_DP = 5f
    const val DIVIDER_HEIGHT_DP = 1f
    const val CHIP_HEIGHT_DP = 32f
    const val CHIP_ICON_DP = 16f
    const val CHIP_ICON_GAP_DP = 6f
    const val CHIP_TEXT_SP = 14f

    const val MAX_ACTIONS = 3
    const val ACTION_VISUAL_HEIGHT_DP = 44f
    const val ACTION_TOUCH_HEIGHT_DP = 48f
    const val ACTION_RADIUS_DP = 16f
    const val ACTION_GAP_DP = 8f
    const val ACTION_TEXT_SP = 14f
    const val ACTION_PAD_X_DP = 6f
    const val ACTION_TOP_GAP_DP = 12f
    const val HINT_ROW_DP = 26f
    const val CARD_BOTTOM_DP = 12f

    const val FADE_COVER_PAD_DP = 6f
    const val SCROLLBAR_WIDTH_DP = 3f
    const val SCROLLBAR_MIN_THUMB_DP = 24f
    const val SCROLLBAR_VERTICAL_INSET_DP = 6f
    const val DIRECTION_LOCK_DP = 8f
    const val SWIPE_DISMISS_RATIO = 0.25f
    const val SWIPE_FLING_MIN_RATIO = 0.06f
    const val BODY_TAP_MAX_MS = 260L

    const val IN_APP_UNTOUCHED_MS = 8_000L
    const val OVERLAY_PLAIN_MS = 14_000L
    const val OVERLAY_ACTIONS_MS = 30_000L
    const val IDLE_AFTER_TOUCH_MS = 60_000L
    const val ENTER_FADE_MS = 200L
    const val SWIPE_OUT_MS = 175L
}

/**
 * 伙伴说话卡的纯几何推导（纯 JVM 可测，零 Android 依赖）。
 * 规格真源：契约 `08` §8.9.6 与 `docs/decisions/2026-12-12-伙伴说话卡统一组件重构裁定.md`。
 */
internal object SpeakCardGeometry {

    /** 卡宽：屏宽减两侧 16dp，竖屏上限 420dp、横屏上限 400dp。 */
    fun cardWidthDp(screenWidthDp: Float, screenHeightDp: Float): Float {
        val available = max(1f, screenWidthDp - SpeakCardTokens.SCREEN_MARGIN_DP * 2)
        val cap = if (screenWidthDp > screenHeightDp) {
            SpeakCardTokens.CARD_MAX_WIDTH_LANDSCAPE_DP
        } else {
            SpeakCardTokens.CARD_MAX_WIDTH_PORTRAIT_DP
        }
        return min(available, cap)
    }

    /**
     * 静态尺寸表。
     *
     * @param fontScale 系统字号缩放。字号用 sp 单位时已自带缩放，这里不再二次相乘；
     *   行距预算按实测的字体行距算，所以这个入参只用于记录。
     */
    fun metrics(
        host: SpeakCardHost,
        screenWidthDp: Float,
        screenHeightDp: Float,
        hasChip: Boolean,
        hasHintRow: Boolean,
        actionCount: Int,
        fontScale: Float,
    ): SpeakCardMetrics {
        val landscape = screenWidthDp > screenHeightDp
        val cardWidth = cardWidthDp(screenWidthDp, screenHeightDp)
        val narrow = cardWidth < SpeakCardTokens.NARROW_CARD_DP
        val padX = if (narrow) SpeakCardTokens.PAD_X_NARROW_DP else SpeakCardTokens.PAD_X_DP
        val floor: Float
        val rise: Float
        val box: SpeakCardFigureBox
        when {
            host == SpeakCardHost.WAKE && !narrow && !landscape -> {
                floor = SpeakCardTokens.NOTCH_FLOOR_WAKE_DP
                rise = SpeakCardTokens.NOTCH_RISE_WAKE_DP
                box = SpeakCardFigureBox(
                    SpeakCardTokens.FIGURE_BOX_WAKE_W_DP,
                    SpeakCardTokens.FIGURE_BOX_WAKE_H_DP,
                )
            }
            landscape -> {
                floor = SpeakCardTokens.NOTCH_FLOOR_LANDSCAPE_DP
                rise = SpeakCardTokens.NOTCH_RISE_LANDSCAPE_DP
                box = SpeakCardFigureBox(
                    SpeakCardTokens.FIGURE_BOX_LANDSCAPE_W_DP,
                    SpeakCardTokens.FIGURE_BOX_LANDSCAPE_H_DP,
                )
            }
            narrow -> {
                floor = SpeakCardTokens.NOTCH_FLOOR_NARROW_DP
                rise = SpeakCardTokens.NOTCH_RISE_NARROW_DP
                box = SpeakCardFigureBox(
                    SpeakCardTokens.FIGURE_BOX_NARROW_W_DP,
                    SpeakCardTokens.FIGURE_BOX_NARROW_H_DP,
                )
            }
            else -> {
                floor = SpeakCardTokens.NOTCH_FLOOR_DP
                rise = SpeakCardTokens.NOTCH_RISE_DP
                box = SpeakCardFigureBox(
                    SpeakCardTokens.FIGURE_BOX_W_DP,
                    SpeakCardTokens.FIGURE_BOX_H_DP,
                )
            }
        }
        val figureLeft = if (narrow || landscape) {
            SpeakCardTokens.FIGURE_LEFT_COMPACT_DP
        } else {
            SpeakCardTokens.FIGURE_LEFT_DP
        }
        val showsScrollbar = host != SpeakCardHost.IN_APP
        val textSp = if (host == SpeakCardHost.WAKE) {
            SpeakCardTokens.WAKE_BODY_TEXT_SP
        } else {
            SpeakCardTokens.BODY_TEXT_SP
        }
        val lineHeight = (textSp * SpeakCardTokens.LINE_PITCH_RATIO).roundToInt().toFloat()
        val maxRows = when {
            host == SpeakCardHost.WAKE -> SpeakCardTokens.WAKE_MAX_ROWS
            landscape -> SpeakCardTokens.LANDSCAPE_MAX_ROWS
            else -> SpeakCardTokens.MAX_ROWS
        }
        // 滚动条用右内边距的前 8.5dp。正文、分隔线和动作共用对称的左右边线。
        val bodyWidth = max(1f, cardWidth - padX * 2)
        return SpeakCardMetrics(
            host = host,
            cardWidthDp = cardWidth,
            cardRadiusDp = SpeakCardTokens.CARD_RADIUS_DP,
            padXDp = padX,
            notchDepthDp = SpeakCardTokens.NOTCH_DEPTH_DP,
            notchFloorDp = floor,
            notchRiseDp = rise,
            headerLeftDp = floor + rise,
            bodyWidthDp = bodyWidth,
            bodyTextSizeSp = textSp,
            bodyLineHeightDp = lineHeight,
            maxRows = maxRows,
            showsScrollbar = showsScrollbar,
            figureBox = box,
            figureLeftDp = figureLeft,
            hasChip = hasChip,
            hasHintRow = hasHintRow,
            actionCount = actionCount,
            isLandscape = landscape,
        )
    }

    /**
     * 立绘落位。
     *
     * 缩放按盒宽定（`S = 盒宽 / 墨迹宽`），可见高取「整幅墨迹高」与「盒高」的较小者：
     * 立绘是半身入卡——墨迹顶对齐可见盒顶，墨迹底越过台阶低边的部分被齐平裁掉。
     * 破框区 `zone = ceil(max(0, 可见高 - 台阶深) + 4)`：窗口顶在墨迹顶之上 4dp。
     */
    fun figurePlacement(
        ink: SpeakCardFigureInk,
        box: SpeakCardFigureBox,
        figureLeftDp: Float,
        notchDepthDp: Float,
        density: Float,
    ): SpeakCardFigurePlacement {
        val safeDensity = if (density > 0f) density else 1f
        val inkW = ink.inkWidth.toFloat()
        val inkH = ink.inkHeight.toFloat()
        val scale = box.widthDp / inkW
        val visibleWidth = inkW * scale
        val visibleHeight = min(inkH * scale, box.heightDp)
        val inkLeft = figureLeftDp + (box.widthDp - visibleWidth) / 2f
        val inkTop = notchDepthDp - visibleHeight
        val frameWidth = ink.sourceWidth.toFloat()
        val decodePx = min(frameWidth, ceil(frameWidth * scale * safeDensity)).toInt().coerceAtLeast(1)
        return SpeakCardFigurePlacement(
            scale = scale,
            visibleWidthDp = visibleWidth,
            visibleHeightDp = visibleHeight,
            zoneDp = ceil(max(0f, -inkTop) + SpeakCardTokens.FIGURE_ZONE_PAD_DP).toInt().coerceAtLeast(1),
            decodeTargetPx = decodePx,
            frameWidthDp = ink.sourceWidth * scale,
            frameHeightDp = ink.sourceHeight * scale,
            frameLeftDp = inkLeft - ink.inkLeft * scale,
            frameTopDp = inkTop - ink.inkTop * scale,
            inkLeftDp = inkLeft,
            inkTopDp = inkTop,
            inkRightDp = inkLeft + visibleWidth,
            inkBottomDp = notchDepthDp,
        )
    }

    /** 正文顶（距卡片上沿）：名字行比台阶深时正文让到名字行之下。 */
    fun bodyTopDp(metrics: SpeakCardMetrics, headerHeightDp: Float): Float =
        max(metrics.notchDepthDp, headerHeightDp) + SpeakCardTokens.BODY_TOP_GAP_DP

    /** 分隔线 + 日程胶囊占的高度（没有胶囊时为 0）。 */
    fun chipBlockDp(metrics: SpeakCardMetrics): Float = if (metrics.hasChip) {
        SpeakCardTokens.DIVIDER_TOP_DP + SpeakCardTokens.DIVIDER_HEIGHT_DP +
            SpeakCardTokens.DIVIDER_BOTTOM_DP + metrics.chipHeightDp
    } else {
        0f
    }

    /** 动作行占的高度（没有动作时为 0）。 */
    fun actionBlockDp(metrics: SpeakCardMetrics): Float = if (metrics.hasActions) {
        SpeakCardTokens.ACTION_TOP_GAP_DP + metrics.actionHeightDp
    } else {
        0f
    }

    /** 卡片高度：正文视口 + 提示行 + 胶囊块 + 动作块 + 底内距。 */
    fun cardHeightDp(metrics: SpeakCardMetrics, headerHeightDp: Float, bodyViewportDp: Float): Float =
        bodyTopDp(metrics, headerHeightDp) + bodyViewportDp +
            (if (metrics.hasHintRow) metrics.hintHeightDp else 0f) +
            chipBlockDp(metrics) + actionBlockDp(metrics) + SpeakCardTokens.CARD_BOTTOM_DP

    /**
     * 视口高：内容装得下就取内容高；装不下就取「不超过行数预算的最后一个行底」，
     * 让视口下沿落在行间空白里。
     */
    fun viewportHeightPx(lineBottoms: IntArray, contentHeightPx: Int, budgetPx: Float): Int {
        if (lineBottoms.isEmpty()) return contentHeightPx
        if (contentHeightPx <= budgetPx) return contentHeightPx
        var chosen = lineBottoms[0]
        for (bottom in lineBottoms) {
            if (bottom <= budgetPx) chosen = bottom else break
        }
        return chosen
    }

    /** 宽度分配先保触控面积，再按字宽补齐，最后把余白让给主动作。 */
    fun actionWidths(available: Int, minimum: Int, textWidths: List<Int>, primary: Int): IntArray {
        if (textWidths.isEmpty()) return intArrayOf()
        val total = available.coerceAtLeast(textWidths.size)
        val floor = min(minimum, total / textWidths.size)
        val result = IntArray(textWidths.size) { floor }
        val wants = textWidths.map { max(0, it - floor) }
        val demand = wants.sum()
        val budget = min(total - result.sum(), demand)
        if (demand > 0) for (i in result.indices) {
            result[i] += (budget.toLong() * wants[i] / demand).toInt()
        }
        val left = total - result.sum()
        val sum = result.size * 2 + if (primary in result.indices) 1 else 0
        for (i in result.indices) result[i] += left * (if (i == primary) 3 else 2) / sum
        result[if (primary in result.indices) primary else result.lastIndex] += total - result.sum()
        return result
    }

    /** 命中区：卡片矩形 + 立绘可见墨迹矩形（窗口坐标）。 */
    fun hitRects(
        metrics: SpeakCardMetrics,
        placement: SpeakCardFigurePlacement,
        cardTopDp: Float,
        headerHeightDp: Float,
        bodyViewportDp: Float,
    ): List<SpeakCardRect> {
        val cardHeight = cardHeightDp(metrics, headerHeightDp, bodyViewportDp)
        return listOf(
            SpeakCardRect(0f, cardTopDp, metrics.cardWidthDp, cardTopDp + cardHeight),
            SpeakCardRect(
                placement.inkLeftDp,
                cardTopDp + placement.inkTopDp,
                placement.inkRightDp,
                cardTopDp + placement.inkBottomDp,
            ),
        )
    }
}

/** 自动消失时长：没碰过按宿主档位走；碰过之后一律等闲置 60 秒。 */
internal class SpeakCardAutoHidePolicy(
    host: SpeakCardHost,
    hasActions: Boolean,
    durationOverrideMs: Long? = null,
) {
    val untouchedTimeoutMs: Long = durationOverrideMs ?: when {
        host == SpeakCardHost.WAKE -> 0L
        host == SpeakCardHost.IN_APP -> SpeakCardTokens.IN_APP_UNTOUCHED_MS
        hasActions -> SpeakCardTokens.OVERLAY_ACTIONS_MS
        else -> SpeakCardTokens.OVERLAY_PLAIN_MS
    }
    val idleAfterTouchMs: Long = if (host == SpeakCardHost.WAKE) 0L else SpeakCardTokens.IDLE_AFTER_TOUCH_MS

    /** 当前应投递的倒计时；0 表示不投递（不自动消失）。 */
    fun nextTimeoutMs(touched: Boolean): Long = if (touched) idleAfterTouchMs else untouchedTimeoutMs
}
