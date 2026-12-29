package com.dshpartner.dshpartner.present

import android.graphics.Path
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sin
import kotlin.math.sqrt
import kotlin.math.tan

/**
 * 全站平滑超椭圆默认曲率系数（Figma 85% 连续平滑曲线），与 Dart 端
 * `lib/core/theme/smooth_corner.dart` 中的 `kSmoothCornerSmoothing` 保持同源。
 */
internal const val DEFAULT_CORNER_SMOOTHING: Float = 0.85f

private const val EPSILON: Float = 0.001f
private const val LINE_EPSILON: Float = 1e-4f
private const val ARC_BETA_THRESHOLD_DEG: Double = 0.05
private val SQRT2: Double = sqrt(2.0)

/** 经过比例缩放防自交后的四角半径（顺时针：左上、右上、右下、左下）。 */
internal data class ScaledCornerRadii(
    val tl: Float,
    val tr: Float,
    val br: Float,
    val bl: Float,
) {
    val isSharp: Boolean
        get() = tl <= EPSILON && tr <= EPSILON && br <= EPSILON && bl <= EPSILON
}

/** 单角平滑超椭圆三段式参数（与 Dart 端 `_SmoothCornerParams` 严格同源）。 */
internal data class SmoothCornerParams(
    val r: Float,
    val p: Float,
    val a: Float,
    val b: Float,
    val c: Float,
    val d: Float,
    val isCircular: Boolean,
    val hasArc: Boolean,
    val angleBetaDeg: Float,
    val angleAlphaDeg: Float,
) {
    companion object {
        val SHARP = SmoothCornerParams(
            r = 0f,
            p = 0f,
            a = 0f,
            b = 0f,
            c = 0f,
            d = 0f,
            isCircular = true,
            hasArc = false,
            angleBetaDeg = 0f,
            angleAlphaDeg = 0f,
        )
    }
}

/**
 * 路径命令汇槽（零 Android 框架依赖，便于纯 JVM 单测全量校验几何与退化分支）。
 */
internal interface SmoothPathSink {
    fun addRect(left: Float, top: Float, right: Float, bottom: Float)
    fun addRoundRect(
        left: Float,
        top: Float,
        right: Float,
        bottom: Float,
        tl: Float,
        tr: Float,
        br: Float,
        bl: Float,
    )
    fun moveTo(x: Float, y: Float)
    fun lineTo(x: Float, y: Float)
    fun cubicTo(x1: Float, y1: Float, x2: Float, y2: Float, x3: Float, y3: Float)
    fun arcTo(
        ovalLeft: Float,
        ovalTop: Float,
        ovalRight: Float,
        ovalBottom: Float,
        startAngleDeg: Float,
        sweepAngleDeg: Float,
    )
    fun close()
}


internal class AndroidPathSink(private val path: Path) : SmoothPathSink {
    override fun addRect(left: Float, top: Float, right: Float, bottom: Float) {
        path.addRect(left, top, right, bottom, Path.Direction.CW)
    }

    override fun addRoundRect(
        left: Float,
        top: Float,
        right: Float,
        bottom: Float,
        tl: Float,
        tr: Float,
        br: Float,
        bl: Float,
    ) {
        path.addRoundRect(
            left,
            top,
            right,
            bottom,
            floatArrayOf(tl, tl, tr, tr, br, br, bl, bl),
            Path.Direction.CW,
        )
    }

    override fun moveTo(x: Float, y: Float) {
        path.moveTo(x, y)
    }

    override fun lineTo(x: Float, y: Float) {
        path.lineTo(x, y)
    }

    override fun cubicTo(x1: Float, y1: Float, x2: Float, y2: Float, x3: Float, y3: Float) {
        path.cubicTo(x1, y1, x2, y2, x3, y3)
    }

