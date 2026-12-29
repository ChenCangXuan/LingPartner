/// 远控工作台网关的详情、工具箱、目标、子代理、插件与迁移扩展实现，及镜像血缘补齐辅助。
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:dsh_client/dsh_client.dart';
import 'package:dsh_remote/dsh_remote.dart'
    show
        RemoteDshClient,
        RemoteDshWeb,
        RemoteDshWebGrant,
        RemoteHost,
        RemoteHostSession,
        RemoteSessionTransfer,
        SessionExport,
        SessionTransferData;

import '../../../app/runtime/app_runtime_container.dart';
import '../../../data/db/databases.dart';
import '../../../data/db/host_session_mirror_store.dart';
import '../../../remote/host_link.dart';
import '../../../remote/remote_session_port.dart';
import '../models/remote_session_models.dart';
import 'remote_workbench_gateway.dart';

HostSessionMirrorStore? _resolveMirrorStore(HostSessionMirrorStore? injected) {
  if (injected != null) return injected;
  final PartnerDatabase? db =
      AppRuntimeContainer.instance.partnerDataLayer?.partnerDatabase;
  return db == null ? null : HostSessionMirrorStore(db: db);
}

/// 合并本地镜像表的父子派发血缘、换壳交接链、父标题与会话标题兜底（单批查库，缺库时静默降级）。
Future<
  ({
    Map<String, String> parentBySession,
    Map<String, String> parentTitleBySession,
    Map<String, String> handoffForward,
    Map<String, String> mirrorTitleBySession,
    Set<String> subagentSessionIds,
  })
>
loadDrawerMirrorLineage({
  required HostSessionMirrorStore? mirrorStore,
  String? hostId,
  required List<SessionSummary> visible,
  required List<Workspace> workspaces,
  required Set<String> archived,
  Map<String, String> liveDispatchParents = const <String, String>{},
  Map<String, String> liveHandoffs = const <String, String>{},
}) async {
  final Map<String, String> parentBySession = <String, String>{};
  final Map<String, String> parentTitleBySession = <String, String>{};
  final Map<String, String> handoffForwardMap = <String, String>{
    ...liveHandoffs,
  };
  final Map<String, String> mirrorTitleMap = <String, String>{};
  final Set<String> subagentIds = <String>{};
  final Map<String, String> mergedMirrorParents = <String, String>{
    ...liveDispatchParents,
  };
  final Map<String, String> workspaceBySession = <String, String>{
    for (final Workspace w in workspaces)
      for (final String sid in w.sessionIds) sid: w.workspaceId,
  };
  try {
    final HostSessionMirrorStore? store = _resolveMirrorStore(mirrorStore);
    if (store != null && visible.isNotEmpty) {
      final Map<String, HostSessionMirrorRow> mirrors = await store
          .mirrorsByIds(visible.map((SessionSummary s) => s.sessionId), hostId: hostId);
      for (final MapEntry<String, HostSessionMirrorRow> e in mirrors.entries) {
        if (e.value.isSubagent == 1) subagentIds.add(e.key);
      }
      final Map<String, String> handoffForward =
          await store.handoffForwardMap(hostId: hostId);
      handoffForwardMap.addAll(handoffForward);
      for (final MapEntry<String, HostSessionMirrorRow> e in mirrors.entries) {
        final String? p = e.value.dispatchedParentId?.trim();
        if (p != null && p.isNotEmpty && e.value.isSubagent != 1) {
          mergedMirrorParents.putIfAbsent(e.key, () => p);
        }
      }
      for (final MapEntry<String, HostSessionMirrorRow> e in mirrors.entries) {
        if (e.value.title.trim().isNotEmpty) {
          mirrorTitleMap[e.key] = e.value.title.trim();
        }
      }
    }
    if (visible.isNotEmpty &&
        (mergedMirrorParents.isNotEmpty || handoffForwardMap.isNotEmpty)) {
      final ({
        Map<String, String> parentBySession,
        Map<String, String> parentTitleBySession,
      }) resolved = resolveRemoteLineageWithHandoffs(
        sessions: visible,
        mirrorParentBySession: mergedMirrorParents,
        mirrorTitleBySession: mirrorTitleMap,
        handoffForward: handoffForwardMap,
        archivedSessionIds: archived,
        workspaceBySession: workspaceBySession,
      );
      parentBySession.addAll(resolved.parentBySession);
      parentTitleBySession.addAll(resolved.parentTitleBySession);
      final Set<String> missingParentTitles = <String>{
        for (final MapEntry<String, String> entry in parentBySession.entries)
          if (!parentTitleBySession.containsKey(entry.key)) entry.value,
      };
      if (store != null && missingParentTitles.isNotEmpty) {
        final Map<String, HostSessionMirrorRow> parentMirrors = await store
            .mirrorsByIds(missingParentTitles, hostId: hostId);
        for (final MapEntry<String, String> entry in parentBySession.entries) {
          if (parentTitleBySession.containsKey(entry.key)) continue;
          final String title = (parentMirrors[entry.value]?.title ?? '').trim();
          if (title.isNotEmpty) {
            parentTitleBySession[entry.key] = title;
          }
        }
      }
    }
  } on Object {
    // 镜像不可读时仍保留实时派发映射，不退化平铺。
    if (visible.isNotEmpty && mergedMirrorParents.isNotEmpty) {
      final resolved = resolveRemoteLineageWithHandoffs(
        sessions: visible,
        mirrorParentBySession: mergedMirrorParents,
        mirrorTitleBySession: mirrorTitleMap,
        handoffForward: handoffForwardMap,
        archivedSessionIds: archived,
        workspaceBySession: workspaceBySession,
      );
      parentBySession.addAll(resolved.parentBySession);
      parentTitleBySession.addAll(resolved.parentTitleBySession);
    }
  }
  return (
    parentBySession: parentBySession,
    parentTitleBySession: parentTitleBySession,
    handoffForward: handoffForwardMap,
    mirrorTitleBySession: mirrorTitleMap,
    subagentSessionIds: subagentIds,
  );
}

