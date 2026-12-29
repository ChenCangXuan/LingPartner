/// 宿主审批与提问的事件桥（契约 `02` §2.5.9；证据债 D47）。
///
/// **主体在哪**：宿主的 `approval/request` 与 `user-questions/request` 是
/// 两条 waterfall（`packages/dsh_client/lib/src/models.dart` 的
/// `ApprovalRequestedEvent` / `UserQuestionRequestedEvent`），回答走
/// `DshClient.respondApproval` / `DshClient.answerQuestion`。
///
/// **本文件做什么**：把宿主事件流收敛成「按 `eventId` 幂等的待答卡片列表」，
/// 并把回答回投到宿主。它只认事件，不认界面——`lib/ui` 拿 [HostAskEntry]
/// 渲染，回答只经过 [HostAskBridge.answer] 一个口子。
///
/// **本文件不做什么**：
/// 1. **不定义第二套审批类型**：层级用 `lib/writechain/approval_layers.dart`
///    的 `ApprovalLayer`（执行审批 / 澄清提问两值），呈现面用
///    `lib/writechain/approval_router.dart` 的 `ApprovalSurface`；
/// 2. **不把回答委托给 Router 工具面**：用户作答直接落 `DshClient`；
///    伙伴代答是另一条受控通道（`lib/router/tools/host_question_tools.dart`），
///    风险判定与审计留痕都在工具层完成；
/// 3. **不扩 `OutreachKind` / `AttentionKind` 闭集**，也不写收件箱（见
///    `docs/reports/2026-11-16-M5c-2-施工报告.md` 遗留项）；
/// 4. **不自己判「已答」**：答完由宿主推 `HostRequestCancelledEvent` 或本地
///    client 合成同一事件，卡片状态一律由事件驱动（避免「本地删了卡、宿主
///    还在等」）。
library;

import 'dart:async';

import 'host_ask_lifecycle.dart'
    show HostAskLifecycleEvent, HostAskLifecycleKind, HostAskSource;

import 'package:dsh_client/dsh_client.dart'
    show
        ApprovalDecision,
        ApprovalRequest,
        ApprovalRequestedEvent,
        DshClient,
        HostEvent,
        HostRequestCancelledEvent,
        QuestionAnswer,
        SessionRemovedEvent,
        SessionStatusEvent,
        UserQuestion,
        UserQuestionRequest,
        UserQuestionRequestedEvent;

import '../core/events/partner_domain_event_bus.dart';
import '../core/logging/app_logger.dart';
import '../writechain/approval_layers.dart';
import '../writechain/approval_router.dart';

part 'host_ask_bridge_support.dart';

/// 宿主事件 → 待答卡片列表的收敛器。
///
/// 本桥对宿主上的全部会话一视同仁：v1.3 §2.8.6 是全域活跃池，伙伴对全部会话
/// 都有知情权。按会话白名单过滤会让子代理或用户自开会话的审批卡永远不出现，
/// 所以这里不设过滤器，任何会话的 approval/question 都进桥。
///
/// 生命周期：[start] 订阅事件流并先播种 [pendingSeed]（断线重连时宿主会把
/// 仍在等待的请求重投，`client.mux.pendingRequests` 就是这一批），
/// [dispose] 取消订阅。
class HostAskBridge {
  HostAskBridge({
    required this.events,
    required this.responder,
    this.canRespond,
    this.bindRequest,
    List<HostEvent> Function()? pendingSeed,
    DateTime Function()? clock,
    this.onAnswered,
    this.onLifecycle,
    Object? sourceConnection,
    String sourceHostId = '',
    String sourceAccountScope = '',
  }) : _pendingSeed = pendingSeed ?? (() => const <HostEvent>[]),
       _clock = clock ?? DateTime.now,
       _source = (
         connection: sourceConnection,
         hostId: sourceHostId.trim(),
         accountScope: sourceAccountScope.trim(),
       );

  /// 订阅 `DshClient.hostEvents`（broadcast，可多订阅）。
  ///
  /// **可换**（[rebind]）：宿主连接重建后 `DshClient` 会换新对象，旧流跟着作废。
  Stream<HostEvent> events;

