package com.dshpartner.dshpartner.present

/**
 * 呈现状态闭集（契约 `07` §7.5.3；S14）。
 *
 * **这是 Dart 侧 `PresentationState` 的镜像，唯一真源在 Dart。**
 * Kotlin 只消费，不推导：
 * - 不得从自身窗口、`System.currentTimeMillis()` 或 `AlarmManager` 回调
 *   另推人格表达槽位或 `desired` 可见性（§7.5.1）；
 * - 不得映射出「第二个状态名」（§7.5.3 末段）。
 *
 * 为什么这份常量表必须存在而算「第二份手写清单」的例外：跨进程协议需要
 * 一个能编译的枚举；契约要求的门禁是「Dart 侧枚举与 Kotlin 侧常量表**由同一
 * 脚本比对**」（§7.5.3）。见 `scripts/check_state_enum.py`。
 */
enum class PresentationState(val wire: String) {
    IDLE("idle"),
    THINKING("thinking"),
    WORKING("working"),
    WAITING("waiting"),
    BLOCKED("blocked"),
    LISTENING("listening"),
    WAKING("waking"),
    UNAVAILABLE("unavailable");

    companion object {
        fun fromWire(wire: String?): PresentationState? =
            entries.firstOrNull { it.wire == wire }
    }
}

/**
 * 美术槽位闭集（契约 `07` §7.5.5、`03` §3.10.2；S14）。
 *
 * **与呈现状态闭集不是一个闭集**：8 个状态映射到 6 个槽。
 */
enum class ArtSlot(val wire: String) {
    IDLE("idle"),
    LISTENING("listening"),
    THINKING("thinking"),
    SPEAKING("speaking"),
    EXECUTING("executing"),
    WAITING_CONFIRMATION("waiting_confirmation");

    companion object {
        fun fromWire(wire: String?): ArtSlot? = entries.firstOrNull { it.wire == wire }

        /** 六槽的 wire 清单（供门禁比对）。 */
        fun allWires(): List<String> = entries.map { it.wire }
    }
}

/**
 * `unavailable.reason` 闭集三值（契约 `07` §7.5.4）。
 */
enum class UnavailableReason(val wire: String) {
    ENGINE_REBUILD_FAILED("engine_rebuild_failed"),
    ENGINE_STORE_CORRUPT("engine_store_corrupt"),
    NETWORK_UNREACHABLE("network_unreachable");

    /**
     * 是否收起浮窗（fail-closed）。
     *
     * 判据是「伙伴还能不能应答」：引擎类收起后确实无法应答，留着就是空壳；
     * 网络类伙伴仍在场，收起等于把「连不上」错报成「消失」。
     */
    val collapsesOverlay: Boolean
        get() = this == ENGINE_REBUILD_FAILED || this == ENGINE_STORE_CORRUPT

    companion object {
        fun fromWire(wire: String?): UnavailableReason? =
            entries.firstOrNull { it.wire == wire }
    }
}

/**
 * 动作池里的一条动作（契约 `03` §3.10.3a）。
 *
 * **不是状态槽**：它是叠加在当前槽之上的短演出——播完回到**当时**的槽，
 * 不参与槽位判定。所以它不能进 `slotAssetKeys`，也不能影响
 * [PresentSnapshot.slotFor] 的结果（那条映射与 Dart 侧 `SlotMapping.slotFor`
 * 逐行一致，改动即破门禁）。
 *
 * @property assetPath pack 内的相对路径（Dart 侧已拼好 `assets/pets/<packId>/…`）。
 * @property loop 是否循环播放。
 *
 * **不含时长**（SPEC 7.4.8 / `03` §3.10.3a 纪律 3）：一圈时长不是声明字段，
 * 只能由该 WebP 的 `ANMF` 块逐帧相加得出，而 Kotlin 读不到 `ANMF`
 * （SPEC 8.4 K4）。所以时长由 Dart 侧 `WebpRound` 解析后随 `playExtra`
 * 传进来；**传不进来就不播**——宁可不动，也不用一个猜出来的毫秒数硬切。
 */
data class ExtraAnimationSpec(
    val assetPath: String,
    val loop: Boolean,
)

/**
 * 圆形席位与行内表情共享的固定归一化裁切参数（`08` §8.13）。
 */
data class SeatViewportSpec(
    val scale: Float = 1.0f,
    val anchorX: Float = 0.5f,
    val anchorY: Float = 0.5f,
) {
    val isIdentity: Boolean
        get() = kotlin.math.abs(scale - 1.0f) < 1e-4f &&
            kotlin.math.abs(anchorX - 0.5f) < 1e-4f &&
            kotlin.math.abs(anchorY - 0.5f) < 1e-4f
}

/**
 * 一次呈现快照（Kotlin 侧的应用形态）。
 *
 * **只保存「最近一次已应用」的快照**，不是独立推导源（§7.5.1）。
 */
