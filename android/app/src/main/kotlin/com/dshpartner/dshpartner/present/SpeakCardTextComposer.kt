package com.dshpartner.dshpartner.present

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.ColorFilter
import android.graphics.Paint
import android.graphics.PixelFormat
import android.graphics.RectF
import android.graphics.drawable.Drawable
import android.text.SpannableString
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.widget.LinearLayout
import android.widget.TextView
import kotlin.math.min
import kotlin.math.roundToInt

/** 引用只有一个开引号。借纸面浅凹表达来源，不叠框、不增加正文字符或读屏噪声。 */
private class SpeakCardQuoteDrawable(colors: SpeakCardColors, density: Float) : Drawable() {
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = colors.quoteRail }
    private val size = SpeakCardTokens.QUOTE_MARK_DP * density
    private val inset = SpeakCardTokens.QUOTE_PAD_X_DP * density
    private val fill = SmoothCornerDrawable(
        fillColor = colors.quoteFill, cornerRadius = SpeakCardTokens.QUOTE_RADIUS_DP * density,
    )
    private val pair = android.graphics.Path().apply {
        for (x in listOf(0f, .54f)) {
            moveTo(x + .42f, 0f)
            cubicTo(x + .2f, .07f, x, .29f, x, .58f)
            cubicTo(x, .9f, x + .41f, .89f, x + .41f, .61f)
            cubicTo(x + .41f, .51f, x + .36f, .45f, x + .23f, .42f)
            cubicTo(x + .25f, .29f, x + .34f, .19f, x + .46f, .14f)
            close()
        }
    }

    override fun draw(canvas: Canvas) {
        fill.bounds = bounds
        fill.draw(canvas)
        val save = canvas.save()
        canvas.translate(bounds.left + inset, bounds.top + inset)
        canvas.scale(size, size)
        canvas.drawPath(pair, paint)
        canvas.restoreToCount(save)
    }

    override fun setAlpha(alpha: Int) { paint.alpha = alpha }
    override fun setColorFilter(colorFilter: ColorFilter?) { paint.colorFilter = colorFilter }
    override fun getOpacity(): Int = PixelFormat.TRANSLUCENT
}

/**
 * 正文排版：切块、建块视图、读屏播报文案。
 *
 * 正文按段落与引用块切开，各自是一个 `TextView`；行内富文本与行内表情在各块内贴，
 * 占位符按出现顺序跨块连续配对（配对规则只此一处，走 [InlineEmojiSpans]）。
 */
internal class SpeakCardTextComposer(private val context: Context) {

    /**
     * 把正文切成块。
     *
     * - 连续的非空行是一段，空行分段；
     * - 以 `>` 开头的连续行是一块引用（前缀 `> ` 去掉；只有 `>` 的行是引用块内的分段）。
     */
    fun parse(body: String): List<SpeakCardBlock> = parseSpeakCardBlocks(body)


    /** 建一块的 `TextView`：文字、行内富文本、行内表情都已贴好。 */
    fun buildBlockView(
        block: SpeakCardBlock,
        metrics: SpeakCardMetrics,
        colors: SpeakCardColors,
        emotions: List<String>,
        lead: Boolean = false,
    ): TextView {
        val density = context.resources.displayMetrics.density
        val quote = block.kind == SpeakCardBlockKind.QUOTE
        val view = TextView(context).apply {
            typeface = if (lead && !quote) PartnerFonts.sansMedium(context) else PartnerFonts.sansRegular(context)
            val size = when {
                quote -> SpeakCardTokens.QUOTE_TEXT_SP
                lead -> SpeakCardTokens.LEAD_TEXT_SP
                metrics.host == SpeakCardHost.WAKE -> SpeakCardTokens.WAKE_FACT_TEXT_SP
                else -> metrics.bodyTextSizeSp
            }
            setTextSize(TypedValue.COMPLEX_UNIT_SP, size)
            setTextColor(when {
                quote -> colors.quoteInk
                !lead && metrics.host == SpeakCardHost.WAKE -> colors.chipInk
                else -> colors.inkBody
            })
            includeFontPadding = false
            setLineSpacing(0f, if (quote) 1.25f else 1.15f)
            setTextIsSelectable(false)
            if (quote) {
                background = SpeakCardQuoteDrawable(colors, density)
                val left = (SpeakCardTokens.QUOTE_TEXT_INSET_DP * density).roundToInt()
                val right = (SpeakCardTokens.QUOTE_PAD_X_DP * density).roundToInt()
                val vertical = (SpeakCardTokens.QUOTE_PAD_Y_DP * density).roundToInt()
                setPadding(left, vertical, right, vertical)
            }
        }
        val styler = if (block.kind == SpeakCardBlockKind.CODE || metrics.host == SpeakCardHost.WAKE) null else LightMarkdownStyler.style(block.text, colors.codeBg)
        val text = styler?.text ?: block.text
        val placeholders = text.count { it == LightMarkdownStyler.INLINE_PLACEHOLDER }
        val slice = emotions.subList(0, min(placeholders, emotions.size))
        val spannable: SpannableString =
            InlineEmojiSpans.build(view, text, slice, InlineEmoji.sizePx(context))
        styler?.applyTo(spannable)
        if (block.kind == SpeakCardBlockKind.CODE) view.typeface = android.graphics.Typeface.MONOSPACE
        if (quote) view.contentDescription = block.spokenText()
        view.text = spannable
        return view
    }

