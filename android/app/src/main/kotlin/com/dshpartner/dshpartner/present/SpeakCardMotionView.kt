package com.dshpartner.dshpartner.present

import android.animation.ValueAnimator
import android.content.Context
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.drawable.Animatable
import android.graphics.drawable.Drawable
import android.util.Log
import android.view.View
import kotlin.math.roundToInt

/** 动画独占纸面下的一层：由系统 Drawable 按原片帧率失效，不重绘文字、纸面或投影。 */
internal class SpeakCardMotionView(
    context: Context,
    private val image: Drawable,
    placement: SpeakCardFigurePlacement,
    topPx: Int,
) : View(context) {
    val layerWidthPx: Int
    val layerHeightPx: Int
    private var playing = false

    init {
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
        val density = resources.displayMetrics.density
        // AnimatedImageDrawable 直接放大时部分设备会重复像素行。以原始像素绘制，
        // 把一次线性采样交给小图层；不扩大解码尺寸，也不对正文做栅格化。
        val widthPx = placement.frameWidthDp * density
        val scale = if (image.intrinsicWidth > 0) {
            (widthPx / image.intrinsicWidth).coerceAtLeast(1f)
        } else 1f
        val left = (placement.frameLeftDp * density / scale).roundToInt()
        val top = ((topPx + placement.frameTopDp * density) / scale).roundToInt()
        layerWidthPx = (left + (widthPx / scale).roundToInt()).coerceAtLeast(1)
        layerHeightPx = ((topPx + placement.inkBottomDp * density) / scale).roundToInt().coerceAtLeast(1)
        val bottom = top + (placement.frameHeightDp * density / scale).roundToInt()
        image.setBounds(left, top, layerWidthPx, bottom)
        if (scale > 1f) {
            pivotX = 0f
            pivotY = 0f
            scaleX = scale
            scaleY = scale
            setLayerType(LAYER_TYPE_HARDWARE, Paint(Paint.FILTER_BITMAP_FLAG))
        }
    }

    override fun verifyDrawable(who: Drawable) = who === image || super.verifyDrawable(who)

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        image.callback = this
        sync(isShown)
    }

    override fun onVisibilityAggregated(isVisible: Boolean) {
        super.onVisibilityAggregated(isVisible)
        if (isAttachedToWindow) sync(isVisible)
    }

    override fun onDetachedFromWindow() {
        sync(false)
        image.callback = null
        unscheduleDrawable(image)
        super.onDetachedFromWindow()
    }

    private fun sync(visible: Boolean) {
        val player = image as? Animatable ?: return
        if (visible && ValueAnimator.areAnimatorsEnabled()) {
            if (!player.isRunning) player.start()
        } else {
            player.stop()
        }
        if (playing != player.isRunning) {
            playing = player.isRunning
            Log.d("SpeakCardMotion", "visible=$visible running=$playing")
        }
    }

    override fun onDraw(canvas: Canvas) {
        if (!ValueAnimator.areAnimatorsEnabled()) (image as? Animatable)?.stop()
        val save = canvas.save()
        canvas.clipRect(0, 0, width, height)
        image.draw(canvas)
        canvas.restoreToCount(save)
    }
}
