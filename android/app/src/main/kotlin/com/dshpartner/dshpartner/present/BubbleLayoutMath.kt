package com.dshpartner.dshpartner.present

import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * Hades 角色坐角破框悬浮对话框与锁屏唤醒卡的纯数学布局、倒计时暂停、
 * 横滑阈值与锁屏隐私脱敏策略（纯 JVM 可测，零 Android 依赖）。
 *
 * 与 [PartnerBubbleCardView] / [PartnerWakeActivity] 解耦：
 * 1. 对称 `16dp` 屏距与横屏最大舒适宽度上限；
 * 2. 左右停靠（[DockSide]）镜像朝向；
 * 3. `18dp` 角色头肩破框顶部安全区（永不撞进状态栏）；
 * 4. 按住非按钮区暂停倒计时与松手恢复合理阅读时长；
 * 5. `25%` 面板宽或快速甩动的水平轻扫收起判据；
 * 6. 契约 `08` 锁屏隐私三档脱敏边界（`hidden` / `summary` / `full`）。
 */
internal data class BubbleActionSpec(
    val id: String,
    val label: String,
    val kind: String,
    val payloadJson: String = "",
)

/** 悬浮对话框停靠与角色立绘坐角镜像朝向。 */
internal enum class DockSide {
    LEFT,
    RIGHT,
    ;

    /** 靠右停靠时立绘镜像到右上角，双层肩章铭牌紧贴立绘内侧左肩。 */
    val isMirrored: Boolean
        get() = this == RIGHT

    fun toDockSide(): Dock.Side = if (this == RIGHT) Dock.Side.RIGHT else Dock.Side.LEFT

    companion object {
        fun from(side: Dock.Side): DockSide =
            if (side == Dock.Side.RIGHT) RIGHT else LEFT
    }
}

internal enum class BubbleSwipeOutcome {
    DISMISS_LEFT,
    DISMISS_RIGHT,
    SPRING_BACK,
}

/**
 * 悬浮对话框窗口几何定位结果。
 *
 * - [xPx] / [yPx] 为整个对话框窗口（含顶部 `18dp` 透明破框绘制区）的屏幕左上角坐标；
 * - [cardTopScreenYPx] 为主面板上沿在屏幕上的绝对 Y 坐标（`yPx + breakoutTopPx`），
 *   恒满足 `yPx >= topInset + verticalMarginPx` 且
 *   `cardTopScreenYPx >= topInset + verticalMarginPx + breakoutTopPx`；
 * - [dockSide] 与 [isMirrored] 显式暴露角色立绘与肩章铭牌的镜像朝向。
 */
internal data class BubbleWindowPlacement(
    val dockSide: DockSide,
    val isMirrored: Boolean,
    val xPx: Int,
    val yPx: Int,
    val cardTopScreenYPx: Int,
    val widthPx: Int,
    val horizontalMarginPx: Int,
    val breakoutTopPx: Int,
)

/**
 * 手指按住非按钮区暂停自动收起倒计时的纯状态机（纯 JVM 可测）。
 */
internal class BubbleHoldTimerState(
    private val minResumeDelayMs: Long = BubbleLayoutMath.MIN_RESUME_DELAY_MS,
) {
    var remainingMs: Long = 0L
        private set

    var isPaused: Boolean = false
        private set

    private var startedAtMs: Long = 0L
    private var active: Boolean = false

    fun start(totalDelayMs: Long, nowMs: Long): Long {
        val safeTotal = totalDelayMs.coerceAtLeast(minResumeDelayMs)
        remainingMs = safeTotal
        startedAtMs = nowMs
        isPaused = false
        active = true
        return safeTotal
    }

    /** 按住暂停：扣除已流逝时长并保留不低于 [minResumeDelayMs] 的合理阅读余量。 */
    fun pause(nowMs: Long): Boolean {
        if (!active || isPaused) return false
        val elapsed = max(0L, nowMs - startedAtMs)
        remainingMs = max(minResumeDelayMs, remainingMs - elapsed)
        isPaused = true
        return true
    }

    /** 松手恢复：返回应重新投递的倒计时延迟；未处于暂停态返回 null。 */
    fun resume(nowMs: Long): Long? {
        if (!active || !isPaused) return null
        isPaused = false
        startedAtMs = nowMs
        remainingMs = remainingMs.coerceAtLeast(minResumeDelayMs)
        return remainingMs
    }

    fun cancel() {
        active = false
        isPaused = false
        remainingMs = 0L
        startedAtMs = 0L
    }
}

