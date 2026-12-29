/// 播放决策：调度器的**唯一出口**（批 IDLE-IMPL；设计 `docs/reports/2026-11-23-待机动画节奏机制设计.md` §2.3.2）。
///
/// ## 为什么从 `ActiveAction?` 换成它
///
/// 修前 `ActionScheduler.active` 只发「播哪条」，`null` 表示「回槽」。
/// 那条流的语义是**二值**的：有动作 / 没动作。而「待机动一动、停一停」
/// 需要第三态——**主动的停顿**：画面回到 `idle` 槽的循环动画继续播，
/// 但不再换别的动作，且这段停顿有明确时长与结束点。
///
/// 用 `null` 表达停顿不行：`null` 在既有实现里同时意味着「启动瞬间」、
/// 「手动钉住」、「被打断后无可播」三种互不相同的状态，把停顿塞进去就再也
/// 分不清「该等」还是「该停」。所以改成显式的三条分支。
///
/// ## 三条分支
///
/// | 决策 | 画面 | 谁排表 |
/// |---|---|---|
/// | [PlayDecision] | 播这一条动作，播完一圈即止 | `ActionScheduler._roundTimer`（`roundMs`） |
/// | [RestDecision] | 回到 [RestDecision.slotWire] 槽的**循环动画**继续播 | `ActionScheduler._restTimer`（[RestDecision.durationMs]） |
/// | [StopDecision] | 不该有由调度器决定的画面（手动钉住 / 交接 / 无候选） | 无 |
///
/// **「停」不是「冻结」**（2026-11-23 主控当面修正设计稿 §2.3.5 原方案）：
/// `idle` 槽那一圈 120 帧 / 9999ms 的动画自带闭眼、单眼眨、眯眼与呼吸，
/// 它本身就是生命感。停顿期要的是「不再换别的动作」，而不是「换成一帧 PNG」。
///
/// ## 降级链（设计 §2.5.1 G12）
///
/// [RestDecision.slotAnimatedPath] 为 `null`（该槽动画不可解析：素材缺失 /
/// 没有 `animatedFrame`）时 [RestDecision.degraded] 为真，呈现层按
/// [RestDecision.stillAssetPath] 画静态帧；它也为 `null` 时**保持最后一帧**。
/// 两端（席位 widget / Kotlin 浮窗）拿的是**同一条决策**，所以降级标记
/// 天然一致——不需要两边各自判断一次。
///
/// ## 三层待机（批 IDLE-LAND）
///
/// 待机时间轴上有三个**互斥**的占用等级（设计 `三层待机与状态覆盖机制设计.md` §2）：
///
/// | 层 | 是什么 | 出口 |
/// |---|---|---|
/// | L1 呼吸 | 槽动画常驻，是地板不是节目 | [RestDecision]（默认 `kind: idle`） |
/// | L2 小节目 | 哈欠 / 伸懒腰 / 小憩 / 照镜子这类小动作 | [PlayDecision]（`layerKind: micro`） |
/// | L3 表演 | 涮火锅 / 跳舞 / 堆雪人这类完整节目 | [PlayDecision]（`layerKind: performance`） |
///
/// 三层共用**同一条**决策流，靠 [PlayDecision.layerKind] 与
/// [RestDecision.coverBreath] 标注来源，呈现层不需要因此分叉——它照旧
/// 「有动作就播、有停顿就回槽」。
///
/// 覆盖（忙态）期间另有一档：[RestDecision.coverBreath] 为真的短呼吸，
/// 用来把长任务切成「忙 → 呼吸一下 → 继续忙」；它**不是**一次待机呼吸，
/// 不计入纯静期，也不进任何一层。
///
/// [RestDecision.microActionId] 保留但**本批不启用**：它留给「呼吸窗内插播」，
/// 与 L2 不是同一件事（L2 是独立占一整个画面，不与呼吸叠加）。
///
/// 本类是 `sealed` 的：将来加第四条决策时，所有 `switch` 会被编译器强制
/// 补齐分支——这正是选 `sealed` 而不是基类的理由（漏处理会直接编译失败，
/// 不会静默走默认路径）。
library;

import 'active_action.dart';
import 'idle_rhythm.dart';

/// 跨视觉目标切换的交叉淡化时长（批 PLAY-2 唯一真源，毫秒）。
///
/// 同一动作 loop / 同一槽续期 / 同动作重绑不淡化；只有视觉目标真的变了才用。
/// 席位与浮窗共用本值，两端时长与曲线保持一致。
const int kCrossFadeMs = 160;

