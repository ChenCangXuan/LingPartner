package com.dshpartner.dshpartner.present

import android.content.Context
import android.graphics.Canvas
import android.graphics.Matrix
import android.graphics.Typeface
import android.graphics.drawable.Drawable
import android.graphics.drawable.GradientDrawable
import android.os.Build
import android.text.TextUtils
import android.util.Log
import android.util.TypedValue
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.view.ViewOutlineProvider
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * Hades 角色坐角破框悬浮对话框与锁屏唤醒卡共享的视觉令牌、立绘破框视图、
 * 双层肩章铭牌与 48dp 热区胶囊按钮构建器。
 *
 * 对齐 `2.3.0`「纸与圆石」设计令牌：
 * - 浅色暖纸白底 `#FFFFFF` / 柔灰细描边 `#E6E2DC` / 暖墨主字 `#1C1917` / 弱化次字 `#78716C`；
 * - 深色温碳黑底 `#1F1E1C` / 柔细描边 `#33302C` / 柔白主字 `#F5F5F4` / 柔灰次字 `#A8A29E`；
 * - 优先消费 Flutter 下发的主题配色令牌（`surface` / `glassOverlayBorder` / `accentPrimary` /
 *   `textPrimary` / `textSecondary` / `pillFilterBg`），并按停靠侧镜像调整朝向呼吸边距。
 */
internal data class HadesDialogPalette(
    val cardBg: Int,
    val nameplateBg: Int,
    val borderColor: Int,
    val dividerColor: Int,
    val primary: Int,
    val onPrimary: Int,
    val textPrimary: Int,
    val textSecondary: Int,
    val pillBg: Int,
    val codeBg: Int,
    val isDark: Boolean,
    val shadowColor: Int = if (isDark) HadesDialogStyle.DARK_SHADOW_COLOR else HadesDialogStyle.LIGHT_SHADOW_COLOR,
)

internal data class HadesHeaderRefs(
    val rootContainer: FrameLayout,
    val cardSurface: LinearLayout,
    val portraitView: HadesPortraitImageView,
    val nameplateBox: LinearLayout,
    val accentStripe: View,
    val nameTextView: TextView,
    val categoryDotView: View,
    val categoryTextView: TextView,
    val dividerView: View,
)

internal object HadesDialogStyle {

    private const val TAG = "HadesDialogStyle"

    /** 标识按钮触控区，供外层按住暂停与正文点击识别非按钮区域。 */
    const val ACTION_BUTTON_TAG = "hades_action_button"

    /** 破框半身像尺寸（dp）：顶部 18dp 破出主面板顶边，下部 64dp 坐落角区并齐平分割线。 */
    const val PORTRAIT_SIZE_DP = 82

    /** 破框半身像水平内缩边距（dp）。 */
    const val PORTRAIT_INSET_DP = 10

    /** 主纸面卡片圆角（dp，遵循 2.3.0 纸与圆石 20–22dp 柔和圆角规范）。 */
    const val CARD_CORNER_RADIUS_DP = 20

    /** 温和柔和纸面投影高度（dp）。 */
    const val CARD_ELEVATION_DP = 4

    /** 破框立绘 Z 轴抬升高度（dp）：必须严格高于主卡片投影高度，防止 FrameLayout 按 Z 轴排序时把角色半身像压在纸面底板下方。 */
    const val PORTRAIT_TRANSLATION_Z_DP = CARD_ELEVATION_DP + 2

    /** 底部留给温和投影绘制的透明缓冲高度（dp）。 */
    const val SHADOW_BOTTOM_BUFFER_DP = 6

    /** 胶囊操作钮触控热区高度（dp）。 */
    const val ACTION_TOUCH_HEIGHT_DP = 48

    /** 胶囊操作钮视觉药丸高度（dp）。 */
    const val ACTION_VISUAL_HEIGHT_DP = 34