/** 契约 `08` 锁屏隐私三档脱敏枚举（缺省或未知值一律 fail-closed 落为 [HIDDEN]）。 */
internal enum class WakePrivacyTier(val wire: String) {
    HIDDEN("hidden"),
    SUMMARY("summary"),
    FULL("full"),
    ;

    companion object {
        fun fromWire(raw: String?): WakePrivacyTier {
            val clean = raw?.trim()?.lowercase() ?: return HIDDEN
            return entries.firstOrNull { it.wire == clean } ?: HIDDEN
        }
    }
}

internal data class WakePrivacyResolution(
    val displayText: String,
    val pendingRevealText: String?,
    val showsLockedHint: Boolean,
)

/**
 * 锁屏唤醒卡三档隐私裁剪纯判据（纯 JVM 可测）。
 *
 * - 未解锁态：
 *   - [WakePrivacyTier.HIDDEN]：绝不泄露摘要或正文，只显示 [LOCKED_PLACEHOLDER] 并挂起待解锁揭示；
 *   - [WakePrivacyTier.SUMMARY]：只显示预先脱敏的短摘要（压平换行、上限 80 字），绝不泄原始正文；
 *   - [WakePrivacyTier.FULL]：显示完整正文。
 * - 已解锁态：无论原档位为何，直接显示完整正文。
 */
internal object WakePrivacyPolicy {
    const val LOCKED_PLACEHOLDER = "伙伴正在回话"
    const val DEFAULT_FALLBACK_TEXT = "有一件事想提醒你。"
    const val MAX_SUMMARY_CHARS = 80

    fun resolve(
        isUnlocked: Boolean,
        tier: WakePrivacyTier,
        redactedSummary: String?,
        fullContent: String?,
    ): WakePrivacyResolution {
        val cleanSummary = sanitizeSummary(redactedSummary)
        val cleanFull = fullContent?.trim().orEmpty()
        val effectiveFull = cleanFull.ifEmpty { cleanSummary }.ifEmpty { DEFAULT_FALLBACK_TEXT }

        if (isUnlocked) {
            return WakePrivacyResolution(
                displayText = effectiveFull,
                pendingRevealText = null,
                showsLockedHint = false,
            )
        }

        return when (tier) {
            WakePrivacyTier.HIDDEN -> WakePrivacyResolution(
                displayText = LOCKED_PLACEHOLDER,
                pendingRevealText = effectiveFull,
                showsLockedHint = true,
            )
            WakePrivacyTier.SUMMARY -> {
                val summaryDisplay = cleanSummary.ifEmpty { LOCKED_PLACEHOLDER }
                val shouldQueueFull = cleanFull.isNotEmpty() && cleanFull != summaryDisplay
                WakePrivacyResolution(
                    displayText = summaryDisplay,
                    pendingRevealText = if (shouldQueueFull) effectiveFull else null,
                    showsLockedHint = cleanSummary.isEmpty() || shouldQueueFull,
                )
            }
            WakePrivacyTier.FULL -> WakePrivacyResolution(
                displayText = effectiveFull,
                pendingRevealText = null,
                showsLockedHint = false,
            )
        }
    }

    internal fun sanitizeSummary(raw: String?): String {
        val collapsed = raw?.replace(Regex("\\s+"), " ")?.trim().orEmpty()
        if (collapsed.isEmpty()) return ""
        if (collapsed.length <= MAX_SUMMARY_CHARS) return collapsed
        return collapsed.substring(0, MAX_SUMMARY_CHARS - 1) + "\u2026"
    }
}

