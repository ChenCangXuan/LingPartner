/// 远控工作台模型闭环：目录缓存与预热、当前模型真源、切模型回执与本机记忆。
///
/// 与 [RemoteWorkbenchController] 同库共享私有状态，故作为 controller 的 part。
part of 'remote_workbench_controller.dart';

/// 流式增量帧合并窗口：约 32ms，既跟手又不让每个字都重建整页。
const Duration _kStreamNotifyInterval = Duration(milliseconds: 32);

typedef _ModelLink = ({
  RemoteWorkbenchGateway? gateway,
  RemoteSessionPort? port,
  DshClient? client,
  int? generation,
  String? host,
  bool connected,
});

/// 每次 UI watch 独占：同一底层 follow 重开时可以有新的权威首帧。
class _ModelFollowCursor {
  SessionFollowEpoch? acceptedFollow;
  bool acceptedTimeline = false;
}

/// 模型目录、当前模型、切模型回执、建会话落地与流式刷新节流。
extension RemoteWorkbenchModelStateOps on RemoteWorkbenchController {
  /// 当前会话已见到的最大事件序号（无事件时返回 0）。
  int latestTranscriptSeq() {
    int best = _transcript.newestSeq ?? 0;
    for (final SessionLogEvent event in _transcript.events) {
      if (event.seq > best) best = event.seq;
    }
    for (final ChatItem item in _transcript.items) {
      final int seq = switch (item) {
        UserChatItem(:final int seq) => seq,
        AssistantChatItem(:final int? seq) => seq ?? 0,
        ToolChatItem(:final int? seq) => seq ?? 0,
        NoticeChatItem(:final int seq) => seq,
      };
      if (seq > best) best = seq;
    }
    return best;
  }

  /// 已缓存的电脑端模型目录；还没预拉到时为 null。
  ModelCatalog? get modelCatalog {
    _syncModelScope();
    return _modelCatalog;
  }

  /// 当前生效的模型选择。
  ///
  /// 草稿态：本次手选 → 这台电脑上次选用 → 电脑端目录默认 → 上一条会话的模型。
  /// 普通会话：本会话乐观/已确认选择 → 转录里的最新模型事件 → 电脑端投影
  /// （下一个 / 上次使用）→ 目录默认 → 这台电脑上次选用。
  ModelSelection? effectiveModelSelection() {
    _syncModelScope();
    final String? sid = _activeSessionId;
    if (sid == null) {
      return _draftModelSelection ??
          _lastUsedModelForHost() ??
          _modelCatalog?.defaultSelection ??
          _previousSessionModel;
    }
    return _queuedModels[sid] ??
        _sessionModelOverrides[sid] ??
        _transcript.selectedModel ??
        _transcript.projections.nextModel ??
        _transcript.projections.lastUsedModel ??
        _modelCatalog?.defaultSelection;
  }

  /// 未发送新建草稿的当前配置（工作区 / 新目录 / 权限档位）。
  RemoteNewSessionDraftConfig get newSessionDraftConfig =>
      _newSessionDraftConfig;

  /// 已缓存的电脑端权限档位目录；还没预拉到时为 null（草稿页据此不出权限胶囊）。
  RemotePermissionCatalog? get permissionCatalog => _permissionCatalog;

  /// 改草稿配置：只动本地状态并通知界面，**绝不向电脑端建会话**。
  void updateNewSessionDraftConfig({
    String? workspaceId,
    String? customPath,
    String? permissionPreset,
    bool resetWorkspace = false,
    bool resetCustomPath = false,
    bool resetPermission = false,
  }) {
    RemoteNewSessionDraftConfig next = _newSessionDraftConfig;
    final String? ws = workspaceId?.trim();
    final String? path = customPath?.trim();
    final String? permission = permissionPreset?.trim();
    if (resetWorkspace || (ws != null && ws.isNotEmpty)) {
      next = next.copyWith(
        workspaceId: resetWorkspace ? null : ws,
        clearCustomPath: !resetWorkspace,
      );
    }
    if (resetCustomPath || (path != null && path.isNotEmpty)) {
      next = next.copyWith(
        customPath: resetCustomPath ? null : path,
        clearWorkspace: !resetCustomPath,
      );
    }
    if (resetPermission || (permission != null && permission.isNotEmpty)) {
      next = next.copyWith(
        permissionPreset: permission,
        clearPermission: resetPermission,
      );
    }
    if (identical(next, _newSessionDraftConfig)) return;
    _newSessionDraftConfig = next;
    _notify();
  }

