package com.dshpartner.dshpartner.present

import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.drawable.AnimatedImageDrawable
import android.graphics.drawable.Drawable
import android.os.Build
import android.text.style.ImageSpan
import android.widget.TextView

/**
 * 浮窗气泡正文里的一枚**行内动图**（契约 `07` §7.6.6、SPEC §4.3.2）。
 *
 * ## 为什么不能只 `setText(SpannableString)` 就完事
 *
 * `AnimatedImageDrawable extends Drawable implements Animatable2`，而 `ImageSpan`
 * 正好接受 `Drawable`——所以「把动图塞进 `ImageSpan`」在**类型上**成立。
 * 真正拦路的是**重绘驱动**：
 *
 * | 层 | 事实 |
 * |---|---|
 * | 类型 | `ImageSpan(Context, Drawable)` 接受任意 `Drawable` |
 * | 播放 | `AnimatedImageDrawable.start()` 后自己按帧推时间轴 |
 * | **断点** | `TextView` 的重绘由自己的 invalidate 循环驱动；**Span 内的 `Drawable` 不在这个循环里**——它不会替你把 `invalidate()` 打上去 |
 * | 结果 | 对象是动画类型、`isRunning` 为 true、**屏幕上永远停在第一帧** |
 *
 * 所以必须**自己驱动重绘**：把 span 注册成 drawable 的 `Drawable.Callback`
 * （在回调里向宿主 `TextView` 转发 `invalidate()`），并在 `start()` 之后挂一个
 * **节流兜底循环**（80ms 一拍，见 `postFrame`），直到动画结束。
 *
 * > 2026-11-22 UI-W1 §4.4 第 3 项：兜底循环原先是 `Choreographer.postFrameCallback`
 * > 按 vsync 自循环（每秒 60 次无条件整条重绘），现改为 `postDelayed(80ms)` +
 * > 可见性与滑动空闲判定，无动图帧时立即停止申请下一帧。
 *
 * ## 四条纪律（违反的后果都写清楚）
 *
 * | # | 纪律 | 违反后果 |
 * |---|---|---|
 * | K1 | `setLoopCount(1)` + `onAnimationEnd → stop()` | 不设 loopCount 会无限循环，气泡里的表情永远在动，读者会等它停 |
 * | K2 | `drawable.callback = this` | 不设回调，drawable 的 invalidate 没人接；`start()` 后**画面不动**（最典型的「看起来对了但没动」） |
 * | K3 | `release()` 必须在气泡被回收 / Activity 销毁时调 | 不释放 native 资源，来回翻聊天记录会累积 OOM |
 * | K4 | 尺寸用 `TypedValue.applyDimension(COMPLEX_UNIT_DIP, 18f, …)` | 直接给 px 会在不同密度屏上大小不一 |
 *
 * ## 为什么不用 `ValueAnimator` 给整段文本做动画
 *
 * 气泡是 `TextView`，正文与表情共用一次布局；给整段文本套动画（如改 alpha）
 * 会让**文字跟着闪**，那是另一个东西。动图只能落在 span 里。
 *
 * ## API 分层（minSdk 26，`AnimatedImageDrawable` 需 28）
 *
 * | 版本 | 做法 | 用户看到 |
 * |---|---|---|
 * | ≥ 28 | `AnimatedImageDrawable` + 本类驱动重绘 | 18dp 动图，播一遍停末帧 |
 * | 26–27 | 调用方传 `BitmapDrawable`（首帧） | 18dp 静态小图 |
 *
 * **类引用必须在 SDK_INT 分支内部**：`AnimatedImageDrawable` 在 26/27 上
 * 会走 `NoClassDefFoundError`。所以本类里所有 `as? AnimatedImageDrawable`
 * 都写在方法体内，且调用方保证只在 ≥ 28 时构造（见 [canAnimate]）。
 */
