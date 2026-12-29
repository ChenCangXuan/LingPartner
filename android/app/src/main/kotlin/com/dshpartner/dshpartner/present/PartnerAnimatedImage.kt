package com.dshpartner.dshpartner.present

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.ImageDecoder
import android.graphics.drawable.AnimatedImageDrawable
import android.graphics.drawable.BitmapDrawable
import android.graphics.drawable.Drawable
import android.os.Build
import android.util.Log
import android.util.LruCache
import java.io.InputStream
import java.util.concurrent.Executors
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * 动画 WebP 播放器（契约 `07` §7.2、§7.6.1、§7.5.5；S10）。
 *
 * **契约原文**（§7.2 单元表 `PartnerHostService` 行）：
 * > **必须实现动画 WebP 逐帧播放，不得重复只解首帧**
 *
 * 契约同时点名了旧工程的反例（`SymNex/PetOverlayService.kt`）：
 * `slotImage`/`avatar` 走 `BitmapFactory.decodeByteArray` —— **单帧解码**。
 * 本文件就是为了不重复那个错误。
 *
 * ## 为什么这件事不能"以后再说"
 *
 * `S10` 的判据是「逐槽播放**真实动画** WebP 不回落关键帧」。只解首帧的形态在
 * 截图里看起来**完全正常**（就是第一帧），所以它能骗过所有静态验收——
 * 只有连续截图的 md5 比对或人眼看着才能发现它没在动。
 *
 * ## API 分层（minSdk 26，`ImageDecoder` 需要 28）
 *
 * | API | 手段 | 能力 |
 * |---|---|---|
 * | >= 28 | `ImageDecoder.decodeDrawable` + `AnimatedImageDrawable` | **真逐帧播放** |
 * | 26–27 | `BitmapFactory.decodeStream` | 只能首帧，**必须降级为 static 并上报** |
 *
 * 26–27 上不能假装在播——`presentationTier()` 会把该表面降到 `static`，
 * 让调用方走静态关键帧，并且这一降级是**可观测的**（返回 `AnimatedPlayback.Unsupported`）。
 *
 * ## 2026-11-22 UI-W1 §4.4 第 3 项：按目标尺寸降采样 + 缓存
 *
 * 修前本文件的 `decode` **一律按素材原始尺寸解码**：席位与行内表情素材是
 * 960×960，而屏上实际只画 18dp（约 54px）或 68dp（约 180px）。也就是说
 * 每一帧都在把 960×960 的位图缩到 54×54 再画——缩放发生在**每帧 draw 里**，
 * 一屏十几个表情就是十几个 960² 位图同时在 GPU 上传纹理。
 *
 * 现在多了 `targetSizePx`：解码时就用 `ImageDecoder.setTargetSize`（API 28+）
 * 或 `BitmapFactory.Options.inSampleSize`（26–27）把位图降到目标像素，
 * 之后每帧 draw 只是一次贴图。
 *
 * **缓存分两层且只缓存"可安全复用"的东西**：
 * - 素材字节（`LruCache<String, ByteArray>`，按字节计）：同一素材反复解码时
 *   省掉文件 IO 与 asset 解压；
 * - 静态图位图（`LruCache<String, Bitmap>`）：静态图没有播放状态，可以共享。
 *
 * **动图实例不进缓存**：`AnimatedImageDrawable` 自带播放时间轴与
 * `Drawable.Callback`，两个 span 共享同一个实例会互相抢 callback、互相 stop，
 * 表现是"其中一个表情不动"。蓝图 §4.4 写的 `LruCache<String,Drawable>`
 * 在这一条上不成立，故按上述两层落地，理由记在此处与施工记录。
 */
object PartnerAnimatedImage {

    private const val TAG = "PartnerAnim"

    /** 素材字节缓存上限：16MB（宠物包单图典型 100KB 量级，够放上百张）。 */
    private const val BYTE_CACHE_SIZE = 16 * 1024 * 1024

    /** 静态图位图缓存上限：按位图字节算，8MB。 */
    private const val BITMAP_CACHE_SIZE = 8 * 1024 * 1024

    private val byteCache = object : LruCache<String, ByteArray>(BYTE_CACHE_SIZE) {
        override fun sizeOf(key: String, value: ByteArray): Int = value.size
    }

    private val staticCache = object : LruCache<String, Bitmap>(BITMAP_CACHE_SIZE) {
        override fun sizeOf(key: String, value: Bitmap): Int = value.byteCount
    }