    /** 胶囊操作钮圆石圆角（dp，34dp 对应 4/9 圆石比例约 15dp）。 */
    const val ACTION_CORNER_RADIUS_DP = 15

    /** 2.3.0 纸与圆石默认浅色令牌。 */
    const val LIGHT_PAPER_BG: Int = 0xFFFFFFFF.toInt()
    const val LIGHT_BORDER: Int = 0xFFE6E2DC.toInt()
    const val LIGHT_TEXT_PRIMARY: Int = 0xFF1C1917.toInt()
    const val LIGHT_TEXT_SECONDARY: Int = 0xFF78716C.toInt()
    const val LIGHT_DIVIDER: Int = 0xFFEAE6E0.toInt()
    const val LIGHT_PILL_BG: Int = 0xFFF4F1EC.toInt()
    const val LIGHT_CODE_BG: Int = 0xFFF2EFEA.toInt()
    const val LIGHT_PRIMARY: Int = 0xFFB0553A.toInt()
    const val LIGHT_SHADOW_COLOR: Int = 0x261C1917

    /** 2.3.0 纸与圆石默认深色令牌。 */
    const val DARK_CARBON_BG: Int = 0xFF1F1E1C.toInt()
    const val DARK_BORDER: Int = 0xFF33302C.toInt()
    const val DARK_TEXT_PRIMARY: Int = 0xFFF5F5F4.toInt()
    const val DARK_TEXT_SECONDARY: Int = 0xFFA8A29E.toInt()
    const val DARK_DIVIDER: Int = 0xFF2E2B27.toInt()
    const val DARK_PILL_BG: Int = 0xFF2B2824.toInt()
    const val DARK_CODE_BG: Int = 0xFF2B2824.toInt()
    const val DARK_PRIMARY: Int = 0xFFC9B896.toInt()
    const val DARK_SHADOW_COLOR: Int = 0x4D000000

    private const val COLOR_WHITE: Int = 0xFFFFFFFF.toInt()
    private const val COLOR_TRANSPARENT: Int = 0x00000000

    fun resolvePalette(colors: Map<String, String>): HadesDialogPalette {
        val explicitDark = colors["isDark"]?.trim()?.equals("true", ignoreCase = true) == true
        val rawSurface = parseHexColorOrNull(
            colors["surface"]
                ?: colors["surfaceCard"]
                ?: colors["glassOverlayFallbackBg"]
                ?: colors["glassOverlayBg"]
                ?: colors["bubblePartnerBg"]
                ?: colors["partnerBubble"]
                ?: colors["surfaceBase"],
        )
        val fallbackBg = if (explicitDark) DARK_CARBON_BG else LIGHT_PAPER_BG
        val resolvedBg = rawSurface ?: fallbackBg
        // 保持纸面高可读性：若来自半透明磨砂底色，柔抬不透明度至 >= 0xFA 防止跨应用花壁纸透字。
        val alpha = (resolvedBg ushr 24) and 0xFF
        val cardBg = if (alpha < 0xFA) withAlpha(resolvedBg, 0xFC) else resolvedBg
        val isDark = if (rawSurface != null) relativeLuminance(cardBg) < 0.42 else explicitDark

        val primary = parseHexColor(
            colors["primary"] ?: colors["accentPrimary"],
            if (isDark) DARK_PRIMARY else LIGHT_PRIMARY,
        )
        val onPrimary = parseHexColor(
            colors["accentOnPrimary"],
            if (relativeLuminance(primary) > 0.55) 0xFF1A2630.toInt() else COLOR_WHITE,
        )
        val textPrimary = parseHexColor(
            colors["bubbleTextPrimary"] ?: colors["textPrimary"],
            if (isDark) DARK_TEXT_PRIMARY else LIGHT_TEXT_PRIMARY,
        )
        val textSecondary = parseHexColor(
            colors["textSecondary"],
            if (isDark) DARK_TEXT_SECONDARY else LIGHT_TEXT_SECONDARY,
        )
        val borderColor = parseHexColor(
            colors["glassOverlayBorder"],
            if (isDark) DARK_BORDER else LIGHT_BORDER,
        )
        val pillBg = parseHexColor(
            colors["pillFilterBg"],
            if (isDark) DARK_PILL_BG else LIGHT_PILL_BG,
        )
        val codeBg = parseHexColor(
            colors["pillFilterBg"],
            if (isDark) DARK_CODE_BG else LIGHT_CODE_BG,
        )
        val nameplateBg = blendOver(
            base = cardBg,
            overlay = primary,
            alphaFraction = if (isDark) 0.14f else 0.08f,
        )
        val dividerColor = if (isDark) DARK_DIVIDER else LIGHT_DIVIDER
        val shadowColor = if (isDark) DARK_SHADOW_COLOR else LIGHT_SHADOW_COLOR
        return HadesDialogPalette(
            cardBg = cardBg,
            nameplateBg = nameplateBg,
            borderColor = borderColor,
            dividerColor = dividerColor,
            primary = primary,
            onPrimary = onPrimary,
            textPrimary = textPrimary,
            textSecondary = textSecondary,
            pillBg = pillBg,
            codeBg = codeBg,
            isDark = isDark,
            shadowColor = shadowColor,
        )
    }