internal class AnimatedImageSpan(
    private val host: TextView,
    private val drawable: Drawable,
    private val sizePx: Int,
    private val viewport: SeatViewportSpec = SeatViewportSpec(),
) : ImageSpan(drawable, ALIGN_BOTTOM), Drawable.Callback {

    private var frameRunnable: Runnable? = null
    private var started = false
    private var released = false

    /** 上一次真正向宿主要重绘的时刻（`SystemClock.uptimeMillis`）。 */
    private var lastInvalidateMs = 0L

    /**
     * 真正开始播放。
     *
     * **调用时机**：`TextView.setText(spannable)` **之后**。早于它调
     * `setBounds` 会让 span 拿到旧的文本布局，表情的落点会错一格。
     */
    fun start() {
        if (released || started) return
        started = true
        drawable.setBounds(0, 0, sizePx, sizePx)
        // **K2：把重绘请求接到宿主上**。
        drawable.callback = this

        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.P) {
            // 26–27：调用方传的是 BitmapDrawable，没有可驱动的动画。
            // 只保证尺寸正确、静态可读，不假装在播。
            return
        }
        // **K1：播一遍**。设定重复次数为 1 之后动画自己停在末帧。
        //
        // **为什么是 `setRepeatCount` 而不是 `setLoopCount`**：Android 的
        // 公开 API 是 `AnimatedImageDrawable.setRepeatCount(int)`（API 28+）。
        // `setLoopCount` 是 SPEC 文档里的写法，实际不存在——编译期就会拦下。
        val anim = drawable
        if (anim is AnimatedImageDrawable) {
            anim.setRepeatCount(1)
            val cb = object : android.graphics.drawable.Animatable2.AnimationCallback() {
                override fun onAnimationEnd(d: Drawable?) {
                    if (released || d !== anim) return
                    try {
                        anim.stop()
                    } catch (_: RuntimeException) {
                        // The platform may already have stopped this drawable.
                    } finally {
                        stopDriving()
                    }
                }
            }
            anim.registerAnimationCallback(cb)
            anim.start()
            postFrame()
        }
    }

    /**
     * 按**真实动图节拍**向宿主要重绘，直到动画不再是 `isRunning`。
     *
     * ## 2026-11-22 UI-W1 §4.4 第 3 项：把 60fps 空刷改掉
     *
     * 修前这里是 `Choreographer.postFrameCallback` 自循环：**每个 vsync（16.6ms）
     * 无条件 `host.invalidate()`**，不管这条动图的下一帧到底在多少毫秒之后。
     * 素材帧间隔常在 60–120ms，于是每画一帧要白刷 4–7 次整条气泡；一屏十几个
     * 表情就是十几个自循环在抢主线程，滑动时直接掉帧。
     *
     * 修后三条：
     * 1. **不再按 vsync 自循环**，改 `host.postDelayed(80ms)` —— 每 80ms 一次回调，
     *    而不是每秒 60 次；无动图帧时（`isRunning == false`）立即停止申请下一帧。
     * 2. **节流**：距上次真正重绘不足 [MIN_INVALIDATE_INTERVAL_MS] 时只续约不重绘，
     *    动图本身经 `Drawable.Callback` 的 `invalidateSelf` 仍会精确到帧地触发重绘，
     *    本循环只是兜底（旧实现两套驱动并存，等于双倍开销）。
     * 3. **不可见 / 滑动中不刷**：宿主未附着、被隐藏或列表正在滑动时跳过重绘，
     *    等下一拍再看——滑动期间的表情停在当前帧，松手后继续，观感无损。
     */
    private fun postFrame() {
        if (released || Build.VERSION.SDK_INT < Build.VERSION_CODES.P) return
        if (frameRunnable != null) return
        val tick = object : Runnable {
            override fun run() {
                frameRunnable = null
                if (released) return
                val d = drawable as? AnimatedImageDrawable ?: return stopDriving()
                // **无动图帧就不再申请下一帧**：这是「取消 60fps 空刷」的字面要求。
                if (!d.isRunning) return stopDriving()
                val now = android.os.SystemClock.uptimeMillis()
                val visible = host.isAttachedToWindow && host.isShown
                val idle = InlineEmojiRepaintGate.isIdle()
                if (visible && idle && now - lastInvalidateMs >= MIN_INVALIDATE_INTERVAL_MS) {
                    lastInvalidateMs = now
                    host.invalidate()
                }
                // 不可见 / 滑动中也续约（每 80ms 一次的空回调，代价可忽略），
                // 这样恢复可见时能立刻接上，不必等外部再踢一次。
                frameRunnable = this
                host.postDelayed(this, MIN_INVALIDATE_INTERVAL_MS)
            }
        }
        frameRunnable = tick
        host.postDelayed(tick, MIN_INVALIDATE_INTERVAL_MS)
    }

    private fun stopDriving() {
        frameRunnable?.let { host.removeCallbacks(it) }
        frameRunnable = null
    }

    /**
     * **K3：释放**。气泡被回收 / Activity 销毁时调。
     *
     * 幂等：调两次不会抛（`stop()` 与 `removeCallbacks` 都对已停对象安全），
     * 因为「谁负责释放」在实践里往往不只一处（列表回收 + Activity onDestroy）。
     */
    fun release() {
        if (released) return
        released = true
        stopDriving()
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                // Android queues start/end callbacks on the main thread. Removing
                // its last callback clears the list a queued callback still reads.
                // Each span owns an uncached drawable: stop it and detach redraws;
                // its callback list can be collected with the drawable.
                (drawable as? AnimatedImageDrawable)?.stop()
            }
        } finally {
            drawable.callback = null
        }
    }

    // ---- Drawable.Callback：把 drawable 的重绘/定时请求转给宿主 ----

    override fun invalidateDrawable(who: Drawable) {
        if (!released) host.invalidate()
    }

    override fun scheduleDrawable(who: Drawable, what: Runnable, whenMs: Long) {
        if (!released) host.postDelayed(what, whenMs)
    }

    override fun unscheduleDrawable(who: Drawable, what: Runnable) {
        host.removeCallbacks(what)
    }

    /**
     * 让 `ImageSpan` 在测量时用**我们给的方形**，而不是 drawable 的固有尺寸。
     *
     * 为什么需要：动画 WebP 是 960×960，`ImageSpan` 会按 drawable 的
     * `getIntrinsicWidth()` 报告一个巨大的行高，于是**整段文字被撑开**。
     * 覆写这四个 getter 是把它压回 18dp 的唯一手段。
     */
    override fun getSize(
        paint: Paint,
        text: CharSequence?,
        start: Int,
        end: Int,
        fm: Paint.FontMetricsInt?,
    ): Int {
        // 与 `ALIGN_BOTTOM` 配套：把 span 的底边压在基线上，
        // 并让报告的高度等于 sizePx（不是 drawable 的真实高度）。
        val paintFontMetrics = paint.fontMetricsInt
        if (fm != null) {
            fm.ascent = paintFontMetrics.ascent - sizePx
            fm.descent = paintFontMetrics.descent
            fm.top = fm.ascent
            fm.bottom = fm.descent
        }
        return sizePx
    }

    override fun draw(
        canvas: Canvas,
        text: CharSequence?,
        start: Int,
        end: Int,
        x: Float,
        top: Int,
        y: Int,
        bottom: Int,
        paint: Paint,
    ) {
        // 自己控制落点：水平居中于该字符位，垂直底边对齐 baseline，
        // 并与席位共享归一化裁切视口 + 圆形轮廓，保证微缩头像表情清晰且不跨 action 跳变。
        val transY = (y + paint.fontMetricsInt.descent - sizePx).toFloat()
        val vp = PartnerHostService.instance?.latestSnapshot()?.seatViewport ?: viewport
        canvas.save()
        canvas.translate(x, transY)
        if (!vp.isIdentity) {
            val clip = android.graphics.Path().apply {
                addCircle(
                    sizePx * 0.5f,
                    sizePx * 0.5f,
                    sizePx * 0.5f,
                    android.graphics.Path.Direction.CW,
                )
            }
            canvas.clipPath(clip)
            val dx = sizePx * (0.5f - vp.anchorX * vp.scale)
            val dy = sizePx * (0.5f - vp.anchorY * vp.scale)
            canvas.translate(dx, dy)
            canvas.scale(vp.scale, vp.scale)
        }
        drawable.setBounds(0, 0, sizePx, sizePx)
        drawable.draw(canvas)
        canvas.restore()
    }

    companion object {
        /**
         * 这一台设备能不能播放动图。
         *
         * **判据放在这里而不是调用方**：`AnimatedImageDrawable` 的类引用
         * 在 26/27 上会 `NoClassDefFoundError`，所以「能不能用」必须由
         * 一个不触碰该类的地方判定。本方法是那个地方。
         */
        fun canAnimate(): Boolean = Build.VERSION.SDK_INT >= Build.VERSION_CODES.P

        /**
         * 两次兜底重绘之间的最小间隔：**80ms**（约 12fps）。
         *
         * 为什么是 80 而不是 16：素材帧间隔常在 60–120ms，按 vsync 16.6ms 刷
         * 有 3–7 帧是纯浪费；80ms 足够让兜底跟上真实节拍，而每帧重绘的
         * 实际触发仍由 `Drawable.Callback.invalidateSelf` 精确驱动。
         */
        const val MIN_INVALIDATE_INTERVAL_MS = 80L
    }
}