data class PresentSnapshot(
    val generation: Int,
    val derivedAtMillis: Long,
    val state: PresentationState,
    val unavailableReason: UnavailableReason?,
    val streaming: Boolean,
    val desiredVisible: Boolean,
    val nameLine: String?,
    /**
     * 伙伴显示名（如「大肥鱼」），**由 Dart 侧下发**。
     *
     * 与 [themeColors] 同一条纪律：真源是 Dart 的 persona 目录，Kotlin 只消费。
     * 缺省 null 表示旧版 Dart 没发——那时退回内置「伙伴」占位，不得猜名字。
     */
    val displayName: String?,
    val personaKey: String?,
    val packId: String?,
    val tier: String,
    val avatarAsset: String?,
    val slotAssetKeys: Map<String, String>,
    /**
     * 主题色（`07` §7.1.1 D1）：Dart 侧按当前令牌算好，Kotlin 只应用。
     *
     * 键是语义名（`surface` / `bar` / `seat` / `textPrimary` …），
     * 值是 `#AARRGGBB`。**空 map 表示旧版 Dart 没发**——那时保留内置兜底色。
     */
    val themeColors: Map<String, String> = emptyMap(),
    /**
     * 动作池（契约 `03` §3.10.3a；`07` §7.5.5）。
     *
     * 键是动作名，值是该动作的播放参数。**空 map 表示旧版 Dart 没发**——
     * 那时 `PartnerOverlayWindow.playExtra` 只应记一行「动作未声明」并忽略。
     *
     * **不进 [slotAssetKeys]、不参与槽位优先级**：两者正交（§3.10.3a 第 1 条）。
     */
    val extraAnimations: Map<String, ExtraAnimationSpec> = emptyMap(),
    val handoffAssetKeys: Map<String, String> = emptyMap(),
    val seatViewport: SeatViewportSpec = SeatViewportSpec(),
    val seatSizeDp: Float = 96f,
    val overlaySizeDp: Float = 96f,
    val dragAction: String? = null,
    val packRevision: String? = null,
    val overlayStatus: String? = null,
) {
    /**
     * 该快照是否满足闭集约束。
     *
     * 与 Dart 侧 `PartnerPresentationSnapshot.isValid` 同一条：
     * `unavailable` 必须带合法 reason，非 `unavailable` 不得带 reason。
     */
    val isValid: Boolean
        get() = (state == PresentationState.UNAVAILABLE) == (unavailableReason != null)

    /**
     * 状态到槽位的确定性映射（契约 `07` §7.5.5 表）。
     *
     * 返回 null 表示**不占动画槽**（`unavailable` 走降级卡）。
     *
     * **映射在这里也必须唯一实现**：Kotlin 只消费 Dart 给的 `slotAssetKeys`，
     * 但这个函数仍要存在，因为「Kotlin 该请求哪张图」这件事总得有人答。
     * 它必须与 Dart 侧 `SlotMapping.slotFor` 逐行一致（门禁比对）。
     */
    fun slotFor(): ArtSlot? = when (state) {
        PresentationState.IDLE -> ArtSlot.IDLE
        PresentationState.LISTENING -> ArtSlot.LISTENING
        PresentationState.THINKING -> if (streaming) ArtSlot.SPEAKING else ArtSlot.THINKING
        PresentationState.WORKING -> if (streaming) ArtSlot.SPEAKING else ArtSlot.EXECUTING
        PresentationState.WAITING -> ArtSlot.WAITING_CONFIRMATION
        PresentationState.BLOCKED -> ArtSlot.WAITING_CONFIRMATION
        PresentationState.WAKING -> ArtSlot.THINKING
        PresentationState.UNAVAILABLE -> null
    }
}

/**
 * 快照要请求的**槽位图**路径（契约 `08` §8.13；三处回落语义的唯一实现）。
 *
 * 返回 null 的三种情形都是「这一帧没有槽位图可贴」：
 * - [PresentSnapshot.slotFor] 为 null（`unavailable` 走降级卡，不占动画槽）；
 * - 槽位存在但 `slotAssetKeys` 里没有该槽的键（旧包 / 缺素材）；
 * - 有键但值是空串（半张表，不许当成路径去解码）。
 *
 * 调用方拿到 null 必须**保持上一帧、不清空**（清空会让宠物闪一下变透明）。
 */
fun PresentSnapshot.slotAssetPath(): String? {
    val slot = slotFor() ?: return null
    val path = slotAssetKeys[slot.wire] ?: return null
    return path.ifBlank { null }
}

/**
 * 圆形席位要请求的图路径（席位恒用 `idle` 槽，不随呈现状态变）。
 *
 * null 语义同 [slotAssetPath]：没有 `idle` 键或键值为空串时没有图可贴。
 */
fun PresentSnapshot.seatAssetPath(): String? {
    val path = slotAssetKeys[ArtSlot.IDLE.wire] ?: return null
    return path.ifBlank { null }
}

/**
 * 协议版本（与 Dart 侧 `PresentBridgeProtocol.version` 必须一致）。
 */
const val PRESENT_PROTOCOL_VERSION: Int = 1

/**
 * 陈旧上界（契约 `07` §7.5.2；S6）。
 *
 * **上界未定 = 该行为不可验收**，引擎停止后宠物会在这段时间里继续撒谎。
 * 30 秒是待标定起点；真机基准稿会改它，所以它只有这一个定义处。
 */
const val STALE_UPPER_BOUND_MILLIS: Long = 30_000L
