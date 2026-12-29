package com.dshpartner.dshpartner.present

import android.content.Context
import java.text.SimpleDateFormat
import java.util.Calendar
import java.util.Date
import java.util.Locale

/**
 * 悬浮窗陪伴三态的纯策略层（契约 §8.9.5、§8.8.2；施工补充条款 R1–R7、R11）。
 *
 * 本文件只做判定与文案，不碰窗口、不碰服务生命周期；因此可以在 JVM 单测里直接跑。
 * 显隐判定按陪伴态与在场上下文两层正交计算，任一层开关都不替另一层做决定。
 */
enum class OverlayPresenceMode(val wireName: String, val label: String) {
    COMPANION("companion", "陪在屏边"),
    QUIET("quiet", "安静待着"),
    HIDDEN_TIMED("hiddenTimed", "先躲起来"),
    HIDDEN_MANUAL("hiddenManual", "关闭悬浮窗"),
    ;

    companion object {
        /** 未知 wire 值一律回落到常态，避免脏持久化值把浮窗卡死在隐藏态。 */
        fun fromWire(raw: String?): OverlayPresenceMode =
            values().firstOrNull { it.wireName == raw } ?: COMPANION
    }
}

/**
 * 三态的不可变快照。
 *
 * 前五个字段是跨进程协议的一部分：snapshotMap 严格只输出这五个键（R3），
 * 后两个字段是原生侧计算上下文，不对外、不落盘。
 */
data class OverlayPresenceState(
    val mode: OverlayPresenceMode,
    val untilEpochMs: Long? = null,
    val allowTempPeekOnMessage: Boolean = true,
    val tempPeekActive: Boolean = false,
    val visible: Boolean = true,
    val appContextVisible: Boolean = false,
    val engineUnavailable: Boolean = false,
) {
    /** 只含五个协议键；顺序固定便于断言与日志比对。 */
    fun snapshotMap(): Map<String, Any?> = mapOf(
        "mode" to mode.wireName,
        "untilEpochMs" to untilEpochMs,
        "allowTempPeekOnMessage" to allowTempPeekOnMessage,
        "tempPeekActive" to tempPeekActive,
        "visible" to visible,
    )

    /** 用当前时刻消决定时到期与显隐，得到真正生效的状态。 */
    fun withEffectiveNow(nowMs: Long): OverlayPresenceState =
        OverlayPresencePolicy.resolveEffectiveState(this, nowMs)
}

/** 气泡门控结果：[ok] 是否放行，[code] 拦截来源码，[tempPeek] 是否需要临时露面。 */
data class BubbleDecision(
    val ok: Boolean,
    val code: String? = null,
    val tempPeek: Boolean = false,
)

/** 通知按钮规格：文案、目标态、时长与唯一 requestCode。 */
data class PresenceActionButton(
    val label: String,
    val mode: OverlayPresenceMode,
    val durationMinutes: Int?,
    val requestCode: Int,
)

/** 通知规格：标题、正文与按钮表。 */
data class PresenceNotificationSpec(
    val title: String,
    val text: String,
    val buttons: List<PresenceActionButton>,
)

/** 三态策略的唯一实现处（§8.9.5）。 */
object OverlayPresencePolicy {

    const val TEMP_PEEK_DISMISS_DELAY_MS: Long = 3000L
    const val DEFAULT_TIMED_MINUTES: Int = 60

    const val PREFS_NAME: String = "partner_overlay_presence"
    const val KEY_MODE: String = "presence_mode"
    const val KEY_UNTIL_EPOCH_MS: String = "presence_until_epoch_ms"
    const val KEY_ALLOW_TEMP_PEEK: String = "presence_allow_temp_peek"

    const val REQ_QUIET_30: Int = 4301
    const val REQ_QUIET_60: Int = 4302
    const val REQ_QUIET_120: Int = 4303
    const val REQ_QUIET_MORNING: Int = 4304
    const val REQ_HIDE_30: Int = 4311
    const val REQ_HIDE_60: Int = 4312
    const val REQ_HIDE_120: Int = 4313
    const val REQ_HIDE_MANUAL: Int = 4314
    const val REQ_COMPANION: Int = 4320

    /** 任务书简写常量别名，值与 §1.1 骨架一致。 */
    const val REQ_MORNING: Int = REQ_QUIET_MORNING
    const val REQ_MANUAL: Int = REQ_HIDE_MANUAL

    /** 安静到明早 8 点的时长哨兵：不按分钟算，走日历跨日。 */
    const val DURATION_UNTIL_MORNING: Int = -1

    private const val TITLE_PREFIX = "伙伴"
    private const val TITLE_COMPANION = "伙伴 · 陪在屏边"
    private const val TITLE_NEUTRAL = "伙伴"
    private const val BODY_UNAVAILABLE = "暂时不可用"
    private const val BODY_QUIET = "人在屏边，暂不弹气泡"
    private const val BODY_HIDDEN_PEEK = "悬浮窗已收起，有消息临时露面"
    private const val BODY_HIDDEN_NO_PEEK = "悬浮窗已收起，暂不自动露面"
    private const val BODY_HIDDEN_MANUAL = "仅走通知提醒，随时可叫回"