internal object BubbleLayoutMath {

    /** 左右对称安全屏距（16dp + 16dp）。 */
    const val HORIZONTAL_MARGIN_DP = 16

    /** 角色头肩向上突破主面板顶边的高度（18dp）。 */
    const val PORTRAIT_BREAKOUT_TOP_DP = 18

    /** 竖屏最大舒适宽度上限（兼容平板与折叠屏展开态）。 */
    const val PORTRAIT_MAX_WIDTH_DP = 420

    /** 横屏最大舒适宽度上限，保持贴靠侧自然对称而不横穿全屏。 */
    const val LANDSCAPE_MAX_WIDTH_DP = 400

    /** 上下安全留白（额外避免紧贴状态栏或手势条）。 */
    const val VERTICAL_SAFE_MARGIN_DP = 8

    const val DEFAULT_HIDE_DELAY_MS = 14_000L
    const val ACTION_HIDE_DELAY_MS = 30_000L
    const val MIN_RESUME_DELAY_MS = 3_000L

    /** 按住阅读超过该时长松手视为「暂停细读」，不误触正文快聊。 */
    const val HOLD_PAUSE_TAP_SUPPRESS_MS = 350L

    const val MAX_ACTION_HALF_UNITS = 12
    const val MAX_ACTIONS = 3

    /** 水平轻扫超过 25% 面板宽即触发收起。 */
    const val DISMISS_DISTANCE_RATIO = 0.25f

    /** 计算展示时长：带快捷操作按钮时给 30 秒，纯消息气泡给 14 秒。 */
    fun autoHideDelayMs(actionCount: Int): Long =
        if (actionCount > 0) ACTION_HIDE_DELAY_MS else DEFAULT_HIDE_DELAY_MS

    /** 松手时是否应触发正文轻点（长按细读松手不误触打开快聊）。 */
    fun isBodyTapRelease(holdDurationMs: Long, movedBeyondSlop: Boolean): Boolean =
        !movedBeyondSlop && holdDurationMs in 0L until HOLD_PAUSE_TAP_SUPPRESS_MS

    /** 按全角 2 单位 / 半角 1 单位截取按钮文本（默认上限 12 单位 = 6 汉字）。 */
    fun clampActionLabel(raw: String, maxHalfUnits: Int = MAX_ACTION_HALF_UNITS): String {
        val collapsed = raw.trim().replace(Regex("\\s+"), " ")
        if (collapsed.isEmpty()) return ""
        if (displayWidth(collapsed) <= maxHalfUnits) return collapsed
        val ellipsis = "\u2026"
        val ellipsisWidth = 2
        val target = if (maxHalfUnits > ellipsisWidth) maxHalfUnits - ellipsisWidth else maxHalfUnits
        val sb = StringBuilder()
        var used = 0
        var idx = 0
        while (idx < collapsed.length) {
            val cp = collapsed.codePointAt(idx)
            val step = Character.charCount(cp)
            val w = if (cp <= 0x7F) 1 else 2
            if (used + w > target) break
            sb.appendCodePoint(cp)
            used += w
            idx += step
        }
        val prefix = sb.toString().trimEnd()
        if (prefix.isEmpty()) return ""
        return if (used + ellipsisWidth <= maxHalfUnits) "$prefix$ellipsis" else prefix
    }

    fun displayWidth(text: String): Int {
        var total = 0
        var idx = 0
        while (idx < text.length) {
            val cp = text.codePointAt(idx)
            total += if (cp <= 0x7F) 1 else 2
            idx += Character.charCount(cp)
        }
        return total
    }

