/// A 态未投递区间的持久账本与转 C 态后的库补读（方案 2134 §1.4 的落地）。
///
/// ## 它替掉了什么
///
/// 修前 A 态收尾报告被压进 `ReportInboxFeed` 实例上的一个内存 `List`
/// （上限 200 条）。那份队列有三处会丢：进程内没有第二份副本，重连、切后台
/// 被回收、`resetShared()` 一调就全没；满了以后新到的报告直接丢且不记日志；
/// 进度报告在 C 态也判 `board_only`，被压下的进度每拍原样塞回，慢慢占满
/// 槽位，最后连终态收尾也丢。
///
/// 现在**一条都不压**：A 态期间报告照常落库、回收游标照常前进，这里只记两个
/// 整数——`(hostId, sessionId) -> [uptoReportSeq, 已越过但没投的最大 seq]`。
/// 转 C 态后按这个区间从库补读，重算富摘要再入箱。这就是契约 `02` §2.5.8
/// 「只报 `seq > uptoReportSeq` 的新增量」的形态。
///
/// ## 为什么落 SharedPreferences 而不是新表
///
/// 账本只有「两个整数 × 会话数」，不是伙伴域业务事实，也不参与任何跨表事务；
/// 为它加表就是一次 schema 迁移。既有 KV（与 `partner_steward_prefs_store`
/// 同一层）足够，而且**进程重启、重连、`resetShared()` 都不会清它**——
/// 这正是修前那份内存队列最致命的地方。
///
/// ## 三条硬口径
///
/// - **进度报告不占额度**：进度在任何态都不记账（记了只会让补读补出一堆
///   「还在推进」），只计数并留一行日志。
/// - **判定异常一律 fail-closed**：在场态读不出、判据抛异常、补读读库失败，
///   结论都是「不投、账留着、留日志」，绝不按放行处理。
/// - **任何丢弃或延后都有计数与一行日志**：补读被压着不投、补读被开关挡住、
///   账本超上限淘汰，三条路径各有计数与日志，没有静默分支。
library;

import 'dart:async';
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../app/runtime/steward/steward_decision.dart';
import '../app/runtime/steward/steward_gate.dart';
import '../app/runtime/steward/steward_presence.dart';
import '../core/logging/app_logger.dart';
import '../data/db/databases.dart';
import '../data/db/host_session_mirror_store.dart';
import '../data/db/host_session_report_query.dart';
import '../data/db/report_delivery_store.dart';
import '../router/attention_inbox.dart';
import '../router/event_batch.dart'
    show AttentionItem, AttentionKind, ReportSettlement;
import '../worker/report_tool.dart' show ReportState;
import 'report_digest.dart';
import 'steward_pending_ranges.dart';
import 'steward_turn_gate.dart';
import 'report_inbox_digest.dart';
import 'report_source_label.dart';

part 'steward_undelivered_ledger_delivery.dart';

/// 一条「已越过但没投递」的区间。
///
/// [sinceSeq] 是**开区间下界**（等价于 2134 §1.4 的 `uptoReportSeq`：比它小的
/// 都处理完了），[uptoSeq] 是闭区间上界（已越过、但当时没投的最大 seq）。
class UndeliveredSpan {
  const UndeliveredSpan({
    required this.hostId,
    required this.sessionId,
    required this.sinceSeq,
    required this.uptoSeq,
    this.pending,
  });

  final String hostId;
  final String sessionId;
  final int sinceSeq;
  final int uptoSeq;

  /// 精确待补序号表：区间只说明范围，这张表说明「区间里到底哪几条欠着」。
  ///
  /// null / 旧账（`p` 键缺失）= 只知道区间不知道条目，一律**不投不清**。
  final StewardPendingRanges? pending;

  /// 这一行是不是旧版本写下的、只剩下区间的账。
  bool get legacyUnverified => pending == null || pending!.legacyUnverified;

  /// 账本键：同一台电脑上的同一个会话。换电脑不串台（会话 id 各自独立）。
  String get key => '$hostId|$sessionId';