    /** 拿不到服务时的 fail-closed 五键快照（R3）；allow 必须为 false。 */
    fun failClosedSnapshot(): Map<String, Any?> = mapOf(
        "mode" to OverlayPresenceMode.COMPANION.wireName,
        "untilEpochMs" to null,
        "allowTempPeekOnMessage" to false,
        "tempPeekActive" to false,
        "visible" to false,
    )

    /**
     * 悬浮窗是否在屏：陪伴态允许且在场上下文允许（§8.9.5 两层正交）。
     *
     * 隐藏但临时露面只认 tempPeekActive，绝不从 visible 反推；
     * visible 是本函数的结果，不是原因。
     */
    fun resolveWindowVisible(
        appContextVisible: Boolean,
        engineUnavailable: Boolean,
        state: OverlayPresenceState,
    ): Boolean = appContextVisible && !engineUnavailable && (
        state.mode == OverlayPresenceMode.COMPANION ||
            state.mode == OverlayPresenceMode.QUIET ||
            (state.mode == OverlayPresenceMode.HIDDEN_TIMED && state.tempPeekActive)
        )

    /**
     * 定时的 QUIET / HIDDEN_TIMED 到期自动回常态并清临时露面；
     * HIDDEN_MANUAL 没有到期概念，永远保持隐藏直到显式召回。
     */
    fun resolveEffectiveState(state: OverlayPresenceState, nowMs: Long): OverlayPresenceState {
        val timed = state.mode == OverlayPresenceMode.QUIET ||
            state.mode == OverlayPresenceMode.HIDDEN_TIMED
        val expired = timed && state.untilEpochMs != null && nowMs >= state.untilEpochMs!!
        val base = if (expired) {
            state.copy(
                mode = OverlayPresenceMode.COMPANION,
                untilEpochMs = null,
                tempPeekActive = false,
            )
        } else {
            state
        }
        val visible = resolveWindowVisible(base.appContextVisible, base.engineUnavailable, base)
        return if (base.visible == visible) base else base.copy(visible = visible)
    }

    /**
     * 气泡门控（R7）。拦截只看模式与临时露面开关，不看 visible。
     *
     * actionCount 与 important 留给调用方决定交互气泡沿用交互时长，
     * 门控本身不因它们放宽：安静态即使要紧消息也不弹气泡。
     */
    @Suppress("UNUSED_PARAMETER")
    fun shouldAllowBubble(
        state: OverlayPresenceState,
        actionCount: Int,
        important: Boolean,
    ): BubbleDecision = when (state.mode) {
        OverlayPresenceMode.QUIET -> BubbleDecision(false, "overlay-quiet", false)
        OverlayPresenceMode.HIDDEN_MANUAL -> BubbleDecision(false, "overlay-hidden-manual", false)
        OverlayPresenceMode.HIDDEN_TIMED ->
            if (state.allowTempPeekOnMessage) {
                BubbleDecision(true, null, true)
            } else {
                BubbleDecision(false, "overlay-quiet", false)
            }
        OverlayPresenceMode.COMPANION -> BubbleDecision(true, null, false)
    }

    /** 通知三要素（R2/R4/R11）；引擎不可用只出中性文案且不挂按钮。 */
    fun notificationSpec(state: OverlayPresenceState, nowMs: Long): PresenceNotificationSpec {
        if (state.engineUnavailable) {
            return PresenceNotificationSpec(TITLE_NEUTRAL, BODY_UNAVAILABLE, emptyList())
        }
        val suffix = formatUntil(state.untilEpochMs, nowMs)
        val withUntil = { base: String -> if (suffix.isEmpty()) base else base + "（" + suffix + "）" }
        return when (state.mode) {
            OverlayPresenceMode.COMPANION -> PresenceNotificationSpec(
                TITLE_COMPANION,
                // 常态正文沿用当前快照状态词，由通知中心回填（设计文档 §3.1）。
                "",
                listOf(
                    PresenceActionButton(
                        OverlayPresenceMode.QUIET.label,
                        OverlayPresenceMode.QUIET,
                        DEFAULT_TIMED_MINUTES,
                        REQ_QUIET_60,
                    ),
                    PresenceActionButton(
                        OverlayPresenceMode.HIDDEN_TIMED.label,
                        OverlayPresenceMode.HIDDEN_TIMED,
                        DEFAULT_TIMED_MINUTES,
                        REQ_HIDE_60,
                    ),
                ),
            )
            OverlayPresenceMode.QUIET -> PresenceNotificationSpec(
                withUntil(TITLE_PREFIX + " · " + OverlayPresenceMode.QUIET.label),
                BODY_QUIET,
                listOf(
                    PresenceActionButton("恢复冒泡", OverlayPresenceMode.COMPANION, null, REQ_COMPANION),
                    PresenceActionButton(
                        OverlayPresenceMode.HIDDEN_TIMED.label,
                        OverlayPresenceMode.HIDDEN_TIMED,
                        DEFAULT_TIMED_MINUTES,
                        REQ_HIDE_60,
                    ),
                ),
            )
            OverlayPresenceMode.HIDDEN_TIMED -> PresenceNotificationSpec(
                withUntil(TITLE_PREFIX + " · " + OverlayPresenceMode.HIDDEN_TIMED.label),
                if (state.allowTempPeekOnMessage) BODY_HIDDEN_PEEK else BODY_HIDDEN_NO_PEEK,
                listOf(
                    PresenceActionButton("叫出来", OverlayPresenceMode.COMPANION, null, REQ_COMPANION),
                    PresenceActionButton(
                        OverlayPresenceMode.QUIET.label,
                        OverlayPresenceMode.QUIET,
                        DEFAULT_TIMED_MINUTES,
                        REQ_QUIET_60,
                    ),
                ),
            )
            OverlayPresenceMode.HIDDEN_MANUAL -> PresenceNotificationSpec(
                TITLE_PREFIX + " · 悬浮窗已关",
                BODY_HIDDEN_MANUAL,
                listOf(PresenceActionButton("叫出来", OverlayPresenceMode.COMPANION, null, REQ_COMPANION)),
            )
        }
    }