    override fun arcTo(
        ovalLeft: Float,
        ovalTop: Float,
        ovalRight: Float,
        ovalBottom: Float,
        startAngleDeg: Float,
        sweepAngleDeg: Float,
    ) {
        path.arcTo(
            ovalLeft,
            ovalTop,
            ovalRight,
            ovalBottom,
            startAngleDeg,
            sweepAngleDeg,
            false,
        )
    }

    override fun close() {
        path.close()
    }
}

internal fun sanitizeRadius(value: Float): Float =
    if (value.isFinite() && value > 0f) value else 0f

private fun degToRad(deg: Double): Double = deg * Math.PI / 180.0

/**
 * 等比缩放四角半径（对齐 Flutter `RRect.scaleRadii()`），确保相邻圆角之和不超过对应边长，
 * 杜绝大半径或非对称角在窄容器上发生自交。
 */
internal fun scaleCornerRadii(
    width: Float,
    height: Float,
    tl: Float,
    tr: Float,
    br: Float,
    bl: Float,
): ScaledCornerRadii {
    if (!width.isFinite() || !height.isFinite() || width <= 0f || height <= 0f) {
        return ScaledCornerRadii(0f, 0f, 0f, 0f)
    }
    val rawTl = sanitizeRadius(tl).toDouble()
    val rawTr = sanitizeRadius(tr).toDouble()
    val rawBr = sanitizeRadius(br).toDouble()
    val rawBl = sanitizeRadius(bl).toDouble()
    val w = width.toDouble()
    val h = height.toDouble()

    var scale = 1.0
    fun limitScale(r1: Double, r2: Double, limit: Double) {
        val sum = r1 + r2
        if (sum > limit && sum > 0.0) {
            scale = min(scale, limit / sum)
        }
    }
    limitScale(rawTl, rawTr, w)
    limitScale(rawBl, rawBr, w)
    limitScale(rawTl, rawBl, h)
    limitScale(rawTr, rawBr, h)

    return if (scale < 1.0) {
        ScaledCornerRadii(
            tl = (rawTl * scale).toFloat(),
            tr = (rawTr * scale).toFloat(),
            br = (rawBr * scale).toFloat(),
            bl = (rawBl * scale).toFloat(),
        )
    } else {
        ScaledCornerRadii(
            tl = rawTl.toFloat(),
            tr = rawTr.toFloat(),
            br = rawBr.toFloat(),
            bl = rawBl.toFloat(),
        )
    }
}

internal fun availableRunIn(edgeLength: Float, r: Float, siblingR: Float): Float {
    if (r <= EPSILON) return 0f
    if (siblingR <= EPSILON) return edgeLength
    return edgeLength * (r / (r + siblingR))
}

internal fun computeCornerParams(
    radius: Float,
    smoothing: Float,
    maxEdgeH: Float,
    maxEdgeV: Float,
): SmoothCornerParams {
    if (!radius.isFinite() || radius <= EPSILON) return SmoothCornerParams.SHARP
    val maxP = min(maxEdgeH, maxEdgeV).toDouble()
    if (!maxP.isFinite() || maxP <= EPSILON) return SmoothCornerParams.SHARP

    val r = min(radius.toDouble(), maxP)
    val s = (if (smoothing.isFinite()) smoothing else DEFAULT_CORNER_SMOOTHING)
        .coerceIn(0f, 1f)
        .toDouble()

    if (s <= EPSILON || r >= maxP - EPSILON) {
        return SmoothCornerParams(
            r = r.toFloat(),
            p = r.toFloat(),
            a = 0f,
            b = 0f,
            c = 0f,
            d = 0f,
            isCircular = true,
            hasArc = true,
            angleBetaDeg = 90f,
            angleAlphaDeg = 0f,
        )
    }

    val p = min((1.0 + s) * r, maxP)
    val halfMaxP = maxP / 2.0
    val angleBeta: Double
    val angleAlpha: Double
    if (r <= halfMaxP) {
        angleBeta = 90.0 * (1.0 - s)
        angleAlpha = 45.0 * s
    } else {
        val changePct = ((r - halfMaxP) / halfMaxP).coerceIn(0.0, 1.0)
        val effectiveS = s * (1.0 - changePct)
        angleBeta = 90.0 * (1.0 - effectiveS)
        angleAlpha = 45.0 * effectiveS
    }

    val angleTheta = (90.0 - angleBeta) / 2.0
    val p3ToP4 = r * tan(degToRad(angleTheta / 2.0))
    val circularSectionLength = sin(degToRad(angleBeta / 2.0)) * r * SQRT2
    val c = p3ToP4 * cos(degToRad(angleAlpha))
    val d = c * tan(degToRad(angleAlpha))
    val b = max(0.0, (p - circularSectionLength - c - d) / 3.0)
    val a = 2.0 * b

    return SmoothCornerParams(
        r = r.toFloat(),
        p = p.toFloat(),
        a = a.toFloat(),
        b = b.toFloat(),
        c = c.toFloat(),
        d = d.toFloat(),
        isCircular = false,
        hasArc = angleBeta > ARC_BETA_THRESHOLD_DEG,
        angleBetaDeg = angleBeta.toFloat(),
        angleAlphaDeg = angleAlpha.toFloat(),
    )
}