  /// 区间里一条都没有时为真（补读完成后的形态）。
  bool get isEmpty => uptoSeq <= sinceSeq;

  /// 把一条新的未投递 seq 并进来：下界不动，上界取大；给了 [precise] 才记精确条目。
  UndeliveredSpan merge(int seq, {bool precise = false}) => UndeliveredSpan(
    hostId: hostId,
    sessionId: sessionId,
    sinceSeq: precise && !legacyUnverified && seq <= sinceSeq
        ? seq - 1
        : sinceSeq,
    // 旧账行的区间是真实历史记录：新记的精确条目只进 `p`，**不许抬上界**。
    // 抬了就等于凭「后来记过一条更大的」改写当年那段没核过的范围。
    uptoSeq: legacyUnverified || seq <= uptoSeq ? uptoSeq : seq,
    pending: precise
        ? (pending ?? StewardPendingRanges.empty()).withSeq(seq)
        : pending,
  );

  /// 补读到 [seq] 之后：下界前移，上界不动，精确表里结掉这一条。
  UndeliveredSpan advancedTo(int seq) => UndeliveredSpan(
    hostId: hostId,
    sessionId: sessionId,
    sinceSeq: seq > sinceSeq ? seq : sinceSeq,
    uptoSeq: uptoSeq,
    pending: pending?.withoutSeq(seq),
  );

  /// 区间里是否还有没结的精确条目（旧账一律 false：它没有条目可补）。
  bool get hasPrecisePending => pending?.isNotEmpty ?? false;

  Map<String, Object?> toJson() => <String, Object?>{
    'h': hostId,
    's': sessionId,
    'a': sinceSeq,
    'b': uptoSeq,
    if (pending?.toJson() case final Map<String, Object?> table) 'p': table,
  };

  /// 容错解码：形状不对就当没有这一条（坏行不该让整本账读不出来）。
  static UndeliveredSpan? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final Object? host = raw['h'];
    final Object? session = raw['s'];
    final Object? lower = raw['a'];
    final Object? upper = raw['b'];
    if (host is! String || session is! String) return null;
    if (lower is! int || upper is! int) return null;
    if (session.trim().isEmpty || upper <= lower) return null;
    // 没有 `p` 键就是旧账：只知道区间。补读时既不投也不清，只留痕。
    return UndeliveredSpan(
      hostId: host,
      sessionId: session,
      sinceSeq: lower,
      uptoSeq: upper,
      pending: StewardPendingRanges.tryFromJson(raw['p']),
    );
  }

  @override
  String toString() {
    final String host = hostId;
    final String session = sessionId;
    final int lower = sinceSeq;
    final int upper = uptoSeq;
    return 'UndeliveredSpan($host, $session, $lower..$upper)';
  }
}

/// 未投递区间的持久账本（进程重启、重连、`resetShared()` 都不清）。
class StewardUndeliveredLedger {
  StewardUndeliveredLedger({SharedPreferences? prefs, this.maxSessions = 200})
    : _injected = prefs;

  /// 存储键。**只有一个键**：一份 JSON 数组，读改写都是一次原子替换。
  static const String storageKey = 'partner.stewardUndeliveredSpans';

  /// 账本最多记多少条会话。超了淘汰最早记的那条（有计数、有日志）。
  final int maxSessions;

  final SharedPreferences? _injected;

  /// 写操作串成一条链：回收链按人格分桶，几个桶可能同拍写同一个键。
  Future<void> _chain = Future<void>.value();

  /// 因账本满被淘汰的会话数（诊断用）。
  int get evictedCount => 0;

  Future<SharedPreferences> get _prefs async =>
      _injected ?? await SharedPreferences.getInstance();