/**
 * 行内动图重绘的**闸门**（纯逻辑，无 Android 依赖）。
 *
 * ## 为什么需要它
 *
 * 气泡里的表情由 [AnimatedImageSpan] 的兜底循环驱动重绘。列表快速滑动时，
 * 每一拍都重绘整条气泡是纯浪费——用户根本看不清，而且滑动本身已经吃满主线程。
 *
 * 2026-11-22 UI-W1 §4.4 第 3 项要求「滑动期间暂停 Span 重绘」。判定放在这里
 * 而不是 span 里，是为了让它能被 JVM 单测直接覆盖（`RecyclerView` 在单测里造不出来）。
 *
 * 真源由 [RecyclerViewScrollProbe] 在列表滚动状态变化时写入。
 */
object InlineEmojiRepaintGate {
    /** 当前是否处于「可以重绘」的空闲态。默认 true（没有列表时不该被拦）。 */
    @Volatile
    private var idle = true

    fun isIdle(): Boolean = idle

    fun setScrolling(scrolling: Boolean) {
        idle = !scrolling
    }
}
/**
 * 列表滚动状态的探针（把 `RecyclerView` 的滚动状态喂给 [InlineEmojiRepaintGate]）。
 *
 * 为什么单独一个 object 而不是让 span 去问列表：span 只拿得到宿主 `TextView`，
 * 从它往上找 `RecyclerView` 是 O(depth) 的 `parent` 遍历，而这条路在每个表情的
 * 每一拍都会走一次（一屏十几个表情 × 每秒 12 拍）。由列表自己在滚动状态变化时
 * 写一个静态标记，读取侧就是一次 volatile 读。
 */
