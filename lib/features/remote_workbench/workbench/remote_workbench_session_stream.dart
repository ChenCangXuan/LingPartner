/// 远控工作台会话打开、流式订阅、追尾进度线、后台任务角标与历史翻页逻辑。
part of 'remote_workbench_controller.dart';

/// 会话流与镜像父任务加载操作（与 [RemoteWorkbenchController] 同库共享私有状态）。
extension RemoteWorkbenchSessionStreamOps on RemoteWorkbenchController {
  Future<void> openSession(String sessionId) async {
    final RemoteWorkbenchGateway? gw = _gateway;
    if (gw == null || _disposed) return;
    // 从草稿态切走：草稿里只存在内存里的暂存文件不再需要，清掉（建会话落地前已先解除草稿态）。
    if (_composingNewSession) composer.clearPendingDraftUploads();
    final String? previousSid = _activeSessionId;
    if (previousSid != null && previousSid != sessionId) {
      unawaited(
        TtsReadAloudController.shared
            .stopForSession(previousSid)
            .catchError((Object _, StackTrace _) {}),
      );
    }
    _spokenRemoteSources.clear();
    _liveReadAloudSeq = null;
    _liveReadAloudTurn = null;
    // 单调递增打开代际：每次切会话、重试或并发重入立即使上一代异步路径作废。
    final int epoch = ++_openEpoch;
    _rebuildStreamTimer?.cancel();
    _rebuildStreamTimer = null;
    _cancelStreamNotify();
    _chaseTimeout?.cancel();
    _chaseTimeout = null;
    // 只通过取消旧流订阅由端口层单一同步释放租约，严禁在此手动二次 release 误发 STREAM_RECYCLED。
    final StreamSubscription<DshEvent>? prevSub = _sessionSub;
    _sessionSub = null;
    if (prevSub != null) unawaited(prevSub.cancel());
    _stopJobBadgeWatch(notify: false);
    _unsettledJobIds.clear();
    final RemoteStreamBudgetGateway? currentBudget = budget;

    // 先把追尾线归属钉到目标会话；旧会话的晚到回调此后一律被代际与双守卫挡掉。
    // 此处保留旧转录不置空：快照尚未就绪的极短窗口内继续显示旧内容，
    // 不出现白屏；真正换实例在快照通知里一次完成。
    _view.clear(); // 旧转录暂留屏幕时不能代表新会话。
    _activeSessionId = sessionId;
    _composingNewSession = false;
    _mirrorParentSessionId = null;
    _mirrorParentSessionTitle = null;
    _chasingSessionId = sessionId;
    _streamChasing = true;
    _chaseLineMounted = true;
    _feedbackByMessageId = <String, MessageFeedback>{};
    _loadingMore = false;
    _bannerError = null;
    _receipts.clear();
    _gapNotice = null;
    _streamDetail = null;
    _streamRetryable = true;
    _streamPhase = RemoteStreamPhase.connecting;
    composer.clearEchoes();
    unawaited(composer.refreshPendingSend(sessionId));
    _notify();

    // 快照读与额度申请解耦：本地缓存读（cursor/count/range）只走微任务，
    // 不等待前台流额度。新会话必须换实例，避免旧行按 seq 覆盖串会话。
    final ChatTranscript nextTranscript = ChatTranscript();
    final RemoteSessionCache? cache = currentBudget?.sessionCache;
    final RemoteSessionTranscript? nextScreen =
        cache == null ? null : RemoteSessionTranscript(cache);
    bool hasCachedItems = false;
    if (cache != null && nextScreen != null) {
      final Future<int> countFuture = cache.countOf(sessionId);
      final Future<
        ({
          List<RemoteMessageItem> items,
          bool fromCache,
          int lastSeq,
          bool ready,
        })
      > initialFuture = nextScreen.loadInitial(sessionId);
      final int cachedCount = await countFuture;
      if (!_isCurrentOpen(sessionId, epoch)) return;
      final loaded = await initialFuture;
      if (!_isCurrentOpen(sessionId, epoch)) return;
      if (loaded.items.isNotEmpty) {
        for (final RemoteMessageItem item in loaded.items) {
          nextTranscript.apply(item.event);
        }
        hasCachedItems = true;
      } else if (cachedCount > 0) {
        hasCachedItems = false;
      }
    }

    if (!_isCurrentOpen(sessionId, epoch)) return;
    _transcript = nextTranscript;
    _view.source = nextTranscript;
    _screen = nextScreen;
    _awaitingLiveSnapshot = hasCachedItems;
    _streamPhase = hasCachedItems ? null : RemoteStreamPhase.connecting;
    _notify();
    // 快照已经上屏，额度申请转后台；首屏可交互后才开始等流空位。
    unawaited(_loadMirrorParentInfo(sessionId, epoch));
    unawaited(
      _followAfterSlot(
        gw,
        currentBudget,
        sessionId,
        hasCachedItems,
        epoch: epoch,
      ),
    );
  }

