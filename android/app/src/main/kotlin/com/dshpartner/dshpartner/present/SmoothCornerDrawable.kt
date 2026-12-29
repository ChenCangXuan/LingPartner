package com.dshpartner.dshpartner.present

import android.graphics.Canvas
import android.graphics.Color
import android.graphics.ColorFilter
import android.graphics.Outline
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PixelFormat
import android.graphics.Rect
import android.graphics.drawable.Drawable
import android.os.Build
import kotlin.math.max
import kotlin.math.min

private const val API_LEVEL_R: Int = 30

/**
 * 轮廓输出汇槽（零 Android 框架依赖，用于纯 JVM 单测验证 API 26–29 与 API 30+ 兜底路径）。
 */
internal interface SmoothOutlineTarget {
    fun setEmpty()
    fun setRect(left: Int, top: Int, right: Int, bottom: Int)
    fun setRoundRect(left: Int, top: Int, right: Int, bottom: Int, radius: Float)
    fun setPath()
    fun setConvexPath()
    fun setAlpha(alpha: Float)
}

internal fun adjustRadiusForInset(radius: Float, inset: Float): Float {
    val r = sanitizeRadius(radius)
    if (r <= 0f) return 0f
    return max(0f, r - inset)
}

internal fun modulateColorAlpha(color: Int, drawableAlpha: Int): Int {
    val baseAlpha = (color ushr 24) and 0xFF
    val clamped = drawableAlpha.coerceIn(0, 255)
    val effectiveAlpha = (baseAlpha * clamped + 127) / 255
    return (color and 0x00FFFFFF) or (effectiveAlpha shl 24)
}

/**
 * 跨 Android 8–15 的安全轮廓分发：
 * - 空尺寸调用 `setEmpty()`；
 * - 直角直接 `setRect()`；
 * - API 30+（Android 11+）调用 `setPath()`，异常时回退 `setRoundRect()`；
 * - API 26–29（Android 8–10）在 `try/catch` 中调用 `setConvexPath()`，若因浮点凸性判定失败抛异常，
 *   立即安全回退 `setRoundRect()`，确保全版本零崩溃。
 */
internal fun applySmoothOutline(
    sdkInt: Int,
    left: Int,
    top: Int,
    right: Int,
    bottom: Int,
    scaledRadii: ScaledCornerRadii,
    outlineAlpha: Float,
    target: SmoothOutlineTarget,
) {
    val width = right - left
    val height = bottom - top
    if (width <= 0 || height <= 0) {
        target.setEmpty()
        target.setAlpha(0f)
        return
    }
    val clampedAlpha = outlineAlpha.coerceIn(0f, 1f)
    val maxHalf = min(width, height) * 0.5f
    val fallbackRadius = (
        (scaledRadii.tl + scaledRadii.tr + scaledRadii.br + scaledRadii.bl) * 0.25f
    ).coerceIn(0f, maxHalf)

    if (scaledRadii.isSharp) {
        target.setRect(left, top, right, bottom)
    } else if (sdkInt >= API_LEVEL_R) {
        try {
            target.setPath()
        } catch (_: Throwable) {
            target.setRoundRect(left, top, right, bottom, fallbackRadius)
        }
    } else {
        try {
            target.setConvexPath()
        } catch (_: Throwable) {
            target.setRoundRect(left, top, right, bottom, fallbackRadius)
        }
    }
    target.setAlpha(clampedAlpha)
}

/**
 * 具备 Figma 100% 平滑超椭圆圆角、可选细描边与全版本安全阴影轮廓的 Android [Drawable]。
 */
