part of 'dsh_execution_port.dart';

/// 仅绑定一个原生会话。新建时 port 为空，首次投递确认后与已有会话共用
/// DshExecutionPort，历史、订阅、队列和停止都走同一组权限检查。
final class DshSessionBinding {
  DshSessionBinding._(this.workspace, this.sessionId);

  final DshWorkspaceChoice workspace;
  final String sessionId;
  DshExecutionSessions get _owner => workspace._owner;
  DshExecutionPort get _root => _owner._root;
  String get serviceId => _owner.serviceId;

  DshExecutionPort? _port;
  bool _revoked = false;
  bool _busy = false;
  String? _firstRequestId;
  DshPromptReceipt? _firstReceipt;
  bool _firstSeen = false;
  void Function()? _interrupt;

  bool get isLive => !_revoked && _owner.isLive;
  DshExecutionPort? get port => isLive ? _port : null;
  String? get firstRequestId => _firstRequestId;

  /// 发送应答独立保存。后续目录或队列读取失败不表示宿主拒收。
  DshPromptReceipt? get firstReceipt => _firstReceipt;
  bool get firstMessageSeen => _firstSeen;

  void revoke() {
    if (_revoked) return;
    _revoked = true;
    _interrupt?.call();
    _port?.revoke();
    _owner._bindings.remove(this);
  }

  void _check() {
    _root._requireReadable();
    if (_revoked) throw _root._outOfScope();
  }

  Future<void> _attach() async {
    _check();
    final source = await _owner._read(
      () => DshExecutionSource.authorize(
        client: _owner._client,
        serviceId: serviceId,
        kind: _root.source.kind,
        connectedSessionIds: {sessionId},
        authorization: _root.source.authorization,
        stillAuthorized: () => isLive,
      ),
    );
    final active = DshExecutionPort(source: source).._workspace = workspace;
    if (!await active.verifySession(sessionId)) throw _root._outOfScope();
    _check();
    _port = active;
  }

  // 消息事件可能比宿主列表更新先到。只允许同目录、仍可用的空会话等待刷新。
  Future<bool> _activateFirst() async {
    if (!_firstSeen) return false;
    try {
      await _attach();
      return true;
    } on DshExecutionException catch (error) {
      if (error.code != 'session-out-of-scope') rethrow;
      final catalog = await _owner._catalog(workspace);
      _check();
      if (catalog.sessions.any(
        (s) => s.sessionId == sessionId && s.blank && s.agentAvailable,
      )) {
        return false;
      }
      rethrow;
    }
  }

  /// requestId 为后台为本次用户发送分配的操作编号。首次请求一旦交给客户端，
  /// 即使超时也只能 refresh 查询，不能借重试创建第二条消息。
  Future<DshPromptReceipt> sendPrompt({
    required String text,
    required String requestId,
  }) async {
    _check();
    _root._requireWritable('prompt');
    _root._validatePrompt(text, requestId);
    if (_firstRequestId == requestId || _busy) throw _pending();
    final active = _port;
    if (active != null) {
      return active.sendPrompt(
        sessionId,
        text: text,
        requestId: requestId,
        mode: DshPromptMode.queue,
      );
    }
    if (_firstRequestId != null) throw _pending();
    _busy = true;
    try {
      final catalog = await _owner._catalog(workspace);
      _check();
      final row = catalog.sessions
          .where((s) => s.sessionId == sessionId)
          .singleOrNull;
      if (row == null ||
          !row.blank ||
          row.running ||
          !row.agentAvailable ||
          row.projections.queuedMessages.isNotEmpty) {
        throw _root._outOfScope();
      }
      await _observeFirst(requestId, text: text);
      _check();
      if (!await _activateFirst()) throw _pending();
      _check();
      return _firstReceipt!;
    } finally {
      _busy = false;
    }
  }

  /// 只读复核。宿主写入稍迟、应答丢失或首次会话清单尚未刷新时可调用。
  /// 找不到本次用户消息时保持待核，不用标题、文本、其他用户的消息推断。
  Future<bool> refresh() async {
    _check();
    final active = _port;
    if (active != null) return active.verifySession(sessionId);
    if (_busy) throw _pending();
    final requestId = _firstRequestId;
    if (requestId == null) return false;
    _busy = true;
    try {
      if (!_firstSeen) {
        final catalog = await _owner._catalog(workspace);
        _check();
        if (!catalog.sessions.any(
          (s) => s.sessionId == sessionId && s.agentAvailable,
        )) {
          throw _root._outOfScope();
        }
        await _observeFirst(requestId);
      }
      _check();
      return await _activateFirst();
    } finally {
      _busy = false;
    }
  }

