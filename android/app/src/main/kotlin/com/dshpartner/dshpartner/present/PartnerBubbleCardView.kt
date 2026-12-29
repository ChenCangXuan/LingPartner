package com.dshpartner.dshpartner.present

import android.content.Context
import android.graphics.PixelFormat
import android.graphics.Rect
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.text.SpannableString
import android.text.TextUtils
import android.util.Log
import android.util.TypedValue
import android.view.Gravity
import android.view.MotionEvent
import android.view.VelocityTracker
import android.view.View
import android.view.ViewConfiguration
import android.view.ViewGroup
import android.view.WindowManager
import android.view.animation.DecelerateInterpolator
import android.view.animation.OvershootInterpolator
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import org.json.JSONObject
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * Hades 角色坐角破框一体式悬浮对话框（`08` §8.9.5）。
 *
 * 相比旧版「独立小宠 + 漂移白框」的割裂呈现：
 * 1. **一体破框构图**：弹出时由 [PartnerOverlayWindow] 临时隐藏独立边缘小宠，
 *    对话框内置动态半身立绘（靠左停靠坐落左上角、靠右停靠自动镜像至右上角），
 *    头肩自然突破主面板上沿 `18dp`；
 * 2. **双层肩章铭牌**：紧贴立绘内侧肩部压印衬线粗体伙伴名 + 主题色点消息性质；
 * 3. **对称 16dp 屏距与 18dp 顶距安全区**：宽与位置由 [BubbleLayoutMath] 纯算法统一计算；
 * 4. **直觉手势**：按住任意非按钮区即暂停倒计时（松手恢复合理阅读余量，不误触快聊），
 *    水平轻扫超 25% 面板宽或快速甩动跟手收起并恢复贴边小宠；
 * 5. **全链路兜底与单向事件流**：不直写业务库，所有动作经 [onInteraction] 回传 Flutter，
 *    全部窗口与触摸入口均有 `try/catch(Throwable)` 观测兜底。
 */