/// 待机三层（设计 §3.8）。**只标注来源，不改变呈现行为**。
enum LayerKind {
  /// 呼吸层（L1）：不属于任何节目的常规动作与情景动作。
  ///
  /// 注意 L1 的「画面」是 [RestDecision]（槽动画循环），本值出现在
  /// [PlayDecision] 上时表示「这条动作由情景直接决定，不是抽出来的节目」。
  breath('breath'),

  /// 待机小节目（L2）：`idleTier == interlude` 的那几条。
  micro('micro'),

  /// 表演节目（L3）：`idleTier == show` 且非移动的那一批。
  performance('performance');

  const LayerKind(this.wire);

  /// 稳定 wire 值（日志与门禁按它筛，不按 `name`）。
  final String wire;
}

/// 调度器的一次决策。
sealed class PlaybackDecision {
  const PlaybackDecision();
}

/// 播一条动作（一圈即止）。
class PlayDecision extends PlaybackDecision {
  const PlayDecision(
    this.action, {
    this.layerKind = LayerKind.breath,
    this.fadeMs = 0,
  });

  /// 要播的动作（自带 `roundMs` / `sceneId` / `surface` / `reason`）。
  final ActiveAction action;

  /// 这条动作属于哪一层（缺省 [LayerKind.breath] = 情景直接决定，不是抽出的节目）。
  final LayerKind layerKind;

  /// 交叉淡化时长（ms）；0 = 直接换图（同动作 loop / 重绑）。
  final int fadeMs;

  @override
  String toString() =>
      'PlayDecision(${action.actionId} round=${action.roundMs}ms '
      'scene=${action.sceneId.wire} reason=${action.reason} '
      'layer=${layerKind.wire} fade=$fadeMs)';
}

/// 停一段：画面回 [slotWire] 槽的循环动画，不再换别的动作。
class RestDecision extends PlaybackDecision {
  const RestDecision({
    required this.durationMs,
    required this.slotWire,
    required this.slotAnimatedPath,
    this.stillAssetPath,
    this.kind = IdleRestKind.idle,
    this.microActionId,
    this.coverBreath = false,
    this.fadeMs = 0,
  }) : degraded = slotAnimatedPath == null;

  /// 这段停顿多长（毫秒）。**唯一排表依据**——呈现层不得各自抽样、各自定时。
  final int durationMs;

  /// 回到哪个槽（wire 值，如 `idle`）。
  final String slotWire;

  /// 该槽的**循环动画**资源路径；`null` = 不可解析，走降级链。
  final String? slotAnimatedPath;

  /// 降级用的静态帧路径；`null` = 连静态帧也没有，保持最后一帧。
  final String? stillAssetPath;

  /// 这一段是哪种停顿（`intro` / `idle` / `drowsy`）。日志与门禁按它筛。
  final IdleRestKind kind;

  /// 槽动画不可解析 → 两端走同一降级（日志标记 `event=rest_degrade`）。
  final bool degraded;

  /// **本批恒 `null`**：呼吸窗内另行插播的低强度小动作。
  ///
  /// 与 L2 不是同一件事：L2 是 [PlayDecision]，独占一整个画面；本字段留给
  /// 「一边呼吸一边叠一个小动作」，本批不启用。
  final String? microActionId;

  /// 这一段是不是**覆盖呼吸窗**（长任务降级插进来的那一段）。
  ///
  /// 真 = 覆盖仍在生效，只是强制回一段呼吸（设计 §3.7）；它不进任何一层、
  /// 不计入纯静期。呈现层可以忽略本字段，它只为诊断与门禁断言存在。
  final bool coverBreath;

  /// 连静态帧都没有 → 保持最后一帧。
  bool get keepLastFrame => slotAnimatedPath == null && stillAssetPath == null;

  /// 交叉淡化时长（ms）；动作 ↔ 停顿切换为 [kCrossFadeMs]。
  final int fadeMs;

  @override
  String toString() =>
      'RestDecision(${kind.wire} ${durationMs}ms slot=$slotWire '
      'path=${slotAnimatedPath ?? '-'} still=${stillAssetPath ?? '-'}'
      '${degraded ? ' degraded' : ''}${coverBreath ? ' coverBreath' : ''} '
      'fade=$fadeMs)';
}

/// 不该有由调度器决定的画面：手动钉住、交接期、被打断后无可播。
///
/// 它对应旧实现里 `active` 流的 `null`。**不是「停顿」**：停顿是
/// [RestDecision]，画面仍在动（回槽循环）。
class StopDecision extends PlaybackDecision {
  const StopDecision(this.reason);

  /// 为什么停（`pinned` / `no-candidate` / `disposed`）。日志与门禁按它筛。
  final String reason;

  @override
  String toString() => 'StopDecision($reason)';
}
