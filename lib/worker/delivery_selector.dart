/// 投递判活选择器与回执分档（契约 `02` §2.8；RW-8 的纯逻辑面）。
///
/// **核心纪律：`mode` 参数不是交付承诺。** `send_assignment_request` 的 `mode`
/// 只表达意图，实际 wire `mode` 由本文件的选择器决定，返回里必须带上**实际用了哪个**
/// （`delivery: 'steer' | 'queue'`）。
///
/// 两条路径的落地（§2.8.2）：
/// | 意图 | wire 调用 | 备注 |
/// |---|---|---|
/// | 插进它正在做的工作（默认） | `session/prompt`，`mode='steer'` | 下一步生效；目标空闲时等价开新轮 |
/// | 显式排队下一整轮 | `session/prompt`，`mode='queue'` | 等价 `followup` |
///
/// **2026-12-11 默认反转**：旧的第三种意图 `context_update`（「补上下文不打扰」）
/// 在运行中曾被硬降级成 `queue`（`degradationReason: inject_unavailable`），
/// 于是「纠正方向」这条消息要等整轮结束才被读到——长回合里等于几十分钟后才生效。
/// 现在：
/// - 工具面只剩两个意图：`next_step`（默认，插队）与 `next_turn`（显式排队）；
/// - 旧值 `context_update` / `contextOnly` / `context-update` 仍可解析，
///   一律按 `next_step` 处理，**不再产生任何降级**；
/// - `DeliverySelector.select` 只按意图选模式：只有 `nextTurn` 走 `queue`。
///   判活结论只影响回执分档与文案，**不再影响投递模式**。
///
/// 为什么判活不该决定模式：`steer` 与 `queue` 在空闲目标上行为等价
/// （宿主都会唤醒并开新轮，消息在该轮首步被 `claim`），差别只在运行中——
/// `steer` 进下一步、`queue` 进下一轮。所以判活判错时偏 `steer`
/// 最坏只多一次唤醒，偏 `queue` 却会把纠正压到整轮之后。
///
/// 为什么不能假装有 `inject`：wire 层 `session/prompt` 的 `mode` 枚举只有
/// `["queue","steer"]`，没有 inject。把它报成 inject 就是**在返回结构里撒谎**。
library;

/// 请求意图（**设计语义**，不是 wire 参数）。
enum RequestIntent {
  /// 插进它正在做的工作：下一次 step 边界整批生效（默认意图）。
  ///
  /// 设计上对应 `steer`；目标空闲时宿主自己开新轮把它叫起来，不丢消息。
  nextStep('next-step'),

  /// 排队下一整轮：等目标把当前这一整轮做完才看到。
  ///
  /// 设计上对应 `followup`；wire 是 `queue`。
  nextTurn('next-turn');

  const RequestIntent(this.wire);

  final String wire;

  static RequestIntent? tryParse(Object? value) {
    if (value is! String) return null;
    for (final RequestIntent intent in values) {
      if (intent.wire == value) return intent;
    }
    return null;
  }
}

/// 实际投递方式（wire 层只有这两种）。
enum DeliveryMode {
  /// `session/prompt` 的 `mode='queue'`。起新 turn，排在当前 turn 之后。
  queue('queue'),

  /// `session/prompt` 的 `mode='steer'`。打进 step 边界；目标空闲时等价开新轮。
  steer('steer');

  const DeliveryMode(this.wire);

  final String wire;

  static DeliveryMode? tryParse(Object? value) {
    if (value is! String) return null;
    for (final DeliveryMode mode in values) {
      if (mode.wire == value) return mode;
    }
    return null;
  }
}

/// 一条消息在宿主收件箱里的**实际落点**（发送后读投影核实的结果）。
///
/// 这是「回执不许推断」的载体：发完之后读一次 `session/projections`，
/// 按消息落在哪条队列（或已被某一步取走）判档，而不是按「我们请求了什么模式」猜。
enum DeliveryPlacement {
  /// 落在 `next-step`：下一次 step 边界整批吃进，即插队成功。
  nextStep('next-step'),

  /// 落在 `next-turn`：等这一整轮做完。
  nextTurn('next-turn'),

  /// 两条队列都没有，但会话事件里已出现该消息：已被某一步 `claim`，
  /// 等于进了它当前这轮。
  claimed('claimed'),

