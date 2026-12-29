package com.dshpartner.dshpartner.present

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.drawable.Drawable
import android.util.Log
import kotlin.math.max

/**
 * 立绘装载：解码、量墨迹、算落位。
 *
 * 从视图里拆出来只为一件事——把「解码边长按显示尺寸算」这条不变式单独放一处，
 * 免得以后有人在视图里另起一条解码路径又把它放大回去（旧壳发虚的根因）。
 *
 * ## 量哪张画哪张
 *
 * 墨迹一律在**将要画出去的那张位图**上量。旧实现优先量静态头像、再把量出来的尺寸套到
 * 动画帧上：头像只要带一点不透明底或顶行不透明，识别就会退化成整帧，立绘在真机上缩成
 * 全身小图标（实测只占卡宽的一半）。
 */
internal class SpeakCardFigureLoader(
    private val context: Context,
    private val slotPlayer: PartnerSlotPlayer,
) {

    /** 一次装载的结果。bitmap 为 null 表示这张卡没有可用立绘。 */
    class Loaded(
        val bitmap: Bitmap?,
        val ink: SpeakCardFigureInk,
        val placement: SpeakCardFigurePlacement,
        val animation: Drawable? = null,
    )

    /**
     * 装载立绘并量出四个输入量。
     *
     * 解码边长按显示尺寸算（`min(帧宽, ceil(帧宽 x S x density))`），解码后不再放大。
     * 动画优先、静态帧兜底；动画快照量不出墨迹（首帧未就绪或整帧透明）时改用静态帧；
     * 两者都量不出墨迹就不画立绘。
     */
    fun load(
        animPath: String?,
        pinned: Boolean,
        verifiedPack: String?,
        stillPath: String?,
        declaredBaselineY: Float?,
        box: SpeakCardFigureBox,
        figureLeftDp: Float,
        notchDepthDp: Float,
        density: Float,
        seedInk: SpeakCardFigureInk,
        seedPlacement: SpeakCardFigurePlacement,
    ): Loaded {
        val identity = PartnerHostService.instance?.latestSnapshot()
        val pack = if (pinned) verifiedPack else WakePortrait.from(context, identity).pack
        if (pack.isNullOrBlank()) {
            slotPlayer.stopCurrent()
            return Loaded(null, seedInk, seedPlacement)
        }
        fun withinPack(path: String?): String? {
            val root = java.io.File(context.filesDir, "pets/$pack")
            return path?.takeIf { value ->
                value.startsWith(root.absolutePath + "/") &&
                    runCatching { java.io.File(value).canonicalPath == value }.getOrDefault(false)
            }
        }
        val useAnim = withinPack(animPath)
        val useStill = withinPack(stillPath)
        val safeDensity = if (density > 0f) density else 1f

        // 第一趟按较大的边长解码：兜底墨迹是整帧，S 会偏小；边长给足才量得准，
        // 也免得第二趟解出来的位图比第一趟还小。
        val firstPassPx = max(seedPlacement.decodeTargetPx, FIRST_PASS_MIN_PX)
        // 只读当前人物的已安装动作；不随 APK 携带、下载或改写角色美术。
        val animate = android.os.Build.VERSION.SDK_INT >= 28 && android.animation.ValueAnimator.areAnimatorsEnabled() &&
            context.getSystemService(android.os.PowerManager::class.java)?.isPowerSaveMode != true
        val repeats = if (pinned) 2 else null
        if (android.os.Build.VERSION.SDK_INT >= 28) {
            val id = pack
            val root = java.io.File(context.filesDir, "pets/$id")
            val explicit = listOfNotNull(useAnim, useStill).firstOrNull { it.contains("/pets/") }
            val own = explicit == null || explicit.contains("/pets/$id/")
            val laptop = id == "gemini" && own
            val slot = if (laptop) "executing" else "speaking"
            val preferred = java.io.File(root, "slots/$slot.webp").takeIf {
                own && it.isFile && runCatching { it.canonicalFile == it }.getOrDefault(false)
            }
            if (laptop && preferred != null) {
                val selected = runCatching {
                    // 利用项目的有界字节缓存，仅保留选段压缩数据。改包即换键；不写入文件。
                    require(preferred.canonicalFile == java.io.File(root.canonicalFile, "slots/executing.webp") && preferred.length() == 1_940_682L)
                    val openStream = { requireNotNull(GeminiLaptopLoop.select(preferred.readBytes())).inputStream() }
                    val assetName = "card:gemini:work:" + preferred.lastModified()
                    val ink = SpeakCardFigureInk(360, 360, 82, 277, 41, 228)
                    val place = SpeakCardGeometry.figurePlacement(
                        ink, box, figureLeftDp, notchDepthDp, safeDensity,
                    )
                    if (animate) {
                        val playback = PartnerAnimatedImage.decode(openStream, assetName, repeatCount = repeats)
                        require(playback is PartnerAnimatedImage.AnimatedPlayback.Animated)
                        playback.drawable.stop() // 在 MotionView 确实可见时再播。
                        Loaded(null, ink, place, playback.drawable)
                    } else {
                        val bytes = PartnerAnimatedImage.bytesOf(openStream, assetName)
                        val poster = requireNotNull(BitmapFactory.decodeByteArray(bytes, 0, bytes.size))
                        Loaded(poster, ink, place)
                    }
                }.getOrNull()
                if (selected != null) return selected
            }
            if (animate) for (path in listOfNotNull(preferred?.absolutePath, useAnim).distinct()) {
                if (runCatching { slotPlayer.play(SLOT, path, firstPassPx, repeatCount = repeats) }.getOrNull() != true) continue
                val animated = (slotPlayer.lastResult as? PartnerAnimatedImage.AnimatedPlayback.Animated)
                    ?.drawable ?: continue
                val w = animated.intrinsicWidth
                val h = animated.intrinsicHeight
                if (w <= 0 || h <= 0) continue
                val ink = drawableToBitmap(animated)?.let { first ->
                    try { inkOf(first, declaredBaselineY) } finally { first.recycle() }
                } ?: SpeakCardFigureInk.fullFrame(w, h)
                return Loaded(null, ink, SpeakCardGeometry.figurePlacement(
                    ink, box, figureLeftDp, notchDepthDp, safeDensity,
                ), animated)
            }
        }
        slotPlayer.stopCurrent()
        val still = useStill?.takeIf { it.isNotBlank() } ?: useAnim ?: return Loaded(null, seedInk, seedPlacement)
        var bitmap = decodeStillBitmap(still, firstPassPx) ?: return Loaded(null, seedInk, seedPlacement)
        var ink = inkOf(bitmap, declaredBaselineY) ?: run {
            bitmap.recycle()
            return Loaded(null, seedInk, seedPlacement)
        }
        var placement = SpeakCardGeometry.figurePlacement(
            ink = ink,
            box = box,
            figureLeftDp = figureLeftDp,
            notchDepthDp = notchDepthDp,
            density = safeDensity,
        )

        // 第二趟：真墨迹算出的落位要的边长比手上这张大，就按正确边长重解一次。
        // 只重解一次——解码后不再放大是这条路径的唯一不变式。
        if (placement.decodeTargetPx > bitmap.width) {
            val better = decodeStillBitmap(still, placement.decodeTargetPx)
            val betterInk = better?.let { inkOf(it, declaredBaselineY) }
            if (better != null && betterInk != null) {
                bitmap.recycle()
                bitmap = better
                ink = betterInk
                placement = SpeakCardGeometry.figurePlacement(
                    ink = ink,
                    box = box,
                    figureLeftDp = figureLeftDp,
                    notchDepthDp = notchDepthDp,
                    density = safeDensity,
                )
            } else {
                better?.recycle()
            }
        }

        return Loaded(bitmap, ink, placement)
    }

    /** 解码成位图；解不出来返回 null（卡片照常画，只是没有立绘）。 */
    private fun decodeStillBitmap(stillPath: String, targetPx: Int): Bitmap? = try {
        // 必须取得可读的独立软件位图，不能在软件 Canvas 上绘制硬件 drawable。
        val options = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        PartnerPackFiles.open(context, stillPath).use { BitmapFactory.decodeStream(it, null, options) }
        val edge = max(options.outWidth, options.outHeight)
        options.inJustDecodeBounds = false
        while (edge / (2 * options.inSampleSize.coerceAtLeast(1)) >= targetPx) {
            options.inSampleSize = options.inSampleSize.coerceAtLeast(1) * 2
        }
        PartnerPackFiles.open(context, stillPath).use { BitmapFactory.decodeStream(it, null, options) }
    } catch (error: Throwable) {
        Log.w(TAG, "still decode failed: " + error.javaClass.simpleName)
        null
    }

    /** 逐像素取 alpha 再交给纯 Kotlin 的墨迹识别；量不出墨迹返回 null（不画立绘）。 */
    private fun inkOf(bitmap: Bitmap, declaredBaselineY: Float?): SpeakCardFigureInk? {
        val size = bitmap.width * bitmap.height
        if (size <= 0) return null
        val pixels = IntArray(size)
        try {
            bitmap.getPixels(pixels, 0, bitmap.width, 0, 0, bitmap.width, bitmap.height)
        } catch (error: Throwable) {
            Log.w(TAG, "getPixels failed: " + error.javaClass.simpleName)
            return null
        }
        val alpha = IntArray(size)
        for (i in 0 until size) {
            alpha[i] = (pixels[i] ushr 24) and 0xFF
        }
        val frame = try {
            SpeakCardInk.scanFrame(
                alpha = alpha,
                width = bitmap.width,
                height = bitmap.height,
                declaredBaselineY = declaredBaselineY,
            )
        } catch (error: Throwable) {
            Log.w(TAG, "scanFrame failed: " + error.javaClass.simpleName)
            null
        }
        return frame?.let { SpeakCardInk.toFigureInk(it, bitmap.width, bitmap.height) }
    }

    private fun drawableToBitmap(drawable: Drawable): Bitmap? {
        val w = drawable.intrinsicWidth
        val h = drawable.intrinsicHeight
        if (w <= 0 || h <= 0) return null
        return try {
            val bitmap = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
            drawable.setBounds(0, 0, w, h)
            drawable.draw(Canvas(bitmap))
            bitmap
        } catch (error: Throwable) {
            Log.w(TAG, "drawable->bitmap failed: " + error.javaClass.simpleName)
            null
        }
    }

    private companion object {
        const val TAG = "SpeakCardFigure"
        const val SLOT = "speak:figure"

        /** 第一趟解码的最小边长：太小会让量出的墨迹撑不起按盒宽定的缩放。 */
        const val FIRST_PASS_MIN_PX = 512
    }
}