  /// 同宿主重连原地追平：保留当前 `_transcript` 与 `_screen` 绝不闪空，仅重建底层跟随流。
  void _reconnectActiveSessionInPlace(String sessionId) {
    final RemoteWorkbenchGateway? gw = _gateway;
    if (gw == null || _disposed || _activeSessionId != sessionId) return;
    final int epoch = ++_openEpoch;
    _rebuildStreamTimer?.cancel();
    _rebuildStreamTimer = null;
    _cancelStreamNotify();
    _chaseTimeout?.cancel();
    _chaseTimeout = null;
    final StreamSubscription<DshEvent>? prevSub = _sessionSub;
    _sessionSub = null;
    if (prevSub != null) unawaited(prevSub.cancel());
    _stopJobBadgeWatch(notify: false);

    _chasingSessionId = sessionId;
    _streamChasing = true;
    _chaseLineMounted = true;
    _readOnlyReason = null;
    _streamDetail = null;
    _streamRetryable = true;
    _view.clear();
    _view.source = _transcript;
    final bool hasVisibleContent =
        _transcript.items.isNotEmpty || (_screen?.items.isNotEmpty ?? false);
    if (hasVisibleContent) {
      _streamPhase = null;
    }
    _notify();

    unawaited(
      _followAfterSlot(
        gw,
        budget,
        sessionId,
        hasVisibleContent,
        epoch: epoch,
      ),
    );
  }

  bool _isCurrentOpen(String sessionId, int epoch) =>
      !_disposed &&
      _openEpoch == epoch &&
      _activeSessionId == sessionId &&
      _chasingSessionId == sessionId;

  /// 抽屉快照尚未补全时从本机镜像表异步兜底解析父会话，支撑抽屉家庭组。
  Future<void> _loadMirrorParentInfo(String sessionId, int epoch) async {
    try {
      final PartnerDatabase? db =
          AppRuntimeContainer.instance.partnerDataLayer?.partnerDatabase;
      if (db == null) return;
      final HostSessionMirrorStore store = HostSessionMirrorStore(db: db);
      final HostSessionMirrorRow? mirror = await store.mirrorOf(sessionId);
      final String? parentId = mirror?.dispatchedParentId?.trim();
      if (parentId == null || parentId.isEmpty || parentId == sessionId) {
        return;
      }
      final HostSessionMirrorRow? parentMirror = await store.mirrorOf(parentId);
      if (_disposed || _openEpoch != epoch || _activeSessionId != sessionId) {
        return;
      }
      final String title = (parentMirror?.title ?? '').trim();
      _mirrorParentSessionId = parentId;
      _mirrorParentSessionTitle = title.isEmpty ? null : title;
      _notify();
    } on Object {
      // 镜像不可读时静默跳过，不打断会话切换。
    }
  }

  ({String parentId, String parentTitle})? activeParentInfo(String? sid) {
    if (sid == null || sid.isEmpty) return null;
    final RemoteSessionSummary? row = sessionRow(sid);
    String? parentId;
    String? parentTitle;
    if (row != null && row.isDispatchedChild) {
      parentId = row.dispatchedParentId?.trim();
      if (parentId != null && parentId.isNotEmpty) {
        final RemoteSessionSummary? parentRow = sessionRow(parentId);
        parentTitle = (parentRow?.title ?? row.parentTitle)?.trim();
      }
    }
    if ((parentId == null || parentId.isEmpty) &&
        _activeSessionId == sid &&
        _mirrorParentSessionId != null &&
        _mirrorParentSessionId!.isNotEmpty) {
      parentId = _mirrorParentSessionId;
      parentTitle = _mirrorParentSessionTitle;
    }
    if (parentId == null || parentId.isEmpty || parentId == sid) return null;
    final String fallback =
        parentId.length <= 8 ? parentId : parentId.substring(0, 8);
    final String resolvedTitle =
        (parentTitle != null && parentTitle.isNotEmpty)
            ? parentTitle
            : fallback;
    return (parentId: parentId, parentTitle: resolvedTitle);
  }

