/// 同步宿主会话镜像，追踪子会话、轮次终态、空闲核查及交接（契约 02 §2.8.6）。
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:dsh_client/dsh_client.dart'
    show
        AssistantMessageEvent,
        ConnectionStateEvent,
        DshEvent,
        SessionActivityEvent,
        SessionAddedEvent,
        SessionLogEvent,
        SessionRemovedEvent,
        SessionSnapshotEvent,
        SessionStatusEvent,
        SessionSummary,
        ToolCallEvent,
        DshRemoteException,
        TurnEndedEvent,
        TurnStartedEvent;

import '../core/logging/app_logger.dart';
import '../data/db/databases.dart';
import '../data/db/host_session_mirror_store.dart';
import '../data/db/worker_assignment_store.dart';
import '../remote/host_link.dart';
import '../remote/session_tool_port.dart';
import '../remote/stream_lease_ledger.dart';
import '../router/attention_inbox.dart';
import '../router/event_batch.dart';
import '../router/session_registry.dart' show PartnerSessionRegistry;
import '../router/tools/session_tools.dart' show HostSessionViewSource;
import '../present/speak_deadline_watch.dart' show SpeakDeadlineWatch;
import 'host_session_archive_sweep.dart';
import 'host_session_observer_utils.dart';
import 'host_turn_facts.dart';
import 'host_session_view_snapshot.dart';

export 'host_session_view_snapshot.dart' show HostSessionView;
import 'host_session_subagent_helper.dart';
import 'report_ingest.dart' show ReportIngest;
import 'report_tool.dart' show ReportState;
import 'stopped_unreported_tracker.dart';

part 'host_session_work_evidence.dart';

/// 开一条会话日志流（生产由 DshClient.watch 提供；没有 client 时返回 null）。
typedef HostWatchOpener = Stream<DshEvent>? Function(String sessionId);

/// 手开电脑会话的低信息量预过滤（`02` §2.12.1；纯函数、零 IO、不读数据库）。
///
/// 判据：先判问句再判长度；零工具调用且无问号且不超过 120 字或属客套闭集时返回 true。
bool hostSessionIdleCheck({
  required int toolCallCount,
  required String lastReplyText,
}) {
  if (toolCallCount != 0) return false;
  final String reply = lastReplyText.trim();
  if (reply.isEmpty) return true;
  if (reply.contains('?') || reply.contains('？')) return false;
  if (reply.runes.length <= 120) return true;
  const Set<String> kCourtesies = <String>{
    '好的', '收到', '知道了', '明白', '嗯', 'ok', 'okay', 'thanks', 'thank you',
    '好的，收到', '好的，知道了', '没问题', '辛苦了', '多谢', '谢谢',
  };
  return kCourtesies.contains(reply);
}

// 空闲核查项的投递 `hostSessionIdleCheckOffer` 已随同轮事实移入
// `host_turn_facts.dart`：本文件贴着单文件上限，只保留有生产调用者的东西。

/// 定时器工厂（测试注入手摇定时器）。
typedef ObserverTimerFactory = Timer Function(
  Duration duration,
  void Function() callback,
);

Timer _defaultTimerFactory(Duration duration, void Function() callback) =>
    Timer(duration, callback);

/// 全域会话观察器。
///
/// 生命周期：start() 起周期与订阅，stop() 全部摘掉。端口被换掉时调用方必须
/// 先 stop() 旧实例、再对新端口建新实例（与 HostLinkHealthBridge 同一条纪律）。
class HostSessionObserver {
  HostSessionObserver({
    required SessionHostGateway Function() gateway,
    required HostSessionMirrorStore mirrorStore,
    required Future<Set<String>> Function() trackedSessionIds,
    Stream<DshEvent>? Function()? hostEventStream,
    HostWatchOpener? openWatch,
    String Function()? hostId,
    AttentionInbox? inbox,
    DateTime Function()? clock,
    Duration period = const Duration(seconds: 30),
    Duration edgeDelay = const Duration(seconds: 2),
    ObserverTimerFactory? timerFactory,
    String Function()? reportToolName,
    StreamLeaseLedger? leaseLedger,
    int Function()? generationOf,

    /// 无报告收工收敛的两个注入点（由装配层按 sessionId 查在途工作线、并转调
    /// store 的收敛方法）。为空时本机制整体停用，不影响既有观察行为。
    Future<WorkerAssignmentRow?> Function(String sessionId)? liveWorklineOf,
    Future<bool> Function(String assignmentId)? onConvergeWithoutReport,
    HostSessionViewSource? sessionView,
    Future<HostSessionDeltaBatch?> Function(String? sinceCursor)?
        fetchSessionDelta,

    /// 宿主已归档会话集合的查询口。返回 null 表示这一轮没拿到，按「未知」处理、
    /// 一律不做收敛——宁可留着旧判定，也不把还在跑的活标成结束。
    Future<Set<String>?> Function()? archivedSessionIds,
    Future<bool> Function({
      required String oldSessionId,
      required String newSessionId,
    })? onHandoffMigrate,
    void Function()? onLineageUpdated,
    int Function()? tenacityAutoContinueGraceMs,
    this.historyPageSize = 1,
  })  :
        // ignore: prefer_initializing_formals
        _gateway = gateway,
        // ignore: prefer_initializing_formals
        _mirrorStore = mirrorStore,
        // ignore: prefer_initializing_formals
        _trackedSessionIds = trackedSessionIds,
        // ignore: prefer_initializing_formals
        _hostEventStream = hostEventStream,
        // ignore: prefer_initializing_formals
        _openWatch = openWatch,
        _hostId = hostId ?? (() => ''),
        _inbox = inbox ?? AttentionInbox.instance,
        _clock = clock ?? DateTime.now,
        // ignore: prefer_initializing_formals
        _period = period,
        // ignore: prefer_initializing_formals
        _edgeDelay = edgeDelay,
        _timerFactory = timerFactory ?? _defaultTimerFactory,
        _reportToolName = reportToolName ?? (() => ReportIngest.reportToolName),
        _ledger = leaseLedger ?? StreamLeaseLedger.shared,
        _generationOf = generationOf ?? (() => 0),
        // ignore: prefer_initializing_formals
        _liveWorklineOf = liveWorklineOf,
        // ignore: prefer_initializing_formals
        _onConvergeWithoutReport = onConvergeWithoutReport,
        // ignore: prefer_initializing_formals
        _sessionView = sessionView,
        // ignore: prefer_initializing_formals
        _fetchSessionDelta = fetchSessionDelta,
        // ignore: prefer_initializing_formals
        _archivedSessionIds = archivedSessionIds,
        // ignore: prefer_initializing_formals
        _onHandoffMigrate = onHandoffMigrate,
        // ignore: prefer_initializing_formals
        _onLineageUpdated = onLineageUpdated,
        _tenacityGraceConfigured = tenacityAutoContinueGraceMs != null,
        _stoppedTracker = StoppedUnreportedTracker(
          clock: clock,
          graceMsProvider: tenacityAutoContinueGraceMs,
        );

  final SessionHostGateway Function() _gateway;
  final HostSessionMirrorStore _mirrorStore;
  final Future<Set<String>> Function() _trackedSessionIds;
  final Stream<DshEvent>? Function()? _hostEventStream;
  final HostWatchOpener? _openWatch;
  final String Function() _hostId;
  final AttentionInbox _inbox;
  final DateTime Function() _clock;
  final Duration _period;
  final Duration _edgeDelay;
  final ObserverTimerFactory _timerFactory;

  /// 进程级流租约账本：观察额度只从这里取，不另设并发上限。
  final StreamLeaseLedger _ledger;
  final int Function() _generationOf;
  int get _generation => _generationOf.call();

  /// 限流退避：键为 `purpose:sessionId:endpoint`，未到期的会话本轮跳过。
  final Map<String, DateTime> _rateLimitedUntil = <String, DateTime>{};
  final Map<String, int> _rateLimitedStreak = <String, int>{};
  static const Duration _rateLimitFloor = Duration(seconds: 1);
  static const Duration _rateLimitCeiling = Duration(seconds: 8);

  /// 报告工具名（默认跟着 ReportIngest 走，不在这里写死字符串）。
  final String Function() _reportToolName;

  /// 会话 id → 本轮的观察素材（完成事实补齐用，进程内内存，不落盘）。
  final Map<String, ObserverTurnTrace> _traces = <String, ObserverTurnTrace>{};

  /// 收口后留存的同轮事实（有界 FIFO）。
  final Map<String, HostTurnFacts> _facts = <String, HostTurnFacts>{};
  final bool _tenacityGraceConfigured;
  final StoppedUnreportedTracker _stoppedTracker;

  /// 查询某根会话是否已收敛为「已停下，未汇报」终态及其最后回复摘录。
  StoppedUnreportedRecord? stoppedUnreportedOf(String sessionId) =>
      _stoppedTracker.recordOf(sessionId);