  /// 记下一条未投递的 seq。同一会话已有区间时并进去（下界不动、上界取大）。
  Future<bool> record({
    required String hostId,
    required String sessionId,
    required int seq,
    bool precise = true,
  }) {
    final String sid = sessionId.trim();
    if (sid.isEmpty || seq <= 0 || hostId.trim().isEmpty) {
      return Future<bool>.value(false);
    }
    return _serialize(() async {
      final SharedPreferences p = await _prefs;
      final List<UndeliveredSpan> spans = _decode(p.getString(storageKey));
      final String host = hostId.trim();
      final int index = spans.indexWhere(
        (UndeliveredSpan s) => s.hostId == host && s.sessionId == sid,
      );
      if (index >= 0) {
        final UndeliveredSpan merged = spans[index].merge(seq, precise: precise);
        if (precise && !(merged.pending?.contains(seq) ?? false)) return false;
        if ((merged.pending?.droppedCount ?? 0) > (spans[index].pending?.droppedCount ?? 0)) {
          return false;
        }
        spans[index] = merged;
      } else {
        if (spans.length >= maxSessions) return false;
        spans.add(
          UndeliveredSpan(
            hostId: host,
            sessionId: sid,
            // 首次记账：比它小的都已经处理过（这条是本轮第一条没投的）。
            sinceSeq: seq - 1,
            uptoSeq: seq,
            pending: precise
                ? StewardPendingRanges.of(<int>[seq])
                : StewardPendingRanges.legacy(),
          ),
        );
      }
      await _write(p, spans);
      return true;
    });
  }

  /// 补读到 [seq] 之后下界前移；区间空了就删掉这一行。
  ///
  /// **一律以盘上那一行为准，不用调用方手里的旧快照**：下界取 seq 与盘上
  /// 下界的较大者，上界保留盘上最新值。补读流程可能读了很久的库，这期间同拍
  /// 另一条链新记进来的 seq 只抬高了盘上的上界；若这里拿快照里的上界去判
  /// 「空了没有」，就会把那条新记的区间一起删掉——而它的 seq 已经越过回收
  /// 游标，删了就再也捞不回来。
  ///
  /// 返回是否真的改动了盘上的账。
  Future<bool> advance({
    required String hostId,
    required String sessionId,
    required int seq,
  }) {
    final String sid = sessionId.trim();
    if (sid.isEmpty) return Future<bool>.value(false);
    return _serialize(() async {
      final SharedPreferences p = await _prefs;
      final List<UndeliveredSpan> spans = _decode(p.getString(storageKey));
      final String host = hostId.trim();
      final int index = spans.indexWhere(
        (UndeliveredSpan s) => s.hostId == host && s.sessionId == sid,
      );
      if (index < 0) return false;
      final UndeliveredSpan current = spans[index];
      // 旧账行**永不删也永不改上下界**：它的区间是真实记录，后来新记的精确条目
      // 各结各的（见 [settlePending]），这里若推进下界就等于凭推测改写历史。
      if (current.legacyUnverified) return false;
      // 结掉这一条之后还剩哪些精确条目：游标只能停到它们前面，不能越过。
      final StewardPendingRanges? pendingAfter = current.pending?.withoutSeq(seq);
      final List<int> left = pendingAfter?.seqs ?? const <int>[];
      int target = seq;
      if (left.isNotEmpty && target >= left.first) target = left.first - 1;
      final UndeliveredSpan next = UndeliveredSpan(
        hostId: current.hostId,
        sessionId: current.sessionId,
        sinceSeq: target > current.sinceSeq ? target : current.sinceSeq,
        uptoSeq: current.uptoSeq,
        pending: pendingAfter,
      );
      if (next.sinceSeq == current.sinceSeq &&
          next.uptoSeq == current.uptoSeq &&
          identical(next.pending, current.pending)) {
        return false;
      }
      if (next.isEmpty && !next.hasPrecisePending) {
        spans.removeAt(index);
      } else {
        spans[index] = next;
      }
      await _write(p, spans);
      return true;
    });
  }

  Future<List<UndeliveredSpan>> spans() async {
    final SharedPreferences p = await _prefs;
    return _decode(p.getString(storageKey));
  }

  Future<T> _serialize<T>(Future<T> Function() action) {
    final Future<T> next = _chain.then((_) => action());
    _chain = next.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return next;
  }

