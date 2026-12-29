package com.dshpartner.dshpartner.present

import android.content.Context
import android.graphics.PixelFormat
import android.os.Build
import android.util.Log
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * 说话卡的悬浮窗宿主。
 *
 * 只做四件事：开窗、摆位、把触摸区域收紧到命中区、把卡片事件翻译成桥接事件。
 * 视觉与手势全在 [PartnerSpeakCardView] 里，宿主不再参与绘制。
 *
 * 事件名与旧悬浮对话框保持一致（`body_tap` / `action_click` / `swipe_dismiss` / `timeout`），
 * Dart 侧 `lib/present/bridge_protocol.dart` 不需要改动。
 */
internal class SpeakCardOverlayHost(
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
    private val onVisibilityChanged: (visible: Boolean) -> Unit,
) {

    /** 仅标记已有另一张提醒占窗，区别无权限、无挂载点等一般失败。 */
    internal class Busy : IllegalStateException()

    private var card: PartnerSpeakCardView? = null
    private var layoutParams: WindowManager.LayoutParams? = null

    private var currentBubbleId: String = ""
    private var currentBubbleText: String = ""
    private var currentTaskId: String? = null
    private var currentOccurrenceId: String? = null
    private var currentThemeColors: Map<String, String> = emptyMap()
    private var currentAnchorX: Int = 0
    private var currentAnchorY: Int = 0
    private var currentPetW: Int = 0
    private var currentPetH: Int = 0
    private var currentDockSide: DockSide = DockSide.LEFT
    private var currentTopInset: Int = 0
    private var currentBottomInset: Int = 0

    fun isShowing(): Boolean = card != null

    fun applyTheme(themeColors: Map<String, String>) {
        if (themeColors.isEmpty()) return
        currentThemeColors = themeColors
        card?.applyTheme(themeColors)
    }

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
        displayName: String?,
        portraitAnimPath: String?,
        portraitStillPath: String?,
        taskId: String? = null,
        occurrenceId: String? = null,
        schedule: SpeakCardSchedule? = null,
    ): Boolean {
        if (text.isBlank()) return false
        val cleanText = text.trim('\n', '\r')
        val wasShowing = isShowing()
        // 不覆盖正在阅读的另一条到点提醒。返回未上屏，交回原有的脱敏通知兜底。
        if (wasShowing && AlarmReceipts.needsSeparateSurface(currentOccurrenceId, occurrenceId, bubbleId)) {
            throw Busy()
        }
        try {
            currentBubbleId = bubbleId
            currentBubbleText = cleanText
            currentTaskId = taskId
            currentOccurrenceId = occurrenceId
            currentThemeColors = themeColors
            currentAnchorX = anchorX
            currentAnchorY = anchorY
            currentPetW = petWidth
            currentPetH = max(1, petHeight)
            currentDockSide = DockSide.from(dockSide)
            currentTopInset = topInset
            currentBottomInset = bottomInset

            removeWindow(notifyVisibility = false, silent = true)

            val resolvedName = displayName?.takeIf { it.isNotBlank() } ?: "伙伴"
            val categoryLabel = BubbleLayoutMath.normalizeCategoryLabel(category, important)
            val spec = SpeakCardSpec(
                host = SpeakCardHost.OVERLAY,
                displayName = resolvedName,
                eyebrow = categoryLabel + " · " + SpeakCardSchedule.clock(),
                schedule = schedule,
                durationOverrideMs = durationMs?.takeIf { it > 0L }?.coerceIn(4_000L, 60_000L),
                body = schedule?.compactBody ?: cleanText,
                emotions = emotions,
                actions = actions.take(BubbleLayoutMath.MAX_ACTIONS),
                themeColors = themeColors,
                figureAnimPath = portraitAnimPath,
                figureStillPath = portraitStillPath,
            )

            // 回调引用实例而非业务 id：出现新卡后，旧卡退场动画不得关掉新卡。
            lateinit var view: PartnerSpeakCardView
            view = PartnerSpeakCardView(
                context = context,
                onOpenPartner = { if (card === view) emitBodyTap() },
                onDismiss = { reason ->
                    val event = if (reason == "swipe") "swipe_dismiss" else "timeout"
                    if (card === view) finishAndEmit(event)
                },
                onAction = { actionSpec -> if (card === view) emitActionClick(actionSpec) },
            )
            val (screenWidthPx, screenHeightPx) = displaySizePx()
            val density = safeDensity()
            // 卡宽按屏幕算，不按应用窗口算：小窗 / 分屏下应用窗口比屏幕窄，悬浮窗却画在整个
            // 屏幕上，按窗口算卡片只剩三分之二屏宽（真机实测）。
            view.relayout(
                screenWidthDp = screenWidthPx / density,
                screenHeightDp = screenHeightPx / density,
                availableHeightDp = availableHeightDp(screenHeightPx, density),
            )
            view.bind(spec)
            val cardWidthPx = view.metrics().cardWidthDp.toPx(density)
            val windowHeightPx = view.windowHeightPx()
            view.measure(
                View.MeasureSpec.makeMeasureSpec(cardWidthPx, View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(windowHeightPx, View.MeasureSpec.EXACTLY),
            )
            view.layout(0, 0, cardWidthPx, windowHeightPx)

            val placement = BubbleLayoutMath.computePlacement(
                petY = currentAnchorY,
                petHeight = currentPetH,
                dockSide = currentDockSide,
                bubbleHeight = windowHeightPx,
                screenWidth = screenWidthPx,
                screenHeight = screenHeightPx,
                topInset = currentTopInset,
                bottomInset = currentBottomInset,
                density = density,
                requestedWidthPx = cardWidthPx,
            )
            val params = buildWindowParams(
                widthPx = placement.widthPx,
                heightPx = windowHeightPx,
                x = placement.xPx,
                y = placement.yPx,
            )
            windowManager.addView(view, params)
            card = view
            layoutParams = params

            // 时长覆盖和默认时长共用视图时钟，按下暂停、松手后按空闲策略重计。
            view.startAutoHide()
            view.announceForAccessibilityIfNeeded()
            if (!wasShowing) safeNotifyVisibility(true)
            return true
        } catch (error: Throwable) {
            Log.w(TAG, "show failed: ${error.javaClass.simpleName}")
            removeWindow(notifyVisibility = false, silent = true)
            if (wasShowing) safeNotifyVisibility(false)
            return false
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
            val view = card ?: return
            val params = layoutParams ?: return
            if (view.isDismissing()) return
            currentAnchorX = anchorX
            currentAnchorY = anchorY
            currentPetW = petWidth
            currentPetH = max(1, petHeight)
            currentDockSide = DockSide.from(dockSide)
            currentTopInset = topInset
            currentBottomInset = bottomInset

            val (screenWidthPx, screenHeightPx) = displaySizePx()
            val density = safeDensity()
            view.relayout(
                screenWidthPx / density, screenHeightPx / density, availableHeightDp(screenHeightPx, density),
            )
            val cardWidthPx = view.metrics().cardWidthDp.toPx(density)
            val windowHeightPx = view.windowHeightPx()
            val placement = BubbleLayoutMath.computePlacement(
                petY = currentAnchorY,
                petHeight = currentPetH,
                dockSide = currentDockSide,
                bubbleHeight = windowHeightPx,
                screenWidth = screenWidthPx,
                screenHeight = screenHeightPx,
                topInset = currentTopInset,
                bottomInset = currentBottomInset,
                density = density,
                requestedWidthPx = cardWidthPx,
            )
            params.width = placement.widthPx
            params.height = windowHeightPx
            params.x = placement.xPx
            params.y = placement.yPx
            windowManager.updateViewLayout(view, params)
        } catch (error: Throwable) {
            Log.w(TAG, "reposition failed: ${error.javaClass.simpleName}")
        }
    }

    /** 宿主窗口尺寸或方向变化后复核位置（不重新计时）。 */
    fun repositionForWindow(
        params: WindowManager.LayoutParams,
        geom: OverlayGeometry,
        dockSide: Dock.Side,
    ) {
        reposition(
            anchorX = params.x,
            anchorY = params.y,
            petWidth = geom.petWidthPx.roundToInt(),
            petHeight = geom.petHeightPx.roundToInt(),
            dockSide = dockSide,
            topInset = geom.topPx.roundToInt(),
            bottomInset = geom.bottomPx.roundToInt(),
        )
    }

    fun dismiss() {
        removeWindow(notifyVisibility = true, silent = true)
    }

    fun destroy() {
        removeWindow(notifyVisibility = true, silent = true)
    }

    // ------------------------------------------------------------------
    // 事件
    // ------------------------------------------------------------------

    private fun emitBodyTap() {
        val bubbleId = currentBubbleId
        val bubbleText = currentBubbleText
        val payload = buildPayload()
        removeWindow(notifyVisibility = true, silent = true)
        safeInvokeInteraction(bubbleId, "body_tap", null, "open_quick_chat", payload, bubbleText)
    }

    private fun emitActionClick(actionSpec: BubbleActionSpec) {
        val bubbleId = currentBubbleId
        val bubbleText = currentBubbleText
        val payload = buildPayload()
        parsePayload(actionSpec.payloadJson).forEach { (key, value) -> payload.putIfAbsent(key, value) }
        removeWindow(notifyVisibility = true, silent = true)
        safeInvokeInteraction(bubbleId, "action_click", actionSpec.id, actionSpec.kind, payload, bubbleText)
    }

    /** 组件自己播完收起动画后回调这里：只补发事件，窗口已由组件内部标记收起。 */
    private fun finishAndEmit(event: String) {
        val bubbleId = currentBubbleId
        val bubbleText = currentBubbleText
        val payload = buildPayload()
        removeWindow(notifyVisibility = true, silent = true)
        safeInvokeInteraction(bubbleId, event, null, null, payload, bubbleText)
    }

    private fun buildPayload(): MutableMap<String, String> {
        val payload = LinkedHashMap<String, String>()
        currentTaskId?.let { payload["taskId"] = it }
        currentOccurrenceId?.let { payload["occurrenceId"] = it }
        return payload
    }

    private fun availableHeightDp(screenHeightPx: Int, density: Float): Float =
        ((screenHeightPx - currentTopInset - currentBottomInset) / density -
            BubbleLayoutMath.VERTICAL_SAFE_MARGIN_DP * 2).coerceAtLeast(1f)

    // ------------------------------------------------------------------
    // 窗口
    // ------------------------------------------------------------------

    private fun removeWindow(notifyVisibility: Boolean, silent: Boolean) {
        val view = card
        card = null
        layoutParams = null
        if (view != null) {
            try {
                view.release()
                windowManager.removeViewImmediate(view)
            } catch (error: Throwable) {
                if (!silent) {
                    Log.w(TAG, "removeView failed: ${error.javaClass.simpleName}")
                }
            }
            if (notifyVisibility) safeNotifyVisibility(false)
        }
    }

    private fun buildWindowParams(
        widthPx: Int,
        heightPx: Int,
        x: Int,
        y: Int,
    ): WindowManager.LayoutParams {
        val windowType = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
        } else {
            @Suppress("DEPRECATION")
            WindowManager.LayoutParams.TYPE_PHONE
        }
        val params = WindowManager.LayoutParams(
            widthPx,
            heightPx,
            windowType,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            PixelFormat.TRANSLUCENT,
        )
        params.gravity = Gravity.TOP or Gravity.START
        params.x = x
        params.y = y
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            @Suppress("DEPRECATION")
            params.layoutInDisplayCutoutMode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
            } else {
                WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            }
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            params.setFitInsetsTypes(0)
        }
        return params
    }

    private fun displaySizePx(): Pair<Int, Int> {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            // 最大窗口范围 = 显示器能占的最大范围，不随应用窗口（小窗 / 分屏）缩小。
            val bounds = windowManager.maximumWindowMetrics.bounds
            return bounds.width() to bounds.height()
        }
        @Suppress("DEPRECATION")
        val dm = android.util.DisplayMetrics()
        @Suppress("DEPRECATION")
        windowManager.defaultDisplay.getRealMetrics(dm)
        return dm.widthPixels to dm.heightPixels
    }

    private fun safeDensity(): Float {
        val d = context.resources.displayMetrics.density
        return if (d > 0f) d else 1f
    }

    private fun Float.toPx(density: Float): Int = (this * density).roundToInt()

    private fun parsePayload(jsonText: String): Map<String, String> {
        val clean = jsonText.trim()
        if (clean.isEmpty()) return emptyMap()
        return try {
            val obj = org.json.JSONObject(clean)
            val out = LinkedHashMap<String, String>()
            val keys = obj.keys()
            while (keys.hasNext()) {
                val key = keys.next()
                out[key] = obj.optString(key, "")
            }
            out
        } catch (_: Throwable) {
            emptyMap()
        }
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

    private companion object {
        const val TAG = "SpeakCardOverlay"
    }
}