  /// 取权限档位目录：优先用连接就绪时预拉的缓存，[force] 为真或没有缓存时才拉。
  Future<RemotePermissionCatalog?> ensurePermissionCatalog({
    bool force = false,
  }) async {
    final RemoteWorkbenchGateway? gw = _gateway;
    if (gw == null || !gw.isConnected) return null;
    if (!identical(_permissionCatalogGateway, gw)) {
      _permissionCatalogGateway = gw;
      _permissionCatalog = null;
      _permissionCatalogLoading = false;
    }
    if (!force && _permissionCatalog != null) return _permissionCatalog;
    if (_permissionCatalogLoading) return _permissionCatalog;
    _permissionCatalogLoading = true;
    try {
      final RemotePermissionCatalog catalog = await gw.permissionPresets();
      if (_disposed || !identical(_gateway, gw)) return null;
      _permissionCatalog = catalog;
      _notify();
      return catalog;
    } on Object {
      return _permissionCatalog;
    } finally {
      _permissionCatalogLoading = false;
    }
  }

  _ModelLink _readModelLink() {
    final gw = _gateway;
    final port = gw is DshRemoteWorkbenchGateway ? gw.port : null;
    return (
      gateway: gw,
      port: port,
      client: port?.client,
      generation: port?.generation,
      host: gw?.connectedHostId ?? gw?.activeHostId,
      connected: gw?.isConnected ?? false,
    );
  }

  // 同一电脑及同一会话也会静默换线。直接读取端口真值，不等界面或链路事件。
  int _syncModelScope() {
    final next = _readModelLink();
    final old = _modelLink;
    if (old != null &&
        identical(next.gateway, old.gateway) &&
        identical(next.port, old.port) &&
        identical(next.client, old.client) &&
        next.generation == old.generation &&
        next.host == old.host &&
        next.connected == old.connected) {
      return _modelScope;
    }
    _modelLink = next;
    if (old != null &&
        (next.host != old.host || !identical(next.port, old.port))) {
      _draftModelSelection = null;
      _previousSessionModel = null;
    }
    _invalidateModelWork();
    return _modelScope;
  }

  void _invalidateModelWork() {
    _modelScope++;
    _modelCatalog = null;
    _catalogRequest = null;
    _modelChanges.clear();
    _queuedModels.clear();
    _sessionModelOverrides.clear();
  }

  /// 换网关或换电脑时，模型与权限目录均按原路径重置。
  void resetCatalogCaches() {
    _modelLink = _readModelLink();
    _invalidateModelWork();
    _permissionCatalog = null;
    _permissionCatalogGateway = null;
    _permissionCatalogLoading = false;
    _draftModelSelection = null;
    _previousSessionModel = null;
  }

  /// 模型选择器判定「当前选中」用同一份真源。
  ModelSelection? currentModelSelection() => effectiveModelSelection();

  String modelPillLabel() {
    final ModelSelection? selection = effectiveModelSelection();
    if (selection == null) return '默认模型';
    return formatRemoteModelPillLabel(selection);
  }

  String? currentModelId() => effectiveModelSelection()?.model;