internal class PartnerBubbleCardView(
    private val context: Context,
    private val windowManager: WindowManager,
    private val onInteraction: (
        bubbleId: String,
        event: String,
        actionId: String?,
        actionKind: String?,
        payload: Map<String, String>,
        bubbleText: String,
    ) -> Unit,
    private val onVisibilityChanged: (visible: Boolean) -> Unit = {},
) {

    private val mainHandler = Handler(Looper.getMainLooper())
    private val inlineSpans = mutableListOf<AnimatedImageSpan>()
    private val portraitSlotPlayer = PartnerSlotPlayer { assetPath ->
        PartnerPackFiles.open(context, assetPath)
    }
    private val holdTimer = BubbleHoldTimerState()

    private var rootFrame: SwipeBubbleRootView? = null
    private var headerRefs: HadesHeaderRefs? = null
    private var bodyTextView: TextView? = null
    private var actionButtonSpecs: List<Pair<FrameLayout, Boolean>> = emptyList()
    private var layoutParams: WindowManager.LayoutParams? = null

    private var currentBubbleId: String = ""
    private var currentBubbleText: String = ""
    private var currentTaskId: String? = null
    private var currentOccurrenceId: String? = null
    private var currentThemeColors: Map<String, String> = emptyMap()

    private var currentAnchorY: Int = 0
    private var currentPetH: Int = 0
    private var currentDockSide: DockSide = DockSide.LEFT
    private var currentTopInset: Int = 0
    private var currentBottomInset: Int = 0

    private var hideRunnable: Runnable? = null
    private var dismissing: Boolean = false

    fun isShowing(): Boolean = rootFrame != null && !dismissing

    fun show(
        bubbleId: String,
        text: String,
        emotions: List<String> = emptyList(),
        category: String? = null,
        actions: List<BubbleActionSpec> = emptyList(),
        durationMs: Long? = null,
        important: Boolean = false,
        anchorX: Int = 0,
        anchorY: Int,
        petWidth: Int = 0,
        petHeight: Int,
        dockSide: Dock.Side,
        topInset: Int,
        bottomInset: Int,
        themeColors: Map<String, String> = emptyMap(),
        displayName: String? = null,
        portraitAnimPath: String? = null,
        portraitStillPath: String? = null,
        seatViewport: SeatViewportSpec = SeatViewportSpec(),
        taskId: String? = null,
        occurrenceId: String? = null,
    ): Boolean {
        val cleanText = text.trim()
        if (cleanText.isEmpty()) return false

        val wasAlreadyShowing = rootFrame != null
        var visibilityRestoredOnError = false
        return try {
            // 替换旧对话框时不提前触发 onVisibilityChanged(false)，避免贴边小宠闪回一帧。
            removeWindowImmediate(
                silent = true,
                notifyDismiss = false,
                notifyVisibility = false,
            )

            currentBubbleId = bubbleId.ifBlank { "bubble_${System.currentTimeMillis()}" }
            currentBubbleText = cleanText
            currentTaskId = taskId?.takeIf { it.isNotBlank() }
            currentOccurrenceId = occurrenceId?.takeIf { it.isNotBlank() }
            currentThemeColors = themeColors
            currentAnchorY = anchorY
            currentPetH = max(1, petHeight)
            currentDockSide = DockSide.from(dockSide)
            currentTopInset = topInset
            currentBottomInset = bottomInset
            dismissing = false

            val cappedActions = actions.take(BubbleLayoutMath.MAX_ACTIONS)
            val palette = HadesDialogStyle.resolvePalette(themeColors)
            val resolvedName = displayName?.takeIf { it.isNotBlank() } ?: "伙伴"
            val categoryLabel = BubbleLayoutMath.normalizeCategoryLabel(category, important)

            val (screenWidthPx, screenHeightPx) = displaySizePx()
            val density = safeDensity()
            val dialogWidthPx = BubbleLayoutMath.computeDialogWidthPx(
                screenWidth = screenWidthPx,
                screenHeight = screenHeightPx,
                density = density,
            )

            val wrapper = SwipeBubbleRootView(
                context = context,
                onHoldStart = { pauseAutoHide() },
                onHoldEnd = { resumeAutoHide() },
                onBodyTap = { handleBodyTap() },
                onSwipeDismiss = { direction -> animateAndDismiss(direction) },
            ).apply {
                clipChildren = false
                clipToPadding = false
            }

            val refs = HadesDialogStyle.buildHadesShell(
                context = context,
                displayName = resolvedName,
                categoryLabel = categoryLabel,
                dockSide = currentDockSide,
                palette = palette,
            )

            // 加载坐角半身动态立绘（复用 PartnerSlotPlayer + PartnerPackFiles）。
            HadesDialogStyle.loadBustVisual(
                context = context,
                slotPlayer = portraitSlotPlayer,
                portraitView = refs.portraitView,
                animPath = portraitAnimPath,
                stillPath = portraitStillPath,
                seatViewport = seatViewport,
            )

            val bodyView = TextView(context).apply {
                typeface = PartnerFonts.sans()
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 14.5f)
                setTextColor(palette.textPrimary)
                setLineSpacing((safeDensity() * 4.5f), 1.0f)
                maxLines = 6
                ellipsize = TextUtils.TruncateAt.END
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                ).apply {
                    bottomMargin = if (cappedActions.isEmpty()) dp(2) else 0
                }
                val styled = LightMarkdownStyler.style(
                    cleanText,
                    codeBackground = palette.codeBg,
                    streaming = false,
                )
                val spannable = if (
                    emotions.isEmpty() ||
                    !styled.text.contains(LightMarkdownStyler.INLINE_PLACEHOLDER)
                ) {
                    SpannableString(styled.text)
                } else {
                    InlineEmojiSpans.build(
                        hostTextView = this,
                        text = styled.text,
                        emotions = emotions,
                        targetSizePx = InlineEmoji.sizePx(context),
                    )
                }
                styled.applyTo(spannable)
                this.text = spannable
                for (span in spannable.getSpans(0, spannable.length, AnimatedImageSpan::class.java)) {
                    inlineSpans.add(span)
                    span.start()
                }
            }
            refs.cardSurface.addView(bodyView)

            val builtButtons = ArrayList<Pair<FrameLayout, Boolean>>(cappedActions.size)
            if (cappedActions.isNotEmpty()) {
                val primaryIndex = resolvePrimaryActionIndex(cappedActions, important)
                val actionRow = LinearLayout(context).apply {
                    orientation = LinearLayout.HORIZONTAL
                    gravity = Gravity.CENTER_VERTICAL or
                        if (currentDockSide.isMirrored) Gravity.END else Gravity.START
                    layoutParams = LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.MATCH_PARENT,
                        LinearLayout.LayoutParams.WRAP_CONTENT,
                    ).apply {
                        topMargin = dp(4)
                    }
                }
                cappedActions.forEachIndexed { index, spec ->
                    val pillLabel = BubbleLayoutMath.clampActionLabel(spec.label)
                    if (pillLabel.isEmpty()) return@forEachIndexed
                    val isPrimary = index == primaryIndex
                    val pill = HadesDialogStyle.buildActionCapsule(
                        context = context,
                        label = pillLabel,
                        palette = palette,
                        primary = isPrimary,
                        fillWeight = if (cappedActions.size >= 3) 1f else 0f,
                        startMarginDp = if (actionRow.childCount > 0) 8 else 0,
                        onClick = { handleActionClick(spec) },
                    )
                    builtButtons.add(pill to isPrimary)
                    actionRow.addView(pill)
                }
                if (actionRow.childCount > 0) {
                    refs.cardSurface.addView(actionRow)
                    // 48dp 触控热区自带上下呼吸边距，收紧卡片底内距避免底部留白过宽。
                    val padStart = dp(if (currentDockSide.isMirrored) 16 else 18)
                    val padEnd = dp(if (currentDockSide.isMirrored) 18 else 16)
                    refs.cardSurface.setPadding(padStart, dp(8), padEnd, dp(10))
                }
            }

            wrapper.addView(
                refs.rootContainer,
                FrameLayout.LayoutParams(
                    dialogWidthPx,
                    FrameLayout.LayoutParams.WRAP_CONTENT,
                ),
            )
            wrapper.setCardTarget(refs.rootContainer)

            val widthSpec = View.MeasureSpec.makeMeasureSpec(dialogWidthPx, View.MeasureSpec.EXACTLY)
            val heightSpec = View.MeasureSpec.makeMeasureSpec(screenHeightPx, View.MeasureSpec.AT_MOST)
            wrapper.measure(widthSpec, heightSpec)
            val measuredH = wrapper.measuredHeight.coerceAtLeast(
                dp(BubbleLayoutMath.PORTRAIT_BREAKOUT_TOP_DP + 72),
            )

            val placement = BubbleLayoutMath.computePlacement(
                petY = currentAnchorY,
                petHeight = currentPetH,
                dockSide = currentDockSide,
                bubbleHeight = measuredH,
                screenWidth = screenWidthPx,
                screenHeight = screenHeightPx,
                topInset = currentTopInset,
                bottomInset = currentBottomInset,
                density = density,
                requestedWidthPx = dialogWidthPx,
            )

            val params = buildWindowParams(placement.widthPx, placement.xPx, placement.yPx)
            try {
                windowManager.addView(wrapper, params)
                rootFrame = wrapper
                headerRefs = refs
                bodyTextView = bodyView
                actionButtonSpecs = builtButtons
                layoutParams = params

                // 轻柔贴侧入场动效：靠左从左微微滑入，靠右从右微微滑入。
                val slideOffset = dp(12).toFloat()
                refs.rootContainer.alpha = 0f
                refs.rootContainer.translationX =
                    if (placement.isMirrored) slideOffset else -slideOffset
                refs.rootContainer.animate()
                    .alpha(1f)
                    .translationX(0f)
                    .setDuration(200L)
                    .setInterpolator(DecelerateInterpolator())
                    .start()

                val totalMs = if (durationMs != null && durationMs > 0L) {
                    durationMs.coerceIn(4_000L, 60_000L)
                } else {
                    BubbleLayoutMath.autoHideDelayMs(cappedActions.size)
                }
                startAutoHide(totalMs)
                if (!wasAlreadyShowing) {
                    safeNotifyVisibility(true)
                }
                true
            } catch (error: Throwable) {
                Log.w(TAG, "addView bubble failed: ${error.javaClass.simpleName}")
                portraitSlotPlayer.stopCurrent()
                releaseInlineSpans()
                if (wasAlreadyShowing) {
                    visibilityRestoredOnError = true
                    safeNotifyVisibility(false)
                }
                false
            }
        } catch (error: Throwable) {
            Log.w(TAG, "show bubble failed: ${error.javaClass.simpleName}")
            portraitSlotPlayer.stopCurrent()
            releaseInlineSpans()
            if (wasAlreadyShowing && !visibilityRestoredOnError) {
                safeNotifyVisibility(false)
            }
            false
        }
    }

    fun reposition(
        anchorX: Int = 0,
        anchorY: Int,
        petWidth: Int = 0,
        petHeight: Int,
        dockSide: Dock.Side,
        topInset: Int,
        bottomInset: Int,
    ) {
        try {
            currentAnchorY = anchorY
            currentPetH = max(1, petHeight)
            currentDockSide = DockSide.from(dockSide)
            currentTopInset = topInset
            currentBottomInset = bottomInset

            val root = rootFrame ?: return
            val refs = headerRefs ?: return
            val params = layoutParams ?: return
            if (dismissing) return

            val (screenWidthPx, screenHeightPx) = displaySizePx()
            val density = safeDensity()
            val dialogWidthPx = BubbleLayoutMath.computeDialogWidthPx(
                screenWidth = screenWidthPx,
                screenHeight = screenHeightPx,
                density = density,
            )

            // 旋转或屏幕尺寸变化时同步更新容器宽度并重测高度，始终遵守 16dp 对称屏距与横屏舒适上限。
            val containerLp = refs.rootContainer.layoutParams
            if (containerLp != null && containerLp.width != dialogWidthPx) {
                containerLp.width = dialogWidthPx
                refs.rootContainer.layoutParams = containerLp
            }
            val widthSpec = View.MeasureSpec.makeMeasureSpec(dialogWidthPx, View.MeasureSpec.EXACTLY)
            val heightSpec = View.MeasureSpec.makeMeasureSpec(screenHeightPx, View.MeasureSpec.AT_MOST)
            root.measure(widthSpec, heightSpec)
            val measuredH = root.measuredHeight.coerceAtLeast(
                if (root.height > 0) root.height else dp(BubbleLayoutMath.PORTRAIT_BREAKOUT_TOP_DP + 72),
            )

            val placement = BubbleLayoutMath.computePlacement(
                petY = anchorY,
                petHeight = currentPetH,
                dockSide = currentDockSide,
                bubbleHeight = measuredH,
                screenWidth = screenWidthPx,
                screenHeight = screenHeightPx,
                topInset = topInset,
                bottomInset = bottomInset,
                density = density,
                requestedWidthPx = dialogWidthPx,
            )
            if (params.width == placement.widthPx &&
                params.x == placement.xPx &&
                params.y == placement.yPx
            ) {
                return
            }
            params.width = placement.widthPx
            params.x = placement.xPx
            params.y = placement.yPx
            windowManager.updateViewLayout(root, params)
        } catch (error: Throwable) {
            Log.w(TAG, "reposition bubble failed: ${error.javaClass.simpleName}")
        }
    }

    fun applyTheme(themeColors: Map<String, String>) {
        if (themeColors.isEmpty() || themeColors == currentThemeColors) return
        currentThemeColors = themeColors
        try {
            val refs = headerRefs ?: return
            val palette = HadesDialogStyle.resolvePalette(themeColors)
            val bottomPadDp = if (actionButtonSpecs.isNotEmpty()) 10 else 14
            HadesDialogStyle.applyPaletteToHeader(
                context,
                refs,
                currentDockSide,
                palette,
                bottomPaddingDp = bottomPadDp,
            )
            bodyTextView?.setTextColor(palette.textPrimary)
            for ((buttonContainer, isPrimary) in actionButtonSpecs) {
                HadesDialogStyle.styleActionCapsule(context, buttonContainer, palette, isPrimary)
            }
        } catch (error: Throwable) {
            Log.w(TAG, "applyTheme bubble failed: ${error.javaClass.simpleName}")
        }
    }

    fun dismiss() {
        removeWindowImmediate(silent = true, notifyDismiss = false, notifyVisibility = true)
    }

    fun destroy() {
        removeWindowImmediate(silent = true, notifyDismiss = false, notifyVisibility = true)
    }

    private fun handleBodyTap() {
        if (dismissing) return
        try {
            val payload = LinkedHashMap<String, String>()
            currentTaskId?.let { payload["taskId"] = it }
            currentOccurrenceId?.let { payload["occurrenceId"] = it }
            val bId = currentBubbleId
            val bText = currentBubbleText
            removeWindowImmediate(silent = true, notifyDismiss = false, notifyVisibility = true)
            safeInvokeInteraction(bId, "body_tap", null, "open_quick_chat", payload, bText)
        } catch (error: Throwable) {
            Log.w(TAG, "handleBodyTap failed: ${error.javaClass.simpleName}")
        }
    }

    private fun handleActionClick(spec: BubbleActionSpec) {
        if (dismissing) return
        try {
            val payload = parsePayload(spec.payloadJson)
            currentTaskId?.let { payload.putIfAbsent("taskId", it) }
            currentOccurrenceId?.let { payload.putIfAbsent("occurrenceId", it) }
            val bId = currentBubbleId
            val bText = currentBubbleText
            removeWindowImmediate(silent = true, notifyDismiss = false, notifyVisibility = true)
            safeInvokeInteraction(bId, "action_click", spec.id, spec.kind, payload, bText)
        } catch (error: Throwable) {
            Log.w(TAG, "handleActionClick failed: ${error.javaClass.simpleName}")
        }
    }

    private fun animateAndDismiss(direction: BubbleSwipeOutcome) {
        if (dismissing) return
        try {
            dismissing = true
            cancelAutoHide()
            holdTimer.cancel()
            val container = headerRefs?.rootContainer
            val bId = currentBubbleId
            val bText = currentBubbleText
            if (container == null) {
                removeWindowImmediate(silent = true, notifyDismiss = false, notifyVisibility = true)
                safeInvokeInteraction(bId, "swipe_dismiss", null, null, emptyMap(), bText)
                return
            }
            val travel = max(dp(200), container.width + dp(48)).toFloat()
            val targetX = if (direction == BubbleSwipeOutcome.DISMISS_LEFT) -travel else travel
            container.animate()
                .translationX(targetX)
                .alpha(0f)
                .setDuration(175L)
                .setInterpolator(DecelerateInterpolator())
                .withEndAction {
                    try {
                        removeWindowImmediate(
                            silent = false,
                            notifyDismiss = false,
                            notifyVisibility = true,
                        )
                        safeInvokeInteraction(bId, "swipe_dismiss", null, null, emptyMap(), bText)
                    } catch (error: Throwable) {
                        Log.w(TAG, "swipe end action failed: ${error.javaClass.simpleName}")
                    }
                }
                .start()
        } catch (error: Throwable) {
            Log.w(TAG, "animateAndDismiss failed: ${error.javaClass.simpleName}")
            removeWindowImmediate(silent = true, notifyDismiss = false, notifyVisibility = true)
        }
    }

    private fun startAutoHide(delayMs: Long) {
        cancelAutoHide()
        val effectiveMs = holdTimer.start(delayMs, SystemClock.uptimeMillis())
        scheduleAutoHide(effectiveMs)
    }

    private fun pauseAutoHide() {
        try {
            if (holdTimer.pause(SystemClock.uptimeMillis())) {
                cancelAutoHide()
            }
        } catch (error: Throwable) {
            Log.w(TAG, "pauseAutoHide failed: ${error.javaClass.simpleName}")
        }
    }

    private fun resumeAutoHide() {
        try {
            if (dismissing || rootFrame == null) return
            val resumeDelay = holdTimer.resume(SystemClock.uptimeMillis()) ?: return
            scheduleAutoHide(resumeDelay)
        } catch (error: Throwable) {
            Log.w(TAG, "resumeAutoHide failed: ${error.javaClass.simpleName}")
        }
    }

    private fun scheduleAutoHide(delayMs: Long) {
        cancelAutoHide()
        val runnable = Runnable {
            hideRunnable = null
            try {
                if (dismissing || rootFrame == null || holdTimer.isPaused) return@Runnable
                val bId = currentBubbleId
                val bText = currentBubbleText
                removeWindowImmediate(silent = false, notifyDismiss = false, notifyVisibility = true)
                safeInvokeInteraction(bId, "timeout", null, null, emptyMap(), bText)
            } catch (error: Throwable) {
                Log.w(TAG, "autoHide runnable failed: ${error.javaClass.simpleName}")
            }
        }
        hideRunnable = runnable
        mainHandler.postDelayed(runnable, delayMs)
    }

    private fun cancelAutoHide() {
        hideRunnable?.let { mainHandler.removeCallbacks(it) }
        hideRunnable = null
    }

    private fun removeWindowImmediate(
        silent: Boolean,
        notifyDismiss: Boolean,
        notifyVisibility: Boolean,
    ) {
        cancelAutoHide()
        holdTimer.cancel()
        val root = rootFrame
        headerRefs?.rootContainer?.animate()?.cancel()
        rootFrame = null
        headerRefs = null
        bodyTextView = null
        actionButtonSpecs = emptyList()
        layoutParams = null
        portraitSlotPlayer.stopCurrent()
        releaseInlineSpans()
        if (root != null) {
            try {
                windowManager.removeViewImmediate(root)
            } catch (error: Throwable) {
                if (!silent) {
                    Log.w(TAG, "removeView bubble failed: ${error.javaClass.simpleName}")
                }
            }
            if (notifyVisibility) {
                safeNotifyVisibility(false)
            }
        }
        if (notifyDismiss && currentBubbleId.isNotEmpty()) {
            val bId = currentBubbleId
            val bText = currentBubbleText
            safeInvokeInteraction(bId, "timeout", null, null, emptyMap(), bText)
        }
        dismissing = false
    }

    private fun safeNotifyVisibility(visible: Boolean) {
        try {
            onVisibilityChanged(visible)
        } catch (error: Throwable) {
            Log.w(TAG, "onVisibilityChanged failed: ${error.javaClass.simpleName}")
        }
    }

    private fun safeInvokeInteraction(
        bubbleId: String,
        event: String,
        actionId: String?,
        actionKind: String?,
        payload: Map<String, String>,
        bubbleText: String,
    ) {
        try {
            onInteraction(bubbleId, event, actionId, actionKind, payload, bubbleText)
        } catch (error: Throwable) {
            Log.w(TAG, "onInteraction failed: ${error.javaClass.simpleName}")
        }
    }

    private fun releaseInlineSpans() {
        if (inlineSpans.isEmpty()) return
        for (span in inlineSpans) {
            try {
                span.release()
            } catch (_: Throwable) {
            }
        }
        inlineSpans.clear()
    }

    private fun resolvePrimaryActionIndex(
        actions: List<BubbleActionSpec>,
        important: Boolean,
    ): Int {
        val explicitIdx = actions.indexOfFirst { spec ->
            val kind = spec.kind.lowercase()
            val id = spec.id.lowercase()
            kind == "approve" ||
                kind == "allow" ||
                kind == "confirm" ||
                kind == "complete_task" ||
                id == "approve" ||
                id == "allow" ||
                id == "confirm"
        }
        if (explicitIdx >= 0) return explicitIdx
        return if (important && actions.isNotEmpty()) 0 else -1
    }

    private fun buildWindowParams(widthPx: Int, x: Int, y: Int): WindowManager.LayoutParams {
        val windowType = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
        } else {
            @Suppress("DEPRECATION")
            WindowManager.LayoutParams.TYPE_PHONE
        }
        return WindowManager.LayoutParams(
            widthPx,
            WindowManager.LayoutParams.WRAP_CONTENT,
            windowType,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            this.x = x
            this.y = y
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                @Suppress("DEPRECATION")
                layoutInDisplayCutoutMode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
                } else {
                    WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
                }
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                setFitInsetsTypes(0)
            }
        }
    }

    private fun displaySizePx(): Pair<Int, Int> {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val bounds = windowManager.currentWindowMetrics.bounds
            return bounds.width() to bounds.height()
        }
        @Suppress("DEPRECATION")
        val dm = android.util.DisplayMetrics()
        @Suppress("DEPRECATION")
        windowManager.defaultDisplay.getRealMetrics(dm)
        return dm.widthPixels to dm.heightPixels
    }

    private fun parsePayload(jsonText: String): MutableMap<String, String> {
        val out = LinkedHashMap<String, String>()
        val clean = jsonText.trim()
        if (clean.isEmpty()) return out
        return try {
            val obj = JSONObject(clean)
            val keys = obj.keys()
            while (keys.hasNext()) {
                val k = keys.next()
                val v = obj.opt(k) ?: continue
                val str = v.toString().trim()
                if (str.isNotEmpty()) {
                    out[k] = str
                }
            }
            out
        } catch (_: Throwable) {
            out
        }
    }

    private fun safeDensity(): Float =
        context.resources.displayMetrics.density.takeIf { it > 0f } ?: 1f

    private fun dp(value: Int): Int =
        (safeDensity() * value).roundToInt()

    /**
     * 处理非按钮区按住暂停倒计时、轻点正文与水平 25% 轻扫收起的自拦截根容器。
     */
    private class SwipeBubbleRootView(
        context: Context,
        private val onHoldStart: () -> Unit,
        private val onHoldEnd: () -> Unit,
        private val onBodyTap: () -> Unit,
        private val onSwipeDismiss: (BubbleSwipeOutcome) -> Unit,
    ) : FrameLayout(context) {

        private val touchSlop = ViewConfiguration.get(context).scaledTouchSlop.toFloat()
        private val minFlingVelocity =
            ViewConfiguration.get(context).scaledMinimumFlingVelocity.toFloat() * 3f
        private val hitRect = Rect()

        private var targetView: View? = null
        private var velocityTracker: VelocityTracker? = null
        private var downRawX = 0f
        private var downRawY = 0f
        private var downTimeMs = 0L
        private var swiping = false
        private var holdingNonButton = false

        fun setCardTarget(view: View) {
            targetView = view
        }

        override fun dispatchTouchEvent(ev: MotionEvent): Boolean {
            return try {
                when (ev.actionMasked) {
                    MotionEvent.ACTION_DOWN -> {
                        downTimeMs = SystemClock.uptimeMillis()
                        holdingNonButton = !isPointOnActionButton(this, ev.rawX, ev.rawY)
                        if (holdingNonButton) {
                            onHoldStart()
                        }
                    }
                    MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                        if (holdingNonButton && !swiping) {
                            holdingNonButton = false
                            onHoldEnd()
                        }
                    }
                }
                super.dispatchTouchEvent(ev)
            } catch (error: Throwable) {
                Log.w(TAG, "dispatchTouchEvent failed: ${error.javaClass.simpleName}")
                false
            }
        }

        override fun onInterceptTouchEvent(ev: MotionEvent): Boolean {
            return try {
                when (ev.actionMasked) {
                    MotionEvent.ACTION_DOWN -> {
                        downRawX = ev.rawX
                        downRawY = ev.rawY
                        swiping = false
                        velocityTracker?.recycle()
                        velocityTracker = VelocityTracker.obtain().also { it.addMovement(ev) }
                        false
                    }
                    MotionEvent.ACTION_MOVE -> {
                        velocityTracker?.addMovement(ev)
                        val dx = ev.rawX - downRawX
                        val dy = ev.rawY - downRawY
                        if (abs(dx) > touchSlop && abs(dx) > abs(dy) * 1.15f) {
                            swiping = true
                            if (!holdingNonButton) {
                                holdingNonButton = true
                                onHoldStart()
                            }
                            true
                        } else {
                            false
                        }
                    }
                    MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                        if (!swiping) {
                            velocityTracker?.recycle()
                            velocityTracker = null
                        }
                        false
                    }
                    else -> false
                }
            } catch (error: Throwable) {
                Log.w(TAG, "onInterceptTouchEvent failed: ${error.javaClass.simpleName}")
                false
            }
        }

        override fun onTouchEvent(ev: MotionEvent): Boolean {
            return try {
                val target = targetView ?: return false
                when (ev.actionMasked) {
                    MotionEvent.ACTION_DOWN -> {
                        downRawX = ev.rawX
                        downRawY = ev.rawY
                        downTimeMs = SystemClock.uptimeMillis()
                        swiping = false
                        if (velocityTracker == null) {
                            velocityTracker = VelocityTracker.obtain()
                        }
                        velocityTracker?.addMovement(ev)
                        true
                    }
                    MotionEvent.ACTION_MOVE -> {
                        velocityTracker?.addMovement(ev)
                        val dx = ev.rawX - downRawX
                        val dy = ev.rawY - downRawY
                        if (!swiping && abs(dx) > touchSlop && abs(dx) > abs(dy) * 1.15f) {
                            swiping = true
                        }
                        if (swiping) {
                            target.translationX = dx
                            val widthPx = max(1f, target.width.toFloat())
                            target.alpha = (1f - abs(dx) / widthPx * 0.45f).coerceIn(0.35f, 1f)
                        }
                        true
                    }
                    MotionEvent.ACTION_UP -> {
                        velocityTracker?.addMovement(ev)
                        velocityTracker?.computeCurrentVelocity(1000)
                        val vx = velocityTracker?.xVelocity ?: 0f
                        velocityTracker?.recycle()
                        velocityTracker = null

                        if (swiping) {
                            val dx = ev.rawX - downRawX
                            val outcome = BubbleLayoutMath.evaluateSwipe(
                                translationX = dx,
                                velocityX = vx,
                                cardWidth = max(1, target.width),
                                flingVelocityPxPerSec = minFlingVelocity,
                            )
                            swiping = false
                            holdingNonButton = false
                            when (outcome) {
                                BubbleSwipeOutcome.DISMISS_LEFT,
                                BubbleSwipeOutcome.DISMISS_RIGHT -> {
                                    onSwipeDismiss(outcome)
                                }
                                BubbleSwipeOutcome.SPRING_BACK -> {
                                    target.animate()
                                        .translationX(0f)
                                        .alpha(1f)
                                        .setDuration(200L)
                                        .setInterpolator(OvershootInterpolator(1.05f))
                                        .start()
                                    onHoldEnd()
                                }
                            }
                        } else {
                            val dx = ev.rawX - downRawX
                            val dy = ev.rawY - downRawY
                            val moved = abs(dx) > touchSlop || abs(dy) > touchSlop
                            val holdDurationMs = SystemClock.uptimeMillis() - downTimeMs
                            holdingNonButton = false
                            if (BubbleLayoutMath.isBodyTapRelease(holdDurationMs, moved)) {
                                onBodyTap()
                            } else {
                                onHoldEnd()
                            }
                        }
                        true
                    }
                    MotionEvent.ACTION_CANCEL -> {
                        velocityTracker?.recycle()
                        velocityTracker = null
                        if (swiping) {
                            swiping = false
                            target.animate()
                                .translationX(0f)
                                .alpha(1f)
                                .setDuration(180L)
                                .start()
                        }
                        holdingNonButton = false
                        onHoldEnd()
                        true
                    }
                    else -> super.onTouchEvent(ev)
                }
            } catch (error: Throwable) {
                Log.w(TAG, "onTouchEvent failed: ${error.javaClass.simpleName}")
                false
            }
        }

        private fun isPointOnActionButton(view: View, rawX: Float, rawY: Float): Boolean {
            if (view.tag == HadesDialogStyle.ACTION_BUTTON_TAG && view.visibility == View.VISIBLE) {
                val loc = IntArray(2)
                view.getLocationOnScreen(loc)
                hitRect.set(loc[0], loc[1], loc[0] + view.width, loc[1] + view.height)
                return hitRect.contains(rawX.roundToInt(), rawY.roundToInt())
            }
            if (view is ViewGroup) {
                for (i in 0 until view.childCount) {
                    if (isPointOnActionButton(view.getChildAt(i), rawX, rawY)) {
                        return true
                    }
                }
            }
            return false
        }
    }

    companion object {
        private const val TAG = "PartnerBubbleCard"
    }
}