  /// 只有重绑时能连同代次一起更换来源，避免旧题沿用新连接的身份。
  ({Object? connection, String hostId, String accountScope}) _source;

  /// 回投口子。
  HostAskResponder responder;

  /// 入桥时为每条新请求捕获应答绑定；作答前会再次核验。
  final HostAskRequestBinder? bindRequest;

  /// 阻止旧问题唤醒正在停止或已停止的工作。
  final Future<bool> Function(String sessionId)? canRespond;

  /// 作答成功后的**纯回调**（可空）。
  ///
  /// 只递两件事实：宿主事件 id 与「用户答了什么」的一句话摘要。桥不知道、
  /// 也不该知道调用方拿它做什么——投收件箱、记诊断、还是什么都不做，都在
  /// 装配层决定（2026-11-16 裁定 C5：本文件不引 `lib/router`，不出现
  /// `AttentionItem` / `AttentionKind` 任何符号）。
  ///
  /// 只在这一条真的从「等待」推进到「已答」之后调一次：重复点、已失效、
  /// 宿主回投失败都不调。
  final void Function(String eventId, String answerSummary)? onAnswered;

  /// 生命周期终态回调（可空）。只递事实，消费方自己决定是撤通知还是记诊断。
  ///
  /// 只在真正推进到终态之后调一次：取消待答卡，或作答回投成功。
  final void Function(HostAskLifecycleEvent event)? onLifecycle;

  List<HostEvent> Function() _pendingSeed;
  final DateTime Function() _clock;

  final Map<String, HostAskEntry> _byEventId = <String, HostAskEntry>{};
  final StreamController<List<HostAskEntry>> _changes =
      StreamController<List<HostAskEntry>>.broadcast();
  final Map<String, Object> _inFlight = <String, Object>{};
  final Set<String> _deferredCancellations = <String>{};
  final Map<String, HostAskResponseBinding> _bindings =
      <String, HostAskResponseBinding>{};
  final Map<String, HostAskRequest?> _retiredRequests =
      <String, HostAskRequest?>{};
  final List<String> _retiredEventOrder = <String>[];
  final Map<String, bool> _sessionRunning = <String, bool>{};

  StreamSubscription<HostEvent>? _subscription;
  bool _disposed = false;
  int _generation = 0;
  int _sourceEpoch = 0;

  HostAskOrigin _currentOrigin(DateTime capturedAt) => HostAskOrigin(
    bridge: this,
    connection: _source.connection,
    hostId: _source.hostId,
    accountScope: _source.accountScope,
    capturedAt: capturedAt,
    epoch: _sourceEpoch,
  );

  /// 这条请求是否仍属于当前桥和当前来源代次。
  bool isOriginCurrent(HostAskOrigin origin) =>
      !_disposed &&
      identical(origin.bridge, this) &&
      origin.epoch == _sourceEpoch &&
      identical(origin.connection, _source.connection) &&
      origin.hostId == _source.hostId &&
      origin.accountScope == _source.accountScope;

  /// 卡片列表变化（只在真的变了时推一次）。
  Stream<List<HostAskEntry>> get changes => _changes.stream;

  /// 当前卡片列表：按到达顺序，含已答的历史（界面自己决定还显不显）。
  ///
  /// 失效卡不在这里：取消事件一到就出集，不留「这条不用再答了」的死卡。
  List<HostAskEntry> get entries =>
      List<HostAskEntry>.unmodifiable(_byEventId.values);

  /// 还等着用户点的那几条。
  List<HostAskEntry> get pendingEntries => List<HostAskEntry>.unmodifiable(
    _byEventId.values.where((HostAskEntry e) => e.isPending),
  );

  /// 是否已经接上事件流。
  bool get isListening => _subscription != null;

  /// 订阅事件流，并先把 [pendingSeed] 里仍在等待的请求播种进来。
  ///
  /// 先播种后订阅：订阅前落下的那几条不会被漏掉（`listen` 本身不重放）。
  void start() {
    if (_disposed || _subscription != null) return;
    _seed();
    _listen();
  }