    fun announcement(displayName: String, body: String): String =
        displayName + " 说：" + parse(body).joinToString("，") { it.spokenText() }
}

/** 先保证时间和标题，余宽显示日期。窄屏去掉相对日期前缀，读屏始终可得完整字段。 */
internal object SpeakCardChip {
    fun height(context: Context): Int {
        val dm = context.resources.displayMetrics
        val font = TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_SP, SpeakCardTokens.CHIP_TEXT_SP, dm)
        return maxOf(SpeakCardTokens.CHIP_HEIGHT_DP * dm.density, font * SpeakCardTokens.LINE_PITCH_RATIO).roundToInt()
    }
    fun build(context: Context, schedule: SpeakCardSchedule, colors: SpeakCardColors, widthPx: Int): View {
        val density = context.resources.displayMetrics.density
        val gap = (SpeakCardTokens.CHIP_ICON_GAP_DP * density).roundToInt()
        val height = height(context)
        fun label(value: String, size: Float, color: Int, bold: Boolean) = TextView(context).apply {
            typeface = if (bold) PartnerFonts.sansMedium(context) else PartnerFonts.sansRegular(context)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, size)
            setTextColor(color)
            includeFontPadding = false
            gravity = Gravity.CENTER_VERTICAL
            maxLines = 1
            ellipsize = android.text.TextUtils.TruncateAt.END
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
            text = value
        }
        val time = label(schedule.time, SpeakCardTokens.CHIP_TEXT_SP, colors.chipInk, true).apply {
            setCompoundDrawablesWithIntrinsicBounds(SpeakCardChipIcon(colors.chipInk, density), null, null, null)
            compoundDrawablePadding = gap
        }
        val title = label(schedule.title, SpeakCardTokens.CHIP_TEXT_SP, colors.ink, false)
        val date = label(schedule.date, SpeakCardTokens.EYEBROW_TEXT_SP, colors.inkSoft, false)
        val free = widthPx - time.compoundPaddingLeft - time.paint.measureText(schedule.time) - 2 * gap
        val maxDate = free - title.paint.measureText(schedule.title.take(5))
        if (date.paint.measureText(schedule.date) > maxDate) date.text = schedule.date.substringAfter(" · ")
        return LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            isBaselineAligned = false
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_YES
            contentDescription = listOf(schedule.date, schedule.time, schedule.title)
                .filter { it.isNotBlank() }.joinToString("，")
            addView(time, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, height))
            addView(title, LinearLayout.LayoutParams(0, height, 1f).apply { leftMargin = gap })
            if (date.text.isNotBlank() && date.paint.measureText(date.text.toString()) <= maxDate) {
                addView(date, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, height).apply { leftMargin = gap })
            }
        }
    }
}

/** 胶囊左侧的日历小图标（纯绘制，不依赖位图资源）。 */
private class SpeakCardChipIcon(color: Int, private val density: Float) : Drawable() {

    private val stroke = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        this.color = color
        style = Paint.Style.STROKE
        strokeWidth = 1.3f * density
        strokeCap = Paint.Cap.ROUND
    }
    private val fill = Paint(Paint.ANTI_ALIAS_FLAG).apply { this.color = color }
    private val rect = RectF()

    override fun getIntrinsicWidth(): Int = (SpeakCardTokens.CHIP_ICON_DP * density).roundToInt()

    override fun getIntrinsicHeight(): Int = (SpeakCardTokens.CHIP_ICON_DP * density).roundToInt()

    override fun draw(canvas: Canvas) {
        val b = bounds
        val side = 1.6f * density
        val left = b.left + side
        val right = b.right - side
        val top = b.top + 3f * density
        val bottom = b.bottom - side
        val radius = 2.4f * density
        rect.set(left, top, right, bottom)
        canvas.drawRoundRect(rect, radius, radius, stroke)
        val headerY = top + (bottom - top) * 0.34f
        canvas.drawLine(left, headerY, right, headerY, stroke)
        val ringOffset = (right - left) * 0.28f
        canvas.drawLine(left + ringOffset, b.top + 1.2f * density, left + ringOffset, top + 1.4f * density, stroke)
        canvas.drawLine(right - ringOffset, b.top + 1.2f * density, right - ringOffset, top + 1.4f * density, stroke)
        val dot = 0.85f * density
        val columns = 3
        val rows = 2
        val cellW = (right - left) / columns
        val cellH = (bottom - headerY) / (rows + 0.4f)
        for (row in 0 until rows) {
            for (column in 0 until columns) {
                val cx = left + cellW * (column + 0.5f)
                val cy = headerY + cellH * (row + 0.9f)
                canvas.drawCircle(cx, cy, dot, fill)
            }
        }
    }

    override fun setAlpha(alpha: Int) {
        stroke.alpha = alpha
        fill.alpha = alpha
    }

    override fun setColorFilter(colorFilter: ColorFilter?) {
        stroke.colorFilter = colorFilter
        fill.colorFilter = colorFilter
    }

    override fun getOpacity(): Int = PixelFormat.TRANSLUCENT
}

internal fun withAlpha(color: Int, alpha: Float): Int = Color.argb(
    (alpha * 255f).roundToInt().coerceIn(0, 255),
    Color.red(color), Color.green(color), Color.blue(color),
)
