/// 远端会话端口的统一租约流入口（session/follow、workspace/follow、job/list、job/follow、观察流）。
part of 'remote_session_port.dart';

/// 可注入的 `partner.session.readRawEvent` RPC 委托（测试桩复用，生产直走隧道）。
typedef RawEventRpc =
    Future<Object?> Function(DshClient client, String sessionId, int seq);

/// 工作台与宿主查询共用的端点常量与受租约管理的流打开逻辑。
extension RemoteSessionPortStreams on RemoteSessionPort {
  static const String kWorkspaceFollowEndpoint = 'workspace/follow';
  static const String kJobListEndpoint = 'job/list';
  static const String kJobFollowEndpoint = 'job/follow';
  static const String kReadRawEventMethod = 'partner.session.readRawEvent';

  /// 当前隧道是否已与宿主协商启用 `smart_compact.v2`。
  bool get compactV2Enabled {
    final Object? carrier = client?.carrier;
    return carrier is RemoteTunnelCarrier && carrier.compactV2Enabled;
  }

  /// 当前隧道是否与服务端协商通过 A5 控制面续命租约。
  bool get supportsLeaseResume {
    final Object? carrier = client?.carrier;
    return carrier is RemoteTunnelCarrier && carrier.supportsLeaseResume;
  }

  /// 按真实 `seq` 单帧直取未截断原始事件（`partner.session.readRawEvent`），并回填本地缓存。
  ///
  /// 走最高前台优先级（`classifyRpcPriority` 自动归入 foreground）；取回后写入
  /// [RemoteSessionCache]，防降级保护会阻止后续断线重连快照用截断版覆盖它。
  Future<SessionLogEvent?> readRawEvent(String sessionId, int seq) async {
    final DshClient? liveClient = client;
    if (liveClient == null) return null;
    final Object? rawResponse;
    if (_rawEventRpc != null) {
      rawResponse = await _rawEventRpc(liveClient, sessionId, seq);
    } else {
      final DshCarrier carrier = liveClient.carrier;
      if (carrier is! RemoteTunnelCarrier) return null;
      rawResponse = await carrier.callPartnerRpc(
        kReadRawEventMethod,
        <String, Object?>{'sessionId': sessionId, 'seq': seq},
      );
    }
    final SessionLogEvent? event = _parseRawEventResponse(rawResponse, seq);
    if (event == null) return null;
    final RemoteSessionCache? localCache = cache;
    if (localCache != null) {
      await localCache.put(
        sessionId,
        event.seq,
        RemoteSessionCache.eventPayload(event),
      );
    }
    return event;
  }

  /// 按 `ToolChatItem.callId` 反查真实的原始事件 `seq`（结果优先取 `ToolResultEvent.seq`，
  /// 而非仅取 `ToolChatItem.seq` 指向的 `tool/call` 序号），调用单帧直取并就地回填。
  Future<SessionLogEvent?> expandToolRawEvent(
    String sessionId,
    ChatTranscript transcript,
    ToolChatItem item, {
    bool preferArguments = false,
  }) async {
    final int? seq = resolveRawEventSeqForTool(
      transcript,
      item,
      preferArguments: preferArguments,
    );
    if (seq == null) return null;
    final SessionLogEvent? event = await readRawEvent(sessionId, seq);
    if (event != null) {
      transcript.apply(event);
    }
    return event;
  }

  /// 从 [ChatTranscript] 的原始事件日志中反查 [ToolChatItem] 对应的真实事件 `seq`。
  static int? resolveRawEventSeqForTool(
    ChatTranscript transcript,
    ToolChatItem item, {
    bool preferArguments = false,
  }) {
    if (!preferArguments) {
      for (final SessionLogEvent event in transcript.events) {
        if (event is ToolResultEvent && event.callId == item.callId) {
          return event.seq;
        }
      }
    }
    for (final SessionLogEvent event in transcript.events) {
      if (event is ToolCallEvent && event.callId == item.callId) {
        return event.seq;
      }
      if (event is AssistantMessageEvent) {
        for (final ToolCallPart call in event.message.toolCalls) {
          if (call.id == item.callId) return event.seq;
        }
      }
    }
    return item.seq;
  }

  static SessionLogEvent? _parseRawEventResponse(
    Object? rawResponse,
    int fallbackSeq,
  ) {
    if (rawResponse is! Map) return null;
    Object? candidate = rawResponse;
    // 兼容解包单层 { event: {...} } 与 session/page 回退路径的双层 { event: { event: {...} } }。
    for (int depth = 0; depth < 2; depth++) {
      if (candidate is Map &&
          candidate['type'] is! String &&
          candidate['event'] is Map) {
        candidate = candidate['event'];
      } else {
        break;
      }
    }
    if (candidate is! Map) return null;
    if (candidate['type'] is! String) return null;
    final Map<String, Object?> normalized = <String, Object?>{
      for (final MapEntry<Object?, Object?> entry in candidate.entries)
        if (entry.key is String) entry.key! as String: entry.value,
    };
    normalized.putIfAbsent('seq', () => fallbackSeq);
    normalized.putIfAbsent(
      'time',
      () => DateTime.now().millisecondsSinceEpoch,
    );
    return SessionLogEvent.fromJson(normalized);
  }

