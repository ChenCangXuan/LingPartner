/// 基于真实 [RemoteSessionPort] 与 [DshClient] 的远控工作台网关核心实现。
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:dsh_client/dsh_client.dart';
import 'package:dsh_remote/dsh_remote.dart'
    show
        RemoteDshClient,
        RemoteHost,
        RemoteHostSession,
        RemoteSessionTransfer,
        RemoteTunnelCarrier;
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../../../data/db/host_session_mirror_store.dart';
import '../../../remote/host_link.dart';
import '../../../remote/host_ref.dart';
import '../../../remote/host_session_directory.dart' show HostSessionDirectory;
import '../../../remote/relay_backend_adapter.dart';
import '../../../remote/remote_diagnostics.dart';
import '../../../remote/remote_session_cache.dart';
import '../../../remote/remote_session_port.dart';
import '../../../remote/stream_lease_ledger.dart';
import '../../../worker/dsh_session_port.dart';
import '../../../worker/delivery_selector.dart' show DeliveryPlacement;
import '../../../worker/dsh_execution_port.dart';
import '../../../worker/execution_port.dart';
import '../drawer/remote_drawer_source.dart';
import '../models/remote_session_models.dart';
import '../models/remote_session_summary.dart';
import '../remote_search_access.dart';
import 'dsh_remote_gateway_detail_toolbox.dart';
import 'remote_workbench_gateway.dart';

part 'dsh_remote_workbench_drawer.dart';

