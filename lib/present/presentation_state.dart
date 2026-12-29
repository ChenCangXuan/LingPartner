/// 呈现状态与快照协议（契约 `07` §7.5；S6、S14）。
///
/// **`PartnerPresentationState` 是唯一跨进程人格表达快照。**
/// Dart 从会话流、计划执行、提醒排程和能力健康**确定性推导**，经 `pet_commands`
/// 下发；Kotlin 应用后把窗口生命周期与结果写回 `pet_state` / `pet_events`。
///
/// 三条不能破的方向纪律（§7.5.1）：
/// 1. `pet_state` 只保存最近一次**已应用**快照，**不是独立推导源**；
/// 2. **Kotlin 不得从自身窗口或闹钟另推人格表达槽位或 `desired` 可见性**；
/// 3. 可见性分 `desired`（Dart 决策）与 `actual`（窗口事件），
///    **只有 `actual` 能证明 shown**。
library;

/// 呈现状态闭集：**八个，一个不多**（§7.5.3）。
///
/// 前五个与 `02` §2.12.1 的聚合级五态同名同义（直传），后三个是呈现层专有。
/// **不新增第九个状态**；`done` 不是状态（§2.12.3：它是事件，聚合时折回 `idle`）。
enum PresentationState {
  /// 无事，等待用户。`idle` 槽；无文案；可点即轻量对话。
  idle('idle'),

  /// Router 正在生成回复，模型往返在飞。
  /// `thinking` 槽 + 简短加载状态；**轻量层不显示任何推理内容**。
  thinking('thinking'),

  /// 有 Worker 在跑（执行投影 `activity=working`）。
  /// `executing` 槽；名字区显示「在做 X」一句话，**不显示工具名与终端流**。
  working('working'),

  /// 等用户：审批、提问或确认。
  /// `waiting_confirmation` 槽 + 轻量层待处理提示 + 未读标记。
  waiting('waiting'),

  /// 失败或缺条件，需要人解。**复用 `waiting_confirmation` 槽**，
  /// 文案明示「卡住了 + 原因类别」；**不得渲染成「已完成」**。
  blocked('blocked'),

  /// 正在接收语音。
  listening('listening'),

  /// Dart 宿主正在重建，原生先渲染。
  /// **原生立即显示，200ms 内可见，不得空白**。
  waking('waking'),

  /// 不可用，原因见 [UnavailableReason] 闭集。
  unavailable('unavailable');

  const PresentationState(this.wire);

  final String wire;

  /// 是否属于「与 `02` 章聚合级五态同名同义」的直传态。
  bool get isBusinessState =>
      this == idle ||
      this == thinking ||
      this == working ||
      this == waiting ||
      this == blocked;

  /// 是否是呈现层专有态。
  bool get isPresentationOnly =>
      this == listening || this == waking || this == unavailable;

  /// 优先级（§7.5.3）。
  ///
  /// 语音采集期间仍优先展示真实工作、回复和待确认事项。
  int get priority => switch (this) {
    unavailable => 100,
    waking => 90,
    // 业务槽位：idle 到 waiting_confirmation 递增覆盖（§7.5.3 原文）。
    blocked => 40,
    waiting => 30,
    working => 20,
    thinking => 10,
    idle => 0,
    // listening 不是业务槽位：排在 idle 与 thinking 之间，但低于一切真实活动。
    listening => 5,
  };

  static PresentationState? tryParse(Object? value) {
    if (value is! String) return null;
    for (final PresentationState s in values) {
      if (s.wire == value) return s;
    }
    return null;
  }
}

/// `unavailable.reason` 闭集：**三个值**（§7.5.4）。
enum UnavailableReason {
  /// 重建引擎 3 秒未完成。
  engineRebuildFailed('engine_rebuild_failed'),

  /// 引擎域/存储不可读。
  engineStoreCorrupt('engine_store_corrupt'),

  /// 模型通道不可达。
  networkUnreachable('network_unreachable');

  const UnavailableReason(this.wire);

  final String wire;