  /// 取模型目录：优先用连接就绪时预拉的缓存，[force] 为真或没有缓存时才拉。
  Future<ModelCatalog?> ensureModelCatalog({bool force = false}) async {
    final scope = _syncModelScope();
    final gw = _gateway;
    if (gw == null || !gw.isConnected) return null;
    if (!force && _modelCatalog != null) return _modelCatalog;
    final pending = _catalogRequest;
    if (pending != null) return pending;
    bool valid() => !_disposed && _syncModelScope() == scope;
    Future<ModelCatalog?> fetch() async {
      try {
        final catalog = await gw.listModels();
        if (!valid()) return null;
        _modelCatalog = catalog;
        _notify();
        return catalog;
      } on Object {
        return valid() ? _modelCatalog : null;
      }
    }

    // 胶囊和预热共享在途读取；旧连接迟到时不清掉新连接自己的请求。
    final request = _catalogRequest = fetch();
    try {
      return await request;
    } finally {
      if (identical(_catalogRequest, request)) _catalogRequest = null;
    }
  }

  /// 仅在真提交时递增页面的操作号；重开后取消仍应收到上一请求的结果。
  Object get modelPickerScope =>
      (this, _syncModelScope(), _openEpoch, _activeSessionId);

  /// 切模型：草稿态只落本地，真实会话先乐观上屏再向电脑端确认，失败回滚。
  Future<({bool ok, String message, ModelSelection? selected})> selectModel(
    ModelSelection selection,
  ) async {
    final scope = _syncModelScope();
    final String hostId = _hostKeyForMemory();
    final String? sid = _activeSessionId;
    if (sid == null) {
      // 草稿态电脑端还没有会话：先记在本机，建会话时一并带过去。
      _draftModelSelection = selection;
      _rememberModelForHost(hostId, selection);
      _notify();
      return (
        ok: true,
        message: '已切到「${formatRemoteModelPillLabel(selection)}」',
        selected: selection,
      );
    }
    final gw = _gateway;
    if (gw == null || !gw.isConnected) {
      return (
        ok: false,
        message: '电脑还没连上，先连上再切模型',
        selected: effectiveModelSelection(),
      );
    }
    bool valid() =>
        !_disposed &&
        _syncModelScope() == scope &&
        hostId == _hostKeyForMemory();
    final expired = (ok: false, message: '连接已变化，请重新选择', selected: null);
    // 同一会话按操作顺序向电脑提交；别的会话和新连接不用等。
    final waiting = _modelChanges[sid];
    final done = Completer<void>();
    _modelChanges[sid] = done.future;
    try {
      if (waiting != null) {
        _queuedModels[sid] = selection;
        _notify();
        await waiting;
        if (!valid()) return expired;
        if (identical(_modelChanges[sid], done.future)) {
          _queuedModels.remove(sid);
        }
      }
      if (!valid()) return expired;
      final previous = _sessionModelOverrides[sid];
      _sessionModelOverrides[sid] = selection;
      _notify();
      try {
        if (!valid()) return expired;
        final confirmed = await gw.setModel(
          sid,
          provider: selection.provider,
          model: selection.model,
          reasoningEffort: selection.reasoningEffort,
        );
        if (!valid()) return expired;
        // 如在等待期间收到新一代选模事件，事件已接管本会话真值。
        if (identical(_sessionModelOverrides[sid], selection)) {
          _sessionModelOverrides[sid] = confirmed;
          _rememberModelForHost(hostId, confirmed);
          _notify();
        } else if (_activeSessionId == sid &&
            !_sameModelSelection(
              effectiveModelSelection() ?? confirmed,
              confirmed,
            )) {
          return (
            ok: false,
            message: '电脑上的模型已变化',
            selected: effectiveModelSelection(),
          );
        }
        if (identical(_modelChanges[sid], done.future)) {
          unawaited(ensureModelCatalog(force: true));
        }
        return (
          ok: true,
          message: '已切到「${formatRemoteModelPillLabel(confirmed)}」',
          selected: confirmed,
        );
      } on Object {
        if (!valid()) return expired;
        if (identical(_sessionModelOverrides[sid], selection)) {
          if (previous != null) {
            _sessionModelOverrides[sid] = previous;
          } else {
            _sessionModelOverrides.remove(sid);
          }
          _notify();
        }
        return (
          ok: false,
          message: '模型没切过去，稍后再试',
          selected: effectiveModelSelection(),
        );
      }
    } finally {
      if (identical(_modelChanges[sid], done.future)) _modelChanges.remove(sid);
      done.complete();
    }
  }