    /** 至 HH:mm；无到期或已到期返回空串，标题就不带括号（§3）。 */
    fun formatUntil(untilEpochMs: Long?, nowMs: Long): String {
        if (untilEpochMs == null || untilEpochMs <= nowMs) return ""
        val hhmm = SimpleDateFormat("HH:mm", Locale.getDefault()).format(Date(untilEpochMs))
        return "至 " + hhmm
    }

    /** 时长转绝对到期时刻；null 表示无定时，哨兵值走明早 8 点。 */
    fun durationMinutesToUntilMs(durationMinutes: Int?, nowMs: Long): Long? = when {
        durationMinutes == null -> null
        durationMinutes == DURATION_UNTIL_MORNING -> nextMorningEightMs(nowMs)
        durationMinutes <= 0 -> null
        else -> nowMs + durationMinutes.toLong() * 60_000L
    }

    /** 下一个本地 8:00；恰好等于当前时刻则顺延一天。 */
    fun nextMorningEightMs(nowMs: Long): Long {
        val calendar = Calendar.getInstance().apply { timeInMillis = nowMs }
        calendar.set(Calendar.HOUR_OF_DAY, 8)
        calendar.set(Calendar.MINUTE, 0)
        calendar.set(Calendar.SECOND, 0)
        calendar.set(Calendar.MILLISECOND, 0)
        if (calendar.timeInMillis <= nowMs) calendar.add(Calendar.DAY_OF_MONTH, 1)
        return calendar.timeInMillis
    }

    /** 模式 + 时长到全局唯一 requestCode；未知时长按该模式的默认档处理。 */
    fun requestCodeFor(mode: OverlayPresenceMode, durationMinutes: Int?): Int = when (mode) {
        OverlayPresenceMode.COMPANION -> REQ_COMPANION
        OverlayPresenceMode.QUIET -> when (durationMinutes) {
            30 -> REQ_QUIET_30
            DURATION_UNTIL_MORNING -> REQ_QUIET_MORNING
            120 -> REQ_QUIET_120
            else -> REQ_QUIET_60
        }
        OverlayPresenceMode.HIDDEN_TIMED -> when (durationMinutes) {
            30 -> REQ_HIDE_30
            120 -> REQ_HIDE_120
            else -> REQ_HIDE_60
        }
        OverlayPresenceMode.HIDDEN_MANUAL -> REQ_HIDE_MANUAL
    }
}

/**
 * 三态持久化：只写三个协议键，tempPeekActive 永不落盘（R5/S5）。
 * 服务重建后按隐藏态恢复，不残留上一次的临时露面。
 */
object OverlayPresenceStore {

    fun load(context: Context): OverlayPresenceState {
        val prefs = context.getSharedPreferences(
            OverlayPresencePolicy.PREFS_NAME,
            Context.MODE_PRIVATE,
        )
        val mode = OverlayPresenceMode.fromWire(
            prefs.getString(OverlayPresencePolicy.KEY_MODE, OverlayPresenceMode.COMPANION.wireName),
        )
        val until = prefs.getLong(OverlayPresencePolicy.KEY_UNTIL_EPOCH_MS, -1L)
            .takeIf { it > 0L }
        val allow = prefs.getBoolean(OverlayPresencePolicy.KEY_ALLOW_TEMP_PEEK, true)
        return OverlayPresenceState(
            mode = mode,
            untilEpochMs = until,
            allowTempPeekOnMessage = allow,
            tempPeekActive = false,
        )
    }

    fun save(context: Context, state: OverlayPresenceState) {
        context.getSharedPreferences(
            OverlayPresencePolicy.PREFS_NAME,
            Context.MODE_PRIVATE,
        ).edit().apply {
            putString(OverlayPresencePolicy.KEY_MODE, state.mode.wireName)
            putLong(OverlayPresencePolicy.KEY_UNTIL_EPOCH_MS, state.untilEpochMs ?: -1L)
            putBoolean(OverlayPresencePolicy.KEY_ALLOW_TEMP_PEEK, state.allowTempPeekOnMessage)
            apply()
        }
    }
}