  /// 事实表上限（条）。
  static const int retainedFacts = 256;

  /// 契约要求「最近 1 页轻量尾部读取」；watch 已给出增量，这里只在必要时补一页。
  final int historyPageSize;

  /// 连续失败退避的起点（契约：1 秒起、翻倍、封顶 60 秒）。
  static const Duration backoffFloor = Duration(seconds: 1);
  static const Duration backoffCeiling = Duration(seconds: 60);

  /// continuity 宽限窗（契约 02 §2.8.6 ③）。
  static const Duration retryGrace = Duration(seconds: 10);
  static const Duration tokensGrace = Duration(seconds: 20);

  /// 确定性硬错误：零等待上报，不给宽限窗。
  static const List<String> hardErrorCodes = <String>[
    'AUTH',
    'AUTH_FAILED',
    'UNAUTHORIZED',
    'QUOTA',
    'QUOTA_EXCEEDED',
    'INVALID_REQUEST',
    'CONTEXT_WINDOW_EXCEEDED',
  ];

  /// 判「子会话已闭合」的终态 turn/end。
  static const List<String> terminalTurnEndKinds = <String>[
    'completed',
    'aborted',
    'error',
    'blocked',
    'forked',
    'max-tokens',
    'interrupted',
  ];

  /// 宿主侧 continuation_handoff 事件按子串匹配
  /// （assets/host_kit/lib/synergy_bridge.mjs::isHandoff）。
  static const String handoffTypeMarker = 'continuation_handoff';

  bool _running = false;
  bool _refreshInFlight = false;
  Timer? _tick;
  Timer? _edge;
  Timer? _graceTimer;
  StreamSubscription<DshEvent>? _hostSub;
  Stream<DshEvent>? _boundHostEventStream;

  final Map<String, StreamSubscription<DshEvent>> _watches =
      <String, StreamSubscription<DshEvent>>{};
  final Map<String, StreamLease> _watchLeases = <String, StreamLease>{};
  final Map<String, void Function(StreamLease)> _watchGoneListeners =
      <String, void Function(StreamLease)>{};

  /// 每个会话已消费到的宿主序号（真序号，不是退化计数器）。
  final Map<String, int> _lastSeq = <String, int>{};

  /// 曾经观测到 running==true 的子会话（判「未闭合」用）。
  final Set<String> _everRan = <String>{};

  /// 从宿主列表里消失、还在宽限窗里等复查的会话（见 `_applySessions`）。
  final Set<String> _vanishedPending = <String>{};

  /// 已见到终态 turn/end 的子会话。
  final Set<String> _closed = <String>{};

  /// 已 handoff 走的旧会话（此后不判「静默停止」）。
  final Set<String> _handedOff = <String>{};

  /// 最近一次观测到活动/事件的时刻（进程内内存，活跃池排序用）。
  final Map<String, DateTime> _lastActiveAt = <String, DateTime>{};

  final Map<String, PendingStop> _pendingStops = <String, PendingStop>{};

  /// 空闲会话首次记下的 idle 时间戳，避免 30s 刷新不断重刷 lastIdleAt。
  final Map<String, String> _idleAtBySession = <String, String>{};

  /// 增量会话同步水位与本地会话缓存（避免每拍全量扫描/重灌 1,900+ 镜像行）。
  String? _lastSyncCursor;
  DateTime? _lastSyncedAt;
  ({int generation, DateTime at})? _lastCatalogSync;
  int? _lastSyncedGeneration;
  int _incrementalSyncCount = 0;
  int _fullSyncCount = 0;
  int _skippedUnchangedCount = 0;
  final Map<String, SessionSummary> _cachedSessionsById =
      <String, SessionSummary>{};

  /// 来自 HostKit 2.4.0 常驻字典的派发血缘、派发态与换壳交接映射（防全量回退倒灌）。
  final Map<String, String> _knownDispatchParents = <String, String>{};
  final Map<String, String> _knownDispatchStatus = <String, String>{};
  final Map<String, String> _knownHandoffs = <String, String>{};

  int _failureStreak = 0;
  int _windowSeq = 0;
  HostSessionView _view = HostSessionView.empty;

  /// 只读快照（list_all_sessions 同步取值口）。
  HostSessionView get view => _view;

  /// 最近一次增量同步水位游标（不支持增量的旧宿主为 null）。
  String? get lastSyncCursor => _lastSyncCursor;

  /// 最近一次成功同步时刻。
  DateTime? get lastSyncedAt => _lastSyncedAt;

  /// 最近同步的在跑证据；未知只暂停提醒。
  ({int runningSubagents, bool waitingChildren})? activeWorkOf(String id) =>
      _activeWorkOf(id);

  /// 当前会话是否需要定点核对子任务状态。
  bool needsChildCheck(String id) => _needsChildCheck(id);

  /// 诊断指标：增量同步命中次数、全量回退次数、因指纹未变跳过的会话数。
  int get incrementalSyncCount => _incrementalSyncCount;
  int get fullSyncCount => _fullSyncCount;
  int get skippedUnchangedCount => _skippedUnchangedCount;

  /// 无报告收工收敛的注入点，语义见构造函数注释。
  final Future<WorkerAssignmentRow?> Function(String sessionId)? _liveWorklineOf;
  final Future<bool> Function(String assignmentId)? _onConvergeWithoutReport;

  /// 宿主会话视图：优先用装配层注入的源；没有就退回本观察器自己的快照。
  ///
  /// 不在这里新造 mux 闭包：视图来源是装配层的决定，观察器只消费。
  final HostSessionViewSource? _sessionView;
  final Future<HostSessionDeltaBatch?> Function(String? sinceCursor)?
      _fetchSessionDelta;

  /// 宿主已归档会话集合的查询口；为空表示这套收敛机制未装配。
  final Future<Set<String>?> Function()? _archivedSessionIds;
  final Future<bool> Function({
    required String oldSessionId,
    required String newSessionId,
  })? _onHandoffMigrate;
  final void Function()? _onLineageUpdated;

  bool get isRunning => _running;

  /// 某个会话最后一次收口时留下的工具调用数；没有留存按 0 算。
  ///
  /// 三个出口只服务空闲核查（`_IdleCheckWatch`）：它每拍要判断「这条会话是不是
  /// 干完活就静静停了」，而判断所需的素材在 turn/end 那一刻就被 `_traces` 摘走了。
  /// 这里返回的是**收口时留存的事实**，不是现读宿主——现读就是 W4-4 下线的那个轮询。
  int toolCallsOf(String sessionId) => _facts[sessionId]?.businessToolCalls ?? 0;

  /// 某个会话最后一轮的末条助手文字；没有留存返回 null。
  String? lastReplyOf(String sessionId) => _facts[sessionId]?.lastReplyText;

  /// 某个会话最后一次收口的时刻；没有留存返回 null。
  DateTime? lastActivityOf(String sessionId) => _facts[sessionId]?.endedAt;

  /// 某个会话最后一轮的同轮事实；没有留存返回 null（未知，不是零）。
  HostTurnFacts? turnFactsOf(String sessionId) => _facts[sessionId];

  /// 取「序号落在这一轮里」的同轮事实；主机不同或序号不在本轮一律 null。
  HostTurnFacts? turnFactsFor({
    required String sessionId,
    required int seq,
    required String hostId,
  }) {
    final HostTurnFacts? facts = _facts[sessionId];
    if (facts == null || hostId.isEmpty || facts.hostId != hostId) return null;
    return facts.containsSeq(seq) ? facts : null;
  }

  /// 会话最近一次实测活动的时刻（进行中的活跃旁证，不是 turn/end 收口事实）。
  DateTime? lastActiveAtOf(String sessionId) => _lastActiveAt[sessionId];

  /// 当前失败退避（测试断言用）。
  Duration get currentBackoff {
    if (_failureStreak <= 0) return Duration.zero;
    int ms = backoffFloor.inMilliseconds;
    for (int i = 1; i < _failureStreak; i++) {
      ms *= 2;
      if (ms >= backoffCeiling.inMilliseconds) {
        return backoffCeiling;
      }
    }
    return Duration(milliseconds: ms);
  }

  /// 起周期与订阅。重复调用无副作用。
  void start() {
    if (_running) return;
    _running = true;
    _ensureHostSubscription();
    unawaited(refreshNow());
  }

  /// 补订阅宿主事件流：感知流实例变更重订，并在 onDone 清空 _hostSub。
  void _ensureHostSubscription() {
    if (!_running) return;
    final Stream<DshEvent>? events = _hostEventStream?.call();
    if (events == null) {
      if (_hostSub != null) unawaited(_hostSub!.cancel());
      _hostSub = null;
      _boundHostEventStream = null;
      return;
    }
    if (_hostSub != null && identical(_boundHostEventStream, events)) return;
    if (_hostSub != null) unawaited(_hostSub!.cancel());
    _boundHostEventStream = events;
    late final StreamSubscription<DshEvent> sub;
    sub = events.listen(
      _onHostEvent,
      onError: (Object error, StackTrace _) => AppLogger.instance.w(
        '会话观察器: 宿主事件流错误 ${AppLogger.summarizeError(error)}',
        tag: LogTag.worker,
      ),
      onDone: () { if (identical(_hostSub, sub)) { _hostSub = null; _boundHostEventStream = null; } },
    );
    _hostSub = sub;
  }