  /// 订阅工作区变更流（`workspace/follow`），纳入前景区统一租约记账（满额可回收后台观察租约）。
  Stream<WorkspaceUpdate> watchWorkspaces() {
    return _openLeasedStream<WorkspaceUpdate>(
      purpose: StreamPurpose.workspaceFollow,
      priority: StreamPriority.foreground,
      sessionId: '',
      endpoint: kWorkspaceFollowEndpoint,
      reclaimBackground: true,
      open: (DshClient liveClient) => liveClient.watchWorkspaces(),
    );
  }

  /// 订阅指定会话的后台任务列表流（`job/list`），纳入前景区统一租约记账。
  Stream<List<JobInfo>> watchJobs(String sessionId) {
    return _openLeasedStream<List<JobInfo>>(
      purpose: StreamPurpose.jobFollow,
      priority: StreamPriority.foreground,
      sessionId: sessionId,
      endpoint: kJobListEndpoint,
      reclaimBackground: true,
      open: (DshClient liveClient) => liveClient.watchJobs(sessionId),
    );
  }

  /// 订阅指定后台任务的实时输出流（`job/follow`），纳入前景区统一租约记账。
  Stream<JobFrame> followJob(String sessionId, String jobId, {int? from}) {
    return _openLeasedStream<JobFrame>(
      purpose: StreamPurpose.jobFollow,
      priority: StreamPriority.foreground,
      sessionId: '$sessionId/$jobId',
      endpoint: kJobFollowEndpoint,
      reclaimBackground: true,
      open: (DshClient liveClient) =>
          liveClient.followJob(sessionId, jobId, from: from),
    );
  }

  /// 为已自行持有观察租约的 [HostSessionObserver] 打开原始观察流，避免端口层二次持租。
  ///
  /// 当宿主已声明 `partnerCapabilities.sync` 能力时返回 null：后台状态与报告改由
  /// `partner.sync` 顶层增量通道承载，50+ 静止任务实现零流槽占用。
  Stream<DshEvent>? openObservedStream(String sessionId) {
    if (partnerCapabilities.sync) return null;
    final DshClient? liveClient = client;
    if (liveClient == null) return null;
    final Stream<DshEvent> source = liveClient.watch(
      sessionId,
      options: RemoteHistoryWindow.buildWatchOptions(
        maxMessages: RemoteSessionPort.kObserveWindowMessages,
        turnWindow: null,
      ),
    );
    repairTraffic.observeFresh++;
    final RemoteSessionCache? localCache = cache;
    return localCache == null
        ? source
        : source.asyncMap(
            (DshEvent event) => _persist(liveClient, localCache, sessionId, event),
          );
  }

  /// 通用受租约管理的非会话跟随流包装：归还租约前先摘除失效监听，避免正常关闭误发 STREAM_RECYCLED。
  Stream<T> _openLeasedStream<T>({
    required StreamPurpose purpose,
    required StreamPriority priority,
    required String sessionId,
    required String endpoint,
    required Stream<T> Function(DshClient liveClient) open,
    bool reclaimBackground = false,
  }) {
    final DshClient? liveClient = client;
    if (liveClient == null) {
      return Stream<T>.error(
        const HostLinkError(
          HostLinkErrorKind.unreachable,
          '电脑还没有连上',
          retryable: true,
        ),
      );
    }
    final int gen = _generation;
    final StreamLease? lease = _leaseLedger.acquire(
      StreamLeaseKey(gen, purpose, sessionId, endpoint),
      priority: priority,
      reclaimBackground: reclaimBackground,
    );
    if (lease == null) {
      _diagnostics.record(
        event: RemoteLogEvent.connect,
        result: priority == StreamPriority.foreground
            ? 'foreground_busy'
            : 'observe_busy',
        reason: 'generation_$gen',
      );
      return Stream<T>.error(
        const HostLinkError(
          HostLinkErrorKind.unreachable,
          '本机同时打开的会话太多，正在等一个空位',
          retryable: true,
          code: 'FOREGROUND_STREAM_BUSY',
        ),
      );
    }
    final StreamLease held = lease;
    final bool isForeground = priority == StreamPriority.foreground;
    late final StreamSubscription<T> subscription;
    late final StreamController<T> controller;
    bool released = false;

    void onGone(StreamLease gone) {
      if (gone != held) return;
      held.removeGoneListener(onGone);
      if (!controller.isClosed) {
        controller.addError(
          const HostLinkError(
            HostLinkErrorKind.unreachable,
            '连接被重建，正在恢复会话',
            retryable: true,
            code: 'STREAM_RECYCLED',
          ),
        );
        unawaited(controller.close());
      }
    }

    void releaseLease() {
      if (released) return;
      released = true;
      // 主动取消或自然结束前先摘除失效监听，绝不把正常释放误报成 STREAM_RECYCLED。
      held.removeGoneListener(onGone);
      if (identical(held.subscription, subscription)) {
        held.subscription = null;
      } else {
        held.detachSubscription(subscription);
      }
      held.release(foreground: isForeground);
      if (isForeground) _leaseLedger.demoteForegroundIfUnused(gen);
    }

    controller = StreamController<T>(
      onCancel: () {
        releaseLease();
        return subscription.cancel();
      },
    );
    subscription = open(liveClient).listen(
      controller.add,
      onError: controller.addError,
      onDone: () {
        releaseLease();
        if (!controller.isClosed) controller.close();
      },
      cancelOnError: false,
    );
    held.addGoneListener(onGone);
    if (identical(held.subscription, null)) {
      held.subscription = subscription;
    } else {
      held.attachSubscription(subscription);
    }
    return controller.stream;
  }