  // null 表示在转录、屏幕缓存和本机记忆之前拒绝这条帧。
  ({int cursor, bool reset})? _modelFrameBaseline(
    DshEvent event,
    _ModelFollowCursor watch,
    int scope,
  ) {
    final cursor = _transcript.cursor;
    if (event is ModelSelectedEvent) {
      if (_syncModelScope() != scope || event.seq <= cursor) return null;
    }
    if (event is! SessionSnapshotEvent) {
      if (event is SessionLogEvent && event.seq > cursor) {
        watch.acceptedTimeline = true;
      }
      return (cursor: cursor, reset: false);
    }

    final follow = event.followEpoch;
    if (_syncModelScope() != scope ||
        event.sessionId != _activeSessionId ||
        (follow != null && !follow.isCurrent)) {
      return null;
    }
    final reset = event.cursor < cursor;
    final first = follow == null
        ? !watch.acceptedTimeline
        : !identical(follow, watch.acceptedFollow);
    if (reset && (event.isResync || !first)) return null;
    watch.acceptedTimeline = true;
    watch.acceptedFollow = follow ?? watch.acceptedFollow;
    if (!reset) return (cursor: cursor, reset: false);

    // 全量首帧是新的时间线；旧消息、流式草稿与可见性都不能沿用。
    final sid = event.sessionId;
    _transcript = ChatTranscript();
    _view
      ..clear()
      ..source = _transcript;
    _loadingMore = false;
    _gapNotice = null;
    _receipts.remove(RemoteFailureSlot.page);
    if (!_modelChanges.containsKey(sid)) _sessionModelOverrides.remove(sid);
    final cache = budget?.sessionCache;
    _screen = cache != null && event.events.isEmpty
        ? RemoteSessionTranscript(cache)
        : null;
    if (cache != null && event.events.isNotEmpty) {
      final ordered = event.events.toList()
        ..sort((a, b) => a.seq.compareTo(b.seq));
      unawaited(
        _resyncScreenFromSnapshot(
          sid,
          cache,
          ordered,
          targetLastSeq: ordered.last.seq,
          epoch: _openEpoch,
        ),
      );
    }
    return (cursor: -1, reset: true);
  }

  /// 正常跟随和断线重连（只下发快照）都能让电脑确认的更新接管。
  void _acceptReportedModel(
    String sid,
    DshEvent event,
    ({int cursor, bool reset}) baseline,
  ) {
    final selection = switch (event) {
      ModelSelectedEvent() => event.selection,
      SessionSnapshotEvent()
          when baseline.reset || event.cursor > baseline.cursor =>
        _transcript.selectedModel,
      _ => null,
    };
    if (selection == null) return;
    // 刚建会话的初始快照可能早于首次选模请求，不能撤下在途选择。
    if (event is SessionSnapshotEvent &&
        baseline.cursor < 0 &&
        _modelChanges.containsKey(sid)) {
      return;
    }
    _sessionModelOverrides.remove(sid);
    _rememberModelForHost(_hostKeyForMemory(), selection);
  }

  /// 这台电脑的标识：优先真正连上的那台，其次最近连过的那台。
  String _hostKeyForMemory() {
    final RemoteWorkbenchGateway? gw = _gateway;
    if (gw is DshRemoteWorkbenchGateway) {
      return remoteStorageHostKey(
        gw.port.storageScope,
        temporary: gw.port.isStorageScopeTemporary,
      );
    }
    final String? id =
        gw?.connectedHostId ?? gw?.activeHostId ?? _lastConnectedHostId;
    return (id ?? '').trim();
  }