    /** 构造 20dp 平滑超椭圆圆角 + 1dp 柔灰/柔碳细描边的「纸与圆石」主对话框底板。 */
    fun buildCardBackground(context: Context, palette: HadesDialogPalette): SmoothCornerDrawable {
        val strokePx = max(1, dp(context, 1)).toFloat()
        return SmoothCornerDrawable(
            fillColor = palette.cardBg,
            strokeColor = palette.borderColor,
            strokeWidthPx = strokePx,
            cornerRadius = dp(context, CARD_CORNER_RADIUS_DP).toFloat(),
        )
    }

    /** 构造贴合角色肩部的柔和「纸与圆石」铭牌底板（左右停靠自动镜像平滑超椭圆圆角）。 */
    fun buildNameplateBackground(
        context: Context,
        palette: HadesDialogPalette,
        isMirrored: Boolean,
    ): SmoothCornerDrawable {
        val radiiDp = nameplateCornerRadiiDp(isMirrored)
        val radiiPx = FloatArray(4) { i -> dp(context, radiiDp[i]).toFloat() }
        return SmoothCornerDrawable(
            fillColor = palette.nameplateBg,
            strokeColor = palette.borderColor,
            strokeWidthPx = max(1, (safeDensity(context) * 0.75f).roundToInt()).toFloat(),
            cornerRadii = radiiPx,
        )
    }

    /** 铭牌四角圆角（dp，顺时针 tl / tr / br / bl），按停靠侧镜像。 */
    internal fun nameplateCornerRadiiDp(isMirrored: Boolean): IntArray =
        if (isMirrored) intArrayOf(14, 8, 8, 14) else intArrayOf(8, 14, 14, 8)

    fun buildAccentDotDrawable(palette: HadesDialogPalette): GradientDrawable =
        GradientDrawable().apply {
            shape = GradientDrawable.OVAL
            setColor(palette.primary)
        }

    fun buildAccentStripeDrawable(context: Context, palette: HadesDialogPalette): GradientDrawable =
        GradientDrawable().apply {
            shape = GradientDrawable.RECTANGLE
            cornerRadius = dp(context, 99).toFloat()
            setColor(palette.primary)
        }