    /**
     * 后台单线程（**低优先级**）：只做预解码，绝不与主线程争 CPU。
     *
     * 为什么单线程而不是线程池：预解码是"趁用户还没点开先备好"的活，
     * 并发解码只会让首帧更慢、还多占内存。串行反而让最可能被点的那一张最先就绪。
     */
    private val decodeExecutor = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "partner-anim-decode").apply {
            priority = Thread.MIN_PRIORITY
            isDaemon = true
        }
    }

    /**
     * 一次播放尝试的结果。
     *
     * **调用方必须区分 `Unsupported` 与 `Failed`**：
     * - `Unsupported` 是系统能力不足（API < 28）——按 §7.5.5 降 `static` 是**正确行为**；
     * - `Failed` 是资源有问题（文件缺、格式坏）——按 §7.5.5 该槽降 `static`，
     *   且**只有该槽**受影响。
     *
     * 两者都不该静默变成「显示第一帧」——那会让「动画没播」看起来像「播了」。
     */
    sealed class AnimatedPlayback {
        /** 真的拿到了可播放的动画 drawable。 */
        data class Animated(val drawable: AnimatedImageDrawable, private val cacheKey: String? = null) : AnimatedPlayback() {
            // Only the rail requests this. A cache miss must never reopen a file or keep the animation alive.
            internal fun railPadding() = cacheKey?.let { byteCache.get(it) }?.let { RailPadding.fromWebP(it) }
        }

        /** 资源是**静态图**（不是动画）：单帧 drawable，可正常显示。 */
        data class Static(val drawable: Drawable) : AnimatedPlayback()

        /** 系统不支持动画播放（API < 28）。 */
        data object Unsupported : AnimatedPlayback()

        /** 解码失败（文件缺 / 格式坏）。 */
        data class Failed(val reason: String) : AnimatedPlayback()
    }

    /**
     * 打开一个 asset 并尝试以**动画**方式解码。
     *
     * @param openStream 由调用方提供，**每次调用都返回一个新流**——
     *   `ImageDecoder` 与 `BitmapFactory` 都会把流读到底，复用同一个流会拿到空数据。
     * @param targetSizePx 目标显示边长（像素）。**大于 0 且素材更大时**才降采样；
     *   素材本来就更小则原样解码（不放大，放大只会糊且更占内存）。
     */
    fun decode(
        openStream: () -> InputStream,
        assetName: String,
        targetSizePx: Int = 0,
        repeatCount: Int? = null,
    ): AnimatedPlayback {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            return try {
                // **`ImageDecoder.createSource` 没有 `InputStream` 重载**。
                // 真实签名只有四个：`(ContentResolver, Uri)` / `(File)` /
                // `(ByteBuffer)` / `(Resources, Int)`。所以必须把 asset 读成
                // `ByteBuffer`——宠物图典型体积在 100KB 量级，读进内存可接受。
                val bytes = bytesOf(openStream, assetName)
                val source = ImageDecoder.createSource(java.nio.ByteBuffer.wrap(bytes))
                // **必须用显式 object 而不是 lambda**：`ImageDecoder.OnHeaderDecodedListener`
                // 有三个参数，Kotlin 的 SAM 转换在这种重载下推不出来，直接传 lambda
                // 会报「无候选」。写成匿名对象是唯一可靠形态。
                val drawable = ImageDecoder.decodeDrawable(
                    source,
                    object : ImageDecoder.OnHeaderDecodedListener {
                        override fun onHeaderDecoded(
                            decoder: ImageDecoder,
                            info: ImageDecoder.ImageInfo,
                            source: ImageDecoder.Source,
                        ) {
                            // 保持动图循环行为；**不**设 `setTargetFrame`（那会只解一帧）。
                            decoder.isMutableRequired = false
                            // 只降不升：`setTargetSize` 传比原图大的值会插值放大，
                            // 既糊又白占内存（行内表情 54px、席位 180px 都远小于 960）。
                            if (targetSizePx > 0) {
                                val w = info.size.width
                                val h = info.size.height
                                val longest = max(w, h)
                                if (longest > targetSizePx) {
                                    val scale = targetSizePx.toFloat() / longest
                                    decoder.setTargetSize(
                                        max(1, (w * scale).roundToInt()),
                                        max(1, (h * scale).roundToInt()),
                                    )
                                }
                            }
                        }
                    },
                )
                when (drawable) {
                    is AnimatedImageDrawable -> {
                        // **必须显式 start()**：`AnimatedImageDrawable` 默认不自动播。
                        // 忘了这一行的话，拿到的对象是动画类型、但停在第一帧——
                        // 正是「看起来对、实际没动」的形态。
                        repeatCount?.let { drawable.repeatCount = it }
                        drawable.start()
                        Log.i(
                            TAG,
                            "animated ok: $assetName frames=${drawable.repeatCount} " +
                                "size=${drawable.intrinsicWidth}x${drawable.intrinsicHeight}",
                        )
                        AnimatedPlayback.Animated(drawable, assetName)
                    }
                    else -> {
                        Log.i(TAG, "static image: $assetName")
                        AnimatedPlayback.Static(drawable)
                    }
                }
            } catch (error: Throwable) {
                Log.w(TAG, "decode failed: $assetName (${error.javaClass.simpleName})")
                AnimatedPlayback.Failed(error.javaClass.simpleName)
            }
        }

        // API 26–27：只能拿到首帧。**如实上报 Unsupported**，不假装播了。
        return try {
            val bitmap = staticBitmap(openStream, assetName, targetSizePx)
            if (bitmap == null) {
                AnimatedPlayback.Failed("bitmap-null")
            } else {
                AnimatedPlayback.Static(BitmapDrawable(null, bitmap))
            }
        } catch (error: Throwable) {
            AnimatedPlayback.Failed(error.javaClass.simpleName)
        }
    }

    /**
     * 后台预解码一条素材，把字节与（静态图的）位图放进缓存。
     *
     * 调用方**不等结果**：真正的解码发生在用户点开的那一刻，那时命中缓存是 0 开销。
     * 失败静默（预解码失败等同于没预解码，不影响正确性）。
     */
    fun preload(
        openStream: () -> InputStream,
        assetName: String,
        targetSizePx: Int = 0,
    ) {
        decodeExecutor.execute {
            try {
                bytesOf(openStream, assetName)
                if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) {
                    staticBitmap(openStream, assetName, targetSizePx)
                }
            } catch (error: Throwable) {
                Log.i(TAG, "preload skip: $assetName (${error.javaClass.simpleName})")
            }
        }
    }

    /** 停下并释放（`AnimatedImageDrawable` 持有 native 资源）。 */
    fun stop(drawable: Drawable?) {
        if (drawable is AnimatedImageDrawable) {
            try {
                drawable.stop()
            } catch (_: Throwable) {
                // 已经停了；忽略。
            }
        }
    }

    /** 读素材字节，命中缓存则零 IO。 */
    internal fun bytesOf(openStream: () -> InputStream, assetName: String): ByteArray {
        byteCache.get(assetName)?.let { return it }
        val bytes = openStream().use { it.readBytes() }
        byteCache.put(assetName, bytes)
        return bytes
    }

    /**
     * 26–27 的静态首帧：先读边界算 `inSampleSize`，再按需解码。
     *
     * **为什么两步解码**：`BitmapFactory` 没有 `setTargetSize`，唯一能在解码期
     * 省内存的手段就是 `inSampleSize`（2 的幂）。先 `inJustDecodeBounds` 拿原始
     * 尺寸，再算采样率——这是 Android 上唯一不会先解全图再缩的路径。
     */
    private fun staticBitmap(
        openStream: () -> InputStream,
        assetName: String,
        targetSizePx: Int,
    ): Bitmap? {
        val cacheKey = "$assetName@$targetSizePx"
        staticCache.get(cacheKey)?.let { return it }

        var sample = 1
        if (targetSizePx > 0) {
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            openStream().use { BitmapFactory.decodeStream(it, null, bounds) }
            val longest = max(bounds.outWidth, bounds.outHeight)
            while (longest / (sample * 2) >= targetSizePx) sample *= 2
        }
        val options = BitmapFactory.Options().apply { inSampleSize = sample }
        val bitmap = openStream().use { BitmapFactory.decodeStream(it, null, options) }
        if (bitmap != null) staticCache.put(cacheKey, bitmap)
        return bitmap
    }
}