  /// 重新播种一次 [pendingSeed]。
  ///
  /// **断线重连之后必须调**：同一个 `DshClient` 跨断线存活（`mux.reconnect()`
  /// 只换载体），事件流不会重放；重连后宿主仍挂在 `mux.pendingRequests` 里的
  /// 那几条只能靠重新播种补回来，否则断线期间来的审批会在界面上凭空消失。
  void reseed() {
    if (_disposed) return;
    _seed();
  }

  /// 换掉事件源与回投口子（宿主连接被重建时用）。
  ///
  /// 进程级的 `RemoteSessionPort` 在配置变化时整体重建，旧 `DshClient` 连同
  /// 它的 `hostEvents` 一起作废。已收下的卡片不清空（它们是宿主上真实还在
  /// 等的事），只把「以后从哪听、往哪答」换掉并推进来源代次；旧条目不作为
  /// 自动授权提交，然后重新订阅 + 重新播种。
  void rebind({
    required Stream<HostEvent> events,
    required HostAskResponder responder,
    List<HostEvent> Function()? pendingSeed,
    Object? sourceConnection,
    bool replaceSource = false,
    String? sourceHostId,
    String? sourceAccountScope,
  }) {
    if (_disposed) return;
    _generation++;
    _sourceEpoch++;
    _sessionRunning.clear();
    if (replaceSource) {
      _source = (
        connection: sourceConnection,
        hostId: (sourceHostId ?? '').trim(),
        accountScope: (sourceAccountScope ?? '').trim(),
      );
    }
    this.events = events;
    this.responder = responder;
    if (pendingSeed != null) _pendingSeed = pendingSeed;
    if (_subscription == null) {
      _seed();
      _listen();
      return;
    }
    unawaited(_resubscribe(_generation));
  }

  Future<void> _resubscribe(int generation) async {
    final StreamSubscription<HostEvent>? previous = _subscription;
    _subscription = null;
    await previous?.cancel();
    if (_disposed || generation != _generation) return;
    _seed();
    _listen();
  }

  void _seed() {
    for (final HostEvent seeded in _pendingSeed()) {
      _apply(seeded);
    }
  }

  void _listen() {
    _subscription = events.listen(
      _apply,
      onError: (Object error) {
        AppLogger.instance.w(
          '宿主事件流中断 type=${error.runtimeType}',
          tag: LogTag.ipc,
        );
      },
    );
  }

  /// 已答卡片最多留这么多条，更旧的按到达时间回收。
  ///
  /// 只收「答过的历史」——用户偶尔要回看一眼刚才答应了什么，一屏够用。
  /// 待答永远不参与回收：还没答的卡从屏幕上消失就是丢事。
  static const int kHostAskTerminalKeep = 12;

  /// 回收过老的已答卡片，只留最近 [keepRecent] 条。
  ///
  /// 只动 [HostAskStatus.answered]；按 `request.receivedAt` 从旧到新淘汰，
  /// 同一时刻到达的按进表顺序（事件流本身就是到达序）。一次删多条也只推
  /// 一次变更。
  void pruneAnswered({int keepRecent = kHostAskTerminalKeep}) {
    final List<({int order, HostAskEntry entry})> answered =
        <({int order, HostAskEntry entry})>[];
    int order = 0;
    for (final HostAskEntry entry in _byEventId.values) {
      if (entry.status == HostAskStatus.answered ||
          entry.status == HostAskStatus.submitted) {
        answered.add((order: order, entry: entry));
      }
      order++;
    }
    if (answered.length <= keepRecent) return;
    answered.sort((
      ({int order, HostAskEntry entry}) a,
      ({int order, HostAskEntry entry}) b,
    ) {
      final int byReceived = a.entry.request.receivedAt.compareTo(
        b.entry.request.receivedAt,
      );
      return byReceived != 0 ? byReceived : a.order.compareTo(b.order);
    });
    for (final ({int order, HostAskEntry entry}) old in answered.take(
      answered.length - keepRecent,
    )) {
      _byEventId.remove(old.entry.request.eventId);
      _bindings.remove(old.entry.request.eventId);
      _retire(old.entry.request.eventId, old.entry.request);
    }
    _notifyChanges();
  }

  /// 回收失败不该让这一帧事件白跑：卡片已经写好或已经推到终态了。
  void _pruneAnsweredSafely() {
    try {
      pruneAnswered();
    } on Object catch (error) {
      AppLogger.instance.w(
        '审批卡回收失败 type=${error.runtimeType}',
        tag: LogTag.ipc,
      );
    }
  }

