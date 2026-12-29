package com.dshpartner.dshpartner.present

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.view.View

/**
 * 卡片底面：投影、纸面、描边，以及压在纸面之前的立绘。
 *
 * 立绘下沿按台阶低边齐平裁掉——半身入卡、头部破出卡片上沿的构图就靠这一刀。
 * 纯装饰，不参与无障碍朗读，也不接触摸。
 */
internal class SpeakCardSurfaceView(context: Context) : View(context) {

    private var cardPath: Path? = null
    private var cardTopPx: Float = 0f
    private var notchFloorYPx: Float = 0f
    private var colors: SpeakCardColors = SpeakCardColors.of(false)
    private var fallbackCenter: Float? = null
    private var figureBitmap: Bitmap? = null
    private var figureRect: RectF? = null
    private val density: Float = resources.displayMetrics.density
    private val figurePaint = Paint(Paint.ANTI_ALIAS_FLAG or Paint.FILTER_BITMAP_FLAG)

    init {
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
        isClickable = false
        isFocusable = false
    }

    fun setCard(
        widthPx: Float,
        heightPx: Float,
        radiusPx: Float,
        notchDepthPx: Float,
        notchFloorPx: Float,
        notchRisePx: Float,
        zonePx: Float,
        colors: SpeakCardColors,
    ) {
        cardPath = SpeakCardPainter.buildCardPath(
            widthPx = widthPx,
            heightPx = heightPx,
            radiusPx = radiusPx,
            notchDepthPx = notchDepthPx,
            notchFloorPx = notchFloorPx,
            notchRisePx = notchRisePx,
        )
        cardTopPx = zonePx
        notchFloorYPx = zonePx + notchDepthPx
        this.colors = colors
        invalidate()
    }

    /** 换立绘。位图所有权转给本视图，替换或释放时回收。 */
    fun setFigure(bitmap: Bitmap?, placement: SpeakCardFigurePlacement, zonePx: Float) {
        fallbackCenter = if (bitmap == null) (placement.inkLeftDp + placement.inkRightDp) * density / 2f else null
        val previous = figureBitmap
        figureBitmap = bitmap
        figureRect = if (bitmap == null) {
            null
        } else {
            val left = placement.frameLeftDp * density
            val top = zonePx + placement.frameTopDp * density
            RectF(
                left,
                top,
                left + placement.frameWidthDp * density,
                top + placement.frameHeightDp * density,
            )
        }
        if (previous !== bitmap) previous?.recycle()
        invalidate()
    }

    fun releaseBitmaps() {
        figureBitmap?.recycle()
        figureBitmap = null
        figureRect = null
    }

    override fun onDraw(canvas: Canvas) {
        val path = cardPath ?: return
        val bitmap = figureBitmap
        val rect = figureRect
        if (bitmap != null && rect != null && !bitmap.isRecycled) {
            canvas.save()
            canvas.clipRect(0f, 0f, width.toFloat(), notchFloorYPx)
            canvas.drawBitmap(bitmap, null, rect, figurePaint)
            canvas.restore()
        }
        // 没有已核实角色素材时放一枚中性圆石，不显示其他角色，也不在动图加载前抢闪。
        fallbackCenter?.let { mid ->
            val radius = minOf(notchFloorYPx * .44f, mid * .66f)
            val y = notchFloorYPx - radius * .70f
            figurePaint.color = colors.inkBody
            canvas.drawCircle(mid, y, radius, figurePaint)
            figurePaint.color = colors.paper
            for (side in listOf(-1, 1)) {
                canvas.drawCircle(mid + side * radius * .28f, y - radius * .12f, radius * .085f, figurePaint)
            }
        }
        // 纸面在前：立绘下沿随弧肩自然遮住，尾巴不会压到姓名一侧。
        canvas.save()
        canvas.translate(0f, cardTopPx)
        SpeakCardPainter.drawCard(canvas, path, colors, density)
        canvas.restore()
    }
}