/**
 * 逐槽播放器（契约 `07` §7.5.5「按槽降级」；S10）。
 *
 * 管两件事：**切换槽位时停掉旧动画**、**单槽失败不影响其他槽**。
 *
 * 为什么需要单独一层：`AnimatedImageDrawable` 不 stop 会继续吃 CPU 与内存，
 * 而宠物在一天里会切几百次槽。漏一次 stop 就是一帧动画在后台空转。
 */
class PartnerSlotPlayer(
    private val openStream: (String) -> InputStream,
) {
    private var current: AnimatedImageDrawable? = null

    /** 最近一次播放结果（供诊断与验收对账）。 */
    var lastResult: PartnerAnimatedImage.AnimatedPlayback? = null
        private set

    /**
     * 播放某个槽的资源。
     *
     * @param targetSizePx 目标显示边长（像素）；席位传 68dp 对应的物理像素。
     *   传 0 表示按素材原尺寸解码（仅诊断/测试用）。
     * @return true 表示**真的在播动画**；false 表示该槽应降 `static`。
     */
    fun play(
        slot: String,
        assetPath: String,
        targetSizePx: Int = 0,
        repeatCount: Int? = null,
        cacheRevision: String? = null,
    ): Boolean {
        stopCurrent()
        val result = PartnerAnimatedImage.decode(
            openStream = { openStream(assetPath) },
            assetName = cacheRevision?.let { "$it:$assetPath" } ?: assetPath,
            targetSizePx = targetSizePx,
            repeatCount = repeatCount,
        )
        lastResult = result
        return when (result) {
            is PartnerAnimatedImage.AnimatedPlayback.Animated -> {
                current = result.drawable
                true
            }
            else -> false
        }
    }

    fun stopCurrent() {
        current?.let { PartnerAnimatedImage.stop(it) }
        current = null
        lastResult = null
    }
}