  DshExecutionException _pending() => const DshExecutionException(
    'first-message-pending',
    'Check the first message before sending again.',
  );

  /// 在 RPC 前装好快照和事件监听器，避免漏掉先于 RPC 应答的 user/message。
  /// 空会话不向普通端口开放。补查只读取同一连接下的快照。
  Future<void> _observeFirst(String requestId, {String? text}) async {
    final snapshot = Completer<SessionSnapshotEvent?>();
    final matched = Completer<bool>();
    SessionFollowEpoch? epoch;
    var invalid = false;
    void interrupt() {
      invalid = true;
      if (!snapshot.isCompleted) snapshot.complete(null);
      if (!matched.isCompleted) matched.complete(false);
    }

    bool matches(SessionLogEvent event) =>
        event is UserMessageEvent &&
        event.seq >= 0 &&
        !event.isSurfaceReplacement &&
        event.isHumanPrompt &&
        event.requestId == requestId;

    void receive(DshEvent event) {
      if (!isLive ||
          invalid ||
          event is ConnectionStateEvent &&
              event.state != DshConnectionState.connected ||
          event is SessionErrorEvent && event.sessionId == sessionId ||
          event is SessionSyncEvent && snapshot.isCompleted) {
        interrupt();
        return;
      }
      if (event is SessionSnapshotEvent) {
        if (snapshot.isCompleted ||
            event.sessionId != sessionId ||
            event.header.id != sessionId ||
            event.header.cwd != workspace.path ||
            event.header.origin == 'subagent' ||
            (event.header.parentSession ?? '').isNotEmpty ||
            event.followEpoch?.isCurrent == false) {
          interrupt();
          return;
        }
        epoch = event.followEpoch;
        snapshot.complete(event);
        return;
      }
      if (!snapshot.isCompleted || epoch?.isCurrent == false) return;
      if (_firstRequestId == null &&
          (event is UserMessageEvent ||
              event is TurnStartedEvent ||
              event is SessionStatusEvent && event.running)) {
        interrupt();
        return;
      }
      if (!matched.isCompleted && event is SessionLogEvent && matches(event)) {
        matched.complete(true);
      }
    }

    final timeout = _owner._timeout;
    StreamSubscription<DshEvent>? subscription;
    _interrupt = () {
      interrupt();
      unawaited(subscription?.cancel());
    };
    try {
      subscription = _owner._client
          .watch(
            sessionId,
            options: const WatchOptions(
              assistantStream: false,
              includeSyncEvents: true,
            ),
          )
          .listen(
            receive,
            onError: (Object _) => interrupt(),
            onDone: interrupt,
          );
      final baseline = await snapshot.future.timeout(
        timeout,
        onTimeout: () => null,
      );
      _check();
      if (baseline == null || invalid || epoch?.isCurrent == false) {
        throw const DshExecutionException(
          'first-snapshot-unavailable',
          'Cannot verify the session snapshot.',
        );
      }
      if (text == null) {
        _firstSeen = baseline.events.any(matches);
        return;
      }
      if (baseline.hasMore ||
          baseline.activeAttempt != null ||
          baseline.projections.values['running'] == true ||
          baseline.projections.queuedMessages.isNotEmpty ||
          baseline.events.any(
            (e) => e is UserMessageEvent || e is TurnStartedEvent,
          )) {
        throw _root._outOfScope();
      }
      _root._requireWritable('prompt');
      _firstRequestId = requestId;
      _firstReceipt = await _root
          ._queuePrompt(sessionId, text, requestId)
          .timeout(timeout);
      _check();
      final seen = await matched.future.timeout(
        timeout,
        onTimeout: () => false,
      );
      _check();
      _firstSeen = seen && !invalid && epoch?.isCurrent != false;
    } on Object catch (error) {
      _check();
      throw _root._mapError(error);
    } finally {
      _interrupt = null;
      await subscription?.cancel();
    }
  }
}