  /// 开一条会话流（前台与后台共用同一套接线，只有额度分区与失败语义不同）。
  _WatchStream? _openSessionStream(
    String sessionId, {
    required StreamPurpose purpose,
    required StreamPriority priority,
    required WatchOptions options,
    bool reclaimBackground = false,
  }) {
    final DshClient? liveClient = client;
    if (liveClient == null) {
      return null;
    }
    final int gen = _generation;
    final String endpoint = RemoteSessionPort.kSessionFollowEndpoint;
    // 同一会话同一端点只留一条租约：复用已存在的观察流时前台必须升槽记账。
    StreamLease? lease = _findSessionLease(gen, sessionId, endpoint);
    if (lease != null) {
      if (priority == StreamPriority.foreground) {
        lease = _leaseLedger.retainAsForeground(
          lease,
          reclaimBackground: reclaimBackground,
        );
      } else {
        lease.retain();
      }
    } else {
      lease = _leaseLedger.acquire(
        StreamLeaseKey(gen, purpose, sessionId, endpoint),
        priority: priority,
        reclaimBackground: reclaimBackground,
      );
    }
    if (lease == null) {
      _diagnostics.record(
        event: RemoteLogEvent.connect,
        result: priority == StreamPriority.foreground
            ? 'foreground_busy'
            : 'observe_busy',
        reason: 'generation_$gen',
      );
      return null;
    }
    final StreamLease held = lease;
    final Stream<DshEvent> source = liveClient.watch(sessionId, options: options);
    final RemoteSessionCache? localCache = cache;
    final Stream<DshEvent> persisted = localCache == null
        ? source
        : source.asyncMap(
            (DshEvent event) => _persist(liveClient, localCache, sessionId, event),
          );
    final bool isForeground = priority == StreamPriority.foreground;
    late final StreamSubscription<DshEvent> subscription;
    late final StreamController<DshEvent> controller;
    bool released = false;

    void onGone(StreamLease gone) {
      if (gone != held) return;
      held.removeGoneListener(onGone);
      if (!controller.isClosed) {
        controller.addError(
          const HostLinkError(
            HostLinkErrorKind.unreachable,
            '连接被重建，正在恢复会话',
            retryable: true,
            code: 'STREAM_RECYCLED',
          ),
        );
        unawaited(controller.close());
      }
    }

    void releaseLease() {
      if (released) return;
      released = true;
      // 主动取消或自然结束前先摘除失效监听，避免正常切换会话误触发 STREAM_RECYCLED。
      held.removeGoneListener(onGone);
      if (identical(held.subscription, subscription)) {
        held.subscription = null;
      } else {
        held.detachSubscription(subscription);
      }
      held.release(foreground: isForeground);
      if (isForeground) _leaseLedger.demoteForegroundIfUnused(gen);
    }

    controller = StreamController<DshEvent>(
      onCancel: () {
        releaseLease();
        return subscription.cancel();
      },
    );
    subscription = persisted.listen(
      controller.add,
      onError: controller.addError,
      onDone: () {
        releaseLease();
        if (!controller.isClosed) controller.close();
      },
      cancelOnError: false,
    );
    held.addGoneListener(onGone);
    if (identical(held.subscription, null)) {
      held.subscription = subscription;
    } else {
      held.attachSubscription(subscription);
    }
    return _WatchStream(controller.stream, held, subscription);
  }

  /// 找同一代里已经为这个会话开着的租约（前台优先，其次后台观察）。
  StreamLease? _findSessionLease(
    int generation,
    String sessionId,
    String endpoint,
  ) {
    for (final StreamPurpose purpose in <StreamPurpose>[
      StreamPurpose.sessionFollow,
      StreamPurpose.observe,
    ]) {
      final StreamLease? lease = _leaseLedger.leaseOf(
        StreamLeaseKey(generation, purpose, sessionId, endpoint),
      );
      if (lease != null && !lease.recycling) return lease;
    }
    return null;
  }
}
