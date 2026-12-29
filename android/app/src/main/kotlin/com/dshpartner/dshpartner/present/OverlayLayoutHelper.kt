package com.dshpartner.dshpartner.present

import android.app.Activity
import android.app.Application
import android.content.Context
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.PixelFormat
import android.os.Build
import android.os.Bundle
import android.util.DisplayMetrics
import android.util.Log
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.WindowInsets
import android.view.WindowManager
import com.dshpartner.dshpartner.MainActivity
import kotlin.math.abs
import kotlin.math.roundToInt

/** 窗口高度沿用用户档位，应用内默认首字保留 48dp 点击高度。 */
internal fun overlayWindowSizeDp(
    requestedDp: Float,
    isLetter: Boolean,
    appInForeground: Boolean,
    hasSizePreference: Boolean,
): Float = if (isLetter && appInForeground && !hasSizePreference && requestedDp == 96f) {
    HadesDialogStyle.ACTION_TOUCH_HEIGHT_DP.toFloat()
} else {
    requestedDp
}

/** 普通页的快聊把手连同窗口一起缩进页边距，避免透明区域挡住输入。 */
internal data class OverlayWindowLayout(val heightDp: Float, val handleColor: Int? = null) {
    val widthDp: Float = if (handleColor != null) 16f else heightDp

    fun widthPx(density: Float): Int = (density * widthDp).roundToInt().coerceAtLeast(1)
    fun heightPx(density: Float): Int = (density * heightDp).roundToInt().coerceAtLeast(1)
}

internal fun overlayWindowLayout(
    snapshot: PresentSnapshot?,
    requestedDp: Float,
    isLetter: Boolean,
    appInForeground: Boolean,
    hasSizePreference: Boolean,
): OverlayWindowLayout {
    val height = overlayWindowSizeDp(requestedDp, isLetter, appInForeground, hasSizePreference)
    if (!isLetter || !appInForeground) return OverlayWindowLayout(height)

    // 有形象但当前动作缺图时仍保留该角色的首字。未选形象的快照可能含内置占位路径。
    fun hasArt(path: String?) = !path.isNullOrBlank() && !path.contains("/_placeholder/")
    val pack = snapshot?.packId
    val configured = (!pack.isNullOrBlank() && pack != "_placeholder") ||
        hasArt(snapshot?.avatarAsset) || snapshot?.slotAssetKeys?.values?.any(::hasArt) == true
    if (configured) return OverlayWindowLayout(height)
    val palette = HadesDialogStyle.resolvePalette(snapshot?.themeColors.orEmpty())
    return OverlayWindowLayout(height, handleColor = palette.primary)
}

/** 一次手势或一帧物理用到的全部几何量（像素；dp 由派生属性换算）。 */
internal data class OverlayGeometry(
    val widthPx: Float,
    val heightPx: Float,
    val petWidthPx: Float,
    val petHeightPx: Float,
    val topPx: Float,
    val bottomPx: Float,
    val density: Float,
    val leftPx: Float = 0f,
    val rightPx: Float = 0f,
    val touchLeftPx: Float = leftPx,
    val touchRightPx: Float = rightPx,
) {
    val widthDp: Float get() = (widthPx - leftPx - rightPx).coerceAtLeast(1f) / density
    val heightDp: Float get() = heightPx / density
    val vDeadDp: Float get() = OverlayMotion.vDead(widthDp)
    val flingThresholdDp: Float get() = OverlayMotion.flingThreshold(widthDp)
}

/**
 * 浮窗布局、几何安全区、尺寸同步与停靠位持久化协作者。
 *
 * 集中处理 WindowManager 参数构造、屏幕 insets、横竖屏与密度变化重算，
 * 以及 `(side, yFraction, tucked)` 持久化读写，不持有窗口视图生命周期。
 */
