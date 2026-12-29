/// 投递前的同轮事实闸门：先过滤，再造摘要；送出之前再核一次。
///
/// 与 `steward_feed_gate.dart` 的关系：那边只回答「判据装没装、判不判得了」，
/// 这里在它的结论之上再叠两件**真实可得**的事实——同一轮到底干了什么、
/// 手机此刻是不是真的在看这一条。判不出、证据不齐一律按原结论走，不静默。
///
/// ## 为什么要单独一个「前提快照」
///
/// 回收链与空闲核查里两次 `await`（读库、取来源标签）之后，主机可能已经换了、
/// 连接可能已经重连过一代、用户可能已经离页。修前这些都不复核，于是「他在看」
/// 这句话可能来自上一代连接。这里把前提一次性捕获，送出之前再比一次。
library;

import '../app/runtime/steward/steward_decision.dart';
import '../app/runtime/steward/steward_gate.dart';
import '../remote/host_link.dart' show HostLinkState;
import '../remote/remote_session_port.dart';
import '../worker/host_session_observer.dart' show HostSessionObserver;
import '../worker/host_turn_facts.dart';
import '../worker/mission_board/mission_ack_sync.dart';
import '../worker/report_ingest.dart';
import '../worker/report_tool.dart' show ReportState;
import 'partner_notification_center.dart';
import 'steward_feed_gate.dart' show resolveStewardVerdict;

/// 一次捕获的投递前提（主机、连接代次、连接真值）。
class DeliverySnapshot {
  const DeliverySnapshot({
    required this.hostId,
    required this.generation,
    required this.connected,
  });

  final String hostId;
  final int generation;
  final bool connected;

  bool get usable => hostId.isNotEmpty && connected;

  @override
  String toString() => 'DeliverySnapshot($hostId, gen=$generation, up=$connected)';
}

/// 投递前的唯一入口：同一轮事实 + 真实在场 + 连接代次。
class StewardTurnGate {
  StewardTurnGate({
    required this.factsOf,
    required this.hostIdOf,
    required this.connectedOf,
    required this.generationOf,
    required this.isWatchingEvent,
    this.wasSeenEvent,
    PartnerNotificationCenter? center,
  }) : _center = center ?? PartnerNotificationCenter.instance;

  /// 生产口径：只读现成端口与观察器实例，不新增宿主接口。
  factory StewardTurnGate.production({
    required RemoteSessionPort? Function() portOf,
    required HostSessionObserver? Function() observerOf,
    PartnerNotificationCenter? center,
  }) {
    final PartnerNotificationCenter resolved =
        center ?? PartnerNotificationCenter.instance;
    return StewardTurnGate(
      factsOf: (String sessionId, int seq) {
        final HostSessionObserver? observer = observerOf();
        if (observer == null) return null;
        return observer.turnFactsFor(
          sessionId: sessionId,
          seq: seq,
          hostId: portOf()?.activeHostId ?? '',
        );
      },
      hostIdOf: () => portOf()?.activeHostId ?? '',
      connectedOf: () => portOf()?.state == HostLinkState.connected,
      generationOf: () => portOf()?.generation ?? -1,
      isWatchingEvent: (String sessionId, int seq) {
        final String hostId = portOf()?.activeHostId ?? '';
        final int generation = portOf()?.generation ?? -1;
        if (hostId.isEmpty || generation < 0) return false;
        return resolved.isViewingEvent(
          hostId: hostId,
          sessionId: sessionId,
          generation: generation,
          seq: seq,
        );
      },
      wasSeenEvent: (String sessionId, int seq) {
        final String hostId = portOf()?.activeHostId ?? '';
        if (hostId.isEmpty) return false;
        return resolved.wasSeenWhileViewing(
          hostId: hostId,
          sessionId: sessionId,
          seq: seq,
        );
      },
      center: resolved,
    );
  }

  final HostTurnFacts? Function(String sessionId, int seq) factsOf;
  final String Function() hostIdOf;
  final bool Function() connectedOf;
  final int Function() generationOf;
  final bool Function(String sessionId, int seq) isWatchingEvent;
  final bool Function(String sessionId, int seq)? wasSeenEvent;

  // ignore: unused_field
  final PartnerNotificationCenter _center;

  DeliverySnapshot capture() => DeliverySnapshot(
    hostId: hostIdOf(),
    generation: generationOf(),
    connected: connectedOf(),
  );

  /// 捕获时不可用（离线 / 拿不到主机）一律不投；期间换主机或换代也不投。
  bool stillValid(DeliverySnapshot captured) {
    if (!captured.usable) return false;
    final DeliverySnapshot now = capture();
    return now.usable &&
        now.hostId == captured.hostId &&
        now.generation == captured.generation;
  }

  /// 送出之前重判一次出口：与捕获时不同（例如刚翻成 C 态或刚转亲管）就不按原路走。
  bool decisionStillHolds(
    StewardDecision before,
    StewardGate gate,
    String sessionId,
  ) =>
      gate.decide(sessionId: sessionId, eventClass: StewardEventClass.terminal) ==
      before;

  /// 判据没装（[guard] 为 null）时退回既有口径，装了才走同轮事实与在场。
  static StewardDecision? resolve({
    required StewardTurnGate? guard,
    required StewardDecision Function(String sessionId, {required bool terminal})?
    gate,
    required IngestResult result,
    required bool terminal,
  }) => guard == null
      ? resolveStewardVerdict(gate: gate, result: result, terminal: terminal)
      : guard.verdictFor(gate: gate, result: result, terminal: terminal);


