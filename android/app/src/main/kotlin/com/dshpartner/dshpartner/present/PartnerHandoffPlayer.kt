package com.dshpartner.dshpartner.present

import android.animation.Animator
import android.animation.AnimatorListenerAdapter
import android.animation.ValueAnimator
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.PorterDuff
import android.graphics.PorterDuffXfermode
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.animation.LinearInterpolator
import android.widget.ImageView
import java.io.ByteArrayOutputStream
import java.io.InputStream

/**
 * 动画 WebP（ANMF 帧）的逐帧解析器。
 *
 * 系统自带的 [android.graphics.drawable.AnimatedImageDrawable] 只能按素材自带的
 * 原速播放（exit.webp 32 帧共 1470ms，enter.webp 36 帧共 1512ms），产品要求
 * 压到约 700ms，所以必须自建「逐帧解码 + 时长缩放」的播放器。
 *
 * ## 容器结构（RIFF/WEBP）
 *
 * ```
 * "RIFF" + u32(size) + "WEBP"
 *   "VP8X"  扩展头：flags(1) + reserved(3) + (canvasW-1)(3) + (canvasH-1)(3)
 *   "ANIM"  动画头：背景色(4) + 循环次数(2)
 *   "ANMF"  帧：x/2(3) + y/2(3) + (w-1)(3) + (h-1)(3) + duration(3) + flags(1)
 *           之后是子块：["ALPH"] + ("VP8 " | "VP8L")
 * ```
 *
 * **帧尺寸不统一**（exit.webp 有 960x762 / 960x843 / 959x960 等），
 * 所以不能按整帧全屏替换，必须按 ANMF 的 (x, y, w, h) 合成到画布上。
 *
 * ## flags 位的口径
 *
 * | 位 | 含义 |
 * |---|---|
 * | VP8X bit4 (0x10) | alpha 通道存在 |
 * | VP8X bit1 (0x02) | 动画（**单帧重打包时不得置上**） |
 * | ANMF bit0 (0x01) | 不做 alpha 混合，直接覆盖 |
 * | ANMF bit1 (0x02) | 本帧显示完把该矩形清成透明 |
 *
 * 解析层**不依赖任何 Android 图形 API**，因此可以在纯 JVM 单测里直接验字节解析。
 */
internal object WebpAnimation {

    /**
     * 一个 ANMF 帧的原始信息（不含解码结果，纯字节解析产物，可单测）。
     *
     * @param x 帧左上角横坐标（规范里存的是除以 2 的值，这里已还原）
     * @param y 帧左上角纵坐标（规范里存的是除以 2 的值，这里已还原）
     * @param width 帧宽（规范里存的是减 1 的值，这里已还原）
     * @param height 帧高（规范里存的是减 1 的值，这里已还原）
     * @param durationMs 该帧原始时长
     * @param noBlend ANMF flags bit0：true = 不做 alpha 混合，直接覆盖
     * @param disposeToBackground ANMF flags bit1：true = 显示完这一帧后把该矩形清成透明
     * @param payload 该帧的 VP8/VP8L 码流（ALPH 块已拼在其前面，可直接包成单帧 WebP 解码）
     */
    internal data class RawFrame(
        val x: Int,
        val y: Int,
        val width: Int,
        val height: Int,
        val durationMs: Int,
        val noBlend: Boolean,
        val disposeToBackground: Boolean,
        val payload: ByteArray,
    )

    /**
     * 画布尺寸 + 帧表。不是动画 WebP 或结构损坏时返回 null。
     */
    internal data class RawAnim(
        val canvasWidth: Int,
        val canvasHeight: Int,
        val frames: List<RawFrame>,
    )

    private const val TAG = "PartnerHandoff"

    /** VP8X：alpha 通道存在位。 */
    private const val VP8X_FLAG_ALPHA = 0x10

    /** VP8X：动画位。单帧重打包时**不得**带上它。 */
    private const val VP8X_FLAG_ANIMATION = 0x02

    /** ANMF：不混合，直接覆盖。 */
    private const val ANMF_FLAG_NO_BLEND = 0x01

    /** ANMF：显示完清背景。 */
    private const val ANMF_FLAG_DISPOSE_BACKGROUND = 0x02