  Future<void> _followAfterSlot(
    RemoteWorkbenchGateway gw,
    RemoteStreamBudgetGateway? currentBudget,
    String sessionId,
    bool hasCachedItems, {
    required int epoch,
  }) async {
    if (currentBudget != null) {
      final bool ready = await currentBudget.waitForStreamSlot();
      if (!_isCurrentOpen(sessionId, epoch)) return;
      if (!ready) {
        _onStreamError(
          sessionId,
          HostLinkError(
            HostLinkErrorKind.unreachable,
            kForegroundBusyText,
            retryable: true,
            code: kForegroundBusyCode,
          ),
          null,
          epoch: epoch,
        );
        return;
      }
    }
    if (!_isCurrentOpen(sessionId, epoch)) return;
    if (!hasCachedItems) {
      _streamPhase = RemoteStreamPhase.loading;
      _notify();
    }
    _chaseTimeout?.cancel();
    _chaseTimeout = Timer(
      const Duration(seconds: 3),
      () => _finishChasing(sessionId, epoch),
    );
    final modelScope = _syncModelScope(), watch = _ModelFollowCursor();
    _sessionSub = gw.watchSession(sessionId).listen(
      (DshEvent event) {
        if (!_isCurrentOpen(sessionId, epoch)) return;
        final baseline = _modelFrameBaseline(event, watch, modelScope);
        if (baseline == null) return;
        final bool applied = _transcript.apply(event);
        _acceptReportedModel(sessionId, event, baseline);
        _trackJobEvents(event);
        if (event is SessionLogEvent) {
          unawaited(autoReadAloudAfterLiveEvent(event));
        }
        transcriptRevision.value = transcriptRevision.value + 1;
        if (event is SessionSnapshotEvent) {
          _syncScreenFromSnapshot(
            sessionId,
            currentBudget?.sessionCache,
            event,
            epoch: epoch,
          );
        } else if (event is SessionLogEvent) {
          _screen?.ingest(RemoteMessageItem.fromEvent(event));
        }
        composer.sweepEchoes();
        final bool clearedAwaiting = _awaitingLiveSnapshot;
        if (clearedAwaiting) {
          _awaitingLiveSnapshot = false;
        }
        final bool shouldClearPhase =
            _streamPhase == RemoteStreamPhase.loading ||
            _streamPhase == RemoteStreamPhase.connecting ||
            _streamPhase == RemoteStreamPhase.stopping;
        if (shouldClearPhase) {
          _streamPhase = null;
          _streamDetail = null;
        }
        // 首帧之后每一条实时事件都要让页面动起来：状态跃迁立即刷，
        // 逐字增量合并到约 30fps，避免高速吐字时整页重建掉帧。
        if (shouldClearPhase ||
            clearedAwaiting ||
            _isImmediateNotifyEvent(event)) {
          _cancelStreamNotify();
          _notify();
        } else if (applied) {
          _scheduleStreamNotify();
        }
        _finishChasing(sessionId, epoch);
        _syncJobBadgeWatch(gw, sessionId, epoch: epoch);
        if (clearedAwaiting || event is SessionSnapshotEvent) {
          emitMissionUserAction(sessionId, RemoteMissionActionKind.view);
        }
      },
      onError: (Object error, StackTrace stack) =>
          _onStreamError(sessionId, error, stack, epoch: epoch),
    );

    unawaited(_loadFeedback(sessionId, epoch));
    _syncJobBadgeWatch(gw, sessionId, epoch: epoch);
  }

  /// 实时流收到首帧或重连快照时同步推进 `_screen` 基线，防止后续事件误判假缺口。
  void _syncScreenFromSnapshot(
    String sessionId,
    RemoteSessionCache? cache,
    SessionSnapshotEvent event, {
    required int epoch,
  }) {
    final RemoteSessionTranscript? screen = _screen;
    if (screen == null || event.events.isEmpty) return;
    final List<SessionLogEvent> ordered = List<SessionLogEvent>.of(event.events)
      ..sort((SessionLogEvent a, SessionLogEvent b) => a.seq.compareTo(b.seq));
    if (ordered.first.seq <= screen.lastSeq + 1) {
      for (final SessionLogEvent log in ordered) {
        screen.ingest(RemoteMessageItem.fromEvent(log));
      }
      if (!screen.hasGap && _gapNotice != null) _gapNotice = null;
      return;
    }
    if (cache != null) {
      unawaited(
        _resyncScreenFromSnapshot(
          sessionId,
          cache,
          ordered,
          targetLastSeq: ordered.last.seq,
          epoch: epoch,
        ),
      );
    }
  }