  /// 回投一次作答。
  ///
  /// 只对仍在等待的请求生效（重复点、卡片已失效都不再回投）。回投成功后本地
  /// 置 [HostAskStatus.answered] 并记下用户选了什么，顺手回收过老的已答卡。
  ///
  /// 宿主随后推来的取消事件**不会**把已答条目改写成失效
  /// （见 [_put] 的终态不可回退）：用户点过的那一下是既成事实，卡片应当继续
  /// 显示「已经答过了：允许这一次」，而不是被说成「这条已经失效」。
  Future<void> answer(
    String eventId, {
    ApprovalDecision? decision,
    List<HostAskAnswer> answers = const <HostAskAnswer>[],
    String? answeredLabel,
  }) async {
    await submit(
      eventId,
      decision: decision,
      answers: answers,
      answeredLabel: answeredLabel,
    );
  }

  /// 界面只允许一次批准、明确拒绝或提交原问题的答案。
  /// 不能把未知动作交给宿主的缺省拒绝逻辑，避免替用户作出决定。
  Future<HostAskSubmitResult> submitWire(
    String eventId, {
    HostAskEntry? expectedEntry,
    String? decisionWire,
    List<HostAskAnswer> answers = const <HostAskAnswer>[],
    String? answeredLabel,
  }) {
    final kind = _byEventId[eventId]?.request.kind;
    final decision = switch (decisionWire) {
      'allowed-once' => ApprovalDecision.allowOnce,
      'rejected' => ApprovalDecision.reject,
      _ => null,
    };
    final valid = switch (kind) {
      HostAskKind.approval => decision != null && answers.isEmpty,
      HostAskKind.question => decisionWire == null && answers.isNotEmpty,
      null => false,
    };
    if (!valid) return Future.value(HostAskSubmitResult.ignored);
    return submit(
      eventId,
      expectedEntry: expectedEntry,
      decision: decision,
      answers: answers,
      answeredLabel: answeredLabel,
    );
  }

  /// 回投一次作答并返回本次桥内的真实结果。
  ///
  /// 同一 `eventId` 只允许一次在途提交；已答后的重复点击、并发点击、失效卡
  /// 和桥更换期间返回 [HostAskSubmitResult.ignored]，且不调用回投器。
  /// 生产授权提交传 [expectedEntry]，必须仍是授权时的原条目和当前来源代次。
  Future<HostAskSubmitResult> submit(
    String eventId, {
    HostAskEntry? expectedEntry,
    ApprovalDecision? decision,
    List<HostAskAnswer> answers = const <HostAskAnswer>[],
    String? answeredLabel,
  }) async {
    final HostAskEntry? entry = _byEventId[eventId];
    if (_disposed ||
        entry == null ||
        !entry.isPending ||
        (expectedEntry != null && !identical(entry, expectedEntry)) ||
        (expectedEntry != null &&
            (entry.request.origin == null ||
                !isOriginCurrent(entry.request.origin!))) ||
        _inFlight.containsKey(eventId)) {
      return HostAskSubmitResult.ignored;
    }
    final HostAskResponseBinding? binding = _bindings[eventId];
    final Object token = Object();
    final int generation = _generation;
    _inFlight[eventId] = token;
    _deferredCancellations.remove(eventId);
    try {
      if (binding != null) {
        final bool allowed = await binding.verify();
        if (!allowed || !_stillSubmitting(eventId, entry, token, generation)) {
          throw StateError('工作或问题状态已变化，请重新核对');
        }
      }
      final guard = canRespond;
      if (guard != null) {
        final bool allowed = await guard(entry.request.sessionId);
        if (!allowed || !_stillSubmitting(eventId, entry, token, generation)) {
          throw StateError('工作或问题状态已变化，请重新核对');
        }
      }
      await responder(entry.request, decision, answers);
    } on Object {
      if (identical(_inFlight[eventId], token)) {
        _inFlight.remove(eventId);
        final bool deferred = _deferredCancellations.remove(eventId);
        if (!_disposed && generation == _generation && deferred) {
          _applyHostCancellation(eventId);
        }
      }
      rethrow;
    }
    if (!identical(_inFlight[eventId], token)) {
      return HostAskSubmitResult.ignored;
    }
    _inFlight.remove(eventId);
    final bool cancelledWhileSubmitting = _deferredCancellations.remove(
      eventId,
    );
    if (_disposed || generation != _generation) {
      return HostAskSubmitResult.ignored;
    }
    final HostAskEntry? current = _byEventId[eventId];
    if (current == null || !current.isPending) {
      return HostAskSubmitResult.ignored;
    }
    if (cancelledWhileSubmitting) {
      _put(
        current.copyWith(
          status: HostAskStatus.submitted,
          answeredLabel: answeredLabel,
        ),
      );
      _pruneAnsweredSafely();
      return HostAskSubmitResult.submitted;
    }
    _put(
      current.copyWith(
        status: HostAskStatus.answered,
        answeredLabel: answeredLabel,
      ),
    );
    // 答完立刻回收一次：没有后续事件时没人会顺手清，卡片只会越堆越多。
    _pruneAnsweredSafely();
    // 推到终态之后才回调：宿主回投抛错时上面已经跳出，这里不会误报「答过了」。
    onAnswered?.call(
      eventId,
      _answerSummaryOf(decision, answers, answeredLabel),
    );
    onLifecycle?.call(
      HostAskLifecycleEvent(
        eventId: eventId,
        sessionId: current.request.sessionId,
        kind: HostAskLifecycleKind.answered,
        source: HostAskSource.local,
      ),
    );
    return HostAskSubmitResult.answered;
  }