object RecyclerViewScrollProbe {
    /** 由列表的 `OnScrollListener.onScrollStateChanged` 调用。
     *
     * `RecyclerView.SCROLL_STATE_IDLE == 0`，其余两态（拖动 / 惯性）都算「在动」。
     */
    fun onScrollStateChanged(state: Int) {
        InlineEmojiRepaintGate.setScrolling(state != 0)
    }
}

/**
 * 行内表情的播放策略（**纯逻辑，无 Android 依赖**）。
 *
 * ## 为什么要把这三行抽出来
 *
 * `Choreographer` 在 JVM 单测里造不出来（`@hide` 且依赖 `Looper`），
 * 所以「播完了要不要继续驱动」这件事**没法在单测里验**。
 * 把它抽成一个纯函数之后，边界条件（`<` / `==` / `>`）就能被 JVM 单测逐档覆盖，
 * 而设备层只需要验「真的在动、播完停住」。
 *
 * 这是 SPEC §4.3.3 末尾那句「不假装能在单测里验证帧调度」的实现形态：
 * **能验的抽出来验，不能验的如实记债**。
 */
object SpanPlaybackPolicy {
    /**
     * 该不该继续驱动重绘。
     *
     * @param elapsedMs 已经从 `start()` 起过了多久
     * @param durationMs 这条素材的一圈时长（来自 ANMF；**不是声明值**）
     * @return `true` = 还要继续 postFrame；`false` = 停在末帧、停止驱动
     */
    fun keepAnimating(elapsedMs: Long, durationMs: Long): Boolean {
        // 缺时长（<= 0）或已超出：**停止**。
        //
        // 「缺时长就停」而不是「缺时长就无限转」：后者会让一条读不出时长的
        // 素材在气泡里永远动，读者会以为它坏了（而日志里什么都没有）。
        if (durationMs <= 0L) return false
        if (elapsedMs < 0L) return false
        return elapsedMs < durationMs
    }