/// 搜索结果命中集合补齐父子血缘与父任务来源标题。
Future<
  ({
    Map<String, String> parentBySession,
    Map<String, String> parentTitleBySession,
    Set<String> subagentSessionIds,
  })
>
loadSearchMirrorLineage({
  required HostSessionMirrorStore? mirrorStore,
  String? hostId,
  required List<SessionSummary> knownList,
  required Map<String, SessionSummary> known,
  required Iterable<String> lookupIds,
}) async {
  final Map<String, String> parentBySession = <String, String>{};
  final Map<String, String> parentTitleBySession = <String, String>{};
  final Set<String> subagentIds = <String>{};
  try {
    final HostSessionMirrorStore? store = _resolveMirrorStore(mirrorStore);
    final Set<String> idSet = lookupIds.toSet();
    if (store != null && idSet.isNotEmpty) {
      final Map<String, HostSessionMirrorRow> mirrors = await store
          .mirrorsByIds(idSet, hostId: hostId);
      for (final MapEntry<String, HostSessionMirrorRow> e in mirrors.entries) {
        if (e.value.isSubagent == 1) subagentIds.add(e.key);
      }
      final Map<String, String> handoffForward =
          await store.handoffForwardMap(hostId: hostId);
      final Map<String, String> mirrorParents = <String, String>{
        for (final MapEntry<String, HostSessionMirrorRow> e in mirrors.entries)
          if ((e.value.dispatchedParentId ?? '').trim().isNotEmpty)
            e.key: e.value.dispatchedParentId!.trim(),
      };
      final Map<String, String> mirrorTitles = <String, String>{
        for (final MapEntry<String, HostSessionMirrorRow> e in mirrors.entries)
          if (e.value.title.trim().isNotEmpty) e.key: e.value.title.trim(),
      };
      final ({
        Map<String, String> parentBySession,
        Map<String, String> parentTitleBySession,
      }) resolved = resolveRemoteLineageWithHandoffs(
        sessions: knownList,
        mirrorParentBySession: mirrorParents,
        mirrorTitleBySession: mirrorTitles,
        handoffForward: handoffForward,
      );
      parentBySession.addAll(resolved.parentBySession);
      parentTitleBySession.addAll(resolved.parentTitleBySession);
      for (final MapEntry<String, String> e in mirrorParents.entries) {
        parentBySession.putIfAbsent(e.key, () => e.value);
      }
      final Set<String> missingParents = <String>{
        for (final MapEntry<String, String> entry in parentBySession.entries)
          if (!parentTitleBySession.containsKey(entry.key)) entry.value,
      };
      if (missingParents.isNotEmpty) {
        final Map<String, HostSessionMirrorRow> parentMirrors = await store
            .mirrorsByIds(missingParents, hostId: hostId);
        for (final MapEntry<String, String> entry in parentBySession.entries) {
          if (parentTitleBySession.containsKey(entry.key)) continue;
          final String title =
              (known[entry.value]?.title ??
                      parentMirrors[entry.value]?.title ??
                      '')
                  .trim();
          if (title.isNotEmpty) parentTitleBySession[entry.key] = title;
        }
      }
    }
  } on Object {
    // 镜像不可读时按无父来源退化，不影响搜索结果展示。
  }
  return (
    parentBySession: parentBySession,
    parentTitleBySession: parentTitleBySession,
    subagentSessionIds: subagentIds,
  );
}