    /**
     * 构造一体式 Hades 坐角破框外壳：
     * - 顶部预留 `18dp` 透明破框绘制区（`clipChildren = false` / `clipToPadding = false`）；
     * - 主面板从 `topMargin = 18dp` 起绘，内部头部预留角色坐角宽度，紧贴内侧肩部压印双层肩章铭牌；
     * - 破框半身像置于 Z 轴顶层，头肩自然突破主面板上沿 `18dp`；
     * - `dockSide == DockSide.RIGHT` 时整套构图与立绘朝向自动镜像到右上角。
     */
    fun buildHadesShell(
        context: Context,
        displayName: String,
        categoryLabel: String,
        dockSide: DockSide,
        palette: HadesDialogPalette,
    ): HadesHeaderRefs {
        val isMirrored = dockSide.isMirrored
        val breakoutTopPx = dp(context, BubbleLayoutMath.PORTRAIT_BREAKOUT_TOP_DP)
        val portraitSizePx = dp(context, PORTRAIT_SIZE_DP)
        val portraitInsetPx = dp(context, PORTRAIT_INSET_DP)
        val headerMinHeightPx = (portraitSizePx - breakoutTopPx).coerceAtLeast(dp(context, 58))
        val shoulderReservePx = portraitSizePx + portraitInsetPx + dp(context, 6)

        val rootContainer = FrameLayout(context).apply {
            clipChildren = false
            clipToPadding = false
            setBackgroundColor(COLOR_TRANSPARENT)
        }

        val padStart = dp(context, if (isMirrored) 16 else 18)
        val padEnd = dp(context, if (isMirrored) 18 else 16)
        val cardSurface = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            clipChildren = false
            clipToPadding = false
            background = buildCardBackground(context, palette)
            outlineProvider = ViewOutlineProvider.BACKGROUND
            elevation = dp(context, CARD_ELEVATION_DP).toFloat()
            applySoftShadowTint(this, palette)
            setPadding(padStart, dp(context, 8), padEnd, dp(context, 14))
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.MATCH_PARENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                topMargin = breakoutTopPx
                bottomMargin = dp(context, SHADOW_BOTTOM_BUFFER_DP)
            }
        }

        // ---- 顶部肩部铭牌区（在立绘内侧留出精确空位，绝不互相压字） ----
        val headerBand = FrameLayout(context).apply {
            clipChildren = false
            clipToPadding = false
            minimumHeight = headerMinHeightPx
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
        }

        val nameplateOuter = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = buildNameplateBackground(context, palette, isMirrored)
            setPadding(dp(context, 10), dp(context, 6), dp(context, 12), dp(context, 6))
            layoutParams = FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
                Gravity.CENTER_VERTICAL or if (isMirrored) Gravity.END else Gravity.START,
            ).apply {
                if (isMirrored) {
                    marginEnd = shoulderReservePx - dp(context, 14)
                    marginStart = dp(context, 4)
                } else {
                    marginStart = shoulderReservePx - dp(context, 14)
                    marginEnd = dp(context, 4)
                }
            }
        }

        val accentStripe = View(context).apply {
            background = buildAccentStripeDrawable(context, palette)
            val stripeW = max(2, (safeDensity(context) * 2.5f).roundToInt())
            layoutParams = LinearLayout.LayoutParams(stripeW, dp(context, 26)).apply {
                if (isMirrored) {
                    marginStart = dp(context, 8)
                } else {
                    marginEnd = dp(context, 8)
                }
            }
        }

        val nameplateTextStack = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            gravity = if (isMirrored) Gravity.END else Gravity.START
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
        }

        val nameTextView = TextView(context).apply {
            text = displayName.ifBlank { "伙伴" }
            typeface = PartnerFonts.sansTitle(context)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 15.5f)
            setTextColor(palette.textPrimary)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            gravity = if (isMirrored) Gravity.END else Gravity.START
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
        }

        val natureRow = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL or if (isMirrored) Gravity.END else Gravity.START
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            ).apply {
                topMargin = dp(context, 2)
            }
        }

        val categoryDotView = View(context).apply {
            background = buildAccentDotDrawable(palette)
            val dotSize = max(5, (safeDensity(context) * 5.5f).roundToInt())
            layoutParams = LinearLayout.LayoutParams(dotSize, dotSize).apply {
                if (isMirrored) {
                    marginStart = dp(context, 5)
                } else {
                    marginEnd = dp(context, 5)
                }
            }
        }

        val categoryTextView = TextView(context).apply {
            text = categoryLabel
            typeface = PartnerFonts.sans()
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11.5f)
            setTextColor(palette.textSecondary)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.WRAP_CONTENT,
                LinearLayout.LayoutParams.WRAP_CONTENT,
            )
        }

        if (isMirrored) {
            natureRow.addView(categoryTextView)
            natureRow.addView(categoryDotView)
        } else {
            natureRow.addView(categoryDotView)
            natureRow.addView(categoryTextView)
        }

        nameplateTextStack.addView(nameTextView)
        nameplateTextStack.addView(natureRow)

        if (isMirrored) {
            nameplateOuter.addView(nameplateTextStack)
            nameplateOuter.addView(accentStripe)
        } else {
            nameplateOuter.addView(accentStripe)
            nameplateOuter.addView(nameplateTextStack)
        }

        headerBand.addView(nameplateOuter)
        cardSurface.addView(headerBand)

        // ---- 极细肩部托底分割线（承托角色半身像下沿，视觉收束） ----
        val dividerView = View(context).apply {
            setBackgroundColor(palette.dividerColor)
            layoutParams = LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT,
                max(1, (safeDensity(context) * 0.6f).roundToInt()),
            ).apply {
                topMargin = dp(context, 6)
                bottomMargin = dp(context, 10)
            }
        }
        cardSurface.addView(dividerView)

        // ---- 坐角破框角色动态半身像（置于 Z 轴最前且抬升 translationZ 高于卡片 elevation，头肩自然破出顶边 18dp） ----
        val portraitView = HadesPortraitImageView(context).apply {
            contentDescription = displayName.ifBlank { "伙伴形象" }
            setMirrored(isMirrored)
            outlineProvider = null
            translationZ = dp(context, PORTRAIT_TRANSLATION_Z_DP).toFloat()
            layoutParams = FrameLayout.LayoutParams(
                portraitSizePx,
                portraitSizePx,
                Gravity.TOP or if (isMirrored) Gravity.END else Gravity.START,
            ).apply {
                topMargin = 0
                if (isMirrored) {
                    marginEnd = portraitInsetPx
                } else {
                    marginStart = portraitInsetPx
                }
            }
        }

        rootContainer.addView(cardSurface)
        rootContainer.addView(portraitView)

        return HadesHeaderRefs(
            rootContainer = rootContainer,
            cardSurface = cardSurface,
            portraitView = portraitView,
            nameplateBox = nameplateOuter,
            accentStripe = accentStripe,
            nameTextView = nameTextView,
            categoryDotView = categoryDotView,
            categoryTextView = categoryTextView,
            dividerView = dividerView,
        )
    }

    /** 刷新已构建 Hades 外壳的实时主题配色（热切深浅主题或调色板不闪断）。 */
    fun applyPaletteToHeader(
        context: Context,
        refs: HadesHeaderRefs,
        dockSide: DockSide,
        palette: HadesDialogPalette,
        bottomPaddingDp: Int = 14,
    ) {
        val isMirrored = dockSide.isMirrored
        val padStart = dp(context, if (isMirrored) 16 else 18)
        val padEnd = dp(context, if (isMirrored) 18 else 16)
        refs.cardSurface.background = buildCardBackground(context, palette)
        applySoftShadowTint(refs.cardSurface, palette)
        refs.cardSurface.setPadding(padStart, dp(context, 8), padEnd, dp(context, bottomPaddingDp))
        refs.nameplateBox.background = buildNameplateBackground(context, palette, isMirrored)
        refs.nameplateBox.setPadding(dp(context, 10), dp(context, 6), dp(context, 12), dp(context, 6))
        refs.accentStripe.background = buildAccentStripeDrawable(context, palette)
        refs.nameTextView.setTextColor(palette.textPrimary)
        refs.categoryDotView.background = buildAccentDotDrawable(palette)
        refs.categoryTextView.setTextColor(palette.textSecondary)
        refs.dividerView.setBackgroundColor(palette.dividerColor)
    }

    private fun applySoftShadowTint(view: View, palette: HadesDialogPalette) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            try {
                view.outlineAmbientShadowColor = palette.shadowColor
                view.outlineSpotShadowColor = palette.shadowColor
            } catch (error: Throwable) {
                Log.w(TAG, "applySoftShadowTint failed: ${error.javaClass.simpleName}")
            }
        }
    }

    /**
     * 构造遵循 48dp 触控热区、发丝细边与主题强调色的精致胶囊操作钮。
     *
     * 外层 48dp 透明容器承载点击热区，内层 34dp 视觉胶囊保持通透精致，
     * 兼顾单手舒适点按与克制视觉比例。
     */
    fun buildActionCapsule(
        context: Context,
        label: String,
        palette: HadesDialogPalette,
        primary: Boolean,
        fillWeight: Float = 0f,
        startMarginDp: Int = 0,
        onClick: () -> Unit,
    ): FrameLayout {
        val touchContainer = FrameLayout(context).apply {
            tag = ACTION_BUTTON_TAG
            isClickable = true
            isFocusable = false
            minimumHeight = dp(context, ACTION_TOUCH_HEIGHT_DP)
            minimumWidth = dp(context, ACTION_TOUCH_HEIGHT_DP)
            layoutParams = if (fillWeight > 0f) {
                LinearLayout.LayoutParams(
                    0,
                    dp(context, ACTION_TOUCH_HEIGHT_DP),
                    fillWeight,
                ).apply {
                    if (startMarginDp > 0) marginStart = dp(context, startMarginDp)
                }
            } else {
                LinearLayout.LayoutParams(
                    LinearLayout.LayoutParams.WRAP_CONTENT,
                    dp(context, ACTION_TOUCH_HEIGHT_DP),
                ).apply {
                    if (startMarginDp > 0) marginStart = dp(context, startMarginDp)
                }
            }
        }

        val pillText = TextView(context).apply {
            text = label
            typeface = if (primary) {
                Typeface.create(PartnerFonts.sans(), Typeface.BOLD)
            } else {
                PartnerFonts.sans()
            }
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f)
            isSingleLine = true
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
            gravity = Gravity.CENTER
            setTextColor(if (primary) palette.onPrimary else palette.textPrimary)
            setPadding(dp(context, 13), dp(context, 6), dp(context, 13), dp(context, 6))
            background = buildPillDrawable(context, palette, primary)
            layoutParams = FrameLayout.LayoutParams(
                if (fillWeight > 0f) ViewGroup.LayoutParams.MATCH_PARENT else ViewGroup.LayoutParams.WRAP_CONTENT,
                dp(context, ACTION_VISUAL_HEIGHT_DP),
                Gravity.CENTER,
            )
        }
        touchContainer.addView(pillText)

        // 轻柔按压缩放反馈，避免默认 Android 生硬灰框。
        touchContainer.setOnTouchListener { _, event ->
            try {
                when (event.actionMasked) {
                    MotionEvent.ACTION_DOWN -> {
                        pillText.animate().scaleX(0.96f).scaleY(0.96f).alpha(0.84f).setDuration(80L).start()
                    }
                    MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                        pillText.animate().scaleX(1f).scaleY(1f).alpha(1f).setDuration(110L).start()
                    }
                }
            } catch (error: Throwable) {
                Log.w(TAG, "capsule touch anim failed: ${error.javaClass.simpleName}")
            }
            false
        }
        touchContainer.setOnClickListener {
            try {
                onClick()
            } catch (error: Throwable) {
                Log.w(TAG, "capsule click failed: ${error.javaClass.simpleName}")
            }
        }
        return touchContainer
    }

    fun styleActionCapsule(
        context: Context,
        container: FrameLayout,
        palette: HadesDialogPalette,
        primary: Boolean,
    ) {
        val pill = container.getChildAt(0) as? TextView ?: return
        pill.setTextColor(if (primary) palette.onPrimary else palette.textPrimary)
        pill.background = buildPillDrawable(context, palette, primary)
    }

    /**
     * 为坐角半身像加载动态 WebP（经由 [PartnerSlotPlayer] 统一解码），
     * 不可播时优雅降级为静态关键帧。
     */
    fun loadBustVisual(
        context: Context,
        slotPlayer: PartnerSlotPlayer,
        portraitView: HadesPortraitImageView,
        animPath: String?,
        stillPath: String?,
        seatViewport: SeatViewportSpec,
    ) {
        portraitView.setSeatViewport(seatViewport)
        val targetPx = dp(context, PORTRAIT_SIZE_DP)
        val candidateAnim = animPath?.takeIf { it.isNotBlank() } ?: "slots/idle.webp"
        try {
            val played = slotPlayer.play("hades:bust", candidateAnim, targetSizePx = targetPx)
            val animDrawable = (slotPlayer.lastResult
                as? PartnerAnimatedImage.AnimatedPlayback.Animated)?.drawable
            if (played && animDrawable != null) {
                portraitView.setImageDrawable(animDrawable)
                return
            }
            val staticPlayback = (slotPlayer.lastResult
                as? PartnerAnimatedImage.AnimatedPlayback.Static)?.drawable
            if (staticPlayback != null) {
                portraitView.setImageDrawable(staticPlayback)
                return
            }
        } catch (error: Throwable) {
            Log.w(TAG, "bust anim decode failed: ${error.javaClass.simpleName}")
        }

        val candidateStill = stillPath?.takeIf { it.isNotBlank() } ?: "static/idle.png"
        try {
            PartnerPackFiles.open(context, candidateStill).use { stream ->
                Drawable.createFromStream(stream, candidateStill)?.let { drawable ->
                    portraitView.setImageDrawable(drawable)
                }
            }
        } catch (error: Throwable) {
            Log.w(TAG, "bust still decode failed: ${error.javaClass.simpleName}")
        }
    }

    private fun buildPillDrawable(
        context: Context,
        palette: HadesDialogPalette,
        primary: Boolean,
    ): SmoothCornerDrawable = SmoothCornerDrawable(
        fillColor = if (primary) palette.primary else palette.pillBg,
        strokeColor = if (primary) withAlpha(palette.primary, 0xCC) else palette.borderColor,
        strokeWidthPx = max(
            1,
            (safeDensity(context) * if (primary) 0.75f else 0.8f).roundToInt(),
        ).toFloat(),
        cornerRadius = dp(context, ACTION_CORNER_RADIUS_DP).toFloat(),
    )

    private fun parseHexColor(raw: String?, fallback: Int): Int =
        parseHexColorOrNull(raw) ?: fallback

    /** 纯 Kotlin 解析 `#RRGGBB` / `#AARRGGBB` 色值（零 Android 框架依赖，便于纯 JVM 单测）。 */
    internal fun parseHexColorOrNull(raw: String?): Int? {
        val clean = raw?.trim() ?: return null
        if (!clean.startsWith("#")) return null
        val hex = clean.substring(1)
        val parsed = hex.toLongOrNull(16) ?: return null
        return when (hex.length) {
            6 -> (0xFF000000L or parsed).toInt()
            8 -> parsed.toInt()
            else -> null
        }
    }

    /** 将半透明强调色叠在纸面底色上，避免叠加透明度导致铭牌发灰。 */
    private fun blendOver(base: Int, overlay: Int, alphaFraction: Float): Int {
        val a = alphaFraction.coerceIn(0f, 1f)
        val inv = 1f - a
        val br = (base ushr 16) and 0xFF
        val bg = (base ushr 8) and 0xFF
        val bb = base and 0xFF
        val or = (overlay ushr 16) and 0xFF
        val og = (overlay ushr 8) and 0xFF
        val ob = overlay and 0xFF
        val r = (or * a + br * inv).roundToInt().coerceIn(0, 255)
        val g = (og * a + bg * inv).roundToInt().coerceIn(0, 255)
        val b = (ob * a + bb * inv).roundToInt().coerceIn(0, 255)
        return (0xFF shl 24) or (r shl 16) or (g shl 8) or b
    }

    private fun withAlpha(color: Int, alpha: Int): Int =
        (color and 0x00FFFFFF) or ((alpha and 0xFF) shl 24)

    private fun relativeLuminance(color: Int): Double {
        val r = ((color ushr 16) and 0xFF) / 255.0
        val g = ((color ushr 8) and 0xFF) / 255.0
        val b = (color and 0xFF) / 255.0
        return 0.2126 * r + 0.7152 * g + 0.0722 * b
    }

    private fun safeDensity(context: Context): Float =
        context.resources.displayMetrics.density.takeIf { it > 0f } ?: 1f

    fun dp(context: Context, value: Int): Int =
        (safeDensity(context) * value).roundToInt()
}