    /** 归一化双层肩章铭牌下层的消息性质标签。 */
    @Suppress("UNUSED_PARAMETER")
    fun normalizeCategoryLabel(raw: String?, important: Boolean = false): String {
        // 重要性与来源是两个维度。不得从正文、紧急程度或内部标识猜测用户需要批准。
        return when (raw?.trim()?.lowercase()) {
            "progress", "milestone", "node", "stage" -> "进展节点"
            "approval", "decision", "ask", "host_ask", "waiting_user", "confirmation", "待确认" -> "待确认"
            "review", "pending_review", "delivery", "待你验收" -> "待你验收"
            "reminder", "task_reminder", "待办提醒" -> "待办提醒"
            "schedule", "schedule_reminder", "日程提醒" -> "日程提醒"
            "observation", "plan_deviation", "节奏提醒" -> "节奏提醒"
            "care", "贴心提醒" -> "贴心提醒"
            "briefing", "近况摘要" -> "近况摘要"
            "task", "worker", "任务动态" -> "任务动态"
            "automation", "自动化提醒" -> "自动化提醒"
            "work_report", "worker_report", "报告", "工作汇报" -> "工作汇报"
            "memory", "记忆唤起", "记忆提醒" -> "记忆提醒"
            "forward", "消息转达" -> "消息转达"
            else -> "伙伴消息"
        }
    }

    /**
     * 计算 Hades 对话框的目标宽度（像素）：
     * - 严格受限于 `screenWidth - 2 * 16dp`（永不溢出屏幕）；
     * - 竖屏常规手机吃满对称 `16dp + 16dp` 安全区，平板/折叠屏受 [PORTRAIT_MAX_WIDTH_DP] 约束；
     * - 横屏加 [LANDSCAPE_MAX_WIDTH_DP] 舒适宽度上限并保持贴靠侧自然对称。
     */
    fun computeDialogWidthPx(
        screenWidth: Int,
        screenHeight: Int,
        density: Float,
    ): Int {
        val safeDensity = if (density > 0f) density else 1f
        val safeScreenW = max(1, screenWidth)
        val marginPx = (HORIZONTAL_MARGIN_DP * safeDensity).roundToInt()
        val availableWidth = max(1, safeScreenW - marginPx * 2)
        val isLandscape = OverlayDock.isLandscape(safeScreenW, max(1, screenHeight))
        val capDp = if (isLandscape) LANDSCAPE_MAX_WIDTH_DP else PORTRAIT_MAX_WIDTH_DP
        val maxComfortablePx = (capDp * safeDensity).roundToInt()
        return min(availableWidth, maxComfortablePx).coerceAtLeast(1)
    }