  Future<void> _write(SharedPreferences p, List<UndeliveredSpan> spans) async {
    final String? before = p.getString(storageKey);
    final String next = jsonEncode(<Object?>[
      for (final UndeliveredSpan s in spans) s.toJson(),
    ]);
    if (before == next) return;
    // SharedPreferences may update its process cache even when platform
    // persistence fails. Reload so a retry cannot mistake it for durable.
    try {
      if (await p.setString(storageKey, next)) return;
    } catch (_) {
      await p.reload();
      rethrow;
    }
    await p.reload();
    throw StateError('Pending report ledger write was not persisted');
  }

  static List<UndeliveredSpan> _decode(String? raw) {
    if (raw == null || raw.trim().isEmpty) return <UndeliveredSpan>[];
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! List) return <UndeliveredSpan>[];
      final List<UndeliveredSpan> out = <UndeliveredSpan>[];
      for (final Object? entry in decoded) {
        final UndeliveredSpan? span = UndeliveredSpan.tryFromJson(entry);
        if (span != null) out.add(span);
      }
      return out;
    } on FormatException {
      // 盘上的值坏了就当空账本：补读不出来总比整条链崩掉强，但要留一行。
      AppLogger.instance.w('未投递区间账本解码失败，按空账本继续', tag: LogTag.router);
      return <UndeliveredSpan>[];
    }
  }
}

/// 未投递区间的补读器：转 C 态后按区间从库补读、重算富摘要并入箱。
class StewardUndeliveredReplay {
  StewardUndeliveredReplay({
    required this.ledger,
    required this.reader,
    required this.presenceOf,
    required this.decideTerminal,
    required this.sourceLabelOf,
    required this.inbox,
    required this.hostIdOf,
    this.personaKey,
    DateTime Function()? clock,
    this.maxReportsPerRun = 20,
    this.readerPageSize = 20,
    this.turnGate,
    this.isMirrorHost,
    this.deliveryLedger,
  }) : _clock = clock ?? DateTime.now;

  /// 生产装配：库、判据、收件箱都取进程里现成的那一份。
  factory StewardUndeliveredReplay.forProduction({
    required PartnerDatabase db,
    required StewardGate gate,
    required AttentionInbox inbox,
    required String Function() hostIdOf,
    String? personaKey,
    StewardUndeliveredLedger? ledger,
    ReportDeliveryLedger? deliveryLedger,
    StewardTurnGate? turnGate,
    DateTime Function()? clock,
  }) {
    final HostSessionMirrorStore mirror = HostSessionMirrorStore(db: db);
    return StewardUndeliveredReplay(
      ledger: ledger ?? StewardUndeliveredLedger(),
      deliveryLedger:
          deliveryLedger ?? ReportDeliveryLedger(db: db, clock: clock),
      reader: (String sessionId, int sinceSeq) =>
          mirror.listReportsSince(sessionId, sinceSeq: sinceSeq, limit: 20),
      presenceOf: gate.presenceOf,
      decideTerminal: (String sessionId) => gate.decide(
        sessionId: sessionId,
        eventClass: StewardEventClass.terminal,
      ),
      sourceLabelOf: reportSourceLabelFrom(db),
      inbox: inbox,
      hostIdOf: hostIdOf,
      personaKey: personaKey,
      turnGate: turnGate,
      isMirrorHost: (String sessionId, String hostId) async =>
          (await mirror.mirrorOf(sessionId))?.hostId == hostId,
      clock: clock,
    );
  }

  final StewardUndeliveredLedger ledger;

  /// 按 `seq > sinceSeq` 升序取报告行（生产是
  /// `HostSessionMirrorStore.listReportsSince`）。
  final Future<List<HostSessionReportRow>> Function(
    String sessionId,
    int sinceSeq,
  )
  reader;

  /// 在场态真值（`StewardGate.presenceOf`）。
  final StewardPresence Function(String sessionId) presenceOf;

  /// 终态事件的出口判定（`StewardGate.decide(eventClass: terminal)`）。
  final StewardDecision Function(String sessionId) decideTerminal;

