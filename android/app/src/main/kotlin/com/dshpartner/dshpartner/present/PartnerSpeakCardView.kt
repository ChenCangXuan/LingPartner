package com.dshpartner.dshpartner.present

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.text.Spanned
import android.text.TextUtils
import android.util.Log
import android.util.TypedValue
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityManager
import android.widget.FrameLayout
import android.widget.TextView
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/** 一次上屏的说话卡内容。 */
internal data class SpeakCardSpec(
    val host: SpeakCardHost,
    val displayName: String,
    val eyebrow: String,
    val body: String,
    val emotions: List<String> = emptyList(),
    val actions: List<BubbleActionSpec> = emptyList(),
    val themeColors: Map<String, String>? = null,
    val figureAnimPath: String? = null,
    val figureStillPath: String? = null,
    val verifiedPack: String? = null,
    val baselineY: Float? = null,
    val hintText: String? = null,
    val chipText: String? = null,
    val schedule: SpeakCardSchedule? = null,
    val fontScale: Float = 1f,
    val durationOverrideMs: Long? = null,
)

/**
 * 伙伴说话卡：三宿主共用的那一个原生视图（契约 `08` §8.9.6）。
 *
 * 构图（用户定稿图口径）：
 * 1. **立绘半身入卡**：立绘在卡片左上角，下沿被台阶低边齐平裁掉，头部破出卡片上沿；
 * 2. **名字与眉题同行**：名字贴着立绘右侧，眉题靠右，都是主上沿那一行的字；
 * 3. **正文直接可上下滚动**：段落与引用块排开，停靠位只落在行顶或末尾，静止时看不到半截字；
 * 4. **分隔线下接日程胶囊**，再往下是一排等宽的胶囊按钮。
 *
 * ## 为什么这个类不碰 WindowManager
 *
 * 应用内态要把同一个视图嵌进 Flutter 的平台视图里。只要这个类自己开窗口、自己读窗口类型，
 * 它就再也进不了别人的视图树。所以窗口、位置、时长全部由宿主决定，组件只负责
 * 「按给定宽度画成多高」并把总高度报回去（[windowHeightPx]）。
 *
 * ## 命中区
 *
 * 卡片矩形 ∪ 立绘可见墨迹矩形。落在两者之外的触摸**一律不响应、也不移除卡片**。
 */