  bool _stillSubmitting(
    String eventId,
    HostAskEntry entry,
    Object token,
    int generation,
  ) =>
      !_disposed &&
      generation == _generation &&
      identical(_inFlight[eventId], token) &&
      identical(_byEventId[eventId], entry) &&
      !_deferredCancellations.contains(eventId) &&
      (entry.request.origin == null ||
          isOriginCurrent(entry.request.origin!));

  void _retire(String eventId, HostAskRequest? request) {
    if (eventId.isEmpty) return;
    if (_retiredRequests.containsKey(eventId)) {
      _retiredEventOrder.remove(eventId);
    }
    _retiredRequests[eventId] = request;
    _retiredEventOrder.add(eventId);
    while (_retiredEventOrder.length > 512) {
      _retiredRequests.remove(_retiredEventOrder.removeAt(0));
    }
  }

  /// 「用户答了什么」的一句话摘要（只给回调与诊断看，不上屏）。
  static String _answerSummaryOf(
    ApprovalDecision? decision,
    List<HostAskAnswer> answers,
    String? answeredLabel,
  ) {
    final String? label = answeredLabel?.trim();
    if (label != null && label.isNotEmpty) return label;
    if (decision != null) {
      return switch (decision) {
        ApprovalDecision.allowOnce => '允许这一次',
        ApprovalDecision.allowSession => '本会话允许',
        ApprovalDecision.reject => '不允许',
        ApprovalDecision.pass => '交给别的端答',
      };
    }
    final String joined = answers
        .expand((HostAskAnswer a) => a.selected)
        .map((String s) => s.trim())
        .where((String s) => s.isNotEmpty)
        .join('、');
    return joined.isEmpty ? '已作答' : joined;
  }

  /// 取消订阅。桥可被复用前重新 [start] 吗？不能——`dispose` 是终态。
  Future<void> dispose() async {
    _disposed = true;
    _generation++;
    _inFlight.clear();
    _deferredCancellations.clear();
    _bindings.clear();
    _retiredRequests.clear();
    _retiredEventOrder.clear();
    _sessionRunning.clear();
    await _subscription?.cancel();
    _subscription = null;
    await _changes.close();
  }