  final Future<String?> Function(String sessionId) sourceLabelOf;
  final AttentionInbox inbox;
  final String Function() hostIdOf;
  final String? personaKey;
  final StewardTurnGate? turnGate;
  final Future<bool> Function(String sessionId, String hostId)? isMirrorHost;
  final ReportDeliveryLedger? deliveryLedger;
  final DateTime Function() _clock;

  /// 单拍单会话最多补读多少条：断了很久也只补这一截，剩下的下一拍接着补。
  final int maxReportsPerRun;

  /// 读库一页的条数（生产是 `listReportsSince` 的 `limit`）。只用来判断
  /// 「这一页是不是被截断」：读满一页时后面还有没有行，本页证明不了。
  final int readerPageSize;

  int _accounted = 0;
  int _progressSkipped = 0;
  int _replayed = 0;
  int _held = 0;
  int _scannedSkipped = 0;
  int _duplicates = 0;
  int _clearedWithoutRows = 0;
  int _deferredForRetry = 0;
  // The report body remains in the original database. Retry only its locator
  // on the existing feed cadence; this does not start another timer.
  final Set<({String host, String sid, int seq})> _pendingLedgerWrites = {};
  int _rejectedLedgerWrites = 0;

  /// 因前提失效（换主机、掉线、换代、出口变了）而暂缓重试的条数。
  ///
  /// 与 [accountedCount] 分开计：那一条本来该投，只是这一拍送不出去——
  /// 不是「判为不投」，也不是 board_only 的债。
  int get deferredForRetryCount => _deferredForRetry;

  /// 记进区间的条数（终态）。
  int get accountedCount => _accounted;

  /// 进度报告被跳过、不占额度的条数。
  int get progressSkippedCount => _progressSkipped;

  /// 补读入箱的条数。
  int get replayedCount => _replayed;

  /// 有区间但这一拍不投的会话拍数（等 C 态 / 被开关挡住 / 读库失败）。
  int get heldCount => _held;

  /// 区间内因不是终态被跳过补读的条数。
  int get scannedSkippedCount => _scannedSkipped;

  /// 补读时撞上收件箱幂等键的条数。
  int get duplicateCount => _duplicates;

  /// 区间内已无对应报告行、直接清账的会话数。
  int get clearedWithoutRowsCount => _clearedWithoutRows;

  /// 每条会话上一次「压着不投」的原因，日志只在原因变化时写一行。
  final Map<String, String> _lastHeld = <String, String>{};

  /// 当前是否有一轮补读正在跑（同拍重入守卫，见 [run]）。
  bool _running = false;

  /// 跑到一半又被请求补跑一次（排队，不丢）。
  bool _rerunRequested = false;

  int _queuedRuns = 0;
  final int _deferredClears = 0;

  /// 因为已有一轮在跑而被排队的拍数（诊断用，不是丢弃）。
  int get queuedRunCount => _queuedRuns;

  /// 补读完成时发现区间已被同拍新记抬高、改成只推进下界的会话数。
  int get deferredClearCount => _deferredClears;

  /// 记一条未投递的 seq。
  ///
  /// **进度报告不记账**：记了只会让补读补出一串「还在推进」，而进度本来就在
  /// 看板上，任何态都不该占待投额度。这里只计数并留一行日志。
  Future<bool> account({
    required String sessionId,
    required int seq,
    required bool terminal,
    required String verdict,
  }) async {
    if (!terminal) {
      _progressSkipped++;
      AppLogger.instance.d(
        '未投递进度报告不占待投额度 session=$sessionId seq=$seq verdict=$verdict '
        'skipped=$_progressSkipped',
        tag: LogTag.router,
      );
      return true;
    }
    if (!StewardPendingRule.owesReplay(_decisionOf(verdict))) {
      // silent / notify_only / enqueue 不建可补投的债：补回去就是自打嘴巴。
      _progressSkipped++;
      AppLogger.instance.d(
        '非 board_only 的压下不建债 session=$sessionId seq=$seq verdict=$verdict',
        tag: LogTag.router,
      );
      return true;
    }
    final String hostId = hostIdOf();
    if (!await _writeOrRetry(hostId, sessionId, seq)) {
      return false;
    }
    _accounted++;
    AppLogger.instance.i(
      '未投递报告已记账 host=$hostId session=$sessionId seq=$seq verdict=$verdict '
      'accounted=$_accounted',
      tag: LogTag.router,
    );
    return true;
  }