    private const val CHUNK_VP8X = "VP8X"
    private const val CHUNK_ANMF = "ANMF"
    private const val CHUNK_ALPH = "ALPH"
    private const val CHUNK_VP8 = "VP8 "
    private const val CHUNK_VP8L = "VP8L"

    /**
     * 解析动画 WebP 的字节结构。
     *
     * @return 解析结果；不是动画 WebP / 结构损坏 / 数据被截断时返回 null（**不抛异常**）
     */
    internal fun parseRaw(bytes: ByteArray): RawAnim? {
        // 最短合法长度：RIFF(4) + size(4) + WEBP(4) + 一个块头(8)
        if (bytes.size < 16) return null
        if (fourcc(bytes, 0) != "RIFF") return null
        if (fourcc(bytes, 8) != "WEBP") return null

        var canvasWidth = 0
        var canvasHeight = 0
        var hasVp8x = false
        val frames = ArrayList<RawFrame>()

        var offset = 12
        while (offset + 8 <= bytes.size) {
            val tag = fourcc(bytes, offset)
            val size = u32(bytes, offset + 4)
            if (size < 0L) return null
            val payloadStart = offset + 8L
            // 越界（被截断）即结构损坏。
            if (payloadStart + size > bytes.size.toLong()) return null

            when (tag) {
                CHUNK_VP8X -> {
                    if (size < 10L) return null
                    canvasWidth = u24(bytes, (payloadStart + 4L).toInt()) + 1
                    canvasHeight = u24(bytes, (payloadStart + 7L).toInt()) + 1
                    hasVp8x = true
                }
                CHUNK_ANMF -> {
                    val frame = parseAnmf(bytes, payloadStart.toInt(), size.toInt()) ?: return null
                    frames.add(frame)
                }
            }

            // 块载荷长度为奇数时补一个填充字节；下一个块紧跟其后。
            offset = (payloadStart + size + (size and 1L)).toInt()
        }

        // 没有 VP8X 就没有画布尺寸，没有 ANMF 就没有帧表——都不是动画 WebP。
        if (!hasVp8x) return null
        if (frames.isEmpty()) return null
        return RawAnim(canvasWidth, canvasHeight, frames)
    }

    /** 解析一个 ANMF 块的载荷。 */
    private fun parseAnmf(bytes: ByteArray, start: Int, size: Int): RawFrame? {
        if (size < 16) return null

        // 规范里 x、y 存的是「除以 2」的值，w、h 存的是「减 1」的值。
        val x = u24(bytes, start) * 2
        val y = u24(bytes, start + 3) * 2
        val width = u24(bytes, start + 6) + 1
        val height = u24(bytes, start + 9) + 1
        val durationMs = u24(bytes, start + 12)
        val flags = bytes[start + 15].toInt() and 0xFF
        if (x < 0 || y < 0 || width <= 0 || height <= 0) return null

        val end = start + size
        var offset = start + 16
        var alphaPayload: ByteArray? = null
        var imageTag: String? = null
        var imagePayload: ByteArray? = null

        while (offset + 8 <= end) {
            val tag = fourcc(bytes, offset)
            val chunkSize = u32(bytes, offset + 4)
            if (chunkSize < 0L) return null
            val payloadStart = offset + 8L
            if (payloadStart + chunkSize > end.toLong()) return null
            val chunkEnd = (payloadStart + chunkSize).toInt()
            when (tag) {
                CHUNK_ALPH -> alphaPayload = bytes.copyOfRange(payloadStart.toInt(), chunkEnd)
                CHUNK_VP8, CHUNK_VP8L -> {
                    imageTag = tag
                    imagePayload = bytes.copyOfRange(payloadStart.toInt(), chunkEnd)
                }
            }
            // 子块同样按奇偶对齐。
            offset = chunkEnd + (chunkSize and 1L).toInt()
        }

        val tag = imageTag ?: return null
        val image = imagePayload ?: return null
        val payload = buildSingleFrameWebP(width, height, alphaPayload, tag, image)

        return RawFrame(
            x = x,
            y = y,
            width = width,
            height = height,
            durationMs = durationMs,
            noBlend = (flags and ANMF_FLAG_NO_BLEND) != 0,
            disposeToBackground = (flags and ANMF_FLAG_DISPOSE_BACKGROUND) != 0,
            payload = payload,
        )
    }