  ModelSelection? _lastUsedModelForHost() {
    final String id = _hostKeyForMemory();
    if (id.isEmpty) return null;
    return _lastUsedModelByHost[id];
  }

  /// 记住这台电脑最近一次选用或确认的模型；同值不重复写盘。
  void _rememberModelForHost(String hostId, ModelSelection selection) {
    final String key = hostId.trim();
    if (key.isEmpty) return;
    final ModelSelection? existing = _lastUsedModelByHost[key];
    if (existing != null && _sameModelSelection(existing, selection)) return;
    _lastUsedModelByHost[key] = selection;
    unawaited(_lastModelStore.write(key, selection));
  }

  bool _sameModelSelection(ModelSelection a, ModelSelection b) =>
      a.provider == b.provider &&
      a.model == b.model &&
      (a.reasoningEffort ?? '') == (b.reasoningEffort ?? '');

  /// 启动时把本机记住的上次模型读回内存；内存里已有的不覆盖。
  Future<void> _hydrateLastModels() async {
    try {
      final Map<String, ModelSelection> stored = await _lastModelStore
          .readAll();
      if (_disposed || stored.isEmpty) return;
      bool changed = false;
      for (final MapEntry<String, ModelSelection> entry in stored.entries) {
        if (_lastUsedModelByHost.containsKey(entry.key)) continue;
        _lastUsedModelByHost[entry.key] = entry.value;
        changed = true;
      }
      if (changed) _notify();
    } on Object {
      // 读不到本机记忆就按没有记录处理，界面回落到目录默认。
    }
  }

  /// 流式增量帧合并：一个窗口内多次变更只重建一次。
  void _scheduleStreamNotify() {
    if (_disposed || _streamNotifyTimer != null) return;
    _streamNotifyTimer = Timer(_kStreamNotifyInterval, () {
      _streamNotifyTimer = null;
      if (_disposed) return;
      _notify();
    });
  }

  /// 撤掉还没触发的合并定时器；立即刷新前必须调，避免同一帧重建两次。
  void _cancelStreamNotify() {
    _streamNotifyTimer?.cancel();
    _streamNotifyTimer = null;
  }

  /// 需要立刻刷新的状态跃迁事件：它们改的是「这条会话在做什么」。
  bool _isImmediateNotifyEvent(DshEvent event) => switch (event) {
    SessionSnapshotEvent() ||
    TurnStartedEvent() ||
    TurnEndedEvent() ||
    UserMessageEvent() ||
    ModelSelectedEvent() ||
    ApprovalRequestedEvent() ||
    UserQuestionRequestedEvent() ||
    HostRequestCancelledEvent() ||
    SessionStatusEvent() ||
    TitleChangedEvent() => true,
    _ => false,
  };
  String currentHostLabel() {
    final RemoteWorkbenchGateway? gw = _gateway;
    if (gw?.activeHostName != null && gw!.activeHostName!.isNotEmpty) {
      return gw.activeHostName!;
    }
    final String? id = gw?.activeHostId;
    if (id != null && id.isNotEmpty) {
      for (final RemoteHost h in _hosts) {
        if (h.id == id) return h.name;
      }
      return id;
    }
    return '未选定电脑';
  }

  String pathPillText() {
    final String badge = formatRemotePathBadge(_transportPath);
    final Duration? rtt = _networkStatus?.roundTripTime;
    if (badge == '未测量' || rtt == null) return badge;
    return '$badge · ${rtt.inMilliseconds}ms';
  }

  String statusWord(bool connected) {
    if (connected) return '已连接';
    return _connecting ? '正在连接' : '未连接';
  }