/**
 * 向 [SmoothPathSink] 发出 Figma 100% 连续曲率超椭圆路径命令。
 */
internal fun emitSmoothRectPath(
    sink: SmoothPathSink,
    left: Float,
    top: Float,
    right: Float,
    bottom: Float,
    tl: Float,
    tr: Float,
    br: Float,
    bl: Float,
    cornerSmoothing: Float = DEFAULT_CORNER_SMOOTHING,
    // 可选左肩：只改变左边可用长度与顶边。未指定时仍发出完全相同的四角。
    topLeftDrop: Float = 0f,
    startTopEdge: ((SmoothPathSink, Float, Float) -> Unit)? = null,
) {
    if (!left.isFinite() || !top.isFinite() || !right.isFinite() || !bottom.isFinite()) {
        return
    }
    val w = right - left
    val h = bottom - top
    if (w <= 0f || h <= 0f) {
        sink.addRect(left, top, right, bottom)
        return
    }

    val s = (if (cornerSmoothing.isFinite()) cornerSmoothing else DEFAULT_CORNER_SMOOTHING)
        .coerceIn(0f, 1f)
    val scaled = scaleCornerRadii(w, h, tl, tr, br, bl)

    if (scaled.isSharp) {
        sink.addRect(left, top, right, bottom)
        return
    }
    if (s <= EPSILON) {
        sink.addRoundRect(left, top, right, bottom, scaled.tl, scaled.tr, scaled.br, scaled.bl)
        return
    }

    val leftTop = if (startTopEdge == null) top else top + topLeftDrop.coerceIn(0f, h)
    val leftHeight = if (startTopEdge == null) h else bottom - leftTop
    val pTL = computeCornerParams(
        radius = scaled.tl,
        smoothing = s,
        maxEdgeH = availableRunIn(w, scaled.tl, scaled.tr),
        maxEdgeV = availableRunIn(leftHeight, scaled.tl, scaled.bl),
    )
    val pTR = computeCornerParams(
        radius = scaled.tr,
        smoothing = s,
        maxEdgeH = availableRunIn(w, scaled.tr, scaled.tl),
        maxEdgeV = availableRunIn(h, scaled.tr, scaled.br),
    )
    val pBR = computeCornerParams(
        radius = scaled.br,
        smoothing = s,
        maxEdgeH = availableRunIn(w, scaled.br, scaled.bl),
        maxEdgeV = availableRunIn(h, scaled.br, scaled.tr),
    )
    val pBL = computeCornerParams(
        radius = scaled.bl,
        smoothing = s,
        maxEdgeH = availableRunIn(w, scaled.bl, scaled.br),
        maxEdgeV = availableRunIn(leftHeight, scaled.bl, scaled.tl),
    )

    // 从左上角结束点（顶边起点）顺时针出发
    sink.moveTo(left + pTL.p, leftTop)
    startTopEdge?.invoke(sink, left + pTL.p, right - pTR.p)

    // 顶边 -> 右上角
    if (right - pTR.p > left + pTL.p + LINE_EPSILON) {
        sink.lineTo(right - pTR.p, top)
    }
    if (pTR.r > EPSILON) {
        if (pTR.isCircular) {
            sink.arcTo(
                ovalLeft = right - 2f * pTR.r,
                ovalTop = top,
                ovalRight = right,
                ovalBottom = top + 2f * pTR.r,
                startAngleDeg = -90f,
                sweepAngleDeg = 90f,
            )
        } else {
            sink.cubicTo(
                right - (pTR.p - pTR.a),
                top,
                right - (pTR.p - pTR.a - pTR.b),
                top,
                right - (pTR.p - pTR.a - pTR.b - pTR.c),
                top + pTR.d,
            )
            if (pTR.hasArc) {
                val theta = (90f - pTR.angleBetaDeg) * 0.5f
                sink.arcTo(
                    ovalLeft = right - 2f * pTR.r,
                    ovalTop = top,
                    ovalRight = right,
                    ovalBottom = top + 2f * pTR.r,
                    startAngleDeg = -90f + theta,
                    sweepAngleDeg = pTR.angleBetaDeg,
                )
            }
            sink.cubicTo(
                right,
                top + (pTR.p - pTR.a - pTR.b),
                right,
                top + (pTR.p - pTR.a),
                right,
                top + pTR.p,
            )
        }
    }

    // 右边 -> 右下角
    if (bottom - pBR.p > top + pTR.p + LINE_EPSILON) {
        sink.lineTo(right, bottom - pBR.p)
    }
    if (pBR.r > EPSILON) {
        if (pBR.isCircular) {
            sink.arcTo(
                ovalLeft = right - 2f * pBR.r,
                ovalTop = bottom - 2f * pBR.r,
                ovalRight = right,
                ovalBottom = bottom,
                startAngleDeg = 0f,
                sweepAngleDeg = 90f,
            )
        } else {
            sink.cubicTo(
                right,
                bottom - (pBR.p - pBR.a),
                right,
                bottom - (pBR.p - pBR.a - pBR.b),
                right - pBR.d,
                bottom - (pBR.p - pBR.a - pBR.b - pBR.c),
            )
            if (pBR.hasArc) {
                val theta = (90f - pBR.angleBetaDeg) * 0.5f
                sink.arcTo(
                    ovalLeft = right - 2f * pBR.r,
                    ovalTop = bottom - 2f * pBR.r,
                    ovalRight = right,
                    ovalBottom = bottom,
                    startAngleDeg = theta,
                    sweepAngleDeg = pBR.angleBetaDeg,
                )
            }
            sink.cubicTo(
                right - (pBR.p - pBR.a - pBR.b),
                bottom,
                right - (pBR.p - pBR.a),
                bottom,
                right - pBR.p,
                bottom,
            )
        }
    }

    // 底边 -> 左下角
    if (right - pBR.p > left + pBL.p + LINE_EPSILON) {
        sink.lineTo(left + pBL.p, bottom)
    }
    if (pBL.r > EPSILON) {
        if (pBL.isCircular) {
            sink.arcTo(
                ovalLeft = left,
                ovalTop = bottom - 2f * pBL.r,
                ovalRight = left + 2f * pBL.r,
                ovalBottom = bottom,
                startAngleDeg = 90f,
                sweepAngleDeg = 90f,
            )
        } else {
            sink.cubicTo(
                left + (pBL.p - pBL.a),
                bottom,
                left + (pBL.p - pBL.a - pBL.b),
                bottom,
                left + (pBL.p - pBL.a - pBL.b - pBL.c),
                bottom - pBL.d,
            )
            if (pBL.hasArc) {
                val theta = (90f - pBL.angleBetaDeg) * 0.5f
                sink.arcTo(
                    ovalLeft = left,
                    ovalTop = bottom - 2f * pBL.r,
                    ovalRight = left + 2f * pBL.r,
                    ovalBottom = bottom,
                    startAngleDeg = 90f + theta,
                    sweepAngleDeg = pBL.angleBetaDeg,
                )
            }
            sink.cubicTo(
                left,
                bottom - (pBL.p - pBL.a - pBL.b),
                left,
                bottom - (pBL.p - pBL.a),
                left,
                bottom - pBL.p,
            )
        }
    }

    // 左边 -> 左上角
    if (bottom - pBL.p > leftTop + pTL.p + LINE_EPSILON) {
        sink.lineTo(left, leftTop + pTL.p)
    }
    if (pTL.r > EPSILON) {
        if (pTL.isCircular) {
            sink.arcTo(
                ovalLeft = left,
                ovalTop = leftTop,
                ovalRight = left + 2f * pTL.r,
                ovalBottom = leftTop + 2f * pTL.r,
                startAngleDeg = 180f,
                sweepAngleDeg = 90f,
            )
        } else {
            sink.cubicTo(
                left,
                leftTop + (pTL.p - pTL.a),
                left,
                leftTop + (pTL.p - pTL.a - pTL.b),
                left + pTL.d,
                leftTop + (pTL.p - pTL.a - pTL.b - pTL.c),
            )
            if (pTL.hasArc) {
                val theta = (90f - pTL.angleBetaDeg) * 0.5f
                sink.arcTo(
                    ovalLeft = left,
                    ovalTop = leftTop,
                    ovalRight = left + 2f * pTL.r,
                    ovalBottom = leftTop + 2f * pTL.r,
                    startAngleDeg = 180f + theta,
                    sweepAngleDeg = pTL.angleBetaDeg,
                )
            }
            sink.cubicTo(
                left + (pTL.p - pTL.a - pTL.b),
                leftTop,
                left + (pTL.p - pTL.a),
                leftTop,
                left + pTL.p,
                leftTop,
            )
        }
    }

    sink.close()
}