internal class SmoothCornerDrawable(
    fillColor: Int = Color.TRANSPARENT,
    strokeColor: Int = Color.TRANSPARENT,
    strokeWidthPx: Float = 0f,
    cornerRadius: Float = 0f,
    cornerRadii: FloatArray? = null,
    cornerSmoothing: Float = DEFAULT_CORNER_SMOOTHING,
) : Drawable() {

    private val fillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
    }
    private val strokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeJoin = Paint.Join.ROUND
    }

    private val fillPath = Path()
    private val strokePath = Path()
    private val fillSink = AndroidPathSink(fillPath)
    private val strokeSink = AndroidPathSink(strokePath)

    private var radii4: FloatArray = resolveCornerRadii4(cornerRadius, cornerRadii)
    private var drawableAlpha: Int = 255
    private var pathsDirty: Boolean = true
    private var hasStrokePath: Boolean = false
    private var lastScaledRadii: ScaledCornerRadii = ScaledCornerRadii(0f, 0f, 0f, 0f)

    var fillColor: Int = fillColor
        set(value) {
            if (field != value) {
                field = value
                syncPaintColors()
                invalidateSelf()
            }
        }

    var strokeColor: Int = strokeColor
        set(value) {
            if (field != value) {
                field = value
                syncPaintColors()
                invalidateSelf()
            }
        }

    var strokeWidthPx: Float = sanitizeRadius(strokeWidthPx)
        set(value) {
            val sanitized = sanitizeRadius(value)
            if (field != sanitized) {
                field = sanitized
                strokePaint.strokeWidth = sanitized
                pathsDirty = true
                invalidateSelf()
            }
        }

    var cornerSmoothing: Float = (if (cornerSmoothing.isFinite()) cornerSmoothing else DEFAULT_CORNER_SMOOTHING)
        .coerceIn(0f, 1f)
        set(value) {
            val clamped = (if (value.isFinite()) value else DEFAULT_CORNER_SMOOTHING).coerceIn(0f, 1f)
            if (field != clamped) {
                field = clamped
                pathsDirty = true
                invalidateSelf()
            }
        }

    var cornerRadius: Float
        get() = radii4[0]
        set(value) {
            val r = sanitizeRadius(value)
            radii4 = floatArrayOf(r, r, r, r)
            pathsDirty = true
            invalidateSelf()
        }

    /**
     * 四角独立半径：支持 4 元 `[tl, tr, br, bl]` 或 8 元 `[tlX, tlY, trX, trY, brX, brY, blX, blY]`。
     * 读取时返回 4 元 `[tl, tr, br, bl]` 副本。
     */
    var cornerRadii: FloatArray
        get() = radii4.copyOf()
        set(value) {
            radii4 = resolveCornerRadii4(0f, value)
            pathsDirty = true
            invalidateSelf()
        }

    init {
        strokePaint.strokeWidth = this.strokeWidthPx
        syncPaintColors()
    }

    fun setCornerRadii(topLeft: Float, topRight: Float, bottomRight: Float, bottomLeft: Float) {
        radii4 = floatArrayOf(
            sanitizeRadius(topLeft),
            sanitizeRadius(topRight),
            sanitizeRadius(bottomRight),
            sanitizeRadius(bottomLeft),
        )
        pathsDirty = true
        invalidateSelf()
    }

    override fun onBoundsChange(bounds: Rect) {
        super.onBoundsChange(bounds)
        pathsDirty = true
    }

    override fun draw(canvas: Canvas) {
        val b = bounds
        if (b.isEmpty) return
        ensurePaths(b)

        val effectiveFill = modulateColorAlpha(fillColor, drawableAlpha)
        if (((effectiveFill ushr 24) and 0xFF) > 0) {
            canvas.drawPath(fillPath, fillPaint)
        }
        val effectiveStroke = modulateColorAlpha(strokeColor, drawableAlpha)
        if (hasStrokePath && strokeWidthPx > 0f && ((effectiveStroke ushr 24) and 0xFF) > 0) {
            canvas.drawPath(strokePath, strokePaint)
        }
    }

    override fun getOutline(outline: Outline) {
        val b = bounds
        if (b.isEmpty) {
            outline.setEmpty()
            outline.alpha = 0f
            return
        }
        ensurePaths(b)
        val effectiveFillAlpha = ((modulateColorAlpha(fillColor, drawableAlpha) ushr 24) and 0xFF) / 255f
        applySmoothOutline(
            sdkInt = Build.VERSION.SDK_INT,
            left = b.left,
            top = b.top,
            right = b.right,
            bottom = b.bottom,
            scaledRadii = lastScaledRadii,
            outlineAlpha = effectiveFillAlpha,
            target = object : SmoothOutlineTarget {
                override fun setEmpty() {
                    outline.setEmpty()
                }

                override fun setRect(left: Int, top: Int, right: Int, bottom: Int) {
                    outline.setRect(left, top, right, bottom)
                }

                override fun setRoundRect(left: Int, top: Int, right: Int, bottom: Int, radius: Float) {
                    outline.setRoundRect(left, top, right, bottom, radius)
                }

                override fun setPath() {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                        outline.setPath(fillPath)
                    } else {
                        @Suppress("DEPRECATION")
                        outline.setConvexPath(fillPath)
                    }
                }

                override fun setConvexPath() {
                    @Suppress("DEPRECATION")
                    outline.setConvexPath(fillPath)
                }

                override fun setAlpha(alpha: Float) {
                    outline.alpha = alpha
                }
            },
        )
    }

    override fun setAlpha(alpha: Int) {
        val clamped = alpha.coerceIn(0, 255)
        if (drawableAlpha != clamped) {
            drawableAlpha = clamped
            syncPaintColors()
            invalidateSelf()
        }
    }

    override fun getAlpha(): Int = drawableAlpha

    override fun setColorFilter(colorFilter: ColorFilter?) {
        fillPaint.colorFilter = colorFilter
        strokePaint.colorFilter = colorFilter
        invalidateSelf()
    }

    @Deprecated("Deprecated in Android Drawable")
    override fun getOpacity(): Int = PixelFormat.TRANSLUCENT

    private fun syncPaintColors() {
        fillPaint.color = modulateColorAlpha(fillColor, drawableAlpha)
        strokePaint.color = modulateColorAlpha(strokeColor, drawableAlpha)
    }

    private fun ensurePaths(b: Rect) {
        if (!pathsDirty) return
        pathsDirty = false

        val left = b.left.toFloat()
        val top = b.top.toFloat()
        val right = b.right.toFloat()
        val bottom = b.bottom.toFloat()
        val w = right - left
        val h = bottom - top

        lastScaledRadii = scaleCornerRadii(w, h, radii4[0], radii4[1], radii4[2], radii4[3])
        fillPath.reset()
        emitSmoothRectPath(
            sink = fillSink,
            left = left,
            top = top,
            right = right,
            bottom = bottom,
            tl = radii4[0],
            tr = radii4[1],
            br = radii4[2],
            bl = radii4[3],
            cornerSmoothing = cornerSmoothing,
        )

        strokePath.reset()
        val inset = strokeWidthPx * 0.5f
        if (strokeWidthPx > 0f && w > strokeWidthPx && h > strokeWidthPx) {
            emitSmoothRectPath(
                sink = strokeSink,
                left = left + inset,
                top = top + inset,
                right = right - inset,
                bottom = bottom - inset,
                tl = adjustRadiusForInset(radii4[0], inset),
                tr = adjustRadiusForInset(radii4[1], inset),
                br = adjustRadiusForInset(radii4[2], inset),
                bl = adjustRadiusForInset(radii4[3], inset),
                cornerSmoothing = cornerSmoothing,
            )
            hasStrokePath = true
        } else {
            hasStrokePath = false
        }
    }
}