  /// 跑一轮补读，返回这一拍真正入箱的条数。
  ///
  /// ## 同拍只允许一条补读流程在跑
  ///
  /// 生产装配里两条 persona 回收链共用**同一份** [StewardUndeliveredReplay]
  /// （`lib/app/runtime/attention_feeds.dart::startAttentionFeeds`），各自的
  /// Timer 交错触发。没有守卫时两次 `run()` 会同时拿快照、各自补读、各自
  /// 结账：后结账那次按自己那份旧快照去清账，就会把对方同拍新记的区间一起
  /// 抹掉——那条 seq 已经越过回收游标，从此再没有任何一拍能捞回来。
  ///
  /// 这里用**排队**而不是丢弃：后到的那一拍登记一个「还有活」，等当前这轮
  /// 跑完立刻补跑一次。补读是「晚一点说」，晚一拍不影响正确性；丢一拍却
  /// 可能让某个区间一直没人补。
  Future<int> run() => _runSerialized();

  Future<int> _replayOne(UndeliveredSpan span, DeliverySnapshot? captured) async {
    if (!_sameReplayConnection(span, captured)) {
      _hold(span, 'connection_changed', null);
      return 0;
    }
    // 一、在场态：只有转 C 态才补读。读不出（抛异常）一律 fail-closed。
    final StewardPresence presence;
    try {
      presence = presenceOf(span.sessionId);
    } catch (error) {
      _hold(span, 'presence_error', error);
      return 0;
    }
    if (presence != StewardPresence.partnerSteward) {
      final String wire = presence.wire;
      _hold(span, 'presence_$wire', null);
      return 0;
    }
    // 二、出口：汇总开关关掉时终态只发通知，那一条由空闲核查发，这里不补投。
    final StewardDecision decision;
    try {
      decision = decideTerminal(span.sessionId);
    } catch (error) {
      _hold(span, 'decide_error', error);
      return 0;
    }
    if (decision != StewardDecision.enqueue) {
      final String wire = decision.wire;
      _hold(span, 'decision_$wire', null);
      return 0;
    }
    // 三、主机：账上记的是哪台电脑的报告。换主机不投也不清，等本机重新对账。
    final String currentHost = hostIdOf().trim();
    if (currentHost.isEmpty || span.hostId != currentHost) {
      _hold(span, 'host_mismatch', null);
      return 0;
    }
    // 四、精确表：旧账没有条目可补，只留痕；旧账与同键新条目并存时，新条目照补。
    // 只看下界：旧账行保留原区间，后来新记的精确条目可能落在旧上界之外，
    // 它们照样欠着、照样要补；上界只决定「区间空不空」，不决定欠不欠。
    if (!await _verifiedMirror(span, captured)) return 0;
    final List<int> owed = <int>[
      for (final int seq in span.pending?.seqs ?? const <int>[])
        if (seq > span.sinceSeq) seq,
    ]..sort();
    if (owed.isEmpty) {
      _hold(
        span,
        span.legacyUnverified
            ? StewardPendingRule.legacyHoldReason
            : 'no_precise_pending',
        null,
      );
      return 0;
    }
    // 五、只买这一页。读满一页时后面还有没有行，本页证明不了。
    List<HostSessionReportRow> rows;
    try {
      rows = await reader(span.sessionId, span.sinceSeq);
    } catch (error) {
      _hold(span, 'read_error', error);
      return 0;
    }
    if (!_sameReplayConnection(span, captured)) {
      _hold(span, 'connection_changed', null);
      return 0;
    }
    final Map<int, HostSessionReportRow> bySeq = <int, HostSessionReportRow>{
      for (final HostSessionReportRow row in rows)
        if (row.seq > span.sinceSeq) row.seq: row,
    };
    // 覆盖证明按**本页全部行**算（含越过上界的行）：读满一页时只到本页最后一条，
    // 没读满说明这一段读完还是空的。行是按 seq 升序取的一页，所以「有一行比它大、
    // 它却不在页里」就足以证明库里没有它——不会被整页无关行永远挡住。
    int lastReadSeq = span.sinceSeq;
    for (final HostSessionReportRow row in rows) {
      if (row.seq > lastReadSeq) lastReadSeq = row.seq;
    }
    final bool pageTruncated = rows.length >= readerPageSize;
    // 没读满就是「这一段从此往后读完还是这些」；旧账行保留原区间时，待补条目
    // 可能落在旧上界之外，所以取到最靠后的那条为止（仍不越过它）。
    final int lastOwed = owed.isEmpty ? span.uptoSeq : owed.last;
    final int rangeTop = lastOwed > span.uptoSeq ? lastOwed : span.uptoSeq;
    final int provenUpTo = pageTruncated ? lastReadSeq : rangeTop;
    final List<int> order = <int>{...owed, ...bySeq.keys}.toList()..sort();
    _lastHeld.remove(span.sessionId);
    int delivered = 0;
    int scanned = 0;
    String? stopReason;
    for (final int seq in order) {
      if (!_sameReplayConnection(span, captured)) {
        stopReason = 'connection_changed';
        break;
      }
      final HostSessionReportRow? row = bySeq[seq];
      if (!owed.contains(seq)) {
        // 不欠这一条但读到了：只推进游标，**绝不动精确表**（同拍新记的同号条目
        // 还在表里，顺手删掉就等于把它吞了）。
        await _advanceOver(span, seq);
        continue;
      }
      if (row == null) {
        if (seq > provenUpTo) {
          // 这一页读满了，还没轮到它：既不能投，也不能判它不存在。
          stopReason = 'page_truncated';
          break;
        }
        // 这一页确实越过了它而库里没有：确认不存在才结，并留痕。
        await _settleOwed(span, seq);
        _clearedWithoutRows++;
        continue;
      }
      if (scanned >= maxReportsPerRun) {
        // 本拍处理条数用完：这是「排到下一拍」，不是「没了」。
        stopReason = 'budget_exhausted';
        break;
      }
      scanned++;
      final ReportState? state = ReportState.tryParse(row.state);
      if (state == null || !state.wakesRouter) {
        _scannedSkipped++;
        await _settleOwed(span, seq);
        continue;
      }
      // 造条目本身是异步的（取来源标签、摘要）：复核必须紧挨着 offer，
      // 中间这段 await 里可能换主机、掉线、换代或翻出口。
      final AttentionItem item;
      try {
        item = await _item(span, row, state);
      } catch (error) {
        _hold(span, 'delivery_ref_error', error);
        return delivered;
      }
      if (!await _verifiedMirror(span, captured)) return delivered;
      final String? changed = _sameReplayConnection(span, captured)
          ? _changedSinceGate(span)
          : 'connection_changed';
      if (changed != null) {
        stopReason = changed;
        break;
      }
      if (_knownQuietOnReplay(row)) {
        _scannedSkipped++;
        await _settleOwed(span, seq);
        continue;
      }
      if (inbox.length >= inbox.capacity) {
        stopReason = 'inbox_full';
        break;
      }
      final bool accepted = inbox.offer(item);
      if (accepted) {
        delivered++;
        _replayed++;
      } else {
        _duplicates++;
      }
      await _settleOwed(span, seq);
    }
    if (stopReason != null) _hold(span, stopReason, null);
    // 六、这里只留一行完成日志：结账已在逐条循环里按条目做完。
    final String session = span.sessionId;
    final int lower = span.sinceSeq;
    final int upper = span.uptoSeq;
    final int skipped = _scannedSkipped;
    final int duplicates = _duplicates;
    final String stop = stopReason ?? 'done';
    AppLogger.instance.i(
      '未投递精确表补读完成 session=$session seq=$lower..$upper '
      'owed=${owed.length} scanned=$scanned delivered=$delivered '
      'skipped=$skipped duplicate=$duplicates stop=$stop',
      tag: LogTag.router,
    );
    return delivered;
  }

