package com.dshpartner.dshpartner.present

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.LinearGradient
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Shader
import android.view.View
import kotlin.math.min

/**
 * 正文视口之上的覆盖层：上下渐隐 + 滚动条。
 *
 * 渐隐高度不是固定值：视口下沿切到哪一行，底部就把那一行整段盖住，只在它上沿留一小段过渡，
 * 所以静止时看不到半截字（见 [SpeakCardScrollState.bottomCutPx]）。
 * 覆盖层不接触摸、不参与朗读。
 */
internal class SpeakCardOverlayView(context: Context) : View(context) {

    private var state: SpeakCardScrollState? = null
    private var bodyWidthPx: Int = 0
    private var showsScrollbar: Boolean = false
    private var colors: SpeakCardColors = SpeakCardColors.of(false)
    private val density: Float = resources.displayMetrics.density
    private val fadePaint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val coverPaint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val thumbPaint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val thumbRect = RectF()

    init {
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
        isClickable = false
        isFocusable = false
    }

    fun bind(
        state: SpeakCardScrollState?,
        bodyWidthPx: Int,
        showsScrollbar: Boolean,
        colors: SpeakCardColors,
    ) {
        this.state = state
        this.bodyWidthPx = bodyWidthPx
        this.showsScrollbar = showsScrollbar
        this.colors = colors
        invalidate()
    }

    /** 滚动位置变了：重画渐隐与滚动条。 */
    fun refresh() {
        invalidate()
    }

    override fun onDraw(canvas: Canvas) {
        val scroll = state ?: return
        val height = height.toFloat()
        if (height <= 0f) return
        val coverPad = SpeakCardTokens.FADE_COVER_PAD_DP * density
        if (scroll.showsTopFade()) {
            val cut = scroll.topCutPx()
            if (cut > 0) {
                // 上沿切到的那一行整段盖掉，只在它下沿留一小段渐隐过渡。
                val covered = cut.toFloat()
                drawFade(canvas, covered, min(coverPad, height - covered), true)
                drawCover(canvas, 0f, covered)
            } else {
                // 没切到任何行：只在视口边留一小段过渡，提示下面还有内容。
                drawFade(canvas, 0f, min(coverPad, height), true)
            }
        }
        if (scroll.showsBottomFade()) {
            val cut = scroll.bottomCutPx()
            if (cut > 0) {
                // 下沿切到的那一行整段盖掉，只在它上沿留一小段渐隐过渡。
                val covered = cut.toFloat()
                drawFade(canvas, height - covered - coverPad, coverPad, false)
                drawCover(canvas, height - covered, covered)
            } else {
                drawFade(canvas, height - min(coverPad, height), min(coverPad, height), false)
            }
        }
        if (showsScrollbar && scroll.showsScrollbar) {
            val thumbWidth = SpeakCardTokens.SCROLLBAR_WIDTH_DP * density
            val left = bodyWidthPx + 3f * density
            thumbRect.set(
                left,
                scroll.thumbTopPx().toFloat(),
                left + thumbWidth,
                scroll.thumbTopPx() + scroll.thumbHeightPx().toFloat(),
            )
            thumbPaint.color = Color.argb(if (colors.isDark) 110 else 90, Color.red(colors.inkSoft), Color.green(colors.inkSoft), Color.blue(colors.inkSoft))
            val radius = thumbWidth / 2f
            canvas.drawRoundRect(thumbRect, radius, radius, thumbPaint)
        }
    }

    private fun drawFade(canvas: Canvas, top: Float, fadeHeight: Float, fromPaperAtTop: Boolean) {
        if (fadeHeight <= 0f) return
        val startColor = opaque(colors.paper)
        val endColor = transparent(colors.paper)
        fadePaint.shader = if (fromPaperAtTop) {
            LinearGradient(0f, top, 0f, top + fadeHeight, startColor, endColor, Shader.TileMode.CLAMP)
        } else {
            LinearGradient(0f, top, 0f, top + fadeHeight, endColor, startColor, Shader.TileMode.CLAMP)
        }
        canvas.drawRect(0f, top, bodyWidthPx.toFloat(), top + fadeHeight, fadePaint)
    }

    private fun drawCover(canvas: Canvas, top: Float, coveredHeight: Float) {
        if (coveredHeight <= 0f) return
        coverPaint.color = opaque(colors.paper)
        canvas.drawRect(0f, top, bodyWidthPx.toFloat(), top + coveredHeight, coverPaint)
    }

    private fun opaque(color: Int): Int = Color.argb(255, Color.red(color), Color.green(color), Color.blue(color))

    private fun transparent(color: Int): Int = Color.argb(0, Color.red(color), Color.green(color), Color.blue(color))
}