  Future<String> _materializeNewSessionImpl() async {
    final scope = _syncModelScope();
    final RemoteWorkbenchGateway? gw = _gateway;
    if (gw == null || !gw.isConnected) {
      throw HostLinkError(HostLinkErrorKind.unreachable, '电脑还没有连上');
    }
    // 建会话前先定住要带过去的模型：草稿里手选的优先，其次这台电脑上次用的。
    final ModelSelection? targetModel =
        _draftModelSelection ?? _lastUsedModelForHost();
    final String hostId = _hostKeyForMemory();
    bool sameSource() =>
        !_disposed &&
        _syncModelScope() == scope &&
        hostId == _hostKeyForMemory();
    void checkSource() {
      if (!sameSource()) {
        throw HostLinkError(HostLinkErrorKind.unreachable, '连接已变化，请重新发送');
      }
    }

    final String? pickedPreset = composer
        .draftOf(kRemoteNewSessionDraftKey)
        .agentPreset
        ?.trim();
    final RemoteNewSessionDraftConfig draft = _newSessionDraftConfig;
    String? resolvedWorkspaceId = draft.workspaceId;
    String? cwd;
    final String customPath = (draft.customPath ?? '').trim();
    if (customPath.isNotEmpty) {
      // 只在电脑端登记成功后才建会话：没有工作区归属的会话在列表里找不回来，
      // 宁可让用户重选目录，也不留一条没有归属的会话。
      try {
        resolvedWorkspaceId = (await gw.createWorkspace(customPath))
            .workspaceId;
      } on Object {
        if (sameSource()) {
          _receipts[RemoteFailureSlot.send] = RemoteFailureReceipt(
            slot: RemoteFailureSlot.send,
            text: '这个目录没能登记成工作区，换个目录或稍后重试',
            retryable: true,
          );
          _notify();
        }
        // 界面只给用户看的话；具体原因留在电脑端日志里，不把异常拼进正文。
        throw HostLinkError(HostLinkErrorKind.unreachable, '这个目录没能登记成工作区');
      }
    }
    checkSource();
    final SessionCreated created;
    try {
      created = await gw.createSession(
        workspaceId: resolvedWorkspaceId,
        cwd: cwd,
        agentPreset: (pickedPreset != null && pickedPreset.isNotEmpty)
            ? pickedPreset
            : null,
      );
    } on Object catch (e) {
      if (sameSource()) {
        _receipts[RemoteFailureSlot.send] = RemoteFailureReceipt(
          slot: RemoteFailureSlot.send,
          text: '没能新建会话，${formatRemoteStreamFailure(e)}',
          retryable: true,
        );
        _notify();
      }
      rethrow;
    }
    checkSource();
    composer.migrateDraft(
      fromSessionId: kRemoteNewSessionDraftKey,
      toSessionId: created.sessionId,
      agentPresetOverride: created.agentPreset,
    );
    _composingNewSession = false;
    _draftModelSelection = null;
    // 权限与模型同步与开流并行；同步失败只影响这条会话的配置，不拦首条消息。
    final String permission = (draft.permissionPreset ?? '').trim();
    final Future<void> permissionSync = permission.isEmpty
        ? Future<void>.value()
        : _applyPermissionToNewSession(gw, created.sessionId, permission);
    // openSession 在首个 await 前切到新会话。首发复用同一提交队列，
    // 不能让旧预设的迟到回执覆盖用户随后手选的值。
    final opening = openSession(created.sessionId);
    checkSource();
    final modelSync =
        targetModel != null && _activeSessionId == created.sessionId
        ? selectModel(targetModel)
        : null;
    await opening;
    await permissionSync;
    await modelSync;
    checkSource();
    unawaited(refreshDrawerAndNetwork());
    return created.sessionId;
  }

  /// 建会话后把草稿里选好的权限档位应用到新会话；失败不阻断首条消息。
  Future<void> _applyPermissionToNewSession(
    RemoteWorkbenchGateway gw,
    String sessionId,
    String preset,
  ) async {
    try {
      await gw.setPermissionPreset(sessionId, preset);
    } on Object {
      // 电脑端没接住这次权限档位：会话照建、首条消息照发。
    }
  }
}