    /**
     * 把该帧的子块重新包成**一个合法的单帧 WebP 文件字节**。
     *
     * 结构："RIFF" + size + "WEBP" + ("VP8X") + ("ALPH") + ("VP8 "|"VP8L")，
     * 这样 [BitmapFactory.decodeByteArray] 能直接解。
     *
     * VP8X 的 alpha 位按该帧是否有 ALPH 设置；**不带动画位**。
     */
    private fun buildSingleFrameWebP(
        width: Int,
        height: Int,
        alphaPayload: ByteArray?,
        imageTag: String,
        imagePayload: ByteArray,
    ): ByteArray {
        val body = ByteArrayOutputStream()
        body.write(chunkBytes(CHUNK_VP8X, vp8xPayload(width, height, alphaPayload != null)))
        if (alphaPayload != null) {
            body.write(chunkBytes(CHUNK_ALPH, alphaPayload))
        }
        body.write(chunkBytes(imageTag, imagePayload))
        val bodyBytes = body.toByteArray()

        val out = ByteArrayOutputStream()
        out.write("RIFF".toByteArray(Charsets.US_ASCII))
        out.write(u32Bytes(4L + bodyBytes.size.toLong()))
        out.write("WEBP".toByteArray(Charsets.US_ASCII))
        out.write(bodyBytes)
        return out.toByteArray()
    }

    /** VP8X 载荷：flags(1) + reserved(3) + (canvasW-1)(3) + (canvasH-1)(3)。 */
    private fun vp8xPayload(width: Int, height: Int, hasAlpha: Boolean): ByteArray {
        val payload = ByteArray(10)
        payload[0] = (if (hasAlpha) VP8X_FLAG_ALPHA else 0).toByte()
        System.arraycopy(u24Bytes(width - 1), 0, payload, 4, 3)
        System.arraycopy(u24Bytes(height - 1), 0, payload, 7, 3)
        return payload
    }

    /** 拼一个块：fourcc(4) + size(4, LE) + payload(size) + 奇数时补一字节。 */
    private fun chunkBytes(tag: String, payload: ByteArray): ByteArray {
        val out = ByteArrayOutputStream()
        out.write(tag.toByteArray(Charsets.US_ASCII))
        out.write(u32Bytes(payload.size.toLong()))
        out.write(payload)
        if (payload.size % 2 == 1) out.write(0)
        return out.toByteArray()
    }

    private fun fourcc(bytes: ByteArray, offset: Int): String {
        if (offset < 0 || offset + 4 > bytes.size) return ""
        return String(bytes, offset, 4, Charsets.US_ASCII)
    }

    /** 读 4 字节无符号整数（Long，-1 表示越界）。 */
    private fun u32(bytes: ByteArray, offset: Int): Long {
        if (offset < 0 || offset + 4 > bytes.size) return -1L
        return (bytes[offset].toLong() and 0xFFL) or
            ((bytes[offset + 1].toLong() and 0xFFL) shl 8) or
            ((bytes[offset + 2].toLong() and 0xFFL) shl 16) or
            ((bytes[offset + 3].toLong() and 0xFFL) shl 24)
    }

    /** 读 3 字节无符号整数（-1 表示越界）。 */
    private fun u24(bytes: ByteArray, offset: Int): Int {
        if (offset < 0 || offset + 3 > bytes.size) return -1
        return (bytes[offset].toInt() and 0xFF) or
            ((bytes[offset + 1].toInt() and 0xFF) shl 8) or
            ((bytes[offset + 2].toInt() and 0xFF) shl 16)
    }

    private fun u24Bytes(value: Int): ByteArray = byteArrayOf(
        (value and 0xFF).toByte(),
        ((value shr 8) and 0xFF).toByte(),
        ((value shr 16) and 0xFF).toByte(),
    )

    private fun u32Bytes(value: Long): ByteArray = byteArrayOf(
        (value and 0xFFL).toByte(),
        ((value shr 8) and 0xFFL).toByte(),
        ((value shr 16) and 0xFFL).toByte(),
        ((value shr 24) and 0xFFL).toByte(),
    )
}