  /// 两条队列都没有、事件里也没有：可能进了也可能没进。
  absent('absent'),

  /// 投影读不到（未连宿主 / RPC 异常 / 会话不存在）：壳侧无从核实。
  unknown('unknown');

  const DeliveryPlacement(this.wire);

  final String wire;
}

/// 落点核实的返回形状。
///
/// [itemId] 只在落在两条队列里时非空——它是宿主 inbox 条目 id，
/// `session/updateQueue` 提升时要用；已被取走或读不到时为空。
typedef PlacementInspection = ({DeliveryPlacement placement, String? itemId});

/// 提升已排队消息的尝试结果。
///
/// - [queued] 为 false：`next-turn` 里没有可提升的条目（队列空，或指定条目已被取走）；
/// - [requestId]：被提升条目的 `source.rpcId`（宿主 inbox 消息不带时为空），
///   用于提升后回读投影核实。
typedef PromotionAttempt = ({bool queued, String? requestId});

/// 一次投递决策（**发送前**的结论）。
class DeliveryDecision {
  const DeliveryDecision({
    required this.intent,
    required this.mode,
    required this.targetRunning,
  });

  final RequestIntent intent;

  /// **实际要发给 wire 的值**。这是唯一可信的字段。
  final DeliveryMode mode;

  /// 判活结论（壳侧有滞后，§2.12.4）。**只影响回执分档与文案，不影响 [mode]。**
  final bool targetRunning;

  /// 给 Router 工具返回值用的形状。
  ///
  /// `delivery` 必须如实反映 [mode]，**不得报成意图**（§2.8.3 末段）。
  Map<String, Object?> toJson() => <String, Object?>{
    'intent': intent.wire,
    'delivery': mode.wire,
    'targetRunning': targetRunning,
  };
}

/// 判活选择器（§2.8.3 的实现契约）。
///
/// ```
/// 如果 意图是「排队下一整轮」 →
///     mode='queue'
/// 否则 →
///     mode='steer'
/// ```
///
/// 判活**不参与**模式选择：判错偏 `steer` 最坏多一次唤醒，偏 `queue`
/// 会把纠正压到整轮之后（2026-12-11 事故的直接成因）。
abstract final class DeliverySelector {
  /// 选择投递方式。
  static DeliveryDecision select({
    required RequestIntent intent,
    required bool targetRunning,
  }) {
    return DeliveryDecision(
      intent: intent,
      mode: intent == RequestIntent.nextTurn
          ? DeliveryMode.queue
          : DeliveryMode.steer,
      targetRunning: targetRunning,
    );
  }

  /// 判据的**正确性前提**（§2.8.3 倒数第二段）：
  ///
  /// 「判活只用于选更省的那条路，不是正确性前提」。`mode='steer'` 在目标空闲时
  /// DSH 自己会当成开新轮，不会丢消息。所以判活错了也不会丢，只会多花一次。
  ///
  /// 这个方法不是逻辑，是给测试和审阅者的锚点。
  static const bool livenessIsOptimizationNotCorrectness = true;
}

/// 回执三档的**文案真源**。
///
/// 模型据这一句判断「对方现在是在做我说的这件事，还是做完手上的才看」，
/// 所以每一句都必须与真实落点一致，不得使用「落在第几步」这类壳侧算不出的说法。
abstract final class DeliveryNotes {
  /// 真插进去了。
  static const String steered = '已插进下一步队列，等待对方处理';

  /// 目标当时空闲，这条把它叫起来了。
  static const String startedNewTurn = '它当时没在跑，这条把它叫起来了';

  /// 用户显式要求排队。
  static const String queuedByRequest = '按你的要求排在它这一整轮之后';

  /// 发是发出去了，但投影读不到，无法确认落点。
  static const String unverified = '已提交请求，电脑还没确认收到，请先核对原消息，避免重复发送';

  /// 两条队列都没有、事件里也没有。
  static const String acceptUncertain = '没找到这条消息的落点：可能已进也可能没进，不得自动重投';

  /// 真降级（宿主在取消/收尾边界把唤醒输入改投下一轮）。
  static String degraded(String reason) => '没插进去：$reason，这条排在它这一整轮之后';

  /// `degradationReason` 的唯一取值：宿主把唤醒输入改投下一轮。
  static const String hostDeferred = 'host-deferred';

  /// `host-deferred` 的人话解释。
  static const String hostDeferredReason = '宿主在取消或收尾边界把这条改投到了下一轮';
}