  /// 是否要**收起浮窗**（fail-closed）。
  ///
  /// 判据是「伙伴还能不能应答」（§7.5.4 R1）：
  /// - 引擎类收起后伙伴确实无法应答，留着就是空壳 → 收起；
  /// - 网络类伙伴仍在场（本地能力全正常，`06` §6.11.1），收起等于把
  ///   「连不上」错报成「消失」 → **保留**。
  bool get collapsesOverlay =>
      this == engineRebuildFailed || this == engineStoreCorrupt;

  /// 是否走降级卡（`PartnerWakeActivity` 承载）。
  bool get needsDegradeCard => collapsesOverlay;

  static UnavailableReason? tryParse(Object? value) {
    if (value is! String) return null;
    for (final UnavailableReason r in values) {
      if (r.wire == value) return r;
    }
    return null;
  }
}

/// pack 美术槽位闭集：**六个**（`03` §3.10.2）。
///
/// **与呈现状态闭集不是一个闭集**：8 个状态映射到 6 个槽，
/// `blocked` 复用 `waiting_confirmation`，`waking` 复用 `thinking`，
/// `unavailable` 不占动画槽。
enum ArtSlot {
  idle('idle'),
  listening('listening'),
  thinking('thinking'),
  speaking('speaking'),
  executing('executing'),
  waitingConfirmation('waiting_confirmation');

  const ArtSlot(this.wire);

  final String wire;

  static const List<String> allWires = <String>[
    'idle',
    'listening',
    'thinking',
    'speaking',
    'executing',
    'waiting_confirmation',
  ];

  static ArtSlot? tryParse(Object? value) {
    if (value is! String) return null;
    for (final ArtSlot s in values) {
      if (s.wire == value) return s;
    }
    return null;
  }
}

/// 呈现档位：与槽位**正交**、按表面生效（§7.5.5）。
enum PresentationTier {
  animated('animated'),
  static('static'),
  text('text');

  const PresentationTier(this.wire);

  final String wire;
}

/// 状态到槽位的**确定性映射**（§7.5.5 表）。
///
/// **`streaming` 是 `(state, streaming)` 二元组里的正交布尔，不是第九个状态。**
/// 它由 `turn.delta` 有界合并命令驱动，不跨进程逐 token 下发。
abstract final class SlotMapping {
  /// 映射。
  ///
  /// 返回 null 表示**不占动画槽**（`unavailable` 走 `static`/`text` 降级卡）。
  static ArtSlot? slotFor({
    required PresentationState state,
    required bool streaming,
  }) => switch (state) {
    PresentationState.idle => ArtSlot.idle,
    PresentationState.listening => ArtSlot.listening,
    // thinking + streaming → speaking（Router 正在逐字输出回复）。
    PresentationState.thinking =>
      streaming ? ArtSlot.speaking : ArtSlot.thinking,
    // working + streaming → speaking；否则 executing。
    PresentationState.working =>
      streaming ? ArtSlot.speaking : ArtSlot.executing,
    PresentationState.waiting => ArtSlot.waitingConfirmation,
    // blocked 复用 waiting_confirmation 槽（文案区分，不新增槽位）。
    PresentationState.blocked => ArtSlot.waitingConfirmation,
    // waking 用 thinking 槽的**本地占位**，不等 Dart。
    PresentationState.waking => ArtSlot.thinking,
    // unavailable 不占动画槽。
    PresentationState.unavailable => null,
  };

  /// 映射后的降级档位（§7.5.5 按槽降级）。
  static PresentationTier tierFor({
    required PresentationState state,
    required bool animatedAvailable,
    required bool staticAvailable,
  }) {
    if (state == PresentationState.unavailable) {
      // 不可用态本来就走降级卡，不走动画。
      return staticAvailable ? PresentationTier.static : PresentationTier.text;
    }
    if (animatedAvailable) return PresentationTier.animated;
    if (staticAvailable) return PresentationTier.static;
    return PresentationTier.text;
  }
}

/// 一次呈现快照（跨进程的唯一人格表达载体）。
class PartnerPresentationSnapshot {
  const PartnerPresentationSnapshot({
    required this.generation,
    required this.derivedAt,
    required this.state,
    this.unavailableReason,
    this.streaming = false,
    this.desiredVisible = true,
    this.nameLine,
    this.personaKey,
    this.packId,
    this.trustTier,
  });