/// V1.6-W5 扩展能力实现：会话详情、工作区文件、目标、子代理、后台任务、定时任务、插件、模型商与迁移。
mixin DshRemoteGatewayDetailToolboxMixin
    implements RemoteWorkbenchGateway, AgentPresetSwitcher {
  RemoteSessionPort get port;

  DshClient requireClient();

  RemoteHostSession? get hostSession => port.client?.remoteCarrier?.session;

  @override
  bool get canChangeGoal => port.client?.canChangeGoal ?? false;

  @override
  bool get canOpenDshWeb {
    final RemoteHostSession? session = hostSession;
    return session != null && RemoteDshWeb(session).supported;
  }

  @override
  Future<SessionProjections?> loadSessionProjections(String sessionId) =>
      requireClient().projections(sessionId);

  @override
  Future<DshWorkspaceListing> listWorkspaceFiles(
    String sessionId, [
    String path = '.',
  ]) => requireClient().listWorkspace(sessionId, path.isEmpty ? '.' : path);

  @override
  Future<DshWorkspaceText> readWorkspaceText(
    String sessionId,
    String path, {
    int offset = 1,
    int limit = 400,
  }) => requireClient().readWorkspaceText(
    sessionId,
    path,
    offset: offset,
    limit: limit,
  );

  @override
  Future<DshFileStat> statWorkspaceFile(String sessionId, String path) =>
      requireClient().statFile(sessionId, path);

  @override
  Future<({Uint8List pdf, List<String> missingFonts})> renderOfficePdf(
    String sessionId,
    String path,
  ) => requireClient().renderOfficePdf(sessionId, path);

  @override
  Future<GoalView> createGoal(
    String sessionId,
    String objective, {
    int? maxGoalRounds,
  }) async {
    final GoalRef ref = await requireClient().createGoal(
      sessionId,
      objective,
      maxGoalRounds: maxGoalRounds,
    );
    return GoalView(
      projection: GoalProjection(
        goal: GoalSnapshot(
          id: ref.id,
          revision: ref.revision,
          objective: objective.trim(),
          phase: GoalPhase.active,
          maxGoalRounds: maxGoalRounds ?? 0,
        ),
      ),
      activation: GoalActivation.armed,
    );
  }

  @override
  Future<GoalView> editGoal(
    String sessionId,
    GoalRef ref, {
    String? objective,
    int? maxGoalRounds,
  }) => requireClient().editGoal(
    sessionId,
    ref,
    objective: objective,
    maxGoalRounds: maxGoalRounds,
  );

  @override
  Future<GoalView> pauseGoal(String sessionId, GoalRef ref) =>
      requireClient().pauseGoal(sessionId, ref);

  @override
  Future<GoalView> resumeGoal(String sessionId, GoalRef ref) =>
      requireClient().resumeGoal(sessionId, ref);

  @override
  Future<GoalView> completeGoal(String sessionId, GoalRef ref) =>
      requireClient().completeGoal(sessionId, ref);

  @override
  Future<GoalRef> clearGoal(String sessionId, GoalRef ref) =>
      requireClient().clearGoal(sessionId, ref);

  @override
  Future<List<SubagentCatalogEntry>> listSubagents(String sessionId) async {
    final DshClient client = requireClient();
    final SessionProjections? proj = await client
        .projections(sessionId)
        .catchError((Object _) => null);
    final List<SubagentCatalogEntry>? fromProj = proj?.subagentCatalog;
    if (fromProj != null && fromProj.isNotEmpty) return fromProj;
    try {
      final Object? raw = await client.rpc.call(
        'subagents/list',
        <String, Object?>{'parentSessionId': sessionId},
      );
      if (raw is List) return SubagentCatalogEntry.listFrom(raw);
      if (raw is Map && raw['subagents'] is List) {
        return SubagentCatalogEntry.listFrom(raw['subagents']);
      }
      if (raw is Map && raw['items'] is List) {
        return SubagentCatalogEntry.listFrom(raw['items']);
      }
    } on Object {
      // 忽略子列表读取失败，回退至空列表。
    }
    return fromProj ?? const <SubagentCatalogEntry>[];
  }

  @override
  Future<String> promptSubagent(SubagentAddress route, String text) =>
      requireClient().promptSubagent(route, text);

  @override
  Future<void> interruptSubagent(SubagentAddress route) =>
      requireClient().interruptSubagent(route);

  @override
  Stream<List<JobInfo>> watchJobs(String sessionId) =>
      port.watchJobs(sessionId);

  @override
  Stream<JobFrame> followJob(String sessionId, String jobId, {int? from}) =>
      port.followJob(sessionId, jobId, from: from);

  @override
  Future<List<ScheduleTask>> scheduleCatalog() =>
      requireClient().scheduleCatalog();

  @override
  Future<ScheduleHistory> scheduleHistory(
    ScheduleTask task, {
    int limit = 20,
    String? before,
  }) => requireClient().scheduleHistory(task, limit: limit, before: before);

  @override
  Future<ScheduleUpdate> updateSchedule(
    ScheduleTask task, {
    String? title,
    String? prompt,
  }) => requireClient().updateSchedule(task, title: title, prompt: prompt);

  @override
  Future<bool> deleteSchedule(ScheduleTask task) =>
      requireClient().deleteSchedule(task);

  @override
  Future<List<SkillInfo>> listSkills(String sessionId) =>
      requireClient().listSkills(sessionId);

  @override
  Future<AgentPresetDocument> readAgentPreset(String id) =>
      requireClient().readAgentPreset(id);

  @override
  Future<void> setDefaultAgentPreset(String id) =>
      requireClient().setDefaultAgentPreset(id);

  @override
  Future<String> selectAgentPreset(String sessionId, String preset) =>
      requireClient().selectAgentPreset(sessionId, preset);

  @override
  Future<List<PluginBundle>> listBundles() => requireClient().listBundles();

  @override
  Future<List<PluginEntry>> listPlugins() => requireClient().listPlugins();

  @override
  Future<PluginInventory> pluginInventory() =>
      requireClient().pluginInventory();

  @override
  Future<PluginOperationResult> setBundleEnabled(String name, bool enabled) =>
      requireClient().setBundleEnabled(name, enabled);

  @override
  Future<PluginOperationResult> setPluginEnabled(
    String entryId,
    bool enabled,
  ) => requireClient().setPluginEnabled(entryId, enabled);

  @override
  Future<List<({String id, String name})>> listProviders() =>
      requireClient().listProviders();

  @override
  Future<List<ConfigurableProvider>> listConfigurableProviders() =>
      requireClient().listConfigurableProviders();

  @override
  Future<Map<String, CredentialStatus>> describeCredentials(
    List<String> refs,
  ) => requireClient().describeCredentials(refs);

  @override
  Future<void> setProviderKey(
    String apiKey, {
    String ref = 'DEEPSEEK_API_KEY',
  }) => requireClient().setProviderKey(apiKey, ref: ref);

  @override
  Future<void> clearProviderKey({String ref = 'DEEPSEEK_API_KEY'}) =>
      requireClient().clearProviderKey(ref: ref);

  @override
  Future<SettingsDescription> describeSettings() =>
      requireClient().describeSettings();

  @override
  Future<SettingsSection> mutateSettings(
    String ns,
    List<SettingsOp> ops, {
    int? expectedRevision,
  }) => requireClient().mutateSettings(
    ns,
    ops,
    expectedRevision: expectedRevision,
  );

  @override
  Future<Uri> openDshWebUrl() async {
    final RemoteHostSession? session = hostSession;
    if (session == null) {
      throw HostLinkError(HostLinkErrorKind.unreachable, '电脑还没有连上');
    }
    final RemoteDshWeb web = RemoteDshWeb(session);
    if (!web.supported) {
      throw HostLinkError(HostLinkErrorKind.unreachable, '当前电脑不支持浏览器直达');
    }
    final RemoteDshWebGrant grant = await web.open();
    return grant.url;
  }

  @override
  Future<SessionTransferData?> exportSessionSnapshot(String sessionId) async {
    final RemoteHostSession? session = hostSession;
    if (session == null) return null;
    final RemoteSessionTransfer transfer = RemoteSessionTransfer(session);
    if (!transfer.canExport) return null;
    final SessionExport exp = await transfer.openExport(sessionId: sessionId);
    try {
      if (exp.sessions.isEmpty) return null;
      return await transfer.readSession(exp, exp.sessions.first);
    } finally {
      unawaited(transfer.closeExport(exp).catchError((Object _) {}));
    }
  }

  @override
  Future<String> transferTranscriptToHost({
    required RemoteHost targetHost,
    required String title,
    required String summaryPrompt,
    String? workspacePath,
  }) async {
    await connectHost(targetHost);
    final SessionCreated created = await createSession(cwd: workspacePath);
    if (title.trim().isNotEmpty) {
      await renameSession(
        created.sessionId,
        title.trim(),
      ).catchError((Object _) {});
    }
    await prompt(created.sessionId, summaryPrompt);
    return created.sessionId;
  }

  @override
  Future<SessionAttachmentsResult> listSessionAttachments(String sessionId) =>
      requireClient().listSessionAttachments(sessionId);

  @override
  Future<void> removeSessionAttachment(String sessionId, String path) async {
    final DshClient client = requireClient();
    if (!client.supportsAttachmentsRemove) return;
    await client.removeSessionAttachment(sessionId, path);
  }

  @override
  bool get supportsDraftAttachmentRevoke =>
      port.client?.supportsAttachmentsRevoke ?? false;

  @override
  Future<AttachmentRevokeOutcome> revokeDraftAttachment({
    required String sessionId,
    required String path,
    required String ownerId,
    required String sha256,
  }) => requireClient().revokeDraftAttachment(
    sessionId: sessionId,
    path: path,
    ownerId: ownerId,
    sha256: sha256,
  );

  @override
  Future<int> markAttachmentsSent({
    required String sessionId,
    required List<String> paths,
  }) => requireClient().markAttachmentsSent(
    sessionId: sessionId,
    paths: paths,
  );
}