/// 一次投递的回执（**发送后**读投影核实出来的结论）。
class DeliveryReceipt {
  const DeliveryReceipt({
    required this.outcome,
    required this.delivery,
    required this.targetRunning,
    required this.verified,
    required this.note,
    this.degraded = false,
    this.degradationReason,
  });

  /// 实际造成了什么。
  final DeliveryOutcome outcome;

  /// 实发 wire 模式。
  final DeliveryMode delivery;

  /// 判活结论。
  final bool targetRunning;

  /// 是否成功读取落点。读到明确缺失时仍然不能视作已送达。
  final bool verified;

  /// 一句人话，见 [DeliveryNotes]。
  final String note;

  /// 是否真的发生了降级（意图与真实落点不一致）。
  final bool degraded;

  /// 降级原因闭集：只有 [DeliveryNotes.hostDeferred]。
  final String? degradationReason;

  Map<String, Object?> toJson() => <String, Object?>{
    'outcome': outcome.wire,
    'delivery': delivery.wire,
    'targetRunning': targetRunning,
    'verified': verified,
    if (outcome == DeliveryOutcome.acceptUncertain) 'retryable': false,
    if (degraded) 'degraded': true,
    if (degradationReason != null) 'degradationReason': degradationReason,
    'note': note,
  };
}

/// 落点 + 意图 → 回执分档（§2.8.4 的判定表）。
///
/// | 意图 | 落点 | outcome | degraded |
/// |---|---|---|---|
/// | 任意 | `next-step` 或 `claimed`（目标在跑） | `steered` | 否 |
/// | `next_turn` | `next-turn` | `queued-next-turn` | 否 |
/// | `next_step` | `next-turn` | `queued-next-turn` | 是（`host-deferred`） |
/// | 任意 | 目标先前空闲，当前步已取走 | `started-new-turn` | 否 |
/// | 任意 | `absent` | `accept-uncertain` | 否 |
/// | 任意 | `unknown` | `accept-uncertain`，`verified=false` | 否 |
abstract final class DeliveryReceiptResolver {
  /// A host reply must attest the actual queue or turn. The local runtime
  /// has no host projection, but can confirm starting a reopened assignment.
  static bool accepted(Map<String, Object?> delivery) {
    final outcome = delivery['outcome'];
    if (delivery['kind'] == 'local') {
      return delivery['reopened'] == true &&
          delivery['verified'] == true &&
          outcome == DeliveryOutcome.startedNewTurn.wire;
    }
    return delivery['verified'] == true &&
        (outcome == DeliveryOutcome.queuedNextTurn.wire ||
            outcome == DeliveryOutcome.steered.wire ||
            outcome == DeliveryOutcome.startedNewTurn.wire);
  }

  static DeliveryReceipt resolve({
    required RequestIntent intent,
    required DeliveryMode delivery,
    required bool targetRunning,
    required DeliveryPlacement placement,
  }) {
    // 请求模式和发送前的运行状态都不能证明实际落点。
    if (placement == DeliveryPlacement.unknown) {
      return DeliveryReceipt(
        outcome: DeliveryOutcome.acceptUncertain,
        delivery: delivery,
        targetRunning: targetRunning,
        verified: false,
        note: DeliveryNotes.unverified,
      );
    }

    // 两条队列都没有、事件里也没有：可能进了也可能没进，不得自动重投。
    if (placement == DeliveryPlacement.absent) {
      return DeliveryReceipt(
        outcome: DeliveryOutcome.acceptUncertain,
        delivery: delivery,
        targetRunning: targetRunning,
        verified: true,
        note: DeliveryNotes.acceptUncertain,
      );
    }

    // 只有已取用才可能确认唤起。next-step 仍只是排队。
    if (!targetRunning && placement == DeliveryPlacement.claimed) {
      return DeliveryReceipt(
        outcome: DeliveryOutcome.startedNewTurn,
        delivery: delivery,
        targetRunning: false,
        verified: true,
        note: DeliveryNotes.startedNewTurn,
      );
    }

    if (placement == DeliveryPlacement.nextStep ||
        placement == DeliveryPlacement.claimed) {
      return DeliveryReceipt(
        outcome: DeliveryOutcome.steered,
        delivery: delivery,
        targetRunning: targetRunning,
        verified: true,
        note: DeliveryNotes.steered,
      );
    }

    // 落在 next-turn。
    if (intent == RequestIntent.nextTurn) {
      return DeliveryReceipt(
        outcome: DeliveryOutcome.queuedNextTurn,
        delivery: delivery,
        targetRunning: targetRunning,
        verified: true,
        note: DeliveryNotes.queuedByRequest,
      );
    }
    // 请求的是插队，实际排到了下一轮：宿主在取消/收尾边界改投，必须显式承认降级。
    return DeliveryReceipt(
      outcome: DeliveryOutcome.queuedNextTurn,
      delivery: delivery,
      targetRunning: targetRunning,
      verified: true,
      degraded: true,
      degradationReason: DeliveryNotes.hostDeferred,
      note: DeliveryNotes.degraded(DeliveryNotes.hostDeferredReason),
    );
  }
}