/**
 * 逐帧播放器：把动画 WebP 按指定总时长（毫秒）缩放播放到 [ImageView]。
 *
 * ## 时长缩放
 *
 * 素材自带时长（exit.webp 1470ms / enter.webp 1512ms）与产品要求的 700ms 不一致，
 * 所以按「缩放系数 = 目标时长 / 原总时长」重排各帧的停留时间：
 * 每一帧仍然按原顺序出现，只是停留时间被等比压缩。
 *
 * ## 线程
 *
 * 解码在后台线程做（不引协程依赖），解码完成后 post 回主线程启动
 * [ValueAnimator]。所有对 [ImageView] 的写都在主线程。
 *
 * ## 失败语义
 *
 * - [play] 返回 false：参数非法、或字节不是动画 WebP（**此时不播、不回调**）。
 * - 解码在后台线程，失败时记日志且**不回调** play 的 onEnd。
 *
 * ## 内存
 *
 * 合成结果按帧缓存（每帧一张画布尺寸的位图）。960x960 的 ARGB_8888 一帧约 3.7MB，
 * exit.webp 32 帧峰值约 120MB——真机上如果吃紧，需要按视图尺寸降采样。
 */
internal class PartnerHandoffPlayer(private val target: ImageView) {

    private val mainHandler = Handler(Looper.getMainLooper())

    private var animator: ValueAnimator? = null

    /** 自增令牌：用来作废「还没回来的解码结果」。 */
    private var token: Int = 0

    private var playing: Boolean = false

    /** 骨架动画是否在跑（解码未命中时先给用户一个 160ms 的弹出反馈）。 */
    private var skeletonRunning: Boolean = false

    /** 是否正在播放。 */
    val isPlaying: Boolean
        get() = playing

    /**
     * 播一轮。
     *
     * ## 2026-11-22 UI-W1 §4.4 第 4 项：主线程不再碰 WebP 字节与大图合成
     *
     * 修前：`openStream().readBytes()` 与 `WebpAnimation.parseRaw` 都在**调用线程**
     * （永远是主线程）同步跑，随后才开线程合成——实测点开浮窗那一刻主线程被堵
     * 600ms 左右，席位先白一块再弹出来。修后四条：
     *
     * 1. **字节读取与解析全部搬进后台**（`partner-handoff-decode`，最低优先级）；
     * 2. **按目标席位物理像素降采样**（`targetSizePx`，68dp ≈ 180px），不再固定 384；
     * 3. **解码结果进 LruCache**（键 = 素材路径 + 目标边长），展开/收起的同一段
     *    素材第二次起播是 0ms 命中，不再重解 36 张位图；
     * 4. **未命中先给 160ms 骨架**（轻量缩放 + 淡出），主线程只做 `setImageBitmap` 贴图。
     *
     * @param openStream 提供字节流（每次调用都应返回新流）
     * @param targetMillis 目标总时长；0 表示按原速播；负数视为参数非法
     * @param cacheKey 素材标识（通常就是 assetPath）。为空表示不进缓存
     * @param targetSizePx 目标显示边长（px）；0 表示按 [MAX_SIDE_PX] 兜底
     * @param onEnd 播完（或解码失败）回调（主线程）
     * @return false 仅表示参数非法。素材读不出/解析失败改为**回调 onEnd**，
     *   让调用方走既有的「瞬间出现 / 立刻摘窗」降级路径——异步化之后
     *   失败不可能再靠返回值表达，但用户看到的结果与修前一致。
     */
    fun play(
        openStream: () -> InputStream,
        targetMillis: Long,
        cacheKey: String = "",
        targetSizePx: Int = 0,
        onEnd: () -> Unit,
    ): Boolean {
        if (targetMillis < 0L) {
            Log.w(TAG, "handoff play failed: negative targetMillis")
            return false
        }

        // 重复 play 前先停掉上一轮。
        stop()
        val myToken = ++token
        val side = if (targetSizePx > 0) {
            targetSizePx.coerceIn(MIN_SIDE_PX, MAX_SIDE_PX)
        } else {
            MAX_SIDE_PX
        }
        val key = if (cacheKey.isEmpty()) "" else cacheKey + "@" + side

        // **命中缓存：0ms 起播**，连字节都不读。
        if (key.isNotEmpty()) {
            val hit = frameCache.get(key)
            if (hit != null && hit.isNotEmpty()) {
                startAnimation(myToken, hit, targetMillis, onEnd)
                Log.i(TAG, "handoff play cache hit: key=$key frames=${hit.size}")
                return true
            }
        }

        // **未命中：先给骨架**，让「点了就有反应」，再后台解码。
        startSkeleton(myToken)

        Thread({
            val frames: List<Pair<Bitmap, Int>>? = try {
                val bytes = openStream().use { it.readBytes() }
                val raw = WebpAnimation.parseRaw(bytes)
                if (raw == null) {
                    Log.w(TAG, "handoff play failed: not an animated webp")
                    null
                } else {
                    compose(raw, side)
                }
            } catch (error: Throwable) {
                Log.w(TAG, "handoff play failed: decode ${error.javaClass.simpleName}")
                null
            }
            mainHandler.post {
                if (myToken != token) {
                    // 期间已经被 stop() 或新的 play() 作废：丢掉这次结果。
                    // **缓存里的位图不许 recycle**（还挂在缓存上，回收了下一次命中就是
                    // "Canvas: trying to use a recycled bitmap" 崩溃）；只有本次新合成
                    // 且没进缓存的才回收。
                    val cached = key.isNotEmpty() && frameCache.get(key) === frames
                    if (!cached) frames?.forEach { entry -> entry.first.recycle() }
                    return@post
                }
                if (frames == null || frames.isEmpty()) {
                    // 解不出：撤骨架、如实回调，让调用方走降级路径。
                    finishSkeleton()
                    playing = false
                    onEnd()
                    return@post
                }
                if (key.isNotEmpty()) frameCache.put(key, frames)
                startAnimation(myToken, frames, targetMillis, onEnd)
            }
        }, "partner-handoff-decode").start()

        return true
    }

