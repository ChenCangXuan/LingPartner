package com.dshpartner.dshpartner.present

import android.content.Context
import android.content.res.ColorStateList
import android.graphics.drawable.InsetDrawable
import android.graphics.drawable.RippleDrawable
import android.util.TypedValue
import android.view.Gravity
import android.widget.Button
import android.widget.TextView
import android.widget.LinearLayout
import kotlin.math.ceil
import kotlin.math.roundToInt

/** 文字只用于展示，点击始终把完整原动作交回既有路由。 */
internal object SpeakCardActionRowBuilder {
    // 只允许有真实 Dart 路由的 wire；锁屏本地动作不通过 MethodChannel。
    val supported = setOf(
        "complete_task", "snooze_reminder", "back_to_task", "take_break",
        "open_quick_chat", "open_full_page", "this_is_course", "remind_after", "dismiss",
    )
    private val closing = setOf("dismiss", "snooze", "snooze_reminder")
    private val navigation = setOf("open_reply", "open_quick_chat", "open_full_page")

    fun primaryIndex(actions: List<BubbleActionSpec>): Int =
        actions.indexOfFirst { it.kind !in closing }

    fun build(
        context: Context,
        actions: List<BubbleActionSpec>,
        colors: SpeakCardColors,
        widthPx: Int,
        onAction: (BubbleActionSpec) -> Unit,
    ): LinearLayout? {
        val shown = actions.take(SpeakCardTokens.MAX_ACTIONS)
        if (shown.isEmpty()) return null
        val primaryAt = primaryIndex(shown)
        val density = context.resources.displayMetrics.density
        val touchHeight = (SpeakCardTokens.ACTION_TOUCH_HEIGHT_DP * density).roundToInt()
        val gap = (SpeakCardTokens.ACTION_GAP_DP * density).roundToInt()
        val padX = (SpeakCardTokens.ACTION_PAD_X_DP * density).roundToInt()
        val padY = (SpeakCardTokens.ACTION_PAD_Y_DP * density).roundToInt()
        val row = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            isBaselineAligned = false
        }
        val buttons = shown.mapIndexed { index, action ->
            val primary = index == primaryAt
            val quiet = !primary && action.kind == "dismiss" && shown.size > 1
            Button(context).apply {
                stateListAnimator = null
                typeface = if (primary) PartnerFonts.sansMedium(context) else PartnerFonts.sansRegular(context)
                setTextSize(TypedValue.COMPLEX_UNIT_SP, SpeakCardTokens.ACTION_TEXT_SP)
                setTextColor(when {
                    primary -> colors.btnInk
                    quiet -> colors.inkSoft
                    else -> colors.btnGhostInk
                })
                isAllCaps = false
                includeFontPadding = false
                gravity = Gravity.CENTER
                minimumWidth = 0
                minimumHeight = 0
                minWidth = 0
                minHeight = touchHeight
                isSingleLine = false
                ellipsize = null
                letterSpacing = 0f
                text = action.label
                contentDescription = action.label
                background = capsule(primary, colors, density, quiet)
                setPadding(padX, padY, padX, padY)
                setOnClickListener { onAction(action) }
            }
        }
        // 按真实字号、真实标签分宽，装不下才换行。绝不把整个按钮缩回系统字号以下。
        val edge = (SpeakCardTokens.ACTION_EDGE_DP * density).roundToInt()
        val widths = SpeakCardGeometry.actionWidths(
            available = widthPx - gap * (buttons.size - 1),
            minimum = touchHeight,
            textWidths = buttons.map { ceil(it.paint.measureText(it.text.toString())).toInt() + 2 * padX + edge },
            primary = primaryAt,
        )
        var height = touchHeight
        buttons.forEachIndexed { index, button ->
            val action = shown[index]
            val arrow = action.label + "  →"
            if (index == primaryAt && action.kind in navigation &&
                button.paint.measureText(arrow) + 2 * padX + edge <= widths[index]
            ) button.text = arrow
            button.measure(
                android.view.View.MeasureSpec.makeMeasureSpec(widths[index], android.view.View.MeasureSpec.EXACTLY),
                android.view.View.MeasureSpec.makeMeasureSpec(0, android.view.View.MeasureSpec.UNSPECIFIED),
            )
            height = maxOf(height, button.measuredHeight)
        }
        buttons.forEachIndexed { index, button ->
            row.addView(button, LinearLayout.LayoutParams(widths[index], height).apply {
                if (index > 0) leftMargin = gap
            })
        }
        return row
    }

    /** 锁屏卡的隐私提示行：正文之下一行小字。 */
    fun buildHintRow(context: Context, text: String, colors: SpeakCardColors): TextView {
        val density = context.resources.displayMetrics.density
        return TextView(context).apply {
            typeface = PartnerFonts.sansRegular(context)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, SpeakCardTokens.EYEBROW_TEXT_SP)
            setTextColor(colors.inkSoft)
            includeFontPadding = false
            gravity = Gravity.CENTER_VERTICAL
            isSingleLine = false
            minHeight = (SpeakCardTokens.HINT_ROW_DP * density).roundToInt()
            isClickable = false
            this.text = text
        }
    }

    private fun capsule(primary: Boolean, colors: SpeakCardColors, density: Float, quiet: Boolean): InsetDrawable {
        val inset = ((SpeakCardTokens.ACTION_TOUCH_HEIGHT_DP - SpeakCardTokens.ACTION_VISUAL_HEIGHT_DP) * density / 2).roundToInt()
        val shape = SmoothCornerDrawable(
            fillColor = if (primary) colors.btnFill else if (quiet) colors.paper else colors.btnGhostFill,
            cornerRadius = SpeakCardTokens.ACTION_RADIUS_DP * density,
        )
        val ripple = RippleDrawable(
            ColorStateList.valueOf(withAlpha(if (primary) colors.btnInk else colors.ink, 0.14f)),
            shape, null,
        )
        return InsetDrawable(ripple, 0, inset, 0, inset)
    }
}