  Future<void> _resyncScreenFromSnapshot(
    String sessionId,
    RemoteSessionCache cache,
    List<SessionLogEvent> ordered, {
    required int targetLastSeq,
    required int epoch,
  }) async {
    final source = _transcript;
    bool current() =>
        _isCurrentOpen(sessionId, epoch) && identical(source, _transcript);
    final RemoteSessionTranscript refreshed = RemoteSessionTranscript(cache);
    final loaded = await refreshed.loadInitial(
      sessionId,
      maxSeq: targetLastSeq,
    );
    if (!current()) return;
    if (loaded.lastSeq < targetLastSeq) {
      await cache.putAll(sessionId, <int, Object>{
        for (final SessionLogEvent log in ordered)
          log.seq: RemoteSessionCache.eventPayload(log),
      });
      if (!current()) return;
      await refreshed.loadInitial(sessionId, maxSeq: targetLastSeq);
      if (!current()) return;
    }
    for (final SessionLogEvent later in _transcript.events) {
      if (later.seq > refreshed.lastSeq) {
        refreshed.ingest(RemoteMessageItem.fromEvent(later));
      }
    }
    _screen = refreshed;
    if (!refreshed.hasGap && _gapNotice != null) {
      _gapNotice = null;
      _notify();
    }
  }

  void _trackJobEvents(DshEvent event) {
    if (event is SessionSnapshotEvent) {
      _unsettledJobIds.clear();
      for (final SessionLogEvent log in event.events) {
        _applyJobLogEvent(log);
      }
      return;
    }
    if (event is SessionLogEvent) {
      _applyJobLogEvent(event);
    }
  }

  void _applyJobLogEvent(SessionLogEvent event) {
    if (event.type == 'job/registered') { // endpoint-exempt: 会话日志事件类型，非远程端点
      final Object? rawId = event.data['jobId'] ?? event.data['id'];
      final String id =
          rawId is String && rawId.trim().isNotEmpty ? rawId.trim() : 'seq:${event.seq}';
      _unsettledJobIds.add(id);
    } else if (event.type == 'job/settled') { // endpoint-exempt: 会话日志事件类型，非远程端点
      final Object? rawId = event.data['jobId'] ?? event.data['id'];
      if (rawId is String && rawId.trim().isNotEmpty) {
        _unsettledJobIds.remove(rawId.trim());
      } else {
        _unsettledJobIds.clear();
      }
    }
  }

  bool _shouldWatchJobBadge(String sessionId) {
    if (_unsettledJobIds.isNotEmpty) return true;
    if (_transcript.running) return true;
    return sessionRow(sessionId)?.running ?? false;
  }

  void _syncJobBadgeWatch(
    RemoteWorkbenchGateway gw,
    String sessionId, {
    required int epoch,
  }) {
    if (!_isCurrentOpen(sessionId, epoch)) return;
    if (_shouldWatchJobBadge(sessionId)) {
      if (_jobBadgeSessionId != sessionId) {
        _watchJobBadge(gw, sessionId, epoch: epoch);
      }
      return;
    }
    // 无关联后台任务的静止会话不常驻 job/list 跟随流，避免浪费前景流额度。
    if (_jobBadgeSub != null && (_liveJobCount == null || _liveJobCount == 0)) {
      _stopJobBadgeWatch(notify: true);
    }
  }

  void _stopJobBadgeWatch({required bool notify}) {
    unawaited(_jobBadgeSub?.cancel());
    _jobBadgeSub = null;
    _jobBadgeSessionId = null;
    if (_liveJobCount != null) {
      _liveJobCount = null;
      if (notify) _notify();
    }
  }

  void _finishChasing(String sessionId, int epoch) {
    if (!_isCurrentOpen(sessionId, epoch)) return;
    _chaseTimeout?.cancel();
    _chaseTimeout = null;
    if (!_streamChasing && !_chaseLineMounted) return;
    final bool wasChasing = _streamChasing;
    _streamChasing = false;
    // 只有追尾状态真的变了才刷新：否则每条增量都会顺带整页重建，节流白做。
    if (wasChasing) _notify();
  }