  /// 停掉一切（定时器、订阅、watch）。
  Future<void> stop() async {
    _running = false;
    _refreshInFlight = false;
    _tick?.cancel(); _tick = null;
    _edge?.cancel(); _edge = null;
    _graceTimer?.cancel(); _graceTimer = null;
    await _hostSub?.cancel();
    _hostSub = null;
    _boundHostEventStream = null;
    for (final MapEntry<String, StreamSubscription<DshEvent>> e
        in _watches.entries) {
      _watchLeases[e.key]?.detachSubscription(e.value);
      await e.value.cancel();
    }
    _watches.clear();
    for (final MapEntry<String, StreamLease> e in _watchLeases.entries) {
      final void Function(StreamLease)? gone = _watchGoneListeners.remove(e.key);
      if (gone != null) e.value.removeGoneListener(gone);
      e.value.release();
    }
    _watchLeases.clear();
    _watchGoneListeners.clear();
    _lastSeq.clear();
    _pendingStops.clear();
    _idleAtBySession.clear();
    _vanishedPending.clear();
    _traces.clear();
    _facts.clear();
    _stoppedTracker.clearAll();
    _lastSyncCursor = null;
    _lastSyncedAt = null;
    _lastCatalogSync = null;
    _lastSyncedGeneration = null;
    _cachedSessionsById.clear();
    _knownDispatchParents.clear();
    _knownDispatchStatus.clear();
    _knownHandoffs.clear();
  }

  Future<HostSessionDeltaBatch?> _readSessionDelta(
    SessionHostGateway gateway,
  ) async {
    final Future<HostSessionDeltaBatch?> Function(String? sinceCursor)? custom =
        _fetchSessionDelta;
    if (custom != null) {
      return custom(_lastSyncCursor);
    }
    if (gateway is IncrementalSessionHostGateway) {
      return (gateway as IncrementalSessionHostGateway).fetchSessionDelta(
        sinceCursor: _lastSyncCursor,
      );
    }
    return null;
  }

  /// 立刻跑一轮刷新（测试与「边沿」都走这里）。
  ///
  /// 优先消费宿主增量游标快照（`sessionSyncSnapshot`）：
  /// - 游标未变且链路代次未变时零 RPC / 零写库直接跳过；
  /// - 游标连续且存在增量变更时仅合入受影响会话并只对脏行写库；
  /// - 冷启、旧版宿主或游标窗口溢出时无缝回退全量 `listSessions()`。
  Future<void> refreshNow() async {
    if (_refreshInFlight) return;
    _refreshInFlight = true;
    _ensureHostSubscription();
    final SessionHostGateway gateway = _gateway();
    final int currentGen = _generation;
    final host = _hostId();
    bool current() => host == _hostId() && currentGen == _generation;
    try {
      HostSessionDeltaBatch? delta;
      try {
        delta = await _readSessionDelta(gateway);
      } on Object {
        delta = null;
      }

      if (!current()) return;
      Set<String> lineageChangedIds = const <String>{};
      bool hadLineageUpdate = false;
      if (delta != null) {
        final ({Set<String> changedIds, bool hadUpdate}) ingested =
            await _ingestDeltaLineage(delta, current);
        if (!current()) return;
        lineageChangedIds = ingested.changedIds;
        hadLineageUpdate = ingested.hadUpdate;
      }

      final bool sameGeneration = _lastSyncedGeneration == currentGen;
      final bool canApplyIncremental =
          delta != null &&
          !delta.fullSyncRequired &&
          _lastSyncCursor != null &&
          _cachedSessionsById.isNotEmpty;

      if (canApplyIncremental) {
        final bool noChanges =
            delta.cursor == _lastSyncCursor &&
            delta.items.isEmpty &&
            delta.removedIds.isEmpty &&
            lineageChangedIds.isEmpty;
        if (noChanges && sameGeneration) {
          _incrementalSyncCount++;
          _skippedUnchangedCount += _cachedSessionsById.length;
          _lastSyncedAt = _clock();
          if (_failureStreak != 0) {
            AppLogger.instance.i('会话观察器: 宿主增量同步恢复', tag: LogTag.worker);
          }
          _failureStreak = 0;
          return;
        }
        if (!noChanges) {
          final Set<String> affectedIds = <String>{...lineageChangedIds};
          for (final String removedId in delta.removedIds) {
            final SessionSummary? old = _cachedSessionsById.remove(removedId);
            final String? oldParent =
                _nonEmpty(old?.parentSessionId) ??
                _nonEmpty(_knownDispatchParents[removedId]);
            if (oldParent != null) {
              affectedIds.add(oldParent);
            }
            if (old?.running == true && await _mirrorStore.ownsSession(removedId, host)) {
              if (!current()) return;
              await _mirrorStore.upsertMirror(
                sessionId: removedId, hostId: host,
                activity: 'idle',
                lastStopReason: 'idle',
                touchObservedIfUnchanged: false,
              );
            }
          }
          for (final HostSessionDeltaItem item in delta.items) {
            final SessionSummary? prev = _cachedSessionsById[item.sessionId];
            final String? prevParent =
                _nonEmpty(prev?.parentSessionId) ??
                _nonEmpty(_knownDispatchParents[item.sessionId]);
            if (prevParent != null) {
              affectedIds.add(prevParent);
            }
            final SessionSummary merged = item.mergeInto(prev);
            _cachedSessionsById[item.sessionId] = merged;
            affectedIds.add(item.sessionId);
            final String? nextParent =
                _nonEmpty(merged.parentSessionId) ??
                _nonEmpty(_knownDispatchParents[item.sessionId]);
            if (nextParent != null) {
              affectedIds.add(nextParent);
            }
          }
          if (!current()) return;
          final bool mirrorLineageChanged = await _applySessions(
            _cachedSessionsById.values.toList(growable: false),
            changedSessionIds: affectedIds,
          );
          if (hadLineageUpdate || mirrorLineageChanged) {
            _onLineageUpdated?.call();
          }
        } else {
          await _reconcileWatches();
        }
        _lastSyncCursor = delta.cursor;
        _lastSyncedAt = _clock();
        _lastSyncedGeneration = currentGen;
        _incrementalSyncCount++;
        if (_failureStreak != 0) {
          AppLogger.instance.i('会话观察器: 宿主增量同步恢复', tag: LogTag.worker);
        }
        _failureStreak = 0;
        return;
      }

      final Map<String, String> previousParents = <String, String>{
        for (final MapEntry<String, SessionSummary> e
            in _cachedSessionsById.entries)
          if (_nonEmpty(e.value.parentSessionId) case final String p) e.key: p,
      };
      final List<SessionSummary> sessions = await gateway.listSessions();
      if (!current()) return;
      _cachedSessionsById
        ..clear()
        ..addEntries(
          sessions
              .where((SessionSummary s) => s.sessionId.isNotEmpty)
              .map((SessionSummary s) => MapEntry<String, SessionSummary>(
                    s.sessionId,
                    s,
                  )),
        );
      final bool mirrorLineageChanged = await _applySessions(
        sessions,
        previousParents: previousParents,
      );
      if (hadLineageUpdate || mirrorLineageChanged) {
        _onLineageUpdated?.call();
      }
      if (delta != null && delta.cursor.isNotEmpty) {
        _lastSyncCursor = delta.cursor;
      }
      _lastSyncedAt = _clock();
      _lastSyncedGeneration = currentGen;
      _lastCatalogSync = (generation: currentGen, at: _lastSyncedAt!);
      _fullSyncCount++;
      if (_failureStreak != 0) {
        AppLogger.instance.i('会话观察器: 宿主列表恢复', tag: LogTag.worker);
      }
      _failureStreak = 0;
    } catch (error) {
      // 含 kSessionNoPortCode：宿主没连上不算异常，只退避重试。
      _failureStreak++;
      AppLogger.instance.w(
        '会话观察器: listSessions 失败（第 $_failureStreak 次）'
        ' ${AppLogger.summarizeError(error)}',
        tag: LogTag.worker,
      );
    } finally {
      _refreshInFlight = false;
      _scheduleTick();
    }
  }

  void _scheduleTick() {
    if (!_running) return;
    _tick?.cancel();
    final Duration wait = _failureStreak > 0 ? currentBackoff : _period;
    _tick = _timerFactory(wait, () {
      if (!_running) return;
      unawaited(refreshNow());
    });
  }