    /**
     * 是否要降级成静态首帧（API < 28）。
     *
     * 抽成函数是为了让「26/27 走静态」这条在单测里可断言——
     * 本机只有 API 35 镜像，真机 26/27 的行为验不了。
     */
    fun staticOnly(sdkInt: Int): Boolean =
        sdkInt < Build.VERSION_CODES.P
}

/**
 * 行内表情的解码与尺寸（契约 `07` §7.6.6 K4）。
 *
 * ## 为什么单独一个 object
 *
 * `AnimatedImageSpan` 的职责是「驱动重绘」。它不该同时负责「解码」与
 * 「换算 dp」——那是三件独立的事，混在一个类里会让每一件都难单独验。
 *
 * ## 复用既有解码入口
 *
 * `PartnerAnimatedImage.decode(...)` 已经是「API ≥ 28 走 ImageDecoder、
 * 26–27 走 BitmapFactory 并如实返回 Unsupported」的唯一实现。
 * 这里**不新写第二套分流**：`minSdk = 26` 而 `AnimatedImageDrawable`
 * 是 28 才有的类，第二套分流必然有人写错分支、在 26/27 上
 * `NoClassDefFoundError`。
 */
internal object InlineEmoji {
    /**
     * 行内小表情的尺寸：**22dp**。
     *
     * **必须用 `COMPLEX_UNIT_DIP` 换算，不能直接给 px**：直接给 px 在
     * 320dpi 与 480dpi 上是两个不同的物理尺寸，用户看到的表情一大一小。
     * 22dp 由 W2 行内表情专用尺寸令牌统一（Flutter 侧 `PartnerChatMetrics.inlineEmojiSize`）。
     */
    const val SIZE_DP = 22f

    /** 22dp → 当前设备像素。 */
    fun sizePx(context: android.content.Context): Int =
        android.util.TypedValue.applyDimension(
            android.util.TypedValue.COMPLEX_UNIT_DIP,
            SIZE_DP,
            context.resources.displayMetrics,
        ).toInt()

    /**
     * 解一条行内表情的 drawable。
     *
     * 返回 `null` 表示解不出来（文件缺失 / 不是图片）——调用方**跳过该枚**
     * 而不是贴一个空白 span（空白 spa 会让行内多出一段空隙）。
     */
    fun decode(
        context: android.content.Context,
        assetPath: String,
        targetSizePx: Int = 0,
    ): Drawable? {
        val playback = PartnerAnimatedImage.decode(
            openStream = { PartnerPackFiles.open(context, assetPath) },
            assetName = assetPath,
            // 2026-11-22 UI-W1 §4.4 第 3 项：按**实际显示尺寸**降采样。
            // 素材是 960×960，行内只画 22dp（≈60px）；不传这个参数就是每帧
            // 把 960² 位图缩到 54² 再画，一屏十几个表情等于十几个 960² 纹理。
            // 未显式传入时退回本类自己的 22dp（保持既有调用方行为不变）。
            targetSizePx = if (targetSizePx > 0) targetSizePx else sizePx(context),
        )
        return when (playback) {
            is PartnerAnimatedImage.AnimatedPlayback.Animated -> playback.drawable
            is PartnerAnimatedImage.AnimatedPlayback.Static -> playback.drawable
            // `Unsupported` / `Failed`：不播也不贴空 span。
            else -> null
        }
    }
}