/// 投递结果的接受语义（§2.8.4）。
///
/// **2026-12-02 扩值**：原来的 `accepted` 只说明「wire 没抛错」，看不出这条
/// 消息到底插进了正在跑的 turn、排到了下一轮，还是把一场空闲会话叫起来了——
/// 模型据此判断不了「对方现在是在做我说的这件事，还是做完手上的才看」。
/// 现按实际效果分三档，`accepted` 保留为历史行兼容值（旧投递行里是它），
/// 新回执一律报下面几个精确值。
enum DeliveryOutcome {
  /// 打进正在跑的 turn 的 step 边界：对方当前步做完就换到这条指令。
  steered('steered'),

  /// 目标在跑、这条排在下一轮：对方把当前 turn 做完才看到。
  ///
  /// **只对远程宿主会话成立**：这条值的前提是「宿主上确实有一个能接
  /// `session/prompt` 的会话」。本机工作线没有宿主会话，用它是撒谎——那时
  /// 回执必须是 [notDelivered]。
  queuedNextTurn('queued-next-turn'),

  /// 目标空闲，这条把会话叫起来了（等价开新 turn）。
  startedNewTurn('started-new-turn'),

  /// **未投出**：消息既没打进正在跑的 turn，也没排进任何队列。
  ///
  /// 唯一产生点：本机工作线（`kind='local'`）在进程内查不到执行器。
  /// 本机线没有注入通道，也没有可接 `session/prompt` 的宿主会话，
  /// 交给选择器走 `startNewTurn` 只会换回一条同样误导的回执。这时如实报
  /// 「没投出去」，并把消息落成待办、等重开时拼进首轮。
  notDelivered('not-delivered'),

  /// 历史兼容值：只表示 wire 返回成功，不含语义分档。
  accepted('accepted'),

  /// 两条队列都没有、事件里也没有：消息**可能进了也可能没进**。
  ///
  /// 不得盲目重投（重投可能重复一次指令）。目标 Worker 置 `error`，
  /// 等 Router 下一轮决定：重新派一次，还是 inspect 后再定。
  acceptUncertain('accept-uncertain'),

  /// 已登记首派请求，但原话来源尚未确认，尚未向电脑发送。
  ///
  /// 恢复时必须沿用同一请求号继续，不得另建工作或另造请求号。
  bindingPending('binding-pending');

  const DeliveryOutcome(this.wire);

  final String wire;
}

/// 一次投递的记录（供 `assignment_deliveries` 落表用）。
class DeliveryRecord {
  const DeliveryRecord({
    required this.requestId,
    required this.intent,
    required this.outcome,
    required this.mode,
    this.errorKind,
  });

  /// 壳侧预生成的幂等键（§2.14.3）。
  ///
  /// **重投必须复用同一个 `requestId`**，不得改 id。它的保护作用只在会话存活时
  /// 成立（DSH 判重表挂在会话上），会话不存活时唯一的安全来源是
  /// `side_effect_started_at IS NULL` 这条判据。
  final String requestId;

  final RequestIntent intent;
  final DeliveryOutcome outcome;
  final DeliveryMode mode;

  /// `acceptUncertain` 时的异常类型名（**不记异常正文**：可能含路径/用户正文）。
  final String? errorKind;

  Map<String, Object?> toJson() => <String, Object?>{
    'requestId': requestId,
    'intent': intent.wire,
    'outcome': outcome.wire,
    'delivery': mode.wire,
    if (errorKind != null) 'errorKind': errorKind,
  };
}