  /// 远程会话已停且无终态报告时收敛为 `stopped_unreported`（涵盖派活行与桌面自开根会话）。
  Future<void> _maybeConvergeWithoutReport(
    String sessionId, {
    required String reason,
  }) async {
    final WorkerAssignmentRow? row =
        _liveWorklineOf != null ? await _liveWorklineOf(sessionId) : null;
    final HostSessionMirrorRow? mirror = await _mirrorStore.mirrorOf(sessionId);
    if ((mirror != null && mirror.hostId != _hostId()) || (row?.hostId != null && row!.hostId != _hostId())) return;
    final bool hasTerminalReport;
    if (row != null) {
      if (_onConvergeWithoutReport == null) return;
      hasTerminalReport =
          ReportState.tryParse(row.latestReportState)?.isTerminal == true;
    } else {
      if (!_tenacityGraceConfigured ||
          _handedOff.contains(sessionId) ||
          mirror == null ||
          mirror.hierarchyDepth > 0 ||
          _nonEmpty(mirror.dispatchedParentId) != null ||
          mirror.lastStopReason == 'human_completed' ||
          mirror.lastStopReason == 'human_abort') {
        return;
      }
      final bool active = _everRan.contains(sessionId) ||
          reason == 'running-true-to-false' ||
          reason == 'turn-end' ||
          _facts.containsKey(sessionId) ||
          _traces.containsKey(sessionId) ||
          _stoppedTracker.recordOf(sessionId) != null;
      if (!active) return;
      final HostSessionReportRow? rep =
          await _mirrorStore.latestReportForSession(sessionId);
      hasTerminalReport = ReportState.tryParse(rep?.state)?.isTerminal == true;
    }
    if (hasTerminalReport) return;
    final HostSessionViewSource? source = _sessionView;
    final bool? observedRunning = source != null
        ? source.runningOf(sessionId)
        : _view.runningOf(sessionId);
    // 有工作线行、报告没定稿、宿主又观测不到它 → 同样算「跑完没报告」（会话被
    // 删/换壳后 `runningOf` 只给 null）。已定稿的被上面挡掉，已收尾的被 CAS 挡掉。
    final bool relaxMissingSession =
        observedRunning == null && row != null && _tenacityGraceConfigured;
    if (observedRunning == null && !relaxMissingSession) return;
    final bool running = observedRunning ?? false;
    final bool waitingChildren = (source != null
            ? source.waitingChildrenOf(sessionId)
            : _view.waitingChildrenOf(sessionId)) ||
        mirror?.lastStopReason == 'waiting_children';
    final bool waitingSubagents = mirror?.lastStopReason == 'waiting_subagents';
    final int pending = source?.pendingAsksCountOf(sessionId) ?? 0;
    final String? replyText =
        _facts[sessionId]?.lastReplyText ?? _traces[sessionId]?.lastAssistantText;
    StoppedUnreportedRecord? newlyStopped;
    if (_tenacityGraceConfigured) {
      newlyStopped = _stoppedTracker.evaluate(
        sessionId: sessionId,
        running: running,
        waitingChildren: waitingChildren,
        waitingSubagents: waitingSubagents,
        pendingAsks: pending,
        hasTerminalReport: hasTerminalReport,
        lastReplyText: replyText,
        now: _clock(),
      );
      if (newlyStopped == null) {
        final StoppedUnreportedRecord? up = _stoppedTracker.recordOf(sessionId);
        if (up?.lastReplyExcerpt?.isNotEmpty == true) {
          StoppedUnreportedRegistry.shared.record(up!);
        }
        return;
      }
    } else if (running || waitingChildren || waitingSubagents || pending > 0) {
      return;
    }
    if (row != null && !await _onConvergeWithoutReport!(row.id)) return;
    await _mirrorStore.upsertMirror(
      sessionId: sessionId,
      activity: 'idle',
      lastStopReason: StoppedUnreportedTracker.kStopReasonStoppedUnreported,
      touchObservedIfUnchanged: false,
    );
    final StoppedUnreportedRecord stoppedRec =
        newlyStopped ??
        StoppedUnreportedRecord(
          sessionId: sessionId,
          convergedAt: _clock(),
          idleSince: _clock(),
          lastReplyExcerpt: StoppedUnreportedTracker.clipReplyExcerpt(replyText),
        );
    StoppedUnreportedRegistry.shared.record(stoppedRec);
    if (row != null) {
      SpeakDeadlineWatch.shared?.cancelOverdueForTarget(row.id);
      final String title = row.title.trim().isEmpty ? row.id : row.title.trim();
      final String excerpt = (stoppedRec.lastReplyExcerpt ?? '').trim();
      final String body = excerpt.isNotEmpty
          ? '「$title」已停下（未调用进度上报），最后回复：$excerpt'
          : '「$title」已停下（未调用进度上报），可查看会话原文确认结果或继续推进。';
      _inbox.offerText(
        id: 'stopped-unreported:$sessionId:${stoppedRec.convergedAt.millisecondsSinceEpoch}',
        kind: AttentionKind.workerReportTerminal,
        urgent: true,
        text: body,
        reportState: StoppedUnreportedTracker.kStopReasonStoppedUnreported,
        arrivedAt: _clock(),
      );
    }
    SpeakDeadlineWatch.shared?.cancelOverdueForTarget(sessionId);
    AppLogger.instance.i(
      '已停下未汇报收敛: ${row != null ? 'assignmentId=${row.id}' : 'sessionId=$sessionId'} reason=$reason',
      tag: LogTag.worker,
    );
  }