  void onChaseFadeEnded() {
    if (_disposed || _streamChasing) return;
    _chaseLineMounted = false;
    _notify();
  }

  void _watchJobBadge(
    RemoteWorkbenchGateway gw,
    String sessionId, {
    required int epoch,
  }) {
    unawaited(_jobBadgeSub?.cancel());
    _jobBadgeSessionId = sessionId;
    _jobBadgeSub = gw.watchJobs(sessionId).listen(
      (List<JobInfo> jobs) {
        if (!_isCurrentOpen(sessionId, epoch)) return;
        final int live = jobs.where((JobInfo job) => job.live).length;
        if (live == 0 && !_shouldWatchJobBadge(sessionId)) {
          _stopJobBadgeWatch(notify: true);
          return;
        }
        if (_liveJobCount == live) return;
        _liveJobCount = live;
        _notify();
      },
      onError: (Object _, StackTrace _) {
        if (!_isCurrentOpen(sessionId, epoch)) return;
        _jobBadgeSessionId = null;
        if (_liveJobCount == null) return;
        _liveJobCount = null;
        _notify();
      },
    );
  }

  void _onStreamError(
    String sessionId,
    Object error,
    StackTrace? stack, {
    required int epoch,
  }) {
    if (!_isCurrentOpen(sessionId, epoch)) return;
    _awaitingLiveSnapshot = false;
    _finishChasing(sessionId, epoch);
    final bool retryable = error is HostLinkError ? error.retryable : true;
    final String detail = formatRemoteStreamFailure(error);
    if (error is HostLinkError && error.code == kStreamRecycledCode) {
      _scheduleStreamRebuild(sessionId, epoch);
    }
    _streamRetryable = retryable;
    _streamPhase = retryable
        ? RemoteStreamPhase.backoff
        : RemoteStreamPhase.streamBroken;
    _streamDetail = detail;
    _receipts[RemoteFailureSlot.stream] = RemoteFailureReceipt(
      slot: RemoteFailureSlot.stream,
      text: detail,
      retryable: _streamRetryable,
    );
    final RemoteSessionTranscript? screen = _screen;
    if (screen != null && screen.hasGap) {
      _gapNotice = '中间 ${screen.gapTo - screen.gapFrom + 1} 条未取到，点击补全';
    }
    _notify();
  }

  void _scheduleStreamRebuild(String sessionId, int epoch) {
    _rebuildStreamTimer?.cancel();
    _rebuildStreamTimer = Timer(
      RemoteWorkbenchController._kRebuildDelay,
      () {
        if (!_isCurrentOpen(sessionId, epoch)) return;
        unawaited(openSession(sessionId));
      },
    );
  }

  void retryStream() {
    final String? sid = _activeSessionId;
    if (sid != null) {
      unawaited(openSession(sid));
    }
  }

  void cancelConnect() {
    unawaited(
      TtsReadAloudController.shared
          .stopForSession(_activeSessionId)
          .catchError((Object _, StackTrace _) {}),
    );
    _spokenRemoteSources.clear();
    _liveReadAloudSeq = null;
    _liveReadAloudTurn = null;
    _openEpoch++;
    _view.clear();
    _rebuildStreamTimer?.cancel();
    _rebuildStreamTimer = null;
    _cancelStreamNotify();
    _chaseTimeout?.cancel();
    _chaseTimeout = null;
    final StreamSubscription<DshEvent>? sub = _sessionSub;
    _sessionSub = null;
    unawaited(sub?.cancel());
    _stopJobBadgeWatch(notify: false);
    _awaitingLiveSnapshot = false;
    _streamPhase = null;
    _streamDetail = null;
    _notify();
  }

  void fillGap() {
    unawaited(loadMoreHistory());
    _gapNotice = null;
    _notify();
  }

  Future<void> _loadFeedback(String sessionId, int epoch) async {
    final RemoteWorkbenchGateway? gw = _gateway;
    if (gw == null) return;
    try {
      final List<MessageFeedback> list = await gw.listMessageFeedback(
        sessionId,
      );
      if (_disposed || _openEpoch != epoch || _activeSessionId != sessionId) {
        return;
      }
      _feedbackByMessageId = <String, MessageFeedback>{
        for (final MessageFeedback f in list) f.messageId: f,
      };
      _notify();
    } on Object {
      // 忽略反馈列表加载失败，不阻断消息展示。
    }
  }