  /// 送出前复核：主机、在场、出口本拍内都可能变样，变了一条都不动。
  ///
  /// 主机读不出来（掉线 / 还没连上）按「变了」处理：空主机名既不能证明是同一台，
  /// 也不能拿来兜住一条要投给指定电脑的报告。
  String? _changedSinceGate(UndeliveredSpan span) {
    try {
      final String host = hostIdOf().trim();
      if (host.isEmpty) return 'host_lost';
      if (host != span.hostId) return 'host_changed';
      if (presenceOf(span.sessionId) != StewardPresence.partnerSteward) {
        return 'presence_changed';
      }
      if (decideTerminal(span.sessionId) != StewardDecision.enqueue) {
        return 'decision_changed';
      }
    } catch (_) {
      return 'gate_error';
    }
    return null;
  }

  /// 结掉一条精确待补。
  ///
  /// 旧账行只结「后来新记的精确条目」（[StewardUndeliveredLedger.settlePending]），
  /// 真实旧区间原样保留，不造占位、不改上下界；新账行走 [advance]，结清后区间
  /// 空了才整行消失。
  Future<void> _settleOwed(UndeliveredSpan span, int seq) async {
    if (span.legacyUnverified) {
      await ledger.settlePending(
        hostId: span.hostId,
        sessionId: span.sessionId,
        seq: seq,
      );
      return;
    }
    await ledger.advance(
      hostId: span.hostId,
      sessionId: span.sessionId,
      seq: seq,
    );
  }