    /**
     * 后台**预解码**（不播、不碰 View）。
     *
     * 角色包就绪那一刻就把 enter/exit 两段素材解进 [frameCache]，用户真正点开
     * 浮窗时命中缓存 0ms 起播——这是 §4.4 第 4 项「展开时命中缓存 0ms 起播」
     * 的字面落点。已经命中就直接返回，不重复解码。
     *
     * 单线程顺序解码（[decodeExecutor]），最低优先级，与 UI 抢 CPU 的概率很低。
     */
    fun preload(
        openStream: () -> InputStream,
        cacheKey: String,
        targetSizePx: Int = 0,
    ) {
        if (cacheKey.isEmpty()) return
        val side = if (targetSizePx > 0) {
            targetSizePx.coerceIn(MIN_SIDE_PX, MAX_SIDE_PX)
        } else {
            MAX_SIDE_PX
        }
        val key = cacheKey + "@" + side
        if (frameCache.get(key) != null) return
        decodeExecutor.execute {
            // 双检：排队期间可能已经被别的路径解好了。
            if (frameCache.get(key) != null) return@execute
            val frames = try {
                val bytes = openStream().use { it.readBytes() }
                val raw = WebpAnimation.parseRaw(bytes)
                if (raw == null) null else compose(raw, side)
            } catch (error: Throwable) {
                Log.w(TAG, "handoff preload failed: ${error.javaClass.simpleName}")
                null
            }
            if (frames == null || frames.isEmpty()) {
                frames?.forEach { entry -> entry.first.recycle() }
                return@execute
            }
            frameCache.put(key, frames)
            Log.i(TAG, "handoff preload ready: key=$key frames=${frames.size}")
        }
    }

    /**
     * 解码未命中时的**轻量骨架**：160ms 内缩放到 1.06 并淡到 0.72。
     *
     * 为什么只动 View 属性：这是主线程上唯一的开销（一次 `ViewPropertyAnimator`
     * 启动），不涉及任何位图分配；帧就绪后 [finishSkeleton] 复位，视觉上是
     * 「席位先弹一下，动画随后接上」，而不是「白块 600ms 后突然出现」。
     */
    private fun startSkeleton(myToken: Int) {
        if (myToken != token) return
        skeletonRunning = true
        target.animate().cancel()
        target.animate()
            .scaleX(SKELETON_SCALE)
            .scaleY(SKELETON_SCALE)
            .alpha(SKELETON_ALPHA)
            .setDuration(SKELETON_MILLIS)
            .setInterpolator(android.view.animation.DecelerateInterpolator())
            .start()
    }

    /** 复位骨架（帧就绪 / 解码失败 / 被作废时都要调，否则席位一直是缩小的半透明）。 */
    private fun finishSkeleton() {
        if (!skeletonRunning) return
        skeletonRunning = false
        target.animate().cancel()
        target.scaleX = 1f
        target.scaleY = 1f
        target.alpha = 1f
    }

