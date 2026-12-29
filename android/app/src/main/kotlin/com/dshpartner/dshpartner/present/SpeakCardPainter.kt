package com.dshpartner.dshpartner.present

import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Path
import kotlin.math.max
import kotlin.math.min

/**
 * 卡片纸面绘制：带「台阶」的卡片轮廓、投影与描边。
 *
 * 轮廓左上角让出一个台阶：低边托住立绘下沿，S 形曲线升到主上沿。
 * 其余四角是圆角。所有尺寸以像素传入，来源见 [SpeakCardGeometry]。
 */
internal object SpeakCardPainter {

    /** 卡片轮廓（卡片坐标系：左上角为原点）。 */
    fun buildCardPath(
        widthPx: Float,
        heightPx: Float,
        radiusPx: Float,
        notchDepthPx: Float,
        notchFloorPx: Float,
        notchRisePx: Float,
    ): Path {
        val path = Path()
        val depth = notchDepthPx.coerceIn(0f, max(0f, heightPx * .50f))
        val r = radiusPx.coerceIn(0f, max(0f, min(widthPx, heightPx - depth) / 2f))
        emitSmoothRectPath(
            AndroidPathSink(path), 0f, 0f, widthPx, heightPx, r, r, r, r,
            topLeftDrop = depth,
        ) { sink, left, right ->
            val start = notchFloorPx.coerceIn(left, max(left, right))
            val run = notchRisePx.coerceIn(0f, max(0f, right - start))
            emitShoulder(sink, start, run, depth)
        }
        return path
    }

    /** 肩部两段互为中心对称；两端曲率归零、中间切向连续，描边无拼缝。 */
    internal fun emitShoulder(sink: SmoothPathSink, x: Float, span: Float, depth: Float) {
        // 中点两侧控制柄共线等长，两端二阶切入直线。较宽的躺弧给立绘留出肩部。
        val half = span * .5f
        val hinge = depth * .5f
        sink.lineTo(x, depth)
        sink.cubicTo(x + .18f * span, depth, x + .25f * span, depth, x + half, hinge)
        sink.cubicTo(x + .75f * span, 0f, x + .82f * span, 0f, x + span, 0f)
    }

    /** 画投影 + 纸 + 描边。调用方负责把画布平移到卡片左上角。 */
    fun drawCard(canvas: Canvas, path: Path, colors: SpeakCardColors, density: Float) {
        val safeDensity = if (density > 0f) density else 1f
        // 低起伏实体纸面，只让来自当前主题的细边界分离背景，不叠加固定暖色或重投影。
        canvas.drawPath(path, Paint(Paint.ANTI_ALIAS_FLAG).apply { color = colors.paper })
        canvas.drawPath(
            path,
            Paint(Paint.ANTI_ALIAS_FLAG).apply {
                color = colors.paperBorder
                style = Paint.Style.STROKE
                strokeWidth = SpeakCardTokens.CARD_STROKE_DP * safeDensity
            },
        )
    }
}