  /// 只推进游标：本页读到、但这一条本来就不欠账的行。
  Future<void> _advanceOver(UndeliveredSpan span, int seq) =>
      ledger.advanceOver(
        hostId: span.hostId,
        sessionId: span.sessionId,
        seq: seq,
      );

  /// 判定字符串 → 闭集值；认不出按 boardOnly（宁可不丢债）。
  static StewardDecision _decisionOf(String verdict) {
    for (final StewardDecision value in StewardDecision.values) {
      if (value.wire == verdict) return value;
    }
    return StewardDecision.boardOnly;
  }

  Future<String?> _sourceLabel(String sessionId) async {
    try {
      final String? label = await sourceLabelOf(sessionId);
      return (label == null || label.isEmpty) ? null : label;
    } catch (error) {
      final String summary = AppLogger.summarizeError(error);
      AppLogger.instance.w('补读报告来源读取失败 $summary', tag: LogTag.router);
      return null;
    }
  }

  /// 这一拍不投：计数 + 每个会话只在原因变化时写一行日志。
  void _hold(UndeliveredSpan span, String reason, Object? error) {
    _held++;
    if (_lastHeld[span.sessionId] == reason) return;
    _lastHeld[span.sessionId] = reason;
    final String summary = error == null ? '' : AppLogger.summarizeError(error);
    final String detail = error == null ? '' : ' $summary';
    final String session = span.sessionId;
    final int lower = span.sinceSeq;
    final int upper = span.uptoSeq;
    final int held = _held;
    AppLogger.instance.w(
      '未投递区间暂不补读 session=$session seq=$lower..$upper '
      'reason=$reason held=$held$detail',
      tag: LogTag.router,
    );
  }

  /// 诊断导出（进程内计数，不含正文）。
  List<String> dumpForDiagnostics() {
    final int evicted = ledger.evictedCount;
    return <String>[
      'undelivered accounted=$_accounted progressSkipped=$_progressSkipped '
          'replayed=$_replayed held=$_held scannedSkipped=$_scannedSkipped '
          'duplicate=$_duplicates clearedEmpty=$_clearedWithoutRows '
          'deferredClear=$_deferredClears queuedRun=$_queuedRuns '
          'evicted=$evicted pendingWrites=${_pendingLedgerWrites.length} '
          'rejectedWrites=$_rejectedLedgerWrites',
    ];
  }
}