  void _apply(HostEvent event) {
    if (_disposed) return;
    switch (event) {
      case ApprovalRequestedEvent(:final ApprovalRequest request):
        final DateTime capturedAt = _clock();
        _applyRequest(
          HostAskRequest(
            eventId: request.eventId,
            sessionId: request.sessionId,
            kind: HostAskKind.approval,
            receivedAt: _parseCreatedAt(request.raw) ?? capturedAt,
            toolName: request.toolName,
            reason: request.reason,
            origin: _currentOrigin(capturedAt),
          ),
        );
      case UserQuestionRequestedEvent(:final UserQuestionRequest request):
        final DateTime capturedAt = _clock();
        _applyRequest(
          HostAskRequest(
            eventId: request.eventId,
            sessionId: request.sessionId,
            kind: HostAskKind.question,
            receivedAt: _parseCreatedAt(request.raw) ?? capturedAt,
            origin: _currentOrigin(capturedAt),
            questions: <HostAskQuestion>[
              for (final UserQuestion q in request.questions)
                HostAskQuestion(
                  id: q.id,
                  question: q.question,
                  header: q.header,
                  detail: q.detail,
                  multiSelect: q.multiSelect,
                  intentKind: _intentKindOf(q),
                  options: <HostAskOption>[
                    for (final option in q.options)
                      HostAskOption(
                        label: option.label,
                        description: option.description,
                      ),
                  ],
                ),
            ],
          ),
        );
      case SessionStatusEvent(:final String sessionId, :final bool running):
        _handleSessionStatus(sessionId, running);
        return;
      case SessionRemovedEvent(:final String sessionId):
        _sessionRunning.remove(sessionId.trim());
        _invalidateSession(sessionId, reason: 'session_removed');
        _reverifyPendingBindings();
        return;
      case HostRequestCancelledEvent(:final String eventId):
        // 只收敛「还等着答」的那张：已答的保持「已经答过了」，未知 eventId
        // 不凭空造条目（宿主可能取消的是别的会话、或我们没认的会话）。
        if (_inFlight.containsKey(eventId)) {
          _retire(eventId, _byEventId[eventId]?.request);
          _deferredCancellations.add(eventId);
          return;
        }
        _applyHostCancellation(eventId);
      default:
        return;
    }
    // 一批事件处理完顺手清一次过老的已答卡（新的请求也可能把旧的顶出去）。
    _pruneAnsweredSafely();
  }

  void _applyRequest(HostAskRequest request) {
    final HostAskEntry entry = HostAskEntry(request: request);
    final HostAskEntry? previous = _byEventId[request.eventId];
    final bool installs =
        previous == null ||
        (previous.status == HostAskStatus.pending &&
            !_sameRequest(previous.request, request) &&
            !_inFlight.containsKey(request.eventId));
    final HostAskResponseBinding? binding = installs
        ? _bindRequestIfPresent(request)
        : null;
    _put(entry, binding: binding);
  }

  HostAskResponseBinding? _bindRequestIfPresent(HostAskRequest request) {
    final HostAskRequestBinder? binder = bindRequest;
    if (binder == null) return null;
    try {
      return binder(request);
    } on Object {
      return const _DeniedHostAskResponseBinding();
    }
  }

  void _handleSessionStatus(String sessionId, bool running) {
    final String sid = sessionId.trim();
    if (sid.isEmpty) return;
    final bool? previous = _sessionRunning[sid];
    _sessionRunning[sid] = running;
    if (!running || (previous == false && running)) {
      _invalidateSession(
        sid,
        reason: running ? 'session_turn_changed' : 'session_idle',
      );
    }
    _reverifyPendingBindings();
  }

  void _applyHostCancellation(
    String eventId, {
    String reason = 'host_cancelled',
    bool retire = true,
  }) {
    final HostAskEntry? entry = _byEventId[eventId];
    if (retire) _retire(eventId, entry?.request);
    if (entry == null || !entry.isPending) return;
    final String sessionId = entry.request.sessionId;
    // 失效卡直接出集：宿主已判定它不会再被回答，界面不保留死卡。
    _byEventId.remove(eventId);
    _bindings.remove(eventId);
    _notifyChanges();
    PartnerDomainEventBus.shared.emit(
      HostAskChangedEvent(askId: eventId, resolved: true, occurredAt: _clock()),
    );
    onLifecycle?.call(
      HostAskLifecycleEvent(
        eventId: eventId,
        sessionId: sessionId,
        kind: HostAskLifecycleKind.cancelled,
        source: HostAskSource.host,
        reason: reason,
      ),
    );
  }