/**
 * 复用角色包 `seatViewport` 的坐角半身动态立绘视图。
 *
 * 将归一化锚点稳定映射到破框视窗中，保证头顶与配饰在 `18dp` 破框区完整舒展、
 * 胸肩利落齐平分割线，并在靠右停靠时自动水平镜像朝向对话正文。
 */
internal class HadesPortraitImageView(context: Context) : ImageView(context) {

    private var viewport: SeatViewportSpec = SeatViewportSpec()
    private var mirrored: Boolean = false
    private val viewportMatrix = Matrix()

    init {
        scaleType = ScaleType.FIT_CENTER
    }

    fun setSeatViewport(spec: SeatViewportSpec) {
        if (viewport == spec) return
        viewport = spec
        applyViewportMatrix()
    }

    fun setMirrored(mirror: Boolean) {
        mirrored = mirror
        applyMirrorTransform()
    }

    override fun setImageDrawable(drawable: Drawable?) {
        super.setImageDrawable(drawable)
        applyViewportMatrix()
    }

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        super.onSizeChanged(w, h, oldw, oldh)
        applyMirrorTransform()
        applyViewportMatrix()
    }

    override fun onDraw(canvas: Canvas) {
        // 顶部与左右保留破框舒展空间，底部严格裁剪至视窗下沿（齐平分割线），
        // 杜绝放大后的立绘下半身越界遮挡首行正文。
        val save = canvas.save()
        try {
            canvas.clipRect(-width, -height, width * 2, height)
            super.onDraw(canvas)
        } finally {
            canvas.restoreToCount(save)
        }
    }

    private fun applyMirrorTransform() {
        if (width > 0) {
            pivotX = width * 0.5f
        }
        scaleX = if (mirrored) -1f else 1f
    }

    private fun applyViewportMatrix() {
        val d = drawable
        val vw = width.toFloat()
        val vh = height.toFloat()
        if (d == null || vw <= 0f || vh <= 0f || viewport.isIdentity) {
            scaleType = ScaleType.FIT_CENTER
            return
        }
        val dw = d.intrinsicWidth.toFloat()
        val dh = d.intrinsicHeight.toFloat()
        if (dw <= 0f || dh <= 0f) {
            scaleType = ScaleType.FIT_CENTER
            return
        }
        scaleType = ScaleType.MATRIX
        val baseScale = min(vw / dw, vh / dh)
        val totalScale = baseScale * viewport.scale.coerceIn(1.0f, 2.2f)
        // 锚点略微下沉 2% 留出耳朵与头饰的破框呼吸空间。
        val dx = vw * 0.5f - (dw * viewport.anchorX) * totalScale
        val dy = vh * 0.52f - (dh * viewport.anchorY) * totalScale
        viewportMatrix.reset()
        viewportMatrix.setScale(totalScale, totalScale)
        viewportMatrix.postTranslate(dx, dy)
        imageMatrix = viewportMatrix
    }
}
