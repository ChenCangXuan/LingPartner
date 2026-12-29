package com.dshpartner.dshpartner.present

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.drawable.BitmapDrawable
import java.io.InputStream
import kotlin.math.max

/** Same-character last resort. Never open another pack to fill an empty slot. */
internal object OverlayPortrait {
    fun decodeBitmap(open: () -> InputStream, target: Int = 384, trim: Boolean = false): Bitmap? = try {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        open().use { BitmapFactory.decodeStream(it, null, bounds) }
        val size = max(bounds.outHeight, bounds.outWidth)
        val shortSide = minOf(bounds.outHeight, bounds.outWidth)
        if (size !in 2..8192 || shortSide < 2) null else {
            var sample = 1
            while (size / (sample * 2) >= target.coerceAtLeast(64)) sample *= 2
            val options = BitmapFactory.Options().apply { inSampleSize = sample }
            open().use { BitmapFactory.decodeStream(it, null, options) }?.let { bitmap ->
                val bounds = artBounds(bitmap)
                if (bounds == null) {
                    bitmap.recycle()
                    null
                } else if (trim && (bounds.width() != bitmap.width || bounds.height() != bitmap.height)) {
                    val art = Bitmap.createBitmap(bitmap, bounds.left, bounds.top, bounds.width(), bounds.height())
                    if (art !== bitmap) bitmap.recycle()
                    art
                } else bitmap
            }
        }
    } catch (_: Exception) {
        null
    }

    private fun artBounds(bitmap: Bitmap): android.graphics.Rect? {
        if (!bitmap.hasAlpha()) return android.graphics.Rect(0, 0, bitmap.width, bitmap.height)
        val row = IntArray(bitmap.width)
        var left = bitmap.width
        var right = -1
        var top = bitmap.height
        var bottom = -1
        var inkPixels = 0
        for (y in 0 until bitmap.height) {
            bitmap.getPixels(row, 0, bitmap.width, 0, y, bitmap.width, 1)
            for (x in row.indices) if (row[x] ushr 24 > 16) {
                inkPixels++
                left = minOf(left, x)
                right = maxOf(right, x)
                top = minOf(top, y)
                bottom = maxOf(bottom, y)
            }
        }
        if (right < left || bottom < top || inkPixels < maxOf(4, bitmap.width * bitmap.height / 500)) return null
        // Keep the visible antialiased outline around the strong pixel bounds.
        return android.graphics.Rect(
            maxOf(0, left - 2), maxOf(0, top - 2),
            minOf(bitmap.width, right + 3), minOf(bitmap.height, bottom + 3),
        )
    }

    // 只有实际回退到首字时才标记，不能用包名或缺失的头像路径判断。
    class LetterDrawable(context: Context, bitmap: Bitmap) : BitmapDrawable(context.resources, bitmap)

    fun letterDrawable(context: Context, snapshot: PresentSnapshot?) =
        LetterDrawable(context, letterBitmap(context, snapshot))

    fun letterBitmap(context: Context, snapshot: PresentSnapshot?): Bitmap {
        val palette = HadesDialogStyle.resolvePalette(snapshot?.themeColors.orEmpty())
        // 48dp 触区内留 4dp 呼吸边，投影也留在位图内，贴边时不会被裁掉。
        val bitmap = Bitmap.createBitmap(192, 192, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = palette.nameplateBg
            setShadowLayer(8f, 0f, 3f, palette.shadowColor)
        }
        canvas.drawCircle(96f, 96f, 80f, paint)
        paint.clearShadowLayer()
        paint.style = Paint.Style.STROKE
        paint.strokeWidth = 3f
        paint.color = palette.borderColor
        canvas.drawCircle(96f, 96f, 78.5f, paint)

        val name = snapshot?.displayName?.trim()?.takeIf { it.isNotEmpty() } ?: "伙伴"
        val glyph = name.substring(0, Character.charCount(name.codePointAt(0)))
        paint.style = Paint.Style.FILL
        paint.color = palette.textPrimary
        paint.textAlign = Paint.Align.CENTER
        paint.textSize = 72f
        paint.typeface = PartnerFonts.sansMedium(context)
        canvas.drawText(glyph, 96f, 96f - (paint.ascent() + paint.descent()) / 2, paint)
        return bitmap
    }
}