  void _invalidateSession(String sessionId, {required String reason}) {
    final String sid = sessionId.trim();
    if (sid.isEmpty) return;
    final List<String> ids = <String>[
      for (final HostAskEntry entry in _byEventId.values)
        if (entry.isPending && entry.request.sessionId == sid)
          entry.request.eventId,
    ];
    for (final String eventId in ids) {
      _retire(eventId, _byEventId[eventId]?.request);
      if (_inFlight.containsKey(eventId)) {
        _deferredCancellations.add(eventId);
      } else {
        _applyHostCancellation(eventId, reason: reason);
      }
    }
  }

  void _reverifyPendingBindings() {
    if (_disposed) return;
    final List<
      ({String eventId, HostAskEntry entry, HostAskResponseBinding binding})
    >
    pending = <
      ({String eventId, HostAskEntry entry, HostAskResponseBinding binding})
    >[
      for (final MapEntry<String, HostAskEntry> item in _byEventId.entries)
        if (item.value.isPending && _bindings[item.key] != null)
          (
            eventId: item.key,
            entry: item.value,
            binding: _bindings[item.key]!,
          ),
    ];
    for (final item in pending) {
      unawaited(_verifyAdmission(item.eventId, item.entry, item.binding));
    }
  }

  Future<void> _verifyAdmission(
    String eventId,
    HostAskEntry entry,
    HostAskResponseBinding binding,
  ) async {
    bool allowed = false;
    try {
      allowed = await binding.verify();
    } on Object {
      allowed = false;
    }
    if (allowed ||
        _disposed ||
        !identical(_byEventId[eventId], entry) ||
        !entry.isPending) {
      return;
    }
    if (_inFlight.containsKey(eventId)) {
      _deferredCancellations.add(eventId);
      return;
    }
    _applyHostCancellation(
      eventId,
      reason: 'host_source_changed',
      retire: true,
    );
  }

  void _put(
    HostAskEntry entry, {
    HostAskResponseBinding? binding,
  }) {
    final String eventId = entry.request.eventId;
    final HostAskEntry? previous = _byEventId[eventId];
    if (previous == null && _retiredRequests.containsKey(eventId)) {
      final HostAskRequest? retired = _retiredRequests[eventId];
      if (retired == null || _sameRequest(retired, entry.request)) return;
      _retiredRequests.remove(eventId);
      _retiredEventOrder.remove(eventId);
    }
    if (previous != null) {
      // **终态不可回退**：已答 / 已失效之后，宿主重投同一个 eventId 不许把
      // 卡片打回「待答」。重投是 waterfall 的正常行为（新连接会收到仍在
      // 等待的请求），但它不改变「这条已经被处理过」的事实。
      if (previous.status != HostAskStatus.pending) return;
      // 仍是待答时，同内容重投保持原条目实例；同号换题则先让旧题失效，
      // 再落新题，等待旧题授权的调用不能把答案提交到新题上。
      if (entry.status == HostAskStatus.pending) {
        if (_sameRequest(previous.request, entry.request)) return;
        // 回投在途时保留原题，避免旧答案回来把新题错标成已提交。
        if (_inFlight.containsKey(eventId)) return;
        _applyHostCancellation(eventId, retire: false);
      }
    }
    _byEventId[eventId] = entry;
    if (binding == null) {
      _bindings.remove(eventId);
    } else {
      _bindings[eventId] = binding;
    }
    _notifyChanges();
    PartnerDomainEventBus.shared.emit(
      HostAskChangedEvent(
        askId: eventId,
        resolved: entry.status != HostAskStatus.pending,
        occurredAt: _clock(),
      ),
    );
  }

  void _notifyChanges() {
    if (_changes.isClosed) return;
    _changes.add(entries);
  }

  /// 读取服务端原始 `createdAt`（ISO8601 或 epoch ms），断网重连播种时不误重置等待起点。
  static DateTime? _parseCreatedAt(Map<String, Object?> raw) {
    final Object? value =
        raw['createdAt'] ?? raw['created_at'] ?? raw['timestamp'];
    if (value is String) return DateTime.tryParse(value);
    if (value is int && value > 0) {
      return DateTime.fromMillisecondsSinceEpoch(value, isUtc: true);
    }
    return null;
  }
}