internal class PartnerSpeakCardView(
    context: Context,
    /** 点卡片、立绘、正文 = 「找她」：悬浮窗开快聊、应用内回主对话、锁屏走解锁回复。 */
    private val onOpenPartner: () -> Unit = {},
    /** 收起（横滑 / 自动消失 / 闲置）。reason 取 swipe / timeout / idle。 */
    private val onDismiss: (reason: String) -> Unit = {},
    /** 动作行点击。 */
    private val onAction: (BubbleActionSpec) -> Unit = {},
) : FrameLayout(context), SpeakCardTouchHost {

    private val mainHandler = Handler(Looper.getMainLooper())
    private val density: Float = context.resources.displayMetrics.density.takeIf { it > 0f } ?: 1f

    private val slotPlayer = PartnerSlotPlayer { assetPath -> PartnerPackFiles.open(context, assetPath) }
    private val figureLoader = SpeakCardFigureLoader(context, slotPlayer)
    private val textComposer = SpeakCardTextComposer(context)
    private val textMetrics = SpeakCardTextMetrics(context, density)
    private val touchController = SpeakCardTouchController(this, context)
    private val inlineSpans = mutableListOf<AnimatedImageSpan>()

    private var spec: SpeakCardSpec = SpeakCardSpec(
        host = SpeakCardHost.OVERLAY,
        displayName = "伙伴",
        eyebrow = "伙伴消息",
        body = "",
    )
    private var metrics: SpeakCardMetrics = SpeakCardGeometry.metrics(
        host = SpeakCardHost.OVERLAY,
        screenWidthDp = 411f,
        screenHeightDp = 891f,
        hasChip = false,
        hasHintRow = false,
        actionCount = 0,
        fontScale = 1f,
    )
    private var placement: SpeakCardFigurePlacement = SpeakCardGeometry.figurePlacement(
        ink = FALLBACK_INK,
        box = metrics.figureBox,
        figureLeftDp = metrics.figureLeftDp,
        notchDepthDp = metrics.notchDepthDp,
        density = density,
    )
    private var colors: SpeakCardColors = SpeakCardColors.of(false)
    private var autoHidePolicy = SpeakCardAutoHidePolicy(SpeakCardHost.OVERLAY, false, null)

    private var touched = false
    private var dismissing = false
    private var announced = false
    private var autoHideRunnable: Runnable? = null
    private var overrideWidthDp: Float? = null
    private var overrideHeightDp: Float? = null
    private var availableDp: Float? = null
    private val figureTask = Runnable { if (surfaceView != null) loadFigure() }
    private var headerHeightPx = 0
    private var bodyTopPx = 0
    private var bodyViewportPx = 0
    private var cardHeightPx = 0
    private var cardTopPx = 0
    private var windowHeightPx = 0
    private var savedScrollOffset = 0

    override var scrollState: SpeakCardScrollState =
        SpeakCardScrollState(IntArray(0), IntArray(0), 0, 0, 0)
        private set

    private var surfaceView: SpeakCardSurfaceView? = null
    private var nameTextView: TextView? = null
    private var eyebrowTextView: TextView? = null
    private var bodyViewport: SpeakCardViewport? = null
    private var bodyBlocks: SpeakCardBodyBlocks? = null
    private var overlayView: SpeakCardOverlayView? = null
    private var hintTextView: TextView? = null
    private var chipView: View? = null
    private var actionsRow: View? = null

    init {
        clipChildren = false
        clipToPadding = false
        setWillNotDraw(false)
        isClickable = true
    }

    // ------------------------------------------------------------------
    // 宿主接口
    // ------------------------------------------------------------------

    /** 绑定内容并整卡重建。contentRows 只为兼容旧调用方保留，排版行数一律实测。 */
    fun bind(spec: SpeakCardSpec, contentRows: Int = 0) {
        cancelAutoHide()
        this.spec = spec
        touched = false
        dismissing = false
        announced = false
        savedScrollOffset = 0
        autoHidePolicy = SpeakCardAutoHidePolicy(spec.host, spec.actions.isNotEmpty(), spec.durationOverrideMs)
        colors = resolveColors(spec.themeColors)
        rebuild()
    }

    fun applyTheme(themeColors: Map<String, String>) {
        if (spec.themeColors == themeColors) return
        spec = spec.copy(themeColors = themeColors)
        colors = resolveColors(themeColors)
        rebuild()
    }

    /** 宿主给的屏幕尺寸变了（旋转、窗口大小变化）：按新尺寸整卡重建。 */
    fun relayout(screenWidthDp: Float, screenHeightDp: Float, availableHeightDp: Float = screenHeightDp) {
        if (overrideWidthDp == screenWidthDp && overrideHeightDp == screenHeightDp && availableDp == availableHeightDp) return
        overrideWidthDp = screenWidthDp
        overrideHeightDp = screenHeightDp
        availableDp = availableHeightDp
        rebuild()
    }

    fun metrics(): SpeakCardMetrics = metrics

    fun figurePlacement(): SpeakCardFigurePlacement = placement

    fun windowWidthPx(): Int = (metrics.cardWidthDp * density).roundToInt()

    fun windowHeightPx(): Int = windowHeightPx

    /** 卡片上沿相对窗口顶的偏移（立绘破框区的高度）。 */
    fun cardTopOffsetPx(): Int = cardTopPx

    fun hitRectsPx(): List<SpeakCardRect> = SpeakCardGeometry.hitRects(
        metrics = metrics,
        placement = placement,
        cardTopDp = cardTopPx / density,
        headerHeightDp = headerHeightPx / density,
        bodyViewportDp = bodyViewportPx / density,
    ).map { rect ->
        SpeakCardRect(rect.left * density, rect.top * density, rect.right * density, rect.bottom * density)
    }

    fun isTouched(): Boolean = touched

    fun isDismissing(): Boolean = dismissing

    /** 只读取证读数：正文能不能滚、滚到哪、视口多高（不改任何状态）。 */
    fun scrollProbe(): Map<String, Any?> = mapOf(
        "offset" to scrollState.offset,
        "maxScroll" to scrollState.maxScroll,
        "contentFits" to scrollState.contentFits,
        // Probe reports overflow, independently of whether this host draws a scrollbar.
        "scrollable" to !scrollState.contentFits,
        "visibleRows" to scrollState.visibleRowCount(metrics.maxRows),
        "lineHeightDp" to metrics.bodyLineHeightDp,
        "viewportPx" to bodyViewportPx,
        "cardHeightPx" to cardHeightPx,
        "windowHeightPx" to windowHeightPx,
    )

    /** 开始自动消失倒计时（宿主在真正上屏之后调用）。 */
    fun startAutoHide() {
        cancelAutoHide()
        val delay = autoHidePolicy.nextTimeoutMs(touched)
        if (delay <= 0L) return
        val runnable = Runnable {
            autoHideRunnable = null
            if (dismissing) return@Runnable
            if (touched) onDismiss("idle") else onDismiss("timeout")
        }
        autoHideRunnable = runnable
        mainHandler.postDelayed(runnable, delay)
    }

    fun cancelAutoHide() {
        autoHideRunnable?.let { mainHandler.removeCallbacks(it) }
        autoHideRunnable = null
    }

    /** 发一条读屏播报（悬浮窗上屏时由宿主调用）。 */
    fun announceForAccessibilityIfNeeded() {
        if (announced) return
        announced = true
        try {
            val manager = context.getSystemService(Context.ACCESSIBILITY_SERVICE) as? AccessibilityManager
            if (manager == null || !manager.isEnabled) return
            val event = AccessibilityEvent.obtain(AccessibilityEvent.TYPE_ANNOUNCEMENT).apply {
                packageName = context.packageName
                className = PartnerSpeakCardView::class.java.name
                text.add(textComposer.announcement(spec.displayName, spec.body))
                chipView?.contentDescription?.let { text.add(it) }
            }
            manager.sendAccessibilityEvent(event)
        } catch (error: Throwable) {
            Log.w(TAG, "announce failed: " + error.javaClass.simpleName)
        }
    }

    /** 释放所有原生资源（窗口收起时必须调用）。 */
    fun release() {
        dismissing = true
        animate().cancel()
        cancelAutoHide()
        touchController.cancel()
        slotPlayer.stopCurrent()
        clearChildren()
        surfaceView?.releaseBitmaps()
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val width = resolveSize(windowWidthPx(), widthMeasureSpec)
        val height = resolveSize(windowHeightPx, heightMeasureSpec)
        setMeasuredDimension(width, height)
        // 子视图的尺寸全部由布局参数写死，这里替 FrameLayout 把它们量出来——
        // 不量的话子视图一律是 0x0：底面画得出纸面却裁掉了立绘，正文被视口整段裁没。
        for (i in 0 until childCount) {
            val child = getChildAt(i)
            val params = child.layoutParams
            child.measure(
                getChildMeasureSpec(widthMeasureSpec, 0, params.width),
                getChildMeasureSpec(heightMeasureSpec, 0, params.height),
            )
        }
    }

    // ------------------------------------------------------------------
    // 构建
    // ------------------------------------------------------------------

    private fun rebuild() {
        clearChildren()
        slotPlayer.stopCurrent()
        val widthDp = overrideWidthDp ?: textMetrics.screenWidthDp()
        val heightDp = overrideHeightDp ?: textMetrics.screenHeightDp()
        val safeHeight = availableDp ?: textMetrics.availableHeightDp(spec.host)
        val narrowHeight = safeHeight < widthDp || resources.configuration.fontScale >= 1.5f
        val information = spec.schedule ?: SpeakCardSchedule.legacy(spec.chipText)
        val schedule = information.takeUnless { narrowHeight }
        metrics = SpeakCardGeometry.metrics(
            host = spec.host,
            screenWidthDp = widthDp,
            screenHeightDp = heightDp,
            hasChip = schedule != null,
            hasHintRow = !spec.hintText.isNullOrBlank(),
            actionCount = min(spec.actions.size, SpeakCardTokens.MAX_ACTIONS),
            fontScale = spec.fontScale,
        )
        val cardWidthPx = (metrics.cardWidthDp * density).roundToInt()
        val padXPx = (metrics.padXDp * density).roundToInt()
        val bodyWidthPx = (metrics.bodyWidthDp * density).roundToInt()
        val row = SpeakCardActionRowBuilder.build(context, spec.actions, colors, bodyWidthPx) { action ->
            if (!dismissing) onAction(action)
        }
        fun measured(view: View?): Int {
            if (view == null) return 0
            view.measure(MeasureSpec.makeMeasureSpec(bodyWidthPx, MeasureSpec.EXACTLY),
                MeasureSpec.makeMeasureSpec(0, MeasureSpec.UNSPECIFIED))
            return view.measuredHeight
        }
        val hint = spec.hintText?.takeIf { it.isNotBlank() && !narrowHeight }?.let {
            SpeakCardActionRowBuilder.buildHintRow(context, it, colors)
        }
        val rowHeight = measured(row)
        val hintHeight = measured(hint)
        val chipHeight = SpeakCardChip.height(context)
        metrics = metrics.copy(
            actionHeightDp = rowHeight / density, hintHeightDp = hintHeight / density,
            chipHeightDp = chipHeight / density,
        )
        val notchDepthPx = metrics.notchDepthDp * density
        placement = SpeakCardGeometry.figurePlacement(
            FALLBACK_INK, metrics.figureBox, metrics.figureLeftDp, metrics.notchDepthDp, density,
        )
        cardTopPx = (placement.zoneDp * density).roundToInt()

        // 姓名是签名，来源与投递时刻是索引。窄屏或放大字号改为上下两行，不让时刻挤掉姓名。
        val bandLeftPx = (metrics.headerLeftDp * density).roundToInt()
        val bandWidthPx = max(1, cardWidthPx - padXPx - bandLeftPx)
        val gapPx = (SpeakCardTokens.HEADER_GAP_DP * density).roundToInt()
        val name = buildNameView()
        val eyebrow = buildEyebrowView()
        val stacked = name.paint.measureText(spec.displayName) + eyebrow.paint.measureText(spec.eyebrow) +
            gapPx > bandWidthPx
        if (stacked) {
            eyebrow.maxLines = 2
            eyebrow.gravity = Gravity.START or Gravity.CENTER_VERTICAL
            if (eyebrow.paint.measureText(spec.eyebrow) > bandWidthPx && " · " in spec.eyebrow) {
                eyebrow.text = spec.eyebrow.replace(" · ", "\n")
            }
        }
        name.contentDescription = spec.displayName
        eyebrow.contentDescription = spec.eyebrow
        for (tag in listOf(name, eyebrow)) tag.measure(
            MeasureSpec.makeMeasureSpec(bandWidthPx, MeasureSpec.AT_MOST),
            MeasureSpec.makeMeasureSpec(0, MeasureSpec.UNSPECIFIED),
        )
        val stackGap = (SpeakCardTokens.ACTION_EDGE_DP * density).roundToInt()
        headerHeightPx = if (stacked) name.measuredHeight + stackGap + eyebrow.measuredHeight + stackGap * 2
            else max(name.measuredHeight, eyebrow.measuredHeight) + stackGap * 2
        val bandHeightPx = max(notchDepthPx, headerHeightPx.toFloat())
        bodyTopPx = (bandHeightPx + SpeakCardTokens.BODY_TOP_GAP_DP * density).roundToInt()

        // 正文块与行网格。
        val blocks = SpeakCardBodyBlocks(context)
        // 已核对的任务快照是标题和事实时间，不把用户起的任务名误当 Markdown 指令。
        val parsed = if (spec.host == SpeakCardHost.WAKE) {
            spec.body.lines().filter(String::isNotBlank).map { SpeakCardBlock(SpeakCardBlockKind.PARAGRAPH, it) }
        } else textComposer.parse(spec.body)
        if (parsed.isEmpty()) {
            blocks.addBlock(
                textComposer.buildBlockView(SpeakCardBlock(SpeakCardBlockKind.PARAGRAPH, " "), metrics, colors, emptyList()),
                0,
            )
        }
        var emotionCursor = 0
        parsed.forEachIndexed { index, block ->
            val count = block.text.count { it == LightMarkdownStyler.INLINE_PLACEHOLDER }
            val slice = spec.emotions.subList(
                emotionCursor,
                min(emotionCursor + count, spec.emotions.size),
            )
            emotionCursor += slice.size
            val lead = index == 0 && block.kind == SpeakCardBlockKind.PARAGRAPH
            val blockView = textComposer.buildBlockView(block, metrics, colors, slice, lead = lead)
            if (lead && spec.host != SpeakCardHost.WAKE) {
                // 按真实字号、排版后的行数判定。Markdown 标记和表情源串不参与计数。
                measured(blockView)
                if (blockView.lineCount > 2) {
                    blockView.typeface = PartnerFonts.sansRegular(context)
                    blockView.setTextSize(TypedValue.COMPLEX_UNIT_SP, metrics.bodyTextSizeSp)
                }
            }
            startInlineSpans(blockView)
            val gapDp = when {
                index == 0 -> 0f
                block.kind == SpeakCardBlockKind.QUOTE ||
                    parsed[index - 1].kind == SpeakCardBlockKind.QUOTE -> SpeakCardTokens.QUOTE_GAP_DP
                else -> SpeakCardTokens.PARAGRAPH_GAP_DP
            }
            blocks.addBlock(blockView, (gapDp * density).roundToInt())
        }
        // 低横屏/大字：把日程和说明纳入同一整行滚动区，让三枚动作始终占独立高度。
        if (narrowHeight) {
            val facts = information?.run { listOf(date, time, title).filter {
                it.isNotBlank() && !spec.body.contains(it)
            }.joinToString(" · ") }
            for (literal in listOfNotNull(facts, spec.hintText).filter(String::isNotBlank)) {
                val line = SpeakCardActionRowBuilder.buildHintRow(context, literal, colors)
                blocks.addBlock(line, (SpeakCardTokens.PARAGRAPH_GAP_DP * density).roundToInt())
            }
        }
        blocks.measure(
            MeasureSpec.makeMeasureSpec(bodyWidthPx, MeasureSpec.EXACTLY),
            MeasureSpec.makeMeasureSpec(0, MeasureSpec.UNSPECIFIED),
        )
        val contentHeightPx = blocks.measuredHeight
        val pitchPx = textMetrics.naturalLinePitchPx(
            metrics.bodyTextSizeSp,
            metrics.bodyLineHeightDp * density,
        )
        val chromeDp = SpeakCardGeometry.cardHeightDp(metrics, headerHeightPx / density, 0f) +
            SpeakCardTokens.WINDOW_SHADOW_BOTTOM_DP
        // 屏幕变矮或系统字体放大时，先缩正文视口，操作与日程始终留在可见区域。
        // 小横屏先收紧立绘占高，不缩文字、不把操作挤出触摸区。
        val firstLinePx = blocks.lineBottoms.firstOrNull() ?: contentHeightPx
        val maxTop = max(0f, (safeHeight - chromeDp) * density - firstLinePx)
        if (maxTop < cardTopPx) {
            val box = metrics.figureBox
            val reducedH = max(notchDepthPx, maxTop + notchDepthPx - SpeakCardTokens.FIGURE_ZONE_PAD_DP * density) / density
            val reducedW = box.widthDp * reducedH / box.heightDp
            metrics = metrics.copy(
                figureBox = SpeakCardFigureBox(reducedW, reducedH),
                figureLeftDp = metrics.figureLeftDp + (box.widthDp - reducedW) / 2,
            )
            placement = SpeakCardGeometry.figurePlacement(
                FALLBACK_INK, metrics.figureBox, metrics.figureLeftDp, metrics.notchDepthDp, density,
            )
            cardTopPx = (placement.zoneDp * density).roundToInt()
        }
        val spacePx = (safeHeight - chromeDp) * density - cardTopPx
        // 行数预算只限文字。留出引用内距与段间距，不让六行短文仅因排版就被截断。
        val rows = blocks.lineBottoms
        val rowLimit = if (rows.size <= metrics.maxRows) contentHeightPx else rows[metrics.maxRows - 1]
        bodyViewportPx = SpeakCardGeometry.viewportHeightPx(
            lineBottoms = blocks.lineBottoms,
            contentHeightPx = contentHeightPx,
            budgetPx = min(min(rowLimit.toFloat(), metrics.maxRows * pitchPx * 1.65f), spacePx),
        )
        scrollState = SpeakCardScrollState(
            lineTops = blocks.lineTops,
            lineBottoms = blocks.lineBottoms,
            viewportHeightPx = bodyViewportPx,
            contentHeightPx = contentHeightPx,
            endPadPx = (SpeakCardTokens.SCROLL_END_PAD_DP * density).roundToInt(),
            minThumbPx = (SpeakCardTokens.SCROLLBAR_MIN_THUMB_DP * density).roundToInt(),
            scrollbarVerticalInsetPx = (SpeakCardTokens.SCROLLBAR_VERTICAL_INSET_DP * density).roundToInt(),
        )
        scrollState.scrollTo(savedScrollOffset)

        cardHeightPx = (
            SpeakCardGeometry.cardHeightDp(metrics, headerHeightPx / density, bodyViewportPx / density) * density
            ).roundToInt()
        windowHeightPx = cardTopPx + cardHeightPx +
            (SpeakCardTokens.WINDOW_SHADOW_BOTTOM_DP * density).roundToInt()

        // 底面（投影、纸、描边、立绘）。
        val surface = SpeakCardSurfaceView(context)
        surface.setCard(
            widthPx = cardWidthPx.toFloat(),
            heightPx = cardHeightPx.toFloat(),
            radiusPx = metrics.cardRadiusDp * density,
            notchDepthPx = notchDepthPx,
            notchFloorPx = metrics.notchFloorDp * density,
            notchRisePx = metrics.notchRiseDp * density,
            zonePx = cardTopPx.toFloat(),
            colors = colors,
        )
        addView(surface, LayoutParams(cardWidthPx, windowHeightPx))
        surfaceView = surface

        // 名字行。
        fun headerTop(view: TextView) = cardTopPx + ((bandHeightPx - view.measuredHeight) / 2f).roundToInt()
        addView(
            name,
            LayoutParams(name.measuredWidth, name.measuredHeight).apply {
                leftMargin = bandLeftPx
                topMargin = if (stacked) cardTopPx + stackGap else headerTop(name)
            },
        )
        nameTextView = name
        addView(
            eyebrow,
            LayoutParams(eyebrow.measuredWidth, eyebrow.measuredHeight).apply {
                leftMargin = if (stacked) bandLeftPx else cardWidthPx - padXPx - eyebrow.measuredWidth
                topMargin = if (stacked) cardTopPx + name.measuredHeight + stackGap * 2 else headerTop(eyebrow)
            },
        )
        eyebrowTextView = eyebrow

        // 正文视口与覆盖层。
        val viewport = SpeakCardViewport(context)
        viewport.addView(blocks, LayoutParams(bodyWidthPx, contentHeightPx))
        addView(
            viewport,
            LayoutParams(bodyWidthPx, bodyViewportPx).apply {
                leftMargin = padXPx
                topMargin = cardTopPx + bodyTopPx
            },
        )
        bodyViewport = viewport
        bodyBlocks = blocks
        val overlay = SpeakCardOverlayView(context)
        overlay.bind(scrollState, bodyWidthPx, metrics.showsScrollbar, colors)
        addView(
            overlay,
            LayoutParams(bodyWidthPx + (SpeakCardTokens.SCROLL_SLOT_DP * density).roundToInt(), bodyViewportPx).apply {
                leftMargin = padXPx
                topMargin = cardTopPx + bodyTopPx
            },
        )
        overlayView = overlay

        // 提示行、分隔线、日程胶囊、动作行。
        var cursor = cardTopPx + bodyTopPx + bodyViewportPx
        if (hint != null) {
            addView(hint, LayoutParams(bodyWidthPx, hintHeight).apply {
                leftMargin = padXPx
                topMargin = cursor
            })
            hintTextView = hint
            cursor += hintHeight
        }
        if (schedule != null) {
            cursor += (SpeakCardTokens.DIVIDER_TOP_DP * density).roundToInt()
            val divider = View(context).apply {
                setBackgroundColor(colors.hairline)
                importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
            }
            val dividerHeight = max(1, (SpeakCardTokens.DIVIDER_HEIGHT_DP * density).roundToInt())
            addView(
                divider,
                LayoutParams(bodyWidthPx, dividerHeight).apply {
                    leftMargin = padXPx
                    topMargin = cursor
                },
            )
            cursor += dividerHeight + (SpeakCardTokens.DIVIDER_BOTTOM_DP * density).roundToInt()
            val chip = SpeakCardChip.build(context, schedule, colors, bodyWidthPx)
            addView(
                chip,
                LayoutParams(bodyWidthPx, chipHeight).apply {
                    leftMargin = padXPx
                    topMargin = cursor
                },
            )
            chipView = chip
            cursor += chipHeight
        }
        if (row != null) {
            cursor += (SpeakCardTokens.ACTION_TOP_GAP_DP * density).roundToInt()
            addView(
                row,
                LayoutParams(bodyWidthPx, rowHeight).apply {
                    leftMargin = padXPx
                    topMargin = cursor
                },
            )
            actionsRow = row
        }

        applyScroll()
        mainHandler.post(figureTask)
        requestLayout()
    }

    private fun buildNameView(): TextView = TextView(context).apply {
        typeface = PartnerFonts.sansMedium(context)
        setTextSize(TypedValue.COMPLEX_UNIT_SP, SpeakCardTokens.NAME_TEXT_SP)
        setTextColor(colors.ink)
        includeFontPadding = false
        gravity = Gravity.CENTER_VERTICAL
        maxLines = 1
        ellipsize = TextUtils.TruncateAt.END
        isClickable = false
        isFocusable = false
        text = spec.displayName
    }

    private fun buildEyebrowView(): TextView = TextView(context).apply {
        typeface = PartnerFonts.sansRegular(context)
        setTextSize(TypedValue.COMPLEX_UNIT_SP, SpeakCardTokens.EYEBROW_TEXT_SP)
        setTextColor(colors.inkSoft)
        includeFontPadding = false
        gravity = Gravity.CENTER_VERTICAL or Gravity.END
        maxLines = 2
        ellipsize = TextUtils.TruncateAt.END
        isClickable = false
        isFocusable = false
        text = spec.eyebrow
    }

    private fun loadFigure() {
        try {
            val loaded = figureLoader.load(
                animPath = spec.figureAnimPath,
                pinned = spec.host == SpeakCardHost.WAKE,
                verifiedPack = spec.verifiedPack,
                stillPath = spec.figureStillPath,
                declaredBaselineY = spec.baselineY,
                box = metrics.figureBox,
                figureLeftDp = metrics.figureLeftDp,
                notchDepthDp = metrics.notchDepthDp,
                density = density,
                seedInk = FALLBACK_INK,
                seedPlacement = placement,
            )
            placement = loaded.placement
            if (loaded.animation != null) {
                val motion = SpeakCardMotionView(context, loaded.animation, placement, cardTopPx)
                addView(motion, 0, LayoutParams(motion.layerWidthPx, motion.layerHeightPx))
            } else {
                surfaceView?.setFigure(loaded.bitmap, placement, cardTopPx.toFloat())
            }
        } catch (error: Throwable) {
            Log.w(TAG, "loadFigure failed: " + error.javaClass.simpleName)
        }
    }

    private fun clearChildren() {
        mainHandler.removeCallbacks(figureTask)
        releaseInlineSpans()
        surfaceView?.releaseBitmaps()
        removeAllViews()
        surfaceView = null
        nameTextView = null
        eyebrowTextView = null
        bodyViewport = null
        bodyBlocks = null
        overlayView = null
        hintTextView = null
        chipView = null
        actionsRow = null
    }

    private fun resolveColors(themeColors: Map<String, String>?): SpeakCardColors =
        SpeakCardColors.resolve(themeColors?.takeIf { it.isNotEmpty() } ?: mapOf(
            "isDark" to ((resources.configuration.uiMode and android.content.res.Configuration.UI_MODE_NIGHT_MASK) ==
                android.content.res.Configuration.UI_MODE_NIGHT_YES).toString(),
        ))

    private fun startInlineSpans(host: TextView) {
        val text = host.text as? Spanned ?: return
        for (span in text.getSpans(0, text.length, AnimatedImageSpan::class.java)) {
            span.start()
            inlineSpans += span
        }
    }

    private fun releaseInlineSpans() {
        for (span in inlineSpans) {
            try {
                span.release()
            } catch (_: Throwable) {
            }
        }
        inlineSpans.clear()
    }

    // ------------------------------------------------------------------
    // 手势宿主（SpeakCardTouchHost）
    // ------------------------------------------------------------------

    override fun applyScroll() {
        savedScrollOffset = scrollState.offset
        bodyBlocks?.scrollTo(0, scrollState.offset)
        overlayView?.refresh()
    }

    override fun isInsideHitRegion(x: Float, y: Float): Boolean {
        val rects = hitRectsPx()
        for (rect in rects) {
            if (rect.contains(x, y)) return true
        }
        return false
    }

    override fun cardWidthPx(): Int = (metrics.cardWidthDp * density).roundToInt()

    override fun currentTranslationX(): Float = translationX

    override fun setDragTranslation(dx: Float, alpha: Float) {
        translationX = dx
        this.alpha = alpha
    }

    override fun springBack() {
        animate().translationX(0f).alpha(1f).setDuration(160L).start()
    }

    override fun swipeOut() {
        if (dismissing) return
        dismissing = true
        val target = if (translationX >= 0f) width.toFloat() else -width.toFloat()
        animate()
            .translationX(target)
            .alpha(0f)
            .setDuration(SpeakCardTokens.SWIPE_OUT_MS)
            .withEndAction { onDismiss("swipe") }
            .start()
    }

    override fun isDismissingNow(): Boolean = dismissing

    override fun onFirstTouch() {
        touched = true
        cancelAutoHide()
    }

    override fun onInitializeAccessibilityNodeInfo(info: android.view.accessibility.AccessibilityNodeInfo) {
        super.onInitializeAccessibilityNodeInfo(info)
        info.isDismissable = true
        info.addAction(android.view.accessibility.AccessibilityNodeInfo.AccessibilityAction.ACTION_DISMISS)
        info.isScrollable = !scrollState.contentFits
        if (!scrollState.isAtStart) info.addAction(android.view.accessibility.AccessibilityNodeInfo.ACTION_SCROLL_BACKWARD)
        if (!scrollState.isAtEnd) info.addAction(android.view.accessibility.AccessibilityNodeInfo.ACTION_SCROLL_FORWARD)
    }

    override fun performAccessibilityAction(action: Int, arguments: android.os.Bundle?): Boolean {
        if (dismissing) return false
        val delta = when (action) {
            android.view.accessibility.AccessibilityNodeInfo.ACTION_DISMISS -> { swipeOut(); return true }
            android.view.accessibility.AccessibilityNodeInfo.ACTION_SCROLL_FORWARD -> bodyViewportPx
            android.view.accessibility.AccessibilityNodeInfo.ACTION_SCROLL_BACKWARD -> -bodyViewportPx
            else -> return super.performAccessibilityAction(action, arguments)
        }
        val old = scrollState.offset
        scrollState.dragBy(delta)
        scrollState.snap()
        if (old == scrollState.offset) return false
        onFirstTouch()
        applyScroll()
        startAutoHide()
        sendAccessibilityEvent(AccessibilityEvent.TYPE_VIEW_SCROLLED)
        return true
    }

    override fun onTap() { performClick() }

    override fun performClick(): Boolean {
        if (dismissing) return false
        super.performClick()
        onOpenPartner()
        return true
    }

    override fun onInterceptTouchEvent(ev: MotionEvent): Boolean = touchController.onInterceptTouchEvent(ev)

    override fun onTouchEvent(ev: MotionEvent): Boolean = touchController.onTouchEvent(ev)

    override fun dispatchTouchEvent(ev: MotionEvent): Boolean {
        return try {
            if (dismissing) return false
            when (ev.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    if (!isInsideHitRegion(ev.x, ev.y)) return false
                    onFirstTouch()
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    if (touched) startAutoHide()
                }
            }
            super.dispatchTouchEvent(ev)
        } catch (error: Throwable) {
            Log.w(TAG, "dispatchTouchEvent failed: " + error.javaClass.simpleName)
            false
        }
    }

    private companion object {
        const val TAG = "PartnerSpeakCard"

        /** 兜底墨迹：整帧且偏瘦高，保证破框区按最坏情况预留，真实立绘装进来不会顶出窗口。 */
        val FALLBACK_INK = SpeakCardFigureInk(
            sourceWidth = 1000,
            sourceHeight = 3000,
            inkLeft = 0,
            inkRight = 999,
            inkTop = 0,
            baseline = 2999,
        )
    }
}