    /**
     * 计算 Hades 角色坐角破框悬浮对话框的屏幕坐标与镜像朝向。
     *
     * 几何不变式：
     * 1. **左右对称 16dp 屏距**：
     *    - `widthPx <= screenWidth - 2 * marginPx`；
     *    - 靠左停靠（[DockSide.LEFT]）时左距恰为 `16dp`（竖屏吃满时右距亦恰为 `16dp`）；
     *    - 靠右停靠（[DockSide.RIGHT]）时右距恰为 `16dp`（竖屏吃满时左距亦恰为 `16dp`）；
     *    - 绝不漂移贴到对侧屏边，绝不溢出屏幕。
     * 2. **18dp 破框顶距安全区**：
     *    - [bubbleHeight] 包含顶部 `18dp` 透明破框区与主面板总高；
     *    - 窗口顶边 `yPx >= topInset + verticalMarginPx`，故角色破框头顶永不撞进状态栏；
     *    - 主面板顶边 `cardTopScreenYPx = yPx + breakoutTopPx >= topInset + verticalMarginPx + breakoutTopPx`。
     * 3. **镜像朝向**：
     *    - [DockSide.LEFT] -> `isMirrored = false`（左上角破框立绘）；
     *    - [DockSide.RIGHT] -> `isMirrored = true`（右上角镜像破框立绘）。
     */
    fun computePlacement(
        petY: Int,
        petHeight: Int,
        dockSide: DockSide,
        bubbleHeight: Int,
        screenWidth: Int,
        screenHeight: Int,
        topInset: Int,
        bottomInset: Int,
        density: Float,
        requestedWidthPx: Int? = null,
    ): BubbleWindowPlacement {
        val safeDensity = if (density > 0f) density else 1f
        val safeScreenW = max(1, screenWidth)
        val safeScreenH = max(1, screenHeight)
        val safeTopInset = max(0, topInset)
        val safeBottomInset = max(0, bottomInset)
        val marginPx = (HORIZONTAL_MARGIN_DP * safeDensity).roundToInt()
        val breakoutTopPx = (PORTRAIT_BREAKOUT_TOP_DP * safeDensity).roundToInt()
        val verticalMarginPx = (VERTICAL_SAFE_MARGIN_DP * safeDensity).roundToInt()

        val computedMaxW = computeDialogWidthPx(safeScreenW, safeScreenH, safeDensity)
        val dialogWidth = if (requestedWidthPx != null && requestedWidthPx > 0) {
            min(requestedWidthPx, computedMaxW)
        } else {
            computedMaxW
        }

        val minX = min(marginPx, max(0, safeScreenW - dialogWidth))
        val maxX = max(minX, safeScreenW - marginPx - dialogWidth)
        val xPx = when (dockSide) {
            DockSide.LEFT -> minX
            DockSide.RIGHT -> maxX
        }.coerceIn(minX, maxX)

        val safeBubbleH = max(breakoutTopPx + 1, bubbleHeight)
        val minY = safeTopInset + verticalMarginPx
        val maxY = max(minY, safeScreenH - safeBottomInset - verticalMarginPx - safeBubbleH)
        // 原位展开：尽量让破框角色半身像与原贴边小宠纵向重合，再严格夹紧至安全区。
        val alignedY = petY - (breakoutTopPx / 2f).roundToInt() +
            ((petHeight - min(petHeight, safeBubbleH)) / 4f).roundToInt()
        val clampedY = alignedY.coerceIn(minY, maxY)

        return BubbleWindowPlacement(
            dockSide = dockSide,
            isMirrored = dockSide.isMirrored,
            xPx = xPx,
            yPx = clampedY,
            cardTopScreenYPx = clampedY + breakoutTopPx,
            widthPx = dialogWidth,
            horizontalMarginPx = marginPx,
            breakoutTopPx = breakoutTopPx,
        )
    }

    /** 便捷重载：直接接受 [Dock.Side]。 */
    fun computePlacement(
        petY: Int,
        petHeight: Int,
        dockSide: Dock.Side,
        bubbleHeight: Int,
        screenWidth: Int,
        screenHeight: Int,
        topInset: Int,
        bottomInset: Int,
        density: Float,
        requestedWidthPx: Int? = null,
    ): BubbleWindowPlacement = computePlacement(
        petY = petY,
        petHeight = petHeight,
        dockSide = DockSide.from(dockSide),
        bubbleHeight = bubbleHeight,
        screenWidth = screenWidth,
        screenHeight = screenHeight,
        topInset = topInset,
        bottomInset = bottomInset,
        density = density,
        requestedWidthPx = requestedWidthPx,
    )

    /** 判定横向拖拽松手后是向左关闭、向右关闭还是弹回原位（25% 面板宽或快速甩动）。 */
    fun evaluateSwipe(
        translationX: Float,
        velocityX: Float,
        cardWidth: Int,
        flingVelocityPxPerSec: Float,
    ): BubbleSwipeOutcome {
        if (abs(velocityX) >= flingVelocityPxPerSec) {
            return if (velocityX < 0f) BubbleSwipeOutcome.DISMISS_LEFT else BubbleSwipeOutcome.DISMISS_RIGHT
        }
        val threshold = max(1f, cardWidth.toFloat()) * DISMISS_DISTANCE_RATIO
        return when {
            translationX <= -threshold -> BubbleSwipeOutcome.DISMISS_LEFT
            translationX >= threshold -> BubbleSwipeOutcome.DISMISS_RIGHT
            else -> BubbleSwipeOutcome.SPRING_BACK
        }
    }
}