  static String? _nonEmpty(String? raw) {
    if (raw == null) return null;
    final String trimmed = raw.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  /// 合入 HostKit 常驻血缘、派发态与换壳交接映射；新发现的换壳边立即执行原子过户。
  Future<({Set<String> changedIds, bool hadUpdate})> _ingestDeltaLineage(
    HostSessionDeltaBatch delta, bool Function() current,
  ) async {
    final Set<String> changedIds = <String>{};
    bool hadUpdate = false;

    for (final MapEntry<String, String> entry in delta.dispatchParents.entries) {
      final String childId = entry.key;
      final String parentId = entry.value;
      if (childId == parentId) continue;
      final String? prev = _knownDispatchParents[childId];
      if (prev != parentId) {
        _knownDispatchParents[childId] = parentId;
        changedIds.add(childId);
        changedIds.add(parentId);
        if (prev != null && prev.isNotEmpty) changedIds.add(prev);
        hadUpdate = true;
      }
    }

    for (final MapEntry<String, String> entry in delta.dispatchStatus.entries) {
      final String childId = entry.key;
      final String status = entry.value;
      if (_knownDispatchStatus[childId] != status) {
        _knownDispatchStatus[childId] = status;
        changedIds.add(childId);
        final String? parent = _knownDispatchParents[childId];
        if (parent != null && parent.isNotEmpty) changedIds.add(parent);
      }
    }

    for (final MapEntry<String, String> entry in delta.handoffs.entries) {
      if (!current()) break;
      final String oldId = entry.key;
      final String newId = entry.value;
      if (oldId == newId) continue;
      final bool isNew = _knownHandoffs[oldId] != newId || !_handedOff.contains(oldId);
      if (isNew) {
        await _applyHandoffTransition(oldId, newId, notifyLineage: false);
        changedIds.add(oldId);
        changedIds.add(newId);
        hadUpdate = true;
      }
    }

    return (changedIds: changedIds, hadUpdate: hadUpdate);
  }

  Future<bool> _applySessions(
    List<SessionSummary> sessions, {
    Set<String>? changedSessionIds,
    Map<String, String> previousParents = const <String, String>{},
  }) async {
    final HostSessionView previousView = _view;
    final Stopwatch sw = Stopwatch()..start();
    final String hostId = _hostId();
    final Map<String, bool> running = <String, bool>{};
    final Map<String, int> openChildren = <String, int>{};
    final Set<String> present = <String>{};
    final Map<String, SessionSummary> byId = <String, SessionSummary>{
      for (final SessionSummary s in sessions) if (s.sessionId.isNotEmpty) s.sessionId: s,
    };

    // 先加载已有镜像行，确保全量回退合并血缘前拿到 SQLite 已落库的父指针，杜绝反向覆写。
    final Map<String, HostSessionMirrorRow> existingById =
        <String, HostSessionMirrorRow>{};
    if (changedSessionIds != null) {
      final Set<String> needLookup = <String>{
        ...changedSessionIds,
        for (final SessionSummary s in sessions)
          if (s.sessionId.isNotEmpty &&
              (_knownDispatchParents.containsKey(s.sessionId) ||
                  _nonEmpty(s.parentSessionId) != null))
            s.sessionId,
      };
      existingById.addAll(await _mirrorStore.mirrorsByIds(needLookup));
    } else {
      for (final HostSessionMirrorRow row in await _mirrorStore.listMirrors()) {
        existingById[row.sessionId] = row;
      }
    }

    // 防倒灌父指针合并优先级：原生 summary > HostKit 常驻字典 > 上一轮缓存 > SQLite 既有镜像。
    final Map<String, String> effectiveParentOf = <String, String>{};
    for (final MapEntry<String, HostSessionMirrorRow> e in existingById.entries) {
      final String? p = _nonEmpty(e.value.dispatchedParentId);
      if (p != null && p != e.key) effectiveParentOf[e.key] = p;
    }
    for (final MapEntry<String, String> e in previousParents.entries) {
      final String? p = _nonEmpty(e.value);
      if (p != null && p != e.key) effectiveParentOf[e.key] = p;
    }
    for (final MapEntry<String, String> e in _knownDispatchParents.entries) {
      final String? p = _nonEmpty(e.value);
      if (p != null && p != e.key) effectiveParentOf[e.key] = p;
    }
    bool isNativeSubagentRow(SessionSummary s) =>
        s.isSubagent || s.projections.values['subagentIdentity'] is Map;
    for (final SessionSummary s in sessions) {
      final String? nativeParent = _nonEmpty(s.parentSessionId);
      if (s.sessionId.isNotEmpty && !isNativeSubagentRow(s) && nativeParent != null && nativeParent != s.sessionId) {
        effectiveParentOf[s.sessionId] = nativeParent;
      }
    }

    final Map<String, String> rootOf = <String, String>{};
    final Map<String, int> depthOf = <String, int>{};
    for (final SessionSummary summary in sessions) {
      final String id = summary.sessionId;
      if (id.isEmpty) continue;
      final (String root, int depth) = _lineageOf(id, effectiveParentOf);
      rootOf[id] = root;
      depthOf[id] = depth;
    }
    final Map<String, List<Map<String, Object?>>> subagentsByParent =
        _collectSubagentSummaries(sessions, byId);

    // 先聚合 openChildren，再写镜像行；修前在镜像循环里读它时 Map 还是空的。
    for (final SessionSummary summary in sessions) {
      final String sessionId = summary.sessionId;
      if (sessionId.isEmpty) continue;
      present.add(sessionId);
      running[sessionId] = summary.running;
      if (summary.running) {
        _everRan.add(sessionId);
        _lastActiveAt[sessionId] = _clock();
        _idleAtBySession.remove(sessionId);
        _stoppedTracker.clearSession(sessionId);
        StoppedUnreportedRegistry.shared.clear(sessionId);
      }
      final String? parent = effectiveParentOf[sessionId];
      if (parent != null && parent.isNotEmpty && _isChildOpen(summary)) {
        openChildren[parent] = (openChildren[parent] ?? 0) + 1;
      }
    }

    final List<({
      String sessionId,
      String? title,
      String? parent,
      String activity,
      String? rootSessionId,
      int? hierarchyDepth,
      String? subagentSummaryJson,
      String stopReason,
      String? idleAt,
      String? handedOffTo,
      bool? isSubagent,
    })> dirtyWrites = <({
      String sessionId,
      String? title,
      String? parent,
      String activity,
      String? rootSessionId,
      int? hierarchyDepth,
      String? subagentSummaryJson,
      String stopReason,
      String? idleAt,
      String? handedOffTo,
      bool? isSubagent,
    })>[];

    bool persistedNewParentEdge = false;
    for (final SessionSummary summary in sessions) {
      final String sessionId = summary.sessionId;
      if (sessionId.isEmpty) continue;
      if (changedSessionIds != null && !changedSessionIds.contains(sessionId)) {
        _skippedUnchangedCount++;
        continue;
      }
      final HostSessionMirrorRow? existing = existingById[sessionId];
      final String? parent = effectiveParentOf[sessionId];
      final bool selfStopped = !summary.running;
      final bool waitingChildren = selfStopped &&
          (openChildren[sessionId] ?? 0) > 0;
      final List<Map<String, Object?>> ownSubagents =
          subagentsByParent[sessionId] ?? const <Map<String, Object?>>[];
      final bool waitingSubagents = selfStopped &&
          !waitingChildren &&
          (ownSubagents.any(isSubagentSummaryOpen) ||
              hasCompactWaitingSubagentsFlag(summary));
      final String stopReason = waitingChildren
          ? 'waiting_children'
          : (waitingSubagents
              ? 'waiting_subagents'
              : (selfStopped ? 'idle' : 'completed'));
      final String? subagentSummaryJson = encodeCleanSubagentSummaryJson(
        ownSubagents,
      );
      final String? idleAt = selfStopped
          ? (_idleAtBySession[sessionId] ??=
              (existing?.lastIdleAt != null &&
                      existing!.lastIdleAt!.isNotEmpty
                  ? existing.lastIdleAt!
                  : _clock().toIso8601String()))
          : null;
      final String activity = summary.running ? 'working' : 'idle';
      final String? origin = summary.origin;
      final bool? isSubagent = isNativeSubagentRow(summary)
          ? true
          : (origin == null || origin.isEmpty ? null : false);
      // 严禁拿 null 父指针算出的 (sessionId, 0) 覆写已有血缘行。
      final bool preserveExistingLineage =
          parent == null &&
          existing != null &&
          (_nonEmpty(existing.dispatchedParentId) != null ||
              existing.hierarchyDepth > 0);
      final String? rootSessionId = preserveExistingLineage
          ? existing.rootSessionId
          : rootOf[sessionId];
      final int? hierarchyDepth = preserveExistingLineage
          ? existing.hierarchyDepth
          : depthOf[sessionId];
      final String? handedOffTo = _nonEmpty(_knownHandoffs[sessionId]);
      final bool parentNewlyBound =
          parent != null && parent != existing?.dispatchedParentId;
      final bool dirty = existing == null ||
          hostId != existing.hostId ||
          (summary.title != null && summary.title != existing.title) ||
          parentNewlyBound ||
          activity != existing.activity ||
          (rootSessionId != null && rootSessionId != existing.rootSessionId) ||
          (hierarchyDepth != null &&
              hierarchyDepth != existing.hierarchyDepth) ||
          (subagentSummaryJson != null &&
              subagentSummaryJson != existing.subagentSummaryJson) ||
          stopReason != existing.lastStopReason ||
          (idleAt != null && idleAt != existing.lastIdleAt) ||
          (handedOffTo != null && handedOffTo != existing.handedOffToSessionId) ||
          (isSubagent != null && isSubagent != (existing.isSubagent == 1));
      if (dirty) {
        if (parentNewlyBound) persistedNewParentEdge = true;
        dirtyWrites.add((
          sessionId: sessionId,
          title: summary.title,
          parent: parent,
          activity: activity,
          rootSessionId: rootSessionId,
          hierarchyDepth: hierarchyDepth,
          subagentSummaryJson: subagentSummaryJson,
          stopReason: stopReason,
          idleAt: idleAt,
          handedOffTo: handedOffTo,
          isSubagent: isSubagent,
        ));
      } else {
        _skippedUnchangedCount++;
      }
    }

    // 全量刷新时，清退已从宿主消失（已归档/删除/子代理过滤）但本地镜像仍残留 working 的僵尸行。
    //
    // 第二类僵尸行：父会话早已停下、只把 `last_stop_reason` 留在 `waiting_subagents`。
    // 这类行 `activity` 是 idle，上面那条 `activity == 'working'` 的前置条件把它整个
    // 漏掉，于是宿主归档之后它永远停在「等待子代理」，被看板一路当成在跑。
    //
    // **收敛依据只认宿主归档集合**，不认「本轮列表里没出现」：列表会分页（最多 5 页
    // ×500 行）、host_kit 还有 2048 行预算的静默截断，「没出现」不等于「已消失」，
    // 按它清退会把还在跑的长任务误判结束。归档是宿主的明确动作，才够格当判据；
    // 这一轮没拿到归档集合（null）就整段跳过。
    final Set<String>? archivedIds = changedSessionIds == null
        ? await fetchArchivedSessionIdsForSweep(_archivedSessionIds)
        : null;
    if (changedSessionIds == null) {
      for (final HostSessionMirrorRow stale in existingById.values) {
        final bool vanishedWorking =
            stale.activity == 'working' &&
            stale.hostId == hostId &&
            !present.contains(stale.sessionId);
        // 等待族的冻结行只在宿主明确归档后才收敛（判据见 host_session_archive_sweep）。
        final bool archivedWaiting = shouldConvergeArchivedWaitingRow(
          sessionId: stale.sessionId,
          rowHostId: stale.hostId,
          hostId: hostId,
          activity: stale.activity,
          lastStopReason: stale.lastStopReason,
          present: present,
          archivedIds: archivedIds,
        );
        if (vanishedWorking || archivedWaiting) {
          dirtyWrites.add((
            sessionId: stale.sessionId,
            title: null,
            parent: null,
            activity: 'idle',
            rootSessionId: null,
            hierarchyDepth: null,
            subagentSummaryJson: null,
            stopReason: 'idle',
            idleAt: _clock().toIso8601String(),
            handedOffTo: null,
            isSubagent: null,
          ));
        }
      }
    }

    if (dirtyWrites.isNotEmpty) {
      await _mirrorStore.runInTransaction(() async {
        for (final write in dirtyWrites) {
          // 镜像唯一写入方：只写实测拿到的列，workspaceId 与 lastSeenSeq 一律不传
          // （SessionSummary 没有工作区字段，编一个空串以外的值就是造假）。
          await _mirrorStore.upsertMirror(
            sessionId: write.sessionId,
            hostId: hostId,
            title: write.title,
            dispatchedParentId: write.parent,
            activity: write.activity,
            rootSessionId: write.rootSessionId,
            hierarchyDepth: write.hierarchyDepth,
            subagentSummaryJson: write.subagentSummaryJson,
            lastStopReason: write.stopReason,
            lastIdleAt: write.idleAt,
            handedOffToSessionId: write.handedOffTo,
            isSubagent: write.isSubagent,
            touchObservedIfUnchanged: false,
          );
        }
      });
    }

    // 会话从列表里消失：清理缓存防泄漏；消失的那几条另挂一份待查——它们只走
    // `running` 的收敛循环轮不到，且要每拍复查，宽限窗走完仍看不到才收场。
    _vanishedPending.addAll(
      _everRan.where((String id) => !present.contains(id)),
    );
    _vanishedPending.removeWhere(present.contains);
    _everRan.removeWhere((String id) => !present.contains(id));
    _closed.removeWhere((String id) => !present.contains(id));
    _lastActiveAt.removeWhere((String id, _) => !present.contains(id));
    _idleAtBySession.removeWhere((String id, _) => !present.contains(id));
    _traces.removeWhere((String id, _) => !present.contains(id));
    _facts.removeWhere((String id, _) => !present.contains(id));

    _view = HostSessionView(running: running, openChildren: openChildren);

    // 待查名单按「观测不到」复查（`_view` 已换新才查得到 null）；只对配了宽限窗、
    // 且接了查行口的装配生效，老装配零变化。
    if (_tenacityGraceConfigured && _liveWorklineOf != null) {
      for (final String gone in _vanishedPending.toList(growable: false)) {
        await _maybeConvergeWithoutReport(gone, reason: 'session-vanished');
        if (_stoppedTracker.recordOf(gone) != null) _vanishedPending.remove(gone);
      }
    }

    // running==false 检查：含 running true->false 翻转与满 tenacity 宽限的停下未汇报收敛。
    for (final MapEntry<String, bool> entry in running.entries) {
      if (entry.value) continue;
      if (previousView.runningOf(entry.key) == true || _tenacityGraceConfigured) {
        await _maybeConvergeWithoutReport(
          entry.key,
          reason: previousView.runningOf(entry.key) == true
              ? 'running-true-to-false'
              : 'tenacity-grace-elapsed',
        );
      }
    }

    await _reconcileWatches();
    _sweepGrace(running);
    sw.stop();
    if (sw.elapsedMilliseconds > 100) {
      AppLogger.instance.i(
        '会话观察器: _applySessions ms=${sw.elapsedMilliseconds} '
        'sessions=${sessions.length}',
        tag: LogTag.worker,
      );
    }
    return persistedNewParentEdge;
  }

  /// 近活窗口（契约 02 §2.8.6：30 分钟内有活动的会话进活跃池）。
  static const Duration recentActivityWindow = Duration(minutes: 30);

  /// 最后一轮停止原因闭集（与 HostSessionMirrorStore.stopReasons 同口径）。
  static const Set<String> lastStopReasons = <String>{
    'completed',
    'error',
    'human_abort',
    'human_completed',
    'waiting_children',
    'waiting_subagents',
    'continuity_retrying',
    'stopped_unreported',
    'idle',
  };

  /// 沿 sessions-list 的 parent 链走到根，带环保护；孤立节点即自身为根。
  (String, int) _lineageOf(String id, Map<String, String> parentOf) {
    final Set<String> seen = <String>{id};
    String current = id;
    int depth = 0;
    while (true) {
      final String? parent = parentOf[current];
      if (parent == null || parent.isEmpty || seen.contains(parent)) {
        return (current, depth);
      }
      seen.add(parent);
      current = parent;
      depth++;
    }
  }

  Future<void> _reconcileWatches() async {
    final Set<String> tracked;
    try {
      tracked = await _trackedSessionIds();
    } catch (error) {
      AppLogger.instance.w(
        '会话观察器: 取工作线会话集合失败 ${AppLogger.summarizeError(error)}',
        tag: LogTag.worker,
      );
      return;
    }
    final DateTime now = _clock();
    final Map<String, DateTime> ranked = <String, DateTime>{};
    for (final String id in tracked) {
      ranked[id] = _lastActiveAt[id] ?? now;
    }
    final List<HostSessionMirrorRow> mirrors =
        await _mirrorStore.listMirrors();
    bool runningOf(String id) => _view.running[id] ?? false;
    DateTime lastActiveOf(String id) =>
        _lastActiveAt[id] ??
        (runningOf(id) ? now : DateTime.fromMillisecondsSinceEpoch(0));
    for (final HostSessionMirrorRow mirror in mirrors) {
      final String id = mirror.sessionId;
      final bool delegated = mirror.dispatchedParentId != null;
      final bool running = runningOf(id);
      final bool recent =
          now.difference(lastActiveOf(id)) <= recentActivityWindow;
      if (delegated || running || recent) {
        ranked[id] = lastActiveOf(id);
      }
    }
    final List<String> pool = ranked.keys.toList()
      ..sort((String a, String b) => ranked[b]!.compareTo(ranked[a]!));
    final int gen = _generation;
    final int slots = _ledger.observeSlots(gen);
    _rateLimitedUntil.removeWhere(
      (String key, DateTime until) => !now.isBefore(until),
    );
    final Set<String> activeSet = <String>{};
    // observeSlots 只算空闲额度，已持租约保活不扣额度，仅本轮新 acquire 递减。
    int remaining = slots;
    for (final String id in pool) {
      final String endpoint = 'session/follow';
      final StreamLease? existingLease = _watchLeases[id];
      if (existingLease != null) {
        if (existingLease.key.generation == gen) {
          activeSet.add(id);
          continue;
        }
        // 换代作废旧订阅与旧租约，但保留 seq 游标避免重放整段历史。
        _discardWatch(id, keepCursor: true);
      }
      if (remaining <= 0) continue;
      final String rateKey = '${StreamPurpose.observe.name}:$id:$endpoint';
      final DateTime? until = _rateLimitedUntil[rateKey];
      if (until != null && now.isBefore(until)) continue;
      final StreamLease? lease = _leaseForObserve(gen, id, endpoint);
      if (lease == null) {
        _ledger.recordSkip(gen, id, slots);
        continue;
      }
      remaining--;
      activeSet.add(id);
      _watchLeases[id] = lease;
    }

    for (final String id in _watches.keys.toList()) {
      if (activeSet.contains(id)) continue;
      final StreamSubscription<DshEvent>? sub = _watches.remove(id);
      if (sub != null) {
        _watchLeases[id]?.detachSubscription(sub);
        await sub.cancel();
      }
      _releaseWatchLease(id);
      _lastSeq.remove(id);
    }
    for (final String id in _watchLeases.keys.toList()) {
      if (!activeSet.contains(id)) _releaseWatchLease(id);
    }
    final HostWatchOpener? opener = _openWatch;
    if (opener == null) return;
    for (final String id in activeSet) {
      if (_watches.containsKey(id)) continue;
      final StreamLease? lease = _watchLeases[id];
      if (lease == null) continue;
      final String endpoint = lease.key.endpoint;
      final String rateKey = '${StreamPurpose.observe.name}:$id:$endpoint';
      final DateTime? until = _rateLimitedUntil[rateKey];
      if (until != null && now.isBefore(until)) continue;
      final Stream<DshEvent>? stream = opener(id);
      if (stream == null) {
        _releaseWatchLease(id);
        continue;
      }
      final host = _hostId();
      late final StreamSubscription<DshEvent> subscription;
      subscription = stream.listen(
        (event) {
          if (_hostId() == host && _generation == gen) unawaited(_onLogEvent(id, event));
        },
        onError: (Object error, StackTrace _) {
          AppLogger.instance.w(
            '会话观察器: 会话 $id 日志流错误 ${AppLogger.summarizeError(error)}',
            tag: LogTag.worker,
          );
          unawaited(_onWatchRateLimited(id, endpoint, error));
          _dropWatch(id);
        },
        onDone: () => _dropWatch(id),
      );
      void onGone(StreamLease gone) {
        if (gone != lease) return;
        _discardWatch(id, keepCursor: true);
      }
      _watchGoneListeners[id] = onGone;
      lease.addGoneListener(onGone);
      lease.attachSubscription(subscription);
      _watches[id] = subscription;
    }
  }

  /// 取一条观察租约：同一会话已有前台或观察租约时共享它（累加引用计数）。
  StreamLease? _leaseForObserve(
    int generation,
    String sessionId,
    String endpoint,
  ) {
    for (final StreamPurpose purpose in <StreamPurpose>[
      StreamPurpose.sessionFollow,
      StreamPurpose.observe,
    ]) {
      final StreamLease? shared = _ledger.leaseOf(
        StreamLeaseKey(generation, purpose, sessionId, endpoint),
      );
      if (shared != null && !shared.recycling) {
        shared.retain();
        return shared;
      }
    }
    return _ledger.acquire(
      StreamLeaseKey(generation, StreamPurpose.observe, sessionId, endpoint),
      priority: StreamPriority.observe,
    );
  }

  Future<void> _onWatchRateLimited(
    String sessionId,
    String endpoint,
    Object error,
  ) async {
    final String? code = switch (error) {
      final HostLinkError e => e.code,
      final DshRemoteException e => e.code,
      _ => null,
    };
    if (code != 'RATE_LIMITED') return;
    final String key = '${StreamPurpose.observe.name}:$sessionId:$endpoint';
    final int streak = (_rateLimitedStreak[key] ?? 0) + 1;
    _rateLimitedStreak[key] = streak;
    final int baseMs = _rateLimitFloor.inMilliseconds * (1 << (streak - 1));
    final int cappedMs = baseMs > _rateLimitCeiling.inMilliseconds
        ? _rateLimitCeiling.inMilliseconds
        : baseMs;
    final double jitter = 0.8 + (math.Random().nextDouble() * 0.4);
    _rateLimitedUntil[key] = _clock().add(
      Duration(milliseconds: (cappedMs * jitter).round()),
    );
  }

  void _releaseWatchLease(String sessionId) {
    final StreamLease? lease = _watchLeases.remove(sessionId);
    final void Function(StreamLease)? gone = _watchGoneListeners.remove(sessionId);
    if (lease == null) return;
    if (gone != null) lease.removeGoneListener(gone);
    lease.release();
  }

  void _dropWatch(String sessionId) => _discardWatch(sessionId);

  /// 丢掉一条观察流的本地登记：订阅、租约、游标一起清（共享租约只削自身引用）。
  void _discardWatch(String sessionId, {bool keepCursor = false}) {
    final StreamSubscription<DshEvent>? sub = _watches.remove(sessionId);
    final StreamLease? lease = _watchLeases[sessionId];
    if (sub != null) {
      lease?.detachSubscription(sub);
      unawaited(sub.cancel());
    }
    _releaseWatchLease(sessionId);
    if (!keepCursor) _lastSeq.remove(sessionId);
  }

  void _onHostEvent(DshEvent event) {
    switch (event) {
      case SessionAddedEvent():
      case SessionRemovedEvent():
      case SessionStatusEvent():
      case SessionActivityEvent():
      case ConnectionStateEvent():
        _scheduleEdgeRefresh();
      default:
        break;
    }
  }

  /// 边沿合并：一段时间内的多条宿主事件只补一次全量刷新。
  void _scheduleEdgeRefresh() {
    if (!_running) return;
    _edge?.cancel();
    _edge = _timerFactory(_edgeDelay, () {
      _edge = null;
      if (!_running) return;
      unawaited(refreshNow());
    });
  }

  Future<void> _onLogEvent(String sessionId, DshEvent event) async {
    if (event is SessionSnapshotEvent) {
      // 快照是基线窗口，里面的历史不触发新提醒。
      _lastSeq[sessionId] = event.cursor;
      return;
    }
    if (event is! SessionLogEvent) return;
    final int? last = _lastSeq[sessionId];
    if (last != null && event.seq <= last) return;
    _lastSeq[sessionId] = event.seq;

    // 完成事实补齐（任务书 V1.2-W6 §F）：turn/start、末条助手文字、工具调用
    // 计数与「这一轮报过终态」只在这里累积，turn/end 收口时一次性消费。
    // 放在游标之后：重放与重复投递不重复计数。
    _feedTrace(sessionId, event);

    if (event.type == 'turn/end') {
      await _onTurnEnd(sessionId, event);
      return;
    }
    _lastActiveAt[sessionId] = event.time;

    if (event.type == 'approval/asked' || event.type == 'approval/decided') {
      await _mirrorStore.upsertMirror(sessionId: sessionId, hostId: _hostId());
      return;
    }
    if (event.type.contains(handoffTypeMarker)) {
      await _onHandoff(sessionId, event);
    }
  }

  Future<void> _onTurnEnd(String sessionId, SessionLogEvent event) async {
    final TurnEndedEvent? typed = event is TurnEndedEvent ? event : null;
    final String kind = typed?.reason.kind ?? 'unknown';
    final String? errorCode = typed?.reason.error?.code;

    if (terminalTurnEndKinds.contains(kind)) {
      _closed.add(sessionId);
    }

    // 任何结束方式都先换掉事实：否则下一拍读到的就是上一轮的残留。
    final ObserverTurnTrace? ended = _traces.remove(sessionId);
    if (ended != null) _retainFacts(sessionId, ended, event, kind);

    // 电脑端人工点停止/取消：立即落盘 human_abort 并收口，绝不伪装成未汇报交付或异常出错。
    if (kind == 'cancelled' ||
        kind == 'canceled' ||
        kind == 'aborted' ||
        kind == 'user_abort' ||
        kind == 'human_abort') {
      final host = _hostId();
      if (!await _mirrorStore.ownsSession(sessionId, host) || host != _hostId()) return;
      _pendingStops.remove(sessionId);
      _stoppedTracker.clearSession(sessionId);
      StoppedUnreportedRegistry.shared.clear(sessionId);
      await _mirrorStore.upsertMirror(
        sessionId: sessionId, hostId: host,
        activity: 'idle',
        lastStopReason: 'human_abort',
        touchObservedIfUnchanged: false,
      );
      return;
    }

    await _handleStop(
      sessionId: sessionId,
      seq: event.seq,
      kind: kind,
      errorCode: errorCode,
    );

    if (kind == 'completed') {
      await _maybeOfferCompletionFact(sessionId, event, ended);
    }

    // turn/end 只触发针对这一个会话的补扫；是否收敛仍由 runningOf 与
    // pendingAsks 的实测值决定，视图还没翻成空闲时不收紧。
    await _maybeConvergeWithoutReport(sessionId, reason: 'turn-end');
  }

  /// 把一条日志事件喂进本轮素材。不认识的类型直接跳过。
  void _feedTrace(String sessionId, SessionLogEvent event) {
    if (event is TurnStartedEvent) {
      _traces[sessionId] = ObserverTurnTrace(
        turn: event.turn,
        startSeq: event.seq,
        startedAt: event.time,
      );
      return;
    }
    final ObserverTurnTrace? trace = _traces[sessionId];
    if (trace == null) return;
    if (event.type == 'approval/asked') {
      trace.approvalAsked = true;
      return;
    }
    if (event.type == 'approval/decided') {
      trace.approvalDecided = true;
      return;
    }
    if (event.type == 'deliverables/presented') {
      trace.delivered = true;
      return;
    }
    if (event is AssistantMessageEvent) {
      // 只认非空文字：一轮里最后一条真正说了话的助手消息才算「留下的说明」。
      if (event.message.text.trim().isNotEmpty) {
        trace.lastAssistantText = event.message.text;
      }
      return;
    }
    if (event is ToolCallEvent ||
        event.type == ReportIngest.ptcDispatchEventType) {
      _noteToolCall(sessionId, event);
      return;
    }
    // 认不出的命名空间：交付/审批可能就藏在这里，记一笔让判据不判短轮。
    if (!ObserverEventEvidence.isKnown(event.type)) trace.unclassifiedEvents++;
  }

  /// 记一次工具调用：报告工具单独计数，其余都算「这一轮干过活」；取法与
  /// `ReportIngest` 同源（tool/call 强类型、tool/ptc-dispatch 只有 data map）。
  void _noteToolCall(String sessionId, SessionLogEvent event) {
    final ObserverTurnTrace? trace = _traces[sessionId];
    if (trace == null) return;
    final String name;
    final Map<String, Object?> arguments;
    if (event is ToolCallEvent) {
      name = event.name;
      arguments = event.decodedArguments ?? const <String, Object?>{};
    } else {
      final Map<String, Object?> data = event.data;
      final Object? rawName = data['name'];
      name = rawName is String ? rawName : '';
      arguments = observerAsMap(data['arguments']);
    }
    if (name == _reportToolName()) {
      // 报告自身不算业务工具；只有它自己报了终态才盖旗。
      trace.reportCalls++;
      final Object? state = arguments['state'];
      if (state == 'completed' || state == 'failed') {
        trace.sawTerminalReport = true;
      }
      return;
    }
    trace.toolCalls++;
  }

  /// 完成事实补齐：会话干完一轮却没留下工作线报告时，替它说一句「做完了」。
  /// 门控：非工作线、非派发子会话、没 handoff、本轮报过终态、纯短轮，都不补。
  Future<void> _maybeOfferCompletionFact(
    String sessionId,
    SessionLogEvent event,
    ObserverTurnTrace? trace,
  ) async {
    final HostTurnFacts? facts = _facts[sessionId];
    if (trace == null || facts == null || trace.sawTerminalReport) return;
    // 缺起点、缺终点、负时长都按未知处理：不套短轮特例，照常补一句。
    if (HostTurnFactsRule.isPureShortRound(facts)) return;
    final WorkerAssignmentRow? assignment = await _mirrorStore.rowOf(sessionId);
    if (assignment != null) return;
    final HostSessionMirrorRow? mirror = await _mirrorStore.mirrorOf(sessionId);
    final String? parent = mirror?.dispatchedParentId;
    if (parent != null && parent.isNotEmpty) return;
    if (_handedOff.contains(sessionId)) return;
    final String title =
        (mirror != null && mirror.title.isNotEmpty) ? mirror.title : sessionId;
    offerCompletionFact(
      inbox: _inbox,
      facts: facts,
      sessionId: sessionId,
      title: title,
      at: event.time,
    );
  }

  /// 把收口那一刻的同轮事实留一份到有界事实表（[retainedFacts] 条 FIFO）。
  ///
  /// 只记事实、不做判断：留存与投递解耦，否则被门挡掉的会话，空闲核查就再也
  /// 看不到它做过什么。
  void _retainFacts(
    String sessionId,
    ObserverTurnTrace trace,
    SessionLogEvent event,
    String kind,
  ) {
    // 先删再插：Map 字面量按插入序迭代，删掉旧位再插到末尾，
    // 最老的一条永远在 keys.first——淘汰时不用另外记时间。
    _facts.remove(sessionId);
    _facts[sessionId] = HostTurnFacts.fromTrace(
      trace: trace,
      hostId: _hostId(),
      sessionId: sessionId,
      endSeq: event.seq,
      endedAt: event.time,
      endKind: kind,
    );
    while (_facts.length > retainedFacts) {
      _facts.remove(_facts.keys.first);
    }
  }

  /// continuity 宽限窗（契约 02 §2.8.6 ③）。
  ///
  /// 判据来源是类型化 TurnEndReason：kind 与 error.code。
  /// 硬错误码零等待；max-tokens 给 20 秒；其余异常终态给 10 秒。
  Future<void> _handleStop({
    required String sessionId,
    required int seq,
    required String kind,
    String? errorCode,
  }) async {
    final bool hard = errorCode != null && _isHardErrorCode(errorCode);
    Duration? window;
    if (hard) {
      window = Duration.zero;
    } else if (kind == 'max-tokens') {
      window = tokensGrace;
    } else if (kind == 'error' || kind == 'interrupted' || kind == 'blocked') {
      window = retryGrace;
    }
    if (window == null) {
      _pendingStops.remove(sessionId);
      return;
    }
    _pendingStops[sessionId] = PendingStop(
      sessionId: sessionId,
      seq: seq,
      reason: errorCode ?? kind,
      deadline: _clock().add(window),
    );
    _scheduleGraceSweep();
  }

  bool _isHardErrorCode(String code) {
    final String upper = code.toUpperCase();
    for (final String known in hardErrorCodes) {
      if (upper == known || upper.startsWith('${known}_')) return true;
    }
    return false;
  }

  void _scheduleGraceSweep() {
    _graceTimer?.cancel();
    _graceTimer = null;
    if (!_running || _pendingStops.isEmpty) return;
    DateTime earliest = _pendingStops.values.first.deadline;
    for (final PendingStop stop in _pendingStops.values) {
      if (stop.deadline.isBefore(earliest)) earliest = stop.deadline;
    }
    final Duration wait = earliest.difference(_clock());
    _graceTimer = _timerFactory(
      wait.isNegative ? Duration.zero : wait,
      () => unawaited(_flushExpiredStops()),
    );
  }

  /// 窗内看到 running==true 就静默撤销：连续性恢复成功，不该报「停止」。
  void _sweepGrace(Map<String, bool> running) {
    bool changed = false;
    for (final String id in _pendingStops.keys.toList()) {
      if (running[id] == true) {
        _pendingStops.remove(id);
        changed = true;
      }
    }
    if (changed) _scheduleGraceSweep();
  }

  Future<void> _flushExpiredStops() async {
    _graceTimer = null;
    final DateTime now = _clock();
    final List<PendingStop> expired = <PendingStop>[];
    for (final PendingStop stop in _pendingStops.values) {
      if (!stop.deadline.isAfter(now)) expired.add(stop);
    }
    for (final PendingStop stop in expired) {
      _pendingStops.remove(stop.sessionId);
      await _reportStop(stop);
    }
    _scheduleGraceSweep();
  }

  /// 窗满仍停：按普通结束处理（只对顶层会话）。
  Future<void> _reportStop(PendingStop stop) async {
    final String id = stop.sessionId;
    if (_handedOff.contains(id)) return;
    final HostSessionMirrorRow? mirror = await _mirrorStore.mirrorOf(id);
    final String? parent = mirror?.dispatchedParentId;
    if (parent != null && parent.isNotEmpty) {
      // 契约 §2.8.6 ①：派发子会话的常规 turn/end 只更新镜像，绝不投收件箱。
      return;
    }
    final String title =
        (mirror != null && mirror.title.isNotEmpty) ? mirror.title : id;
    _inbox.offerText(
      id: 'stop-$id-${stop.seq}',
      kind: AttentionKind.observationSegment,
      text: '会话《$title》停止了（${stop.reason}）。',
    );
  }

  /// continuation_handoff：标记旧会话已交接给新会话（契约 02 §2.8.6 ③）。
  Future<void> _onHandoff(String sessionId, SessionLogEvent event) async {
    final Map<String, Object?> data = event.data;
    final Map<String, Object?> nested = observerAsMap(data['data']);
    final String? oldId = observerFirstId(<Object?>[
          observerAsMap(data['session'])['id'],
          data['sourceSessionId'],
          data['oldSessionId'],
          nested['sourceSessionId'],
        ]) ??
        (sessionId.isEmpty ? null : sessionId);
    final String? newId = observerFirstId(<Object?>[
      data['newSessionId'],
      data['to'],
      nested['newSessionId'],
      nested['to'],
    ]);
    if (oldId == null || newId == null || oldId == newId) return;
    await _applyHandoffTransition(oldId, newId, notifyLineage: true);
  }

  Future<void> _applyHandoffTransition(
    String oldId,
    String newId, {
    required bool notifyLineage,
  }) async {
    final host = _hostId();
    final generation = _generation;
    bool current() => _hostId() == host && _generation == generation;
    WorkerAssignmentRow? prevAssignment;
    bool migrated = false;
    try {
      final accepted = await _mirrorStore.runInTransaction(() async {
        if (!await _mirrorStore.ownsSession(oldId, host) ||
            !await _mirrorStore.ownsSession(newId, host)) {
          return false;
        }
        prevAssignment = await _mirrorStore.rowOf(oldId);
        if (!current()) return false;
        // 自定义迁移回调沿用原接口，先把首次出现的镜像绑定到本次来源。
        await _mirrorStore.upsertMirror(sessionId: oldId, hostId: host, touchObservedIfUnchanged: false);
        final migrate = _onHandoffMigrate ??
            WorkerAssignmentStore(db: _mirrorStore.db, clock: _clock).migrateSessionOnHandoff;
        migrated = await migrate(oldSessionId: oldId, newSessionId: newId);
        await _mirrorStore.markHandedOff(oldId, handedOffToSessionId: newId, hostId: host);
        return true;
      });
      if (!accepted || !current()) return;
    } on Object catch (error) {
      AppLogger.instance.w('会话交接未完成：${error.runtimeType}', tag: LogTag.worker);
      return;
    }
    _handedOff.add(oldId);
    _closed.add(oldId);
    _pendingStops.remove(oldId);
    _knownHandoffs[oldId] = newId;
    if (migrated || prevAssignment != null) {
      PartnerSessionRegistry.shared.rebindHandoff(
        oldSessionId: oldId,
        newSessionId: newId,
        fallbackDispatcher: prevAssignment?.originSessionId,
      );
    }
    if (notifyLineage) _onLineageUpdated?.call();
    AppLogger.instance.i(
      '会话观察器: handoff $oldId -> $newId migrated=$migrated',
      tag: LogTag.worker,
    );
  }

  /// 同一窗口只投一次（Watchdog 与观察器共用的窗口序号口径）。
  int nextWindowSeq() => ++_windowSeq;
}