  /// 这一条这一刻该走哪个出口。
  ///
  /// - 判据没装：null（放行，与既有口径一致）。
  /// - 同轮事实齐、主机一致、序号落在本轮内，且是纯短轮：silent（永久静默，不欠投）。
  /// - 其余先按 [resolveStewardVerdict] 取原结论；只有 enqueue 会被
  ///   「正在看 / 已看过同一事件」压成 silent，审批、代答、看板一律不动。
  StewardDecision? verdictFor({
    required StewardDecision Function(String sessionId, {required bool terminal})?
    gate,
    required IngestResult result,
    required bool terminal,
  }) {
    final StewardDecision? base = resolveStewardVerdict(
      gate: gate,
      result: result,
      terminal: terminal,
    );
    if (base == null) return null;
    final ({String sessionId, int seq})? parsed =
        MissionControlSyncCoordinator.parseSessionAndSeq(result.entryId);
    if (parsed == null) return base;
    final String hostId = hostIdOf();
    if (hostId.isEmpty) return base;
    if (isKnownQuiet(
      sessionId: parsed.sessionId,
      seq: parsed.seq,
      reportState: result.reportState,
      checkViewing: base.deliversToInbox,
    )) {
      return StewardDecision.silent;
    }
    return base;
  }

  /// Tests the same positive evidence used by live delivery and replay.
  /// Missing facts are not evidence that a report is safe to suppress.
  bool isKnownQuiet({
    required String sessionId,
    required int seq,
    required String? reportState,
    required bool checkViewing,
  }) {
    final String host = hostIdOf();
    if (host.isEmpty) return false;
    final HostTurnFacts? facts = factsOf(sessionId, seq);
    if (facts != null &&
        facts.hostId == host &&
        facts.sessionId == sessionId &&
        facts.containsSeq(seq) &&
        HostTurnFactsRule.isPureShortRound(facts, reportState: reportState)) {
      return true;
    }
    return checkViewing &&
        (isWatchingEvent(sessionId, seq) ||
            (wasSeenEvent?.call(sessionId, seq) ?? false));
  }

  /// 这条结果按状态算不算终态（与报告回收链逐条循环同一口径）。
  static bool terminalOf(IngestResult result) {
    final String? state = result.reportState;
    final ReportState? parsed = state == null
        ? null
        : ReportState.tryParse(state);
    return parsed == null ? result.wokeRouter : parsed.wakesRouter;
  }

  /// 重连批的投递前处理：先过滤（静默/暂缓不投、按判定记账），再核一次前提。
  ///
  /// 返回被压下条目的 id 集合与本批前提是否仍然成立；集合等于全批时，
  /// 调用方一次摘要模型都不该调。
  Future<({Set<String> suppressed, DeliverySnapshot? captured, bool valid})> prepareBatch({
    required StewardDecision Function(String sessionId, {required bool terminal})?
    stewardGate,
    required List<IngestResult> results,
    required Future<void> Function(
      IngestResult result,
      StewardDecision verdict,
      bool terminal,
    )
    onSuppressed,
  }) async {
    final DeliverySnapshot captured = capture();
    final ({List<IngestResult> deliverable, int suppressed}) split =
        await splitDeliverable(
          stewardGate: stewardGate,
          results: results,
          terminalOf: terminalOf,
          onSuppressed: onSuppressed,
        );
    final Set<String> kept = <String>{
      for (final IngestResult r in split.deliverable) r.entryId,
    };
    final Set<String> suppressed = <String>{
      for (final IngestResult r in results)
        if (!kept.contains(r.entryId)) r.entryId,
    };
    // 捕获快照要交回调用方：送出前的复核必须拿它比，不能重新 capture 一次
    // 再自己跟自己比（那样换主机、换代都查不出来）。
    return (
      suppressed: suppressed,
      captured: captured,
      valid: stillValid(captured),
    );
  }

  /// 把一批结果按同一入口分流：可交付的留下，其余交给 [onSuppressed] 记账。
  ///
  /// 重连批与逐条循环共用它，避免两处各写一遍过滤（两处口径一歪就会漏投或重投）。
  Future<({List<IngestResult> deliverable, int suppressed})> splitDeliverable({
    required StewardDecision Function(String sessionId, {required bool terminal})?
    stewardGate,
    required List<IngestResult> results,
    required bool Function(IngestResult result) terminalOf,
    required Future<void> Function(
      IngestResult result,
      StewardDecision verdict,
      bool terminal,
    )
    onSuppressed,
  }) async {
    final List<IngestResult> deliverable = <IngestResult>[];
    int suppressed = 0;
    for (final IngestResult result in results) {
      // 工作线报告由派发链路自己说话，不在这里分流。
      if (result.assignmentId != null) {
        deliverable.add(result);
        continue;
      }
      final bool terminal = terminalOf(result);
      final StewardDecision? verdict = verdictFor(
        gate: stewardGate,
        result: result,
        terminal: terminal,
      );
      if (verdict != null && !verdict.deliversToInbox) {
        await onSuppressed(result, verdict, terminal);
        suppressed++;
        continue;
      }
      deliverable.add(result);
    }
    return (deliverable: deliverable, suppressed: suppressed);
  }
}