    /** 停下当前播放。 */
    fun stop() {
        // 先作废在途的解码结果。
        token++
        finishSkeleton()
        val current = animator
        animator = null
        if (current != null) {
            current.removeAllUpdateListeners()
            current.removeAllListeners()
            current.cancel()
        }
        playing = false
        clearTarget()
    }

    /**
     * 按帧顺序合成到画布上。
     *
     * 每帧先按**上一帧**的 disposeToBackground 决定是否把那个矩形清成透明，
     * 再把本帧画到 (x, y)：noBlend 用 SRC 覆盖，否则默认 SRC_OVER 混合。
     *
     * 解码失败的单帧跳过但保留原画布内容，不整轮失败。
     */
    private fun compose(raw: WebpAnimation.RawAnim, targetSidePx: Int): List<Pair<Bitmap, Int>> {
        val canvasWidth = raw.canvasWidth
        val canvasHeight = raw.canvasHeight
        if (canvasWidth <= 0 || canvasHeight <= 0) return emptyList()

        val scratch = Bitmap.createBitmap(canvasWidth, canvasHeight, Bitmap.Config.ARGB_8888)
        val scratchCanvas = Canvas(scratch)

        // 显示尺寸按目标边长降采样：960x960 的 ARGB_8888 一帧约 3.7MB，
        // exit.webp 32 帧就是 120MB，真机上必炸。合成画布留全尺寸（只一张），
        // 每帧快照按显示尺寸存。
        //
        // 2026-11-22 UI-W1 §4.4 第 4 项：目标边长由调用方按**席位物理像素**传入
        // （默认 68dp ≈ 180px），不再一律 384——席位只有 180px 时按 384 合成，
        // 多出来的像素既看不见又占内存（32 帧 0.6MB → 0.13MB）。
        val side = if (targetSidePx > 0) targetSidePx else MAX_SIDE_PX
        val longest = maxOf(canvasWidth, canvasHeight)
        val displayScale = if (longest > side) side.toFloat() / longest else 1f
        val displayWidth = (canvasWidth * displayScale).toInt().coerceAtLeast(1)
        val displayHeight = (canvasHeight * displayScale).toInt().coerceAtLeast(1)
        val clearPaint = Paint().apply { xfermode = PorterDuffXfermode(PorterDuff.Mode.CLEAR) }
        val srcPaint = Paint().apply { xfermode = PorterDuffXfermode(PorterDuff.Mode.SRC) }

        val result = ArrayList<Pair<Bitmap, Int>>()
        var previous: WebpAnimation.RawFrame? = null

        for (frame in raw.frames) {
            val prev = previous
            if (prev != null && prev.disposeToBackground) {
                scratchCanvas.drawRect(
                    prev.x.toFloat(),
                    prev.y.toFloat(),
                    (prev.x + prev.width).toFloat(),
                    (prev.y + prev.height).toFloat(),
                    clearPaint,
                )
            }

            val decoded = BitmapFactory.decodeByteArray(frame.payload, 0, frame.payload.size)
            if (decoded != null) {
                if (frame.noBlend) {
                    scratchCanvas.drawBitmap(decoded, frame.x.toFloat(), frame.y.toFloat(), srcPaint)
                } else {
                    scratchCanvas.drawBitmap(decoded, frame.x.toFloat(), frame.y.toFloat(), null)
                }
                decoded.recycle()

                // 存一份画布快照作为该帧的显示内容（按显示尺寸降采样）。
                val composed = Bitmap.createBitmap(displayWidth, displayHeight, Bitmap.Config.ARGB_8888)
                Canvas(composed).drawBitmap(
                    scratch,
                    android.graphics.Rect(0, 0, canvasWidth, canvasHeight),
                    android.graphics.Rect(0, 0, displayWidth, displayHeight),
                    null,
                )
                result.add(composed to frame.durationMs)
            }
            previous = frame
        }

        scratch.recycle()
        return result
    }