/**
 * 把「占位符 + 有序路径表」贴成一串行内动图 span。
 *
 * ## 为什么抽成共享 object（2026-11-11）
 *
 * 这套逻辑原本是 `PartnerComposer.buildInlineSpannable` 的私有方法。浮层气泡
 * （`PartnerOverlayWindow.showBubble`）也要渲染同一批行内小表情，若各写一份，
 * 就是契约 `07` §7.6.6 明令禁止的**第二份解析器**：两份对「索引越界怎么办」
 * 的容忍度必然分叉，而分叉点不会报错，只会把某一枚表情贴到错的位置上。
 *
 * ## 契约
 *
 * - 位置真源是 Dart：第 N 个 `\uFFFC` 用 `emotions[N]`；
 * - 索引越界（Dart 少给了一条）→ **跳过该枚**，不贴 span、也不崩；
 * - 解不出 drawable（文件缺失 / 不是图）→ 同样跳过，不贴空 span
 *   （空 span 会多出一段空隙，看起来像「表情丢了一半」）。
 *
 * ## 调用方必须在 setText 之后起播
 *
 * `AnimatedImageSpan.start()` 会 `drawable.setBounds(0, 0, size, size)`；
 * 早于 `setText` 调它会拿到旧的文本布局，落点错一格（见 `PartnerComposer.addMessage`）。
 * 本函数只**贴 span**，不起播——起播由调用方在 `setText` 之后遍历
 * `getSpans(AnimatedImageSpan::class.java)` 完成。
 */
internal object InlineEmojiSpans {
    /**
     * 占位符与资源路径的**唯一配对实现**（纯函数，可被纯 JVM 单测直接调用）。
     *
     * 语义与修前 [build] 的内联循环一致：第 N 个 \uFFFC 取 `emotions[N]`；
     * 越界（`getOrNull` 为 null）该枚不进结果，`emoIndex` 仍递增，后续占位符
     * 不会串位拿到同一条路径。只做配对，不碰 TextView / 解码。
     */
    internal fun placeholderPairs(text: String, emotions: List<String>): List<Pair<Int, String>> {
        val pairs = mutableListOf<Pair<Int, String>>()
        var emoIndex = 0
        var i = 0
        while (i < text.length) {
            if (text[i] != LightMarkdownStyler.INLINE_PLACEHOLDER) {
                i += 1
                continue
            }
            val assetPath = emotions.getOrNull(emoIndex)
            emoIndex += 1
            if (assetPath == null) {
                i += 1
                continue
            }
            pairs += i to assetPath
            i += 1
        }
        return pairs
    }

    /**
     * @param hostTextView span 的宿主（`AnimatedImageSpan` 靠它转发 invalidate）
     * @param text 含 `\uFFFC` 占位符的正文
     * @param emotions 与占位符一一对应的资源路径（绝对路径或资产相对路径）
     * @param targetSizePx 解码目标边长（px）。`0` = 不降采样（旧行为）。
     *   调用方传 [InlineEmoji.sizePx]，让解码器按实际显示尺寸缩图
     *   （蓝图 §4.4 第 3 项）；不传则退回「解全尺寸再缩」的老路。
     */
    fun build(
        hostTextView: TextView,
        text: String,
        emotions: List<String>,
        targetSizePx: Int = 0,
    ): android.text.SpannableString {
        val spannable = android.text.SpannableString(text)
        if (emotions.isEmpty()) return spannable
        val context = hostTextView.context
        val viewport = PartnerPackFiles.readActiveSeatViewport(context)
        // 配对统一走 [placeholderPairs]（唯一配对实现），本函数只管解码与贴 span。
        for ((position, assetPath) in placeholderPairs(text, emotions)) {
            val drawable = InlineEmoji.decode(context, assetPath, targetSizePx)
            if (drawable == null) {
                // 解不出来：**不贴空 span**（贴了会多一段空隙）。
                continue
            }
            val span = AnimatedImageSpan(
                hostTextView,
                drawable,
                InlineEmoji.sizePx(context),
                viewport,
            )
            spannable.setSpan(
                span,
                position,
                position + 1,
                android.text.Spanned.SPAN_EXCLUSIVE_EXCLUSIVE,
            )
        }
        return spannable
    }
}