/// 基于真实 [RemoteSessionPort] 与 [DshClient] 的远控工作台网关实现。
class DshRemoteWorkbenchGateway
    with DshRemoteGatewayDetailToolboxMixin
    implements
        RemoteWorkbenchGateway,
        RemoteDrawerConnection,
        RemoteDrawerRefreshGateway,
        RemoteStreamBudgetGateway,
        RemoteImageBytesGateway,
        RemoteRawEventGateway,
        RemoteForkAtGateway,
        RemoteRequestIdPromptGateway,
        RemotePlacementGateway,
        AgentPresetSwitcher {
  DshRemoteWorkbenchGateway(this.port, {this.mirrorStore});

  @override
  final RemoteSessionPort port;

  @override
  RemoteDrawerSource? get drawerSource {
    final hostId = connectedHostId?.trim();
    if (hostId == null ||
        hostId.isEmpty ||
        !isConnected ||
        port.state != HostLinkState.connected ||
        remoteDrawerAuthorizationLost(port.lastError)) {
      return null;
    }
    return (
      gateway: this,
      hostId: hostId,
      generation: port.generation,
      accountScope: port.storageScope,
      client: port.client,
    );
  }

  final HostSessionMirrorStore? mirrorStore;
  RemoteDrawerSource? _drawerObservationSource;
  int _drawerObservationRead = 0;
  int _hostListRequest = 0;

  /// 最近一次 [listHosts] 的结果：仅用于把 hostId 反查成可读主机名。
  List<RemoteHost> _knownHosts = const <RemoteHost>[];

  /// 仅供测试与 UI Atlas 调试态覆盖「是否支持会话迁移」能力开关。
  @visibleForTesting
  static bool? debugOverrideCanTransfer;

  /// 本机对置顶集合的即时覆盖。
  ///
  /// 为什么需要：pin/unpin 的 RPC 已回新的置顶集合，而 workspace/follow 的
  /// pinned 帧何时到达由电脑端推送节奏决定；若刷新快于推帧，抽屉会拿着旧
  /// 集合渲染，用户看到「已置顶」提示但图标不变。端点已返回权威集合，直接
  /// 就地覆盖比再等一帧更可靠。null 表示尚无覆盖、以流帧为准。
  Set<String>? _pinnedOverride;

  /// 本机对归档集合的即时覆盖，理由同 [_pinnedOverride]。
  Set<String>? _archivedOverride;

  /// 最近一次装载出的置顶 / 归档集合，作为覆盖集合的基线。
  ///
  /// 覆盖必须从上一份真实集合出发做增删，否则首次操作会把其它已置顶 /
  /// 已归档的会话一起弄丢。
  Set<String> _lastPinned = const <String>{};
  Set<String> _lastArchived = const <String>{};

  @override
  DshClient requireClient() {
    final DshClient? c = port.client;
    if (c == null) {
      throw HostLinkError(HostLinkErrorKind.unreachable, '电脑还没有连上');
    }
    return c;
  }

  @override
  Future<bool> waitForStreamSlot({
    Duration timeout = const Duration(seconds: 3),
  }) => port.waitForForegroundSlot(timeout: timeout);

  @override
  Future<SessionLogEvent?> readRawEvent(String sessionId, int seq) =>
      port.readRawEvent(sessionId, seq);

  @override
  HostLinkState get linkState => port.state;

  @override
  Stream<HostLinkState> get linkStates => port.stateChanges;

  @override
  String get transportPath {
    final DshClient? client = port.client;
    final RemoteHostSession? session = client?.remoteCarrier?.session;
    if (!port.isHostConnected ||
        client == null ||
        session == null ||
        session.isClosed) {
      return '';
    }
    return session.networkDiagnostics?.transportMode?.name ?? '';
  }

  @override
  String? get activeHostId => port.activeHostId;

  /// 只有真连上那台才给 id：布局按它分账，未连接时不写也不读。
  @override
  String? get connectedHostId => port.isHostConnected ? activeHostId : null;

  @override
  String? get activeHostName {
    final String? id = activeHostId;
    if (id == null || id.isEmpty) return null;
    final String? label = port.activeHostLabel?.trim();
    if (label != null && label.isNotEmpty && label != id) return label;
    for (final RemoteHost h in _knownHosts) {
      if (h.id == id) return h.name;
    }
    return null;
  }

  @override
  bool get isConnected => port.isHostConnected && port.client != null;

  @override
  StreamLeaseLedger get leaseLedger => port.leaseLedger;

  @override
  int get streamGeneration => port.generation;

  @override
  RemoteSessionCache? get sessionCache => port.cache;

  @override
  int get leasedStreamCount => port.leaseLedger.totalLeased(port.generation);

  @override
  bool get supportsWorkspaceUpload =>
      port.client?.supportsWorkspaceUpload ?? false;

  @override
  bool get supportsScopedUpload => port.client?.supportsScopedUpload ?? false;

  @override
  bool get supportsAttachmentsList =>
      port.client?.supportsAttachmentsList ?? false;

  @override
  bool get canTransferExport {
    final bool? override = debugOverrideCanTransfer;
    if (override != null) return override;
    final RemoteHostSession? session = hostSession;
    return session != null && RemoteSessionTransfer(session).canExport;
  }

  @override
  List<RemoteLogRecord> get diagnosticRecords => port.diagnostics.records;

  @override
  Future<List<RemoteHost>> listHosts() async {
    final int request = ++_hostListRequest;
    final int generation = port.generation;
    final String scope = port.storageScope;
    final DshClient? client = port.client;
    final List<RemoteHost> hosts = await port.listHosts();
    if (request == _hostListRequest &&
        generation == port.generation &&
        scope == port.storageScope &&
        identical(client, port.client)) {
      _knownHosts = hosts;
    }
    return hosts;
  }

  @override
  Future<void> connectHost(RemoteHost host) async {
    await port.connectHost(HostRef.relay(host.id, name: host.name));
  }

  @override
  Future<void> connectConfiguredHost() async {
    await port.connectConfiguredHost();
  }

  @override
  Future<RemoteNetworkStatus?> inspectNetwork() async {
    final DshClient? c = port.client;
    if (c == null) return null;
    final RemoteRelayBackend helper = RemoteRelayBackend(
      serverUrl: port.settings.serverUrl,
    );
    try {
      return await helper.inspectNetwork(c) ?? helper.networkOf(c);
    } finally {
      unawaited(helper.close());
    }
  }

  @override
  bool reconnectLink() {
    final RemoteTunnelCarrier? carrier = port.client?.remoteCarrier;
    if (carrier == null || carrier.isClosed) return false;
    carrier.reconnect();
    return true;
  }

  @override
  Future<RemoteDrawerSnapshot> loadDrawerSnapshot() => _loadDrawer();

  @override
  Future<RemoteDrawerSnapshot> refreshDrawerSnapshot() =>
      _loadDrawer(force: true);

  @override
  Future<void> loadArchivedSessions() => port.loadArchivedSessions();

  @override
  Future<List<({String sessionId, String snippet})>> searchSessions(
    String query,
  ) => requireClient().searchSessions(query);

  @override
  Future<({List<RemoteSessionSummary> items, bool hasMore})> searchSessionsPage(
    String query,
  ) async {
    final RemoteDrawerSource source = _requireDrawerSource();
    final DshClient client = requireClient();
    final ({List<({String sessionId, String snippet})> items, bool hasMore})
    page;
    try {
      page = await client.searchSessionsPage(query);
    } on Object catch (e) {
      _requireCurrentDrawerSource(source);
      // A structured denial wins even if its message mentions gateway/internal.
      if (remoteSearchAuthorizationLost(e)) rethrow;
      // 宿主没开 FTS 索引时上游回 gateway/internal 且带 "session search is
      // disabled"；转成可识别能力缺失，让搜索页降级为本地结果。
      final String text = e.toString().toLowerCase();
      if (text.contains('search is disabled') ||
          text.contains('gateway/internal')) {
        throw const RemoteSearchCapabilityMissingException('gateway/internal');
      }
      rethrow;
    }
    _requireCurrentDrawerSource(source);
    // 搜索命中只有 sessionId + snippet，没有标题、时间与父子血缘；补齐完整行并拦截子代理。
    final List<SessionSummary> rawSessions = await port.listSessions();
    _requireCurrentDrawerSource(source);
    final Set<String> knownSubagentIds = <String>{
      for (final SessionSummary s in rawSessions)
        if (s.isSubagent) s.sessionId,
    };
    final List<SessionSummary> knownList = <SessionSummary>[
      for (final SessionSummary s in rawSessions)
        if (!s.isSubagent) s,
    ];
    final Map<String, SessionSummary> known = <String, SessionSummary>{
      for (final SessionSummary s in knownList) s.sessionId: s,
    };
    final lineage = await loadSearchMirrorLineage(
      mirrorStore: mirrorStore,
      hostId: source.hostId,
      knownList: knownList,
      known: known,
      lookupIds: page.items.map(
        (({String sessionId, String snippet}) hit) => hit.sessionId,
      ),
    );
    _requireCurrentDrawerSource(source);
    knownSubagentIds.addAll(lineage.subagentSessionIds);
    return (
      items: <RemoteSessionSummary>[
        for (final ({String sessionId, String snippet}) hit in page.items)
          if (!knownSubagentIds.contains(hit.sessionId))
            if (known[hit.sessionId] case final SessionSummary s)
              RemoteSessionSummary.project(
                s,
                dispatchedParentId: lineage.parentBySession[hit.sessionId],
                parentTitle: lineage.parentTitleBySession[hit.sessionId],
              ).copyWith(snippet: hit.snippet)
            else
              RemoteSessionSummary(
                sessionId: hit.sessionId,
                title:
                    '会话 ${hit.sessionId.substring(0, hit.sessionId.length < 8 ? hit.sessionId.length : 8)}',
                updatedAt: DateTime.fromMillisecondsSinceEpoch(0),
                running: false,
                blank: false,
                snippet: hit.snippet,
                dispatchedParentId: lineage.parentBySession[hit.sessionId],
                parentTitle: lineage.parentTitleBySession[hit.sessionId],
              ),
      ],
      hasMore: page.hasMore,
    );
  }

  @override
  Future<void> renameWorkspace(String workspaceId, String title) async {
    await requireClient().renameWorkspace(workspaceId, title);
  }

  @override
  Future<void> deleteWorkspace(String workspaceId) async {
    await requireClient().deleteWorkspace(workspaceId);
  }

  @override
  Future<SessionCreated> createSession({
    String? cwd,
    String? workspaceId,
    String? agentPreset,
  }) => requireClient().createSession(
    cwd: cwd,
    workspaceId: workspaceId,
    agentPreset: agentPreset,
  );

  @override
  Future<Workspace> createWorkspace(String path) async {
    final ({Workspace workspace, bool created}) result = await requireClient()
        .createWorkspace(path);
    return result.workspace;
  }

  @override
  Future<DirectoryListing> listDirectory([String? path]) =>
      requireClient().listDirectory(path);

  @override
  Future<List<AgentPresetInfo>> listAgentPresets() =>
      requireClient().listAgentPresets();

  @override
  Future<RemotePermissionCatalog> permissionPresets() async {
    final result = await requireClient().permissionPresets();
    return RemotePermissionCatalog(
      options: <RemotePermissionOption>[
        for (final option in result.options)
          RemotePermissionOption(
            value: option.value,
            name: option.name,
            description: option.description,
          ),
      ],
      defaultPreset: result.defaultPreset,
    );
  }

  @override
  Future<void> setPermissionPreset(String sessionId, String preset) async {
    await requireClient().setPermissionPreset(sessionId, preset);
  }

  @override
  Future<ModelCatalog> listModels() => requireClient().listModels();

  @override
  Future<ModelSelection> setModel(
    String sessionId, {
    required String provider,
    required String model,
    String? reasoningEffort,
  }) => requireClient().setModel(
    sessionId,
    provider: provider,
    model: model,
    reasoningEffort: reasoningEffort,
  );

  @override
  Future<void> renameSession(String sessionId, String title) async {
    await requireClient().renameSession(sessionId, title);
  }

  @override
  Future<String> forkSession(String sessionId, {int? atSeq}) =>
      requireClient().forkSession(sessionId, atSeq: atSeq);

  @override
  Future<ForkOutcome> forkAt(
    String sessionId,
    int atSeq, {
    String? sourceTitle,
    bool bumpTitle = true,
  }) => requireClient().forkAt(
    sessionId,
    atSeq,
    sourceTitle: sourceTitle,
    bumpTitle: bumpTitle,
  );

  @override
  Future<void> archiveSession(String sessionId) async {
    final RemoteDrawerSource source = _requireDrawerSource();
    _scopeDrawerObservations(source);
    await requireClient().archiveSession(sessionId);
    _requireCurrentDrawerSource(source);
    _archivedOverride = <String>{..._currentArchived(), sessionId};
    _pinnedOverride = <String>{..._currentPinned()}..remove(sessionId);
  }

  @override
  Future<void> unarchiveSession(String sessionId) async {
    final RemoteDrawerSource source = _requireDrawerSource();
    _scopeDrawerObservations(source);
    await requireClient().unarchiveSession(sessionId);
    _requireCurrentDrawerSource(source);
    _archivedOverride = <String>{..._currentArchived()}..remove(sessionId);
  }

  Set<String> _currentPinned() => _pinnedOverride ?? _lastPinned;

  Set<String> _currentArchived() => _archivedOverride ?? _lastArchived;

  @override
  Future<void> pinSession(String sessionId) async {
    final RemoteDrawerSource source = _requireDrawerSource();
    _scopeDrawerObservations(source);
    final List<String> pinned = await requireClient().pinSession(sessionId);
    _requireCurrentDrawerSource(source);
    _pinnedOverride = pinned.toSet();
    _lastPinned = _pinnedOverride!;
  }

  @override
  Future<void> unpinSession(String sessionId) async {
    final RemoteDrawerSource source = _requireDrawerSource();
    _scopeDrawerObservations(source);
    final List<String> pinned = await requireClient().unpinSession(sessionId);
    _requireCurrentDrawerSource(source);
    _pinnedOverride = pinned.toSet();
    _lastPinned = _pinnedOverride!;
  }

  @override
  Stream<DshEvent> watchSession(String sessionId) =>
      port.watchFirstScreen(sessionId);

  @override
  Future<HistoryPage> loadBefore(
    String sessionId, {
    required int beforeSeq,
    int maxMessages = 20,
  }) => port.loadBefore(
    sessionId,
    beforeSeq: beforeSeq,
    maxMessages: maxMessages,
  );

  @override
  Future<String> prompt(
    String sessionId,
    String text, {
    List<PromptImage> images = const <PromptImage>[],
    PromptMode mode = PromptMode.queue,
  }) => requireClient().prompt(sessionId, text, images: images, mode: mode);

  @override
  Future<String> promptWithRequestId(
    String sessionId,
    String text, {
    required String requestId,
    List<PromptImage> images = const <PromptImage>[],
    PromptMode mode = PromptMode.queue,
  }) => requireClient().prompt(
    sessionId,
    text,
    images: images,
    requestId: requestId,
    mode: mode,
  );

  @override
  Future<DeliveryPlacement> inspectPromptPlacement(
    String sessionId,
    String requestId,
  ) async {
    final client = requireClient();
    final inspected = await DshWorkerSessionPort.fromClient(client)
        .inspectPlacement(sessionId, requestId);
    return inspected.placement;
  }

  @override
  Future<void> cancel(String sessionId) async {
    final DshClient client = requireClient();
    await client.cancel(sessionId);
    final bool settled = await DshWorkerSessionPort.fromClient(client)
        .awaitIdle(sessionId, timeout: const Duration(seconds: 10));
    if (!settled) {
      throw StateError('停止尚未确认，不能当作已经停下');
    }
    final LookupResult truth = await DshExecutionPort.fromClient(client)
        .lookup(ActionKey(sessionId: sessionId));
    if (!truth.provenStopped) {
      throw StateError(
        truth.verdict == LookupVerdict.stillActive
            ? '原生回合、队列、工具或子会话仍在运行'
            : '无法确认电脑端已经停下',
      );
    }
  }

  @override
  Future<Uint8List?> loadImageBytes(
    String sessionId,
    ImageAttachment image,
  ) async {
    // 老宿主没有 `session/attachment`：直接返回 null，气泡退回文件胶囊，
    // 不把「这台电脑取不回图」升级成一条报错。
    final DshClient client = requireClient();
    if (!client.supportsEndpoint('session/attachment')) return null;
    try {
      final ({ImageAttachment attachment, Uint8List bytes}) result =
          await client.attachment(sessionId, image);
      return result.bytes;
    } on Object {
      return null;
    }
  }

  @override
  Future<void> updateQueuedPrompt(
    String sessionId,
    String itemId, {
    String? editText,
    bool remove = false,
    bool steer = false,
  }) => requireClient().updateQueue(
    sessionId,
    itemId,
    editText: editText,
    remove: remove,
    steer: steer,
  );

  @override
  Future<CommandResult> executeCommand(String sessionId, String line) =>
      requireClient().executeCommand(sessionId, line);

  @override
  Future<List<RemoteSlashCommand>> listCommands(String sessionId) async {
    final DshClient client = requireClient();
    final Object? raw = await client.rpc.call(
      'commands/list',
      <String, Object?>{'agentId': sessionId},
    );
    final List<Object?> items;
    if (raw is List<Object?>) {
      items = raw;
    } else if (raw is Map && raw['commands'] is List<Object?>) {
      items = raw['commands'] as List<Object?>;
    } else {
      return const <RemoteSlashCommand>[];
    }
    final List<RemoteSlashCommand> out = <RemoteSlashCommand>[];
    for (final Object? entry in items) {
      if (entry is! Map) continue;
      final Object? nameObj = entry['name'] ?? entry['id'];
      if (nameObj is! String || nameObj.trim().isEmpty) continue;
      final Object? descObj = entry['description'] ?? entry['summary'];
      out.add(
        RemoteSlashCommand(
          name: nameObj.trim(),
          description: descObj is String ? descObj.trim() : null,
        ),
      );
    }
    return out;
  }

  @override
  Future<List<FileReferenceCandidate>> fileReferences(
    String sessionId,
    String query,
  ) => requireClient().fileReferences(sessionId, query);

  @override
  Future<WorkspaceUploadedFile> uploadWorkspaceFile(
    String sessionId,
    Uint8List bytes, {
    required String name,
    String? placement,
    String? ownerId,
    void Function(int sentBytes, int totalBytes)? onProgress,
  }) => requireClient().uploadWorkspaceFile(
    sessionId,
    bytes,
    name: name,
    placement: placement,
    ownerId: ownerId,
    onProgress: onProgress,
  );

  @override
  Future<void> respondApproval(
    ApprovalRequest request,
    ApprovalDecision decision,
  ) => requireClient().respondApproval(request, decision);

  @override
  Future<void> answerQuestion(
    UserQuestionRequest request,
    List<QuestionAnswer> answers,
  ) => requireClient().answerQuestion(request, answers);

  @override
  Future<void> rejectQuestion(UserQuestionRequest request) =>
      requireClient().rejectQuestion(request);

  @override
  Future<List<MessageFeedback>> listMessageFeedback(String sessionId) =>
      requireClient().listMessageFeedback(sessionId);

  @override
  Future<MessageFeedback> putMessageFeedback(
    String sessionId,
    String messageId,
    FeedbackRating rating, {
    required String? ifVersion,
  }) => requireClient().putMessageFeedback(
    sessionId,
    messageId,
    rating,
    ifVersion: ifVersion,
  );

  @override
  Future<void> deleteMessageFeedback(
    String sessionId,
    String messageId, {
    required String ifVersion,
  }) => requireClient().deleteMessageFeedback(
    sessionId,
    messageId,
    ifVersion: ifVersion,
  );
}