    /** 在主线程启动缩放播放。 */
    private fun startAnimation(
        myToken: Int,
        frames: List<Pair<Bitmap, Int>>,
        targetMillis: Long,
        onEnd: () -> Unit,
    ) {
        if (frames.isEmpty()) {
            Log.w(TAG, "handoff play failed: no frame")
            finishSkeleton()
            return
        }
        // 帧就绪：先复位骨架再贴第一帧，避免「缩小的半透明图突然跳正」。
        finishSkeleton()

        val totalMillis = frames.fold(0L) { acc, entry -> acc + entry.second.toLong() }
        val scale = if (targetMillis > 0L && totalMillis > 0L) {
            targetMillis.toDouble() / totalMillis.toDouble()
        } else {
            1.0
        }
        val durationMillis = if (targetMillis > 0L) targetMillis else totalMillis

        // 缩放后各帧的累计时长。
        val cumulative = DoubleArray(frames.size)
        var acc = 0.0
        for (i in frames.indices) {
            acc += frames[i].second.toDouble() * scale
            cumulative[i] = acc
        }

        val animation = ValueAnimator.ofFloat(0f, 1f)
        animation.duration = durationMillis
        animation.interpolator = LinearInterpolator()

        var currentIndex = -1
        animation.addUpdateListener { anim ->
            val elapsed = anim.animatedFraction.toDouble() * durationMillis.toDouble()
            var index = frames.size - 1
            for (i in frames.indices) {
                if (elapsed <= cumulative[i]) {
                    index = i
                    break
                }
            }
            if (index != currentIndex) {
                currentIndex = index
                target.setImageBitmap(frames[index].first)
            }
        }
        animation.addListener(object : AnimatorListenerAdapter() {
            override fun onAnimationEnd(anim: Animator) {
                playing = false
                if (animator === animation) {
                    animator = null
                }
                // 最后一帧留着（不清空）。
                if (myToken == token) {
                    onEnd()
                }
            }
        })

        animator = animation
        playing = true
        Log.i(
            TAG,
            "handoff play started: frames=${frames.size} original=${totalMillis}ms " +
                "target=${durationMillis}ms scale=$scale",
        )
        animation.start()
    }

    private fun clearTarget() {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            target.setImageBitmap(null)
        } else {
            mainHandler.post { target.setImageBitmap(null) }
        }
    }

    private companion object {
        const val TAG = "PartnerHandoff"

        /**
         * 预解码线程：单线程 + 最低优先级 + 守护。
         *
         * 单线程是为了「排队即限流」——角色包里有几段素材就排几次，不会同时
         * 起一堆线程抢 CPU；最低优先级让它在用户真正滑动/输入时自动让路。
         */
        val decodeExecutor: java.util.concurrent.ExecutorService =
            java.util.concurrent.Executors.newSingleThreadExecutor { runnable ->
                Thread(runnable, "partner-handoff-preload").apply {
                    priority = Thread.MIN_PRIORITY
                    isDaemon = true
                }
            }

        /** 显示快照的最大边长（px）：再大也看不出差别，只吃内存。 */
        const val MAX_SIDE_PX = 384

        /** 显示快照的最小边长（px）：再小就看得出糊，不再往下缩。 */
        const val MIN_SIDE_PX = 96

        /**
         * 解码结果缓存上限：**24MB**。
         *
         * 按席位 180px 估算，一帧约 0.13MB，32 帧一轮约 4.2MB——放得下
         * enter + exit 两轮还有余量。超出按 LRU 淘汰，命中失败就重解。
         */
        const val FRAME_CACHE_BYTES = 24 * 1024 * 1024

        /** 骨架动画时长（ms）：够用户看到「点到了」，又短于任何一段交接素材。 */
        const val SKELETON_MILLIS = 160L

        /** 骨架态缩放比例：略大于 1，视觉上是「弹出来」。 */
        const val SKELETON_SCALE = 1.06f

        /** 骨架态透明度：留一点透明，暗示「内容还在路上」。 */
        const val SKELETON_ALPHA = 0.72f

        /**
         * 帧缓存：键 = 素材标识 + "@" + 目标边长。
         *
         * **位图进了缓存就不许 recycle**：这是 [play] 里那段 cached 判断的理由——
         * 回收缓存里的位图，下一次命中就是 `trying to use a recycled bitmap` 崩。
         */
        val frameCache = object : android.util.LruCache<String, List<Pair<Bitmap, Int>>>(FRAME_CACHE_BYTES) {
            override fun sizeOf(key: String, value: List<Pair<Bitmap, Int>>): Int =
                value.sumOf { it.first.byteCount }
        }
    }
}