  /// 进入未发送的新会话草稿态（对齐 dsh-go：未发送首条内容前不在电脑端或列表生成空会话）。
  void startNewSessionDraft({String? initialWorkspaceId}) {
    if (_disposed) return;
    unawaited(
      TtsReadAloudController.shared
          .stopForSession(_activeSessionId)
          .catchError((Object _, StackTrace _) {}),
    );
    _spokenRemoteSources.clear();
    _liveReadAloudSeq = null;
    _liveReadAloudTurn = null;
    // 草稿最后一级兜底：记住刚才那条会话的模型，避免胶囊退回「默认模型」。
    final String? previousSid = _activeSessionId;
    if (previousSid != null) {
      _previousSessionModel =
          _sessionModelOverrides[previousSid] ??
          _transcript.selectedModel ??
          _transcript.projections.nextModel ??
          _transcript.projections.lastUsedModel ??
          _previousSessionModel;
    }
    _draftModelSelection = null;
    // 工作区延续：显式带入优先，其次沿用离开前那条会话所属的工作区；新目录与权限档位一律重置。
    final String? pickedWorkspace =
        (initialWorkspaceId?.trim().isNotEmpty ?? false)
        ? initialWorkspaceId!.trim()
        : previousSid == null
        ? null
        : sessionRow(previousSid)?.workspaceId?.trim();
    _newSessionDraftConfig = RemoteNewSessionDraftConfig(
      workspaceId: (pickedWorkspace?.isNotEmpty ?? false) ? pickedWorkspace : null,
    );
    composer.clearPendingDraftUploads();
    unawaited(ensureModelCatalog());
    unawaited(ensurePermissionCatalog());
    _openEpoch++;
    _rebuildStreamTimer?.cancel();
    _rebuildStreamTimer = null;
    _cancelStreamNotify();
    _chaseTimeout?.cancel();
    _chaseTimeout = null;
    final StreamSubscription<DshEvent>? prevSub = _sessionSub;
    _sessionSub = null;
    if (prevSub != null) unawaited(prevSub.cancel());
    _stopJobBadgeWatch(notify: false);
    _unsettledJobIds.clear();
    _activeSessionId = null;
    _composingNewSession = true;
    _mirrorParentSessionId = null;
    _mirrorParentSessionTitle = null;
    _view.clear();
    _transcript = ChatTranscript();
    _screen = null;
    _streamPhase = null;
    _streamDetail = null;
    _streamRetryable = true;
    _awaitingLiveSnapshot = false;
    _streamChasing = false;
    _chasingSessionId = null;
    _chaseLineMounted = false;
    _feedbackByMessageId = <String, MessageFeedback>{};
    _receipts.clear();
    _gapNotice = null;
    _bannerError = null;
    _loadingMore = false;
    composer.clearEchoes();
    composer.focusRequestRevision.value =
        composer.focusRequestRevision.value + 1;
    _notify();
  }

  /// 在草稿态首次真正发送内容时再向电脑端创建真实会话（并发单飞防重复建空会话）。
  Future<String> materializeNewSession() {
    final String? existing = _activeSessionId;
    if (existing != null && !_composingNewSession) {
      return Future<String>.value(existing);
    }
    final Future<String>? inflight = _creatingNewSession;
    if (inflight != null) return inflight;
    final Future<String> task = _materializeNewSessionImpl();
    _creatingNewSession = task;
    return task.whenComplete(() {
      if (identical(_creatingNewSession, task)) _creatingNewSession = null;
    });
  }

  Future<void> loadMoreHistory() async {
    final RemoteWorkbenchGateway? gw = _gateway;
    final String? sid = _activeSessionId;
    final source = _transcript;
    final int? oldest = source.oldestSeq;
    if (gw == null || sid == null || oldest == null || _loadingMore) return;
    bool current() =>
        !_disposed && _activeSessionId == sid && identical(source, _transcript);
    _loadingMore = true;
    _notify();
    try {
      final HistoryPage page = await gw.loadBefore(sid, beforeSeq: oldest);
      if (!current()) return;
      source.prependHistory(page);
      _loadingMore = false;
      _receipts.remove(RemoteFailureSlot.page);
      _notify();
    } on Object {
      if (!current()) return;
      _loadingMore = false;
      _receipts[RemoteFailureSlot.page] = const RemoteFailureReceipt(
        slot: RemoteFailureSlot.page,
        text: '更早的消息没取到，点重试再试一次',
        retryable: true,
      );
      _notify();
    }
  }
}