/**
 * 构建与 Dart 端完全同源的 Figma 100% 连续曲率超椭圆 Android [Path]。
 */
internal fun buildSmoothRectPath(
    left: Float,
    top: Float,
    right: Float,
    bottom: Float,
    tl: Float,
    tr: Float,
    br: Float,
    bl: Float,
    cornerSmoothing: Float = DEFAULT_CORNER_SMOOTHING,
): Path {
    val path = Path()
    emitSmoothRectPath(
        sink = AndroidPathSink(path),
        left = left,
        top = top,
        right = right,
        bottom = bottom,
        tl = tl,
        tr = tr,
        br = br,
        bl = bl,
        cornerSmoothing = cornerSmoothing,
    )
    return path
}

internal fun resolveCornerRadii4(cornerRadius: Float, cornerRadii: FloatArray?): FloatArray {
    if (cornerRadii == null) {
        val r = sanitizeRadius(cornerRadius)
        return floatArrayOf(r, r, r, r)
    }
    return when {
        cornerRadii.size == 4 -> floatArrayOf(
            sanitizeRadius(cornerRadii[0]),
            sanitizeRadius(cornerRadii[1]),
            sanitizeRadius(cornerRadii[2]),
            sanitizeRadius(cornerRadii[3]),
        )
        cornerRadii.size >= 8 -> floatArrayOf(
            min(sanitizeRadius(cornerRadii[0]), sanitizeRadius(cornerRadii[1])),
            min(sanitizeRadius(cornerRadii[2]), sanitizeRadius(cornerRadii[3])),
            min(sanitizeRadius(cornerRadii[4]), sanitizeRadius(cornerRadii[5])),
            min(sanitizeRadius(cornerRadii[6]), sanitizeRadius(cornerRadii[7])),
        )
        else -> {
            val r = sanitizeRadius(cornerRadius)
            floatArrayOf(r, r, r, r)
        }
    }
}