internal class OverlayLayoutHelper(
    private val context: Context,
    private val windowManager: WindowManager,
    private val onForegroundChanged: () -> Unit,
) : Application.ActivityLifecycleCallbacks {
    /** 收边时也保留对应的展开尺寸，供拖出与恢复使用。 */
    var currentLayout = OverlayWindowLayout(PartnerPackFiles.readOverlaySizeDp(context))

    /** 上一次记录的屏幕密度，用于识别运行时 DPI 切换。 */
    var lastDensity: Float = 0f
        private set

    fun currentOverlaySizeDp(snapshot: PresentSnapshot?): Float =
        snapshot?.overlaySizeDp?.takeIf { it > 0f }
            ?: PartnerPackFiles.readOverlaySizeDp(context)

    fun windowLayout(snapshot: PresentSnapshot?, isLetter: Boolean): OverlayWindowLayout =
        overlayWindowLayout(
            snapshot, currentOverlaySizeDp(snapshot), isLetter, MainActivity.inForeground,
            hasSizePreference = isLetter && PartnerPackFiles.hasOverlaySizePreference(context),
        )

    fun applyExpandedSize(pet: android.widget.ImageView, density: Float = context.resources.displayMetrics.density) {
        val width = currentLayout.widthPx(density)
        val height = currentLayout.heightPx(density)
        pet.layoutParams = android.widget.FrameLayout.LayoutParams(width, height, Gravity.TOP or Gravity.LEFT)
        pet.pivotX = width / 2f
        pet.pivotY = height / 2f
    }

    /** 解码始终按原档位，首字出现后首次加载的真实形象也要清晰。 */
    fun fullPetSizePx(
        snapshot: PresentSnapshot?,
        density: Float = context.resources.displayMetrics.density.takeIf { it > 0f } ?: 1f,
    ): Int = (density * currentOverlaySizeDp(snapshot)).roundToInt().coerceAtLeast(1)

    /**
     * 当前几何（像素）。
     *
     * 宠物尺寸只按宠物视图的目标边长算，不用外层容器宽，避免扩展视图影响拖拽边界。
     */
    fun geometry(): OverlayGeometry {
        val dm = context.resources.displayMetrics
        val density = if (dm.density > 0f) dm.density else 1f
        val (widthPx, heightPx) = displaySizePx()
        val (topPx, bottomPx) = systemBarInsetsPx()
        val side = horizontalInsets()
        return OverlayGeometry(
            widthPx, heightPx, currentLayout.widthPx(density).toFloat(), currentLayout.heightPx(density).toFloat(),
            topPx, bottomPx, density,
            side.left, side.right, side.touchLeft, side.touchRight,
        )
    }

    /** 显示区全尺寸（不扣系统栏，系统栏由 [systemBarInsetsPx] 单独给出）。 */
    fun displaySizePx(): Pair<Float, Float> {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val bounds = windowManager.currentWindowMetrics.bounds
            return bounds.width().toFloat() to bounds.height().toFloat()
        }
        val dm = DisplayMetrics()
        @Suppress("DEPRECATION")
        windowManager.defaultDisplay.getRealMetrics(dm)
        return dm.widthPixels.toFloat() to dm.heightPixels.toFloat()
    }

    /**
     * 系统栏与前台底部导航栏安全区（不含 IME，避免键盘弹出导致浮窗跳动）。
     * 横屏贴物理边时不加应用导航栏高度；仅竖屏且 App 在前台时计入 [APP_NAV_BAR_DP]。
     */
    fun systemBarInsetsPx(): Pair<Float, Float> {
        val (sysTop, sysBottom) = systemBarInsetsRawPx()
        val (widthPx, heightPx) = displaySizePx()
        val density = context.resources.displayMetrics.density
        val insets = OverlayDock.resolveInsets(
            isLandscape = OverlayDock.isLandscape(widthPx.roundToInt(), heightPx.roundToInt()),
            appInForeground = MainActivity.inForeground,
            systemBarTopPx = sysTop.roundToInt(),
            systemBarBottomPx = sysBottom.roundToInt(),
            density = density,
            appNavBarDp = APP_NAV_BAR_DP,
        )
        return insets.top.toFloat() to insets.bottom.toFloat()
    }

    /** 纯系统栏高度（不含应用导航栏）。 */
    private fun systemBarInsetsRawPx(): Pair<Float, Float> {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val insets = windowManager.currentWindowMetrics.windowInsets
                .getInsetsIgnoringVisibility(
                    WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout(),
                )
            return insets.top.toFloat() to insets.bottom.toFloat()
        }
        val res = context.resources
        val topId = res.getIdentifier("status_bar_height", "dimen", "android")
        val bottomId = res.getIdentifier("navigation_bar_height", "dimen", "android")
        val top = if (topId != 0) res.getDimensionPixelSize(topId) else 0
        val bottom = if (bottomId != 0) res.getDimensionPixelSize(bottomId) else 0
        return top.toFloat() to bottom.toFloat()
    }

    private data class HorizontalInsets(
        val left: Float, val right: Float, val touchLeft: Float, val touchRight: Float,
    )

    private fun horizontalInsets(): HorizontalInsets {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            val cutout = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                currentOverlayRoot?.rootWindowInsets?.displayCutout
            } else null
            val left = (cutout?.safeInsetLeft ?: 0).toFloat()
            val right = (cutout?.safeInsetRight ?: 0).toFloat()
            return HorizontalInsets(left, right, left, right)
        }
        val insets = windowManager.currentWindowMetrics.windowInsets
        val safe = insets.getInsetsIgnoringVisibility(
            WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout(),
        )
        // Return gesture still belongs to Android; ensure a further 48dp inside the reserved strip.
        val gestures = insets.getInsets(
            WindowInsets.Type.systemGestures() or WindowInsets.Type.mandatorySystemGestures(),
        )
        return HorizontalInsets(
            safe.left.toFloat(), safe.right.toFloat(),
            maxOf(safe.left, gestures.left).toFloat(),
            maxOf(safe.right, gestures.right).toFloat(),
        )
    }

    var currentOverlayRoot: View? = null
        set(value) {
            if (field === value) return
            val app = context.applicationContext as? Application
            if (value == null) app?.unregisterActivityLifecycleCallbacks(this)
            else if (field == null) app?.registerActivityLifecycleCallbacks(this)
            field = value
        }

    // 切应用不一定有新快照，等主界面完成前后台标记后再复核首字尺寸。
    private fun refreshLetter(activity: Activity) {
        if (activity is MainActivity) currentOverlayRoot?.post { onForegroundChanged() }
    }

    override fun onActivityResumed(activity: Activity) = refreshLetter(activity)
    override fun onActivityPaused(activity: Activity) = refreshLetter(activity)
    override fun onActivityCreated(activity: Activity, state: Bundle?) = Unit
    override fun onActivityStarted(activity: Activity) = Unit
    override fun onActivityStopped(activity: Activity) = Unit
    override fun onActivitySaveInstanceState(activity: Activity, state: Bundle) = Unit
    override fun onActivityDestroyed(activity: Activity) = Unit

    fun dp(value: Int): Int =
        (context.resources.displayMetrics.density * value).toInt()

    fun dockPosition(dock: Dock, geom: OverlayGeometry): PixelPosition =
        OverlayDock.position(
            dock = dock,
            W = geom.widthPx,
            H = geom.heightPx,
            h = geom.petHeightPx,
            w = geom.petWidthPx,
            top = geom.topPx,
            bottom = geom.bottomPx,
            left = geom.leftPx,
            right = geom.rightPx,
        )

    fun buildLayoutParams(dock: Dock, geom: OverlayGeometry): WindowManager.LayoutParams {
        val type = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
        } else {
            @Suppress("DEPRECATION")
            WindowManager.LayoutParams.TYPE_PHONE
        }
        val start = dockPosition(dock, geom)
        return WindowManager.LayoutParams(
            // WRAP_CONTENT 保证窗口贴合宠物本体，不可触区域为 0。
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.WRAP_CONTENT,
            type,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_NOT_TOUCH_MODAL or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.TOP or Gravity.LEFT
            x = start.x.roundToInt()
            y = start.y.roundToInt()
            applyOverlayScreenCompat(this)
            disableSystemMoveAnimation(this)
        }
    }

    /** 挖孔与 insets 兼容：浮窗自己算安全区，不让系统再挤一次（横屏贴物理边）。 */
    fun applyOverlayScreenCompat(params: WindowManager.LayoutParams) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            params.layoutInDisplayCutoutMode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS
            } else {
                @Suppress("DEPRECATION")
                WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            }
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            params.setFitInsetsTypes(0)
        }
    }

    /**
     * 关闭系统窗口位移动画，防止拖拽时系统插入补间导致不跟手。
     * API 34+ 走公开 API，以下走反射设置 PRIVATE_FLAG_NO_MOVE_ANIMATION，失败只记日志不抛。
     */
    private fun disableSystemMoveAnimation(params: WindowManager.LayoutParams) {
        if (Build.VERSION.SDK_INT >= 34) {
            params.setCanPlayMoveAnimation(false)
            return
        }
        try {
            val field = WindowManager.LayoutParams::class.java.getField("privateFlags")
            val current = field.getInt(params)
            field.setInt(params, current or PRIVATE_FLAG_NO_MOVE_ANIMATION)
        } catch (error: Throwable) {
            Log.w(TAG, "no-move-animation flag unavailable: ${error.javaClass.simpleName}")
        }
    }

    fun buildContentView(
        snapshot: PresentSnapshot?,
        onApplyInitialSlot: (android.widget.ImageView) -> Unit,
        onTouch: (MotionEvent) -> Boolean,
        onClick: () -> Unit,
        onLongClick: () -> Boolean,
    ): Pair<android.widget.FrameLayout, android.widget.ImageView> {
        val container = android.widget.FrameLayout(context).apply {
            clipChildren = true
            clipToPadding = true
            setBackgroundColor(0x00000000)
            contentDescription = "伙伴"
            id = context.resources.getIdentifier(
                "partner_overlay_pet",
                "id",
                context.packageName,
            ).takeIf { it != 0 } ?: View.generateViewId()
        }
        val pet = object : android.widget.ImageView(context) {
            private val handle = Paint(Paint.ANTI_ALIAS_FLAG)

            override fun onDraw(canvas: Canvas) {
                val color = currentLayout.handleColor
                if (color == null || drawable !is OverlayPortrait.LetterDrawable) {
                    super.onDraw(canvas)
                    return
                }
                // 只换本窗口的画法，保留首字原图，切到其他应用时无需等待新快照。
                val density = resources.displayMetrics.density
                val radius = minOf(3f * density, width / 2f)
                val halfHeight = minOf(16f * density, height / 3f)
                val x = width / 2f
                val y = height / 2f
                handle.color = color
                handle.alpha = 190
                canvas.drawRoundRect(x - radius, y - halfHeight, x + radius, y + halfHeight, radius, radius, handle)
            }
        }.apply {
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
            scaleType = android.widget.ImageView.ScaleType.FIT_CENTER
        }
        // 先拿到实际图像，再同时确定首帧的触区和停靠点。
        onApplyInitialSlot(pet)
        currentLayout = windowLayout(snapshot, pet.drawable is OverlayPortrait.LetterDrawable)
        lastDensity = context.resources.displayMetrics.density
        applyExpandedSize(pet, lastDensity)
        container.addView(pet)
        container.setOnClickListener { onClick() }
        container.setOnLongClickListener { onLongClick() }
        container.setOnTouchListener { _, event -> onTouch(event) }
        return container to pet
    }

    fun syncOverlaySizeIfNeeded(
        snapshot: PresentSnapshot?,
        pet: android.widget.ImageView?,
        rootView: View?,
        isLetter: Boolean,
        isTucked: Boolean,
        onEnterTucked: (Dock, OverlayGeometry) -> Unit,
        onReapplyDock: (Float, Float) -> Unit,
    ) {
        val petView = pet ?: return
        val view = rootView ?: return
        val next = windowLayout(snapshot, isLetter)
        if (next.handleColor == currentLayout.handleColor &&
            abs(next.heightDp - currentLayout.heightDp) < 0.5f
        ) return
        if (isTucked) {
            onEnterTucked(loadDock(), geometry())
            return
        }
        currentLayout = next
        applyExpandedSize(petView)
        petView.invalidate()
        view.requestLayout()
        val target = dockPosition(loadDock(), geometry())
        onReapplyDock(target.x, target.y)
        Log.i(TAG, "overlay resized dp=${next.widthDp}x${next.heightDp}")
    }

    fun rebuildPetSizeIfDensityChanged(
        geom: OverlayGeometry,
        isTucked: Boolean,
        pet: android.widget.ImageView?,
        rootView: View?,
    ) {
        val densityChanged = lastDensity != 0f && lastDensity != geom.density
        lastDensity = geom.density
        if (densityChanged && !isTucked) {
            pet?.let { applyExpandedSize(it, geom.density) }
            rootView?.requestLayout()
            Log.i(TAG, "dock: density changed -> pet size rebuilt")
        }
    }

    private fun prefs() = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    /** 读回归一化停靠位（只读比例与贴边，不读旧版像素键）。 */
    fun loadDock(): Dock {
        val p = prefs()
        val side = Dock.Side.fromWire(p.getString(KEY_DOCK_SIDE, null)) ?: Dock.Side.LEFT
        val fraction = p.getFloat(KEY_DOCK_Y_FRACTION, OverlayDock.DEFAULT_Y_FRACTION)
        val tucked = p.getBoolean(KEY_DOCK_TUCKED, false)
        return Dock(side, fraction, tucked).normalized()
    }

    fun saveDock(dock: Dock) {
        val normalized = dock.normalized()
        prefs().edit()
            .putString(KEY_DOCK_SIDE, normalized.side.wire)
            .putFloat(KEY_DOCK_Y_FRACTION, normalized.yFraction)
            .putBoolean(KEY_DOCK_TUCKED, normalized.tucked)
            .apply()
        Log.i(
            TAG,
            "dock: saved side=${normalized.side.wire} yFraction=${normalized.yFraction} tucked=${normalized.tucked}",
        )
    }

    companion object {
        private const val TAG = "PartnerOverlay"
        private const val PREFS = "partner_overlay"
        private const val KEY_DOCK_SIDE = "dock_side"
        private const val KEY_DOCK_Y_FRACTION = "dock_y_fraction"
        private const val KEY_DOCK_TUCKED = "dock_tucked"

        /** App 底部导航栏高度（dp），需与 Flutter 侧 AppNavigationBar 保持一致。 */
        private const val APP_NAV_BAR_DP = 56

        /** WindowManager.LayoutParams.PRIVATE_FLAG_NO_MOVE_ANIMATION（API < 34 反射路径）。 */
        private const val PRIVATE_FLAG_NO_MOVE_ANIMATION = 0x40
    }
    fun alignPortrait(
        pet: android.widget.ImageView,
        next: android.graphics.drawable.Drawable?,
        side: Dock.Side,
        snapshot: PresentSnapshot?,
        railStill: android.graphics.drawable.Drawable?,
        animationPadding: RailPadding?,
        isTucked: Boolean,
    ) {
        if (isTucked) return
        if (next == null || next is OverlayPortrait.LetterDrawable ||
            (next !is android.graphics.drawable.BitmapDrawable && animationPadding == null)
        ) {
            pet.scaleType = android.widget.ImageView.ScaleType.FIT_CENTER
            return
        }
        val w = next.intrinsicWidth
        val h = next.intrinsicHeight
        if (w <= 0 || h <= 0) return
        val box = (pet.layoutParams?.width ?: fullPetSizePx(snapshot)).toFloat()
        val source = snapshot?.takeIf { next === railStill }
        val padding = if (GeminiPeekFrame.matches(source)) RailPadding.geminiStill else animationPadding
        val fit = if (padding != null) {
            fitPaddedPortrait(w.toFloat(), h.toFloat(), box, side, padding)
        } else {
            fitStaticPortrait(w.toFloat(), h.toFloat(), box, side, source?.takeIf { it.slotFor() == ArtSlot.IDLE })
        }
        pet.scaleType = android.widget.ImageView.ScaleType.MATRIX
        pet.imageMatrix = android.graphics.Matrix().apply {
            setScale(fit.scale, fit.scale)
            postTranslate(fit.x, fit.y)
        }
    }
}