  /// 每次推导递增。**渲染器丢弃旧 generation**。
  final int generation;

  /// 单调递增的推导时间。
  final DateTime derivedAt;

  final PresentationState state;

  /// 只有 `state == unavailable` 时非空。
  final UnavailableReason? unavailableReason;

  final bool streaming;

  /// `desired` 可见性：**Dart 决策**。
  final bool desiredVisible;

  final String? nameLine;
  final String? personaKey;
  final String? packId;

  /// 呈现档位（按表面生效，不是全局）。
  final PresentationTier? trustTier;

  /// 该快照是否满足闭集约束。
  ///
  /// 两条硬约束：`unavailable` 必须带合法 reason；非 `unavailable` 不得带 reason。
  bool get isValid =>
      (state == PresentationState.unavailable) ==
      (unavailableReason != null);

  Map<String, Object?> toJson() => <String, Object?>{
    'generation': generation,
    'derivedAt': derivedAt.toIso8601String(),
    'state': state.wire,
    if (unavailableReason != null) 'reason': unavailableReason!.wire,
    'streaming': streaming,
    'desiredVisible': desiredVisible,
    if (nameLine != null) 'nameLine': nameLine,
    if (personaKey != null) 'personaKey': personaKey,
    if (packId != null) 'packId': packId,
  };
}

/// 陈旧判定（§7.5.2；S6）。
///
/// **陈旧上界冻结到具体值**——上界未定等于该行为不可验收，
/// 引擎停止后宠物会在上界这段时间里继续撒谎。
class StalenessPolicy {
  const StalenessPolicy({this.maxAge = const Duration(seconds: 30)});

  /// 陈旧上界。契约要求「按真实事件节奏与设备功耗标定」，
  /// 30 秒是**待标定起点**（见交付说明的待标定项）。
  final Duration maxAge;

  /// 快照是否已陈旧。
  bool isStale({
    required PartnerPresentationSnapshot snapshot,
    required DateTime now,
  }) => now.difference(snapshot.derivedAt) > maxAge;

  /// 按**年龄**判定陈旧（S6 的发射器入口）。
  ///
  /// ## 为什么需要与 [isStale] 并列的第二个入口
  ///
  /// [isStale] 要一张 [PartnerPresentationSnapshot]（带 `derivedAt`）。而生产路径上
  /// 唯一能算年龄的地方是 `PresenceCoordinator`：它手里有推导输入的时刻，
  /// 却没有「上一张快照」对象（那在 `PresentationPublisher` 私有字段里）。
  /// 没有这个入口，S6 就只能写成「造一个假快照去问」——那正是伪证据。
  ///
  /// **上界仍然只有一处**（[maxAge]）：两个入口共用一个字段，
  /// 不存在「快照判定 30s、年龄判定 60s」这种两套真源。
  bool isAgeStale(Duration age) => age > maxAge;

  /// 陈旧后允许呈现的状态（§7.5.2：「只能保持 `idle` 或降 `static`/`text`」）。
  ///
  /// **不得把旧的 `waiting`/`working` 当成当前事实。**
  static PresentationState downgradeTo(PresentationState stale) =>
      PresentationState.idle;

  /// 陈旧事件（供上报）。
  static String staleEventWire() => 'stale';
}

/// `desired` 与 `actual` 的分界（§7.5.2；S6）。
///
/// **只有 `actual` 能证明 shown。** `desired` 是决策，`actual` 是事实。
class VisibilityPair {
  const VisibilityPair({
    required this.desired,
    required this.actual,
    this.lastWindowEventAt,
  });

  /// Dart 决策的可见性。
  final bool desired;

  /// 窗口事件证明的可见性。**只有它能为真才叫 shown。**
  final bool actual;

  final DateTime? lastWindowEventAt;

  /// 是否真的显示了（**只认 `actual`**）。
  bool get isShown => actual;

  /// 是否处于「想要显示但没显示」的不一致态（需要诊断，不是错误）。
  bool get isDesiredButNotShown => desired && !actual;

  /// 是否处于「不想要但还在显示」的不一致态（通常是收起失败）。
  bool get isShownButNotDesired => !desired && actual;
}
