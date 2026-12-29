package com.dshpartner.dshpartner.present

import android.content.Context
import android.content.res.Configuration
import android.graphics.PixelFormat
import android.graphics.Typeface
import android.os.Build
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.View
import android.view.WindowManager
import android.widget.LinearLayout
import android.widget.TextView
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * 长按三态菜单的独立浮层窗口（§8.9.5、计划 §4；R4/R11 文案闭集）。
 *
 * 窗口与宠物浮窗、气泡卡平级，互不复用 LayoutParams：
 * 三件套按计划 §5.1 统一补齐，水平位置用 OverlayDock.horizontalPosition 同口径贴边并夹取，
 * 保证竖屏 / 横屏都不出屏。
 */
internal class OverlayActionMenuView(
    private val context: Context,
    private val onAction: (OverlayPresenceMode, Int?) -> Unit,
    private val onOpenSettings: () -> Unit,
    private val onDismiss: () -> Unit,
) {

    /** 十项菜单；label 即用户可见文案，禁止出现工程词（R11）。 */
    enum class MenuItem(val label: String) {
        RECALL("叫出来"),
        QUIET_30("安静待着 30 分钟"),
        QUIET_60("安静待着 1 小时"),
        QUIET_120("安静待着 2 小时"),
        QUIET_MORNING("安静到明早 8 点"),
        HIDE_30("先躲起来 30 分钟"),
        HIDE_60("先躲起来 1 小时"),
        HIDE_120("先躲起来 2 小时"),
        HIDE_MANUAL("关闭悬浮窗"),
        SETTINGS("悬浮窗详细设置"),
        ;

        val mode: OverlayPresenceMode?
            get() = when (this) {
                RECALL -> OverlayPresenceMode.COMPANION
                QUIET_30, QUIET_60, QUIET_120, QUIET_MORNING -> OverlayPresenceMode.QUIET
                HIDE_30, HIDE_60, HIDE_120 -> OverlayPresenceMode.HIDDEN_TIMED
                HIDE_MANUAL -> OverlayPresenceMode.HIDDEN_MANUAL
                SETTINGS -> null
            }

        val durationMinutes: Int?
            get() = when (this) {
                QUIET_30, HIDE_30 -> 30
                QUIET_60, HIDE_60 -> OverlayPresencePolicy.DEFAULT_TIMED_MINUTES
                QUIET_120, HIDE_120 -> 120
                QUIET_MORNING -> OverlayPresencePolicy.DURATION_UNTIL_MORNING
                HIDE_MANUAL, RECALL, SETTINGS -> null
            }
    }

    private val windowManager: WindowManager =
        context.getSystemService(Context.WINDOW_SERVICE) as WindowManager
    private var rootView: android.widget.ScrollView? = null
    private var nameLabel: TextView? = null
    private var statusLabel: TextView? = null

    fun updateSnapshot(snapshot: PresentSnapshot?) {
        nameLabel?.text = snapshot?.displayName?.takeIf(String::isNotBlank) ?: "伙伴"
        statusLabel?.text = snapshot?.overlayStatus ?: "正在唤醒"
    }
    private var layoutParams: WindowManager.LayoutParams? = null
    private var screenWidthPx = 0
    private var screenHeightPx = 0
    private var showTimeMs = 0L

    private val configCallbacks = object : android.content.ComponentCallbacks2 {
        override fun onConfigurationChanged(newConfig: Configuration) {
            // 旋转即关，避免旧锚点在新方向下飞出屏幕（计划 §4）。
            dismiss()
        }

        override fun onTrimMemory(level: Int) = Unit
        override fun onLowMemory() = Unit
    }

    fun isShowing(): Boolean = rootView != null

    /** 以宠物浮窗当前 (x, y) 与贴边为锚弹出；dockSide 决定水平贴边方向。 */
    fun show(
        state: OverlayPresenceState,
        anchorX: Int,
        anchorY: Int,
        dockSide: Dock.Side,
        screenWidthPx: Int,
        screenHeightPx: Int,
        themeColors: Map<String, String> = emptyMap(),
        snapshot: PresentSnapshot? = null,
        safeLeft: Int = 0,
        safeRight: Int = 0,
        safeTop: Int = 0,
        safeBottom: Int = 0,
    ) {
        if (isShowing()) dismiss()
        this.screenWidthPx = screenWidthPx
        this.screenHeightPx = screenHeightPx
        this.showTimeMs = System.currentTimeMillis()

        val density = context.resources.displayMetrics.density.takeIf { it > 0f } ?: 1f
        val palette = HadesDialogStyle.resolvePalette(themeColors)
        val menuWidth = min(dp(228f, density), max(1, screenWidthPx - safeLeft - safeRight))
        val rowHeight = dp(HadesDialogStyle.ACTION_TOUCH_HEIGHT_DP.toFloat(), density)
        val dividerHeight = max(1, (density * 0.5f).roundToInt())
        val strokeWidthPx = max(1, dp(1f, density))

        val cardBackground = SmoothCornerDrawable(
            fillColor = palette.cardBg,
            strokeColor = palette.borderColor,
            strokeWidthPx = strokeWidthPx.toFloat(),
            cornerRadius = dp(MENU_CORNER_RADIUS_DP, density).toFloat(),
        )

        val root = android.widget.ScrollView(context).apply {
            isFillViewport = false
            isVerticalScrollBarEnabled = false
            background = cardBackground
            clipToOutline = true
            isFocusableInTouchMode = true
            setOnKeyListener { _: View?, keyCode: Int, event: KeyEvent? ->
                if (keyCode == KeyEvent.KEYCODE_BACK && event?.action == KeyEvent.ACTION_UP) {
                    dismiss()
                    true
                } else {
                    false
                }
            }
            setOnTouchListener { _: View?, event: MotionEvent ->
                if (event.action == MotionEvent.ACTION_OUTSIDE) {
                    dismiss()
                    true
                } else {
                    false
                }
            }
        }

        val paper = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
        }
        root.addView(paper, android.widget.FrameLayout.LayoutParams(
            LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT,
        ))

        fun buildRowDivider(): View = View(context).apply {
            setBackgroundColor(palette.dividerColor)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                dividerHeight,
            )
        }

        // 状态头：常态一行（只有状态+倒计时）；带召回时改两行，
        // 避免「恢复冒泡」与状态文字在 196dp 宽里互相挤压换行。
        val hasRecall = state.mode != OverlayPresenceMode.COMPANION
        val header = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_VERTICAL
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
            setPadding(dp(12f, density), dp(6f, density), dp(12f, density), dp(6f, density))
        }
        nameLabel = TextView(context).apply {
            typeface = PartnerFonts.sansTitle(context)
            textSize = 17f
            maxLines = 2
            ellipsize = android.text.TextUtils.TruncateAt.END
            setTextColor(palette.textPrimary)
        }.also(header::addView)
        statusLabel = TextView(context).apply {
            typeface = PartnerFonts.sans()
            textSize = 14f
            setTextColor(palette.textPrimary)
        }.also(header::addView)
        updateSnapshot(snapshot)

        val status = TextView(context).apply {
            val suffix = OverlayPresencePolicy.formatUntil(state.untilEpochMs, showTimeMs)
            text = if (suffix.isEmpty()) state.mode.label else state.mode.label + " " + suffix
            typeface = PartnerFonts.sansTitle(context)
            textSize = 14f
            maxLines = 2
            ellipsize = android.text.TextUtils.TruncateAt.END
            setTextColor(palette.textSecondary)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
        }
        header.addView(status)
        // R4：状态头下叫回按钮；QUIET 显示「恢复冒泡」，隐藏态显示「叫出来」，
        // 常态不显示召回（COMPANION 已经是最强在场态，无需再叫回）。
        if (hasRecall) {
            val recall = TextView(context).apply {
                text = if (state.mode == OverlayPresenceMode.QUIET) "恢复冒泡" else "叫出来"
                typeface = Typeface.create(PartnerFonts.sans(), Typeface.BOLD)
                textSize = 13f
                setTextColor(palette.textPrimary)
                minimumHeight = rowHeight
                gravity = Gravity.CENTER_VERTICAL
                setOnClickListener { handleItem(MenuItem.RECALL) }
            }
            header.addView(recall)
        }
        paper.addView(header)

        for (item in MenuItem.values()) {
            // SETTINGS 单独放末尾；RECALL 已在状态头，列表里只列时长项避免重复。
            if (item == MenuItem.RECALL || item == MenuItem.SETTINGS) continue
            paper.addView(buildRowDivider())
            val row = TextView(context).apply {
                text = item.label
                typeface = PartnerFonts.sans()
                textSize = 14f
                setTextColor(palette.textPrimary)
                gravity = Gravity.CENTER_VERTICAL
            minimumHeight = rowHeight
                layoutParams = LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.MATCH_PARENT,
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                )
                setPadding(dp(12f, density), 0, dp(12f, density), 0)
                setOnClickListener { handleItem(item) }
            }
            paper.addView(row)
        }
        paper.addView(buildRowDivider())
        val settingsRow = TextView(context).apply {
            text = MenuItem.SETTINGS.label
            typeface = PartnerFonts.sans()
            textSize = 14f
            setTextColor(palette.textSecondary)
            gravity = Gravity.CENTER_VERTICAL
            minimumHeight = rowHeight
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
            setPadding(dp(12f, density), 0, dp(12f, density), 0)
            setOnClickListener { handleItem(MenuItem.SETTINGS) }
        }
        paper.addView(settingsRow)

        val availableHeight = max(1, screenHeightPx - safeTop - safeBottom)
        paper.measure(
            View.MeasureSpec.makeMeasureSpec(menuWidth, View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED),
        )
        val height = min(availableHeight, paper.measuredHeight.coerceAtLeast(1))
        val params = buildWindowParams(menuWidth, height)
        params.x = OverlayDock.horizontalPosition(dockSide, screenWidthPx, menuWidth, safeLeft, safeRight)
        params.y = min(max(safeTop, anchorY), max(safeTop, screenHeightPx - safeBottom - height))

        layoutParams = params
        rootView = root
        context.registerComponentCallbacks(configCallbacks)
        attachTo(windowManager)
        root.post { root.requestFocus() }
    }

    private fun handleItem(item: MenuItem) {
        rootView?.performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
        if (item == MenuItem.SETTINGS) {
            onOpenSettings()
        } else {
            val mode = item.mode ?: OverlayPresenceMode.COMPANION
            onAction(mode, item.durationMinutes)
        }
        dismiss()
    }

    /** 允许外部在窗口服务就绪后再挂接；重复挂接先移除旧视图。 */
    fun attachTo(window: WindowManager) {
        val root = rootView ?: return
        val params = layoutParams ?: return
        try {
            window.addView(root, params)
        } catch (t: Throwable) {
            android.util.Log.w(TAG, "attach menu failed: " + t.message)
            dismiss()
        }
    }

    fun dismiss() {
        val root = rootView ?: return
        rootView = null
        nameLabel = null
        statusLabel = null
        layoutParams = null
        try {
            context.unregisterComponentCallbacks(configCallbacks)
        } catch (t: Throwable) {
            android.util.Log.w(TAG, "unregister menu callbacks failed: " + t.message)
        }
        try {
            windowManager.removeViewImmediate(root)
        } catch (t: Throwable) {
            android.util.Log.w(TAG, "remove menu failed: " + t.message)
        }
        onDismiss()
    }

    /** 三窗口统一三件套（计划 §5.1）：贴边坐标 + 刘海 + 不受 insets 二次偏移。 */
    private fun buildWindowParams(widthPx: Int, heightPx: Int): WindowManager.LayoutParams {
        val type = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
        } else {
            WindowManager.LayoutParams.TYPE_PHONE
        }
        // 菜单窗口**必须可聚焦**：返回键要关菜单，而 FLAG_NOT_FOCUSABLE 的
        // 窗口拿不到任何按键事件（子 View 上的 setOnKeyListener 因此永远不会触发）。
        // 菜单生命周期只有用户点选/点外/旋转/返回这几条短路径，聚焦窗口不会长期
        // 抢占 App 的输入；点外关闭仍靠 NOT_TOUCH_MODAL + WATCH_OUTSIDE_TOUCH 兜住。
        var flags = WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
            WindowManager.LayoutParams.FLAG_WATCH_OUTSIDE_TOUCH or
            WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN
        return WindowManager.LayoutParams(widthPx, heightPx, type, flags, PixelFormat.TRANSLUCENT).apply {
            gravity = Gravity.TOP or Gravity.LEFT
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                layoutInDisplayCutoutMode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
                } else {
                    WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
                }
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                setFitInsetsTypes(0)
            }
            // 聚焦窗口才能收到返回键；点外关闭由 NOT_TOUCH_MODAL +
            // WATCH_OUTSIDE_TOUCH 保证，不需要改 MainActivity。
        }
    }

    private fun dp(value: Float, density: Float): Int =
        (value * density + 0.5f).toInt()

    companion object {
        private const val TAG = "OverlayActionMenu"
        internal val MENU_CORNER_RADIUS_DP = HadesDialogStyle.CARD_CORNER_RADIUS_DP.toFloat()
    }
}
