/// 远控工作台白名单常量与按需探测的扩展网关能力接口。
library;

import 'dart:typed_data';

import 'package:dsh_client/dsh_client.dart';
import 'package:dsh_remote/dsh_remote.dart'
    show RemoteHost, SessionTransferData;

import '../../../remote/host_link.dart';
import '../../../remote/relay_models.dart' show RemoteNetworkStatus;
import '../../../remote/remote_diagnostics.dart';
import '../../../remote/remote_session_cache.dart';
import '../../../remote/stream_lease_ledger.dart';
import '../../../worker/delivery_selector.dart' show DeliveryPlacement;
import '../models/remote_session_models.dart';
import '../models/remote_session_summary.dart';

/// 远控工作台窄接口：生产路径直连 RemoteSessionPort 与 [DshClient]，测试可注入假实现。
abstract class RemoteWorkbenchGateway {
  HostLinkState get linkState;
  Stream<HostLinkState> get linkStates;
  String get transportPath;
  String? get activeHostId;

  /// 已连接主机 id：抽屉的工作区布局（折叠记忆 + 用户顺序）按它分账。
  ///
  /// 与 [activeHostId] 分开而不是改它的语义——后者在未连接/过渡期会回落本地设置
  /// 或空串，那是未读水位、控制器与新建弹窗依赖的口径；布局必须只认「真正连上的
  /// 那一台」，换电脑才不会串味。默认实现沿用 [activeHostId]，实现类可覆写。
  String? get connectedHostId => activeHostId;

  String? get activeHostName;
  bool get isConnected;
  bool get supportsWorkspaceUpload;
  bool get supportsScopedUpload => false;
  bool get supportsAttachmentsList => false;
  List<RemoteLogRecord> get diagnosticRecords;

  Future<List<RemoteHost>> listHosts();
  Future<void> connectHost(RemoteHost host);
  Future<void> connectConfiguredHost();
  Future<RemoteNetworkStatus?> inspectNetwork();
  bool reconnectLink();

  Future<RemoteDrawerSnapshot> loadDrawerSnapshot();

  /// 按需从电脑端拉取已归档会话并合入会话目录；默认空实现供旧网关与测试替身兼容。
  Future<void> loadArchivedSessions() async {}

  Future<List<({String sessionId, String snippet})>> searchSessions(
    String query,
  );

  /// 搜索增强（任务书 §3）：宿主未开索引时抛
  /// [RemoteSearchCapabilityMissingException]，页面据此只给本地结果。
  ///
  /// 默认实现基于 [searchSessions] 转发，既有假实现无需改动即可编译；
  /// 生产实现在 `DshRemoteWorkbenchGateway` 覆写以带出 `hasMore` 与能力缺失。
  Future<({List<RemoteSessionSummary> items, bool hasMore})> searchSessionsPage(
    String query,
  ) async {
    final List<({String sessionId, String snippet})> hits = await searchSessions(
      query,
    );
    return (
      items: <RemoteSessionSummary>[
        for (final ({String sessionId, String snippet}) h in hits)
          RemoteSessionSummary(
            sessionId: h.sessionId,
            title:
                '会话 ${h.sessionId.substring(0, h.sessionId.length < 8 ? h.sessionId.length : 8)}',
            updatedAt: DateTime.fromMillisecondsSinceEpoch(0),
            running: false,
            blank: false,
            snippet: h.snippet,
          ),
      ],
      hasMore: false,
    );
  }

  Future<SessionCreated> createSession({
    String? cwd,
    String? workspaceId,
    String? agentPreset,
  });
  Future<Workspace> createWorkspace(String path);

  /// 重命名工作区（`workspace/rename`，上游白名单内）。
  Future<void> renameWorkspace(String workspaceId, String title) async {}

  /// 删除工作区登记（`workspace/delete`）。**只移除登记，不删电脑上的目录**。
  Future<void> deleteWorkspace(String workspaceId) async {}

  Future<DirectoryListing> listDirectory([String? path]);
  Future<List<AgentPresetInfo>> listAgentPresets();
  Future<RemotePermissionCatalog> permissionPresets();
  Future<void> setPermissionPreset(String sessionId, String preset);
  Future<ModelCatalog> listModels();
  Future<ModelSelection> setModel(
    String sessionId, {
    required String provider,
    required String model,
    String? reasoningEffort,
  });

  Future<void> renameSession(String sessionId, String title);
  Future<String> forkSession(String sessionId, {int? atSeq});
  Future<void> archiveSession(String sessionId);
  Future<void> unarchiveSession(String sessionId);
  Future<void> pinSession(String sessionId);
  Future<void> unpinSession(String sessionId);

  Stream<DshEvent> watchSession(String sessionId);
  Future<HistoryPage> loadBefore(
    String sessionId, {
    required int beforeSeq,
    int maxMessages = 20,
  });

  Future<String> prompt(
    String sessionId,
    String text, {
    List<PromptImage> images = const <PromptImage>[],
    PromptMode mode = PromptMode.queue,
  });
  Future<void> cancel(String sessionId);
  Future<void> updateQueuedPrompt(
    String sessionId,
    String itemId, {
    String? editText,
    bool remove = false,
    bool steer = false,
  });
  Future<CommandResult> executeCommand(String sessionId, String line);
  Future<List<RemoteSlashCommand>> listCommands(String sessionId);
  Future<List<FileReferenceCandidate>> fileReferences(
    String sessionId,
    String query,
  );
  Future<WorkspaceUploadedFile> uploadWorkspaceFile(
    String sessionId,
    Uint8List bytes, {
    required String name,
    String? placement,
    String? ownerId,
    void Function(int sentBytes, int totalBytes)? onProgress,
  });

  /// 查询当前会话已挂装的只读传入素材列表（契约 08 §8.21）。
  Future<SessionAttachmentsResult> listSessionAttachments(
    String sessionId,
  ) async => SessionAttachmentsResult(
    sessionId: sessionId,
    items: const <SessionAttachmentItem>[],
  );

  /// 移除当前会话专属上传桶中的单个文件（草稿移除未发出的预上传附件时调用）。
  Future<void> removeSessionAttachment(String sessionId, String path) async {}

  /// 这台电脑能否按归属凭证撤销一项还没发出的上传。
  bool get supportsDraftAttachmentRevoke => false;

  /// 撤销一项还没发出的上传，并给出电脑端的判定。
  Future<AttachmentRevokeOutcome> revokeDraftAttachment({
    required String sessionId,
    required String path,
    required String ownerId,
    required String sha256,
  }) async => const AttachmentRevokeOutcome(
    removed: false,
    reason: 'unsupported',
  );

  /// 告诉电脑这些上传已经随消息发出，之后任何迟到的撤销都不得删它们。
  Future<int> markAttachmentsSent({
    required String sessionId,
    required List<String> paths,
  }) async => 0;

  Future<void> respondApproval(
    ApprovalRequest request,
    ApprovalDecision decision,
  );
  Future<void> answerQuestion(
    UserQuestionRequest request,
    List<QuestionAnswer> answers,
  );
  Future<void> rejectQuestion(UserQuestionRequest request);

  Future<List<MessageFeedback>> listMessageFeedback(String sessionId);
  Future<MessageFeedback> putMessageFeedback(
    String sessionId,
    String messageId,
    FeedbackRating rating, {
    required String? ifVersion,
  });
  Future<void> deleteMessageFeedback(
    String sessionId,
    String messageId, {
    required String ifVersion,
  });

  // ── V1.6-W5 扩展能力（会话详情 / 后台任务 / 电脑工具箱 / 导出与转移）──
  bool get canChangeGoal;
  bool get canOpenDshWeb;
  bool get canTransferExport;

  Future<SessionProjections?> loadSessionProjections(String sessionId);
  Future<DshWorkspaceListing> listWorkspaceFiles(
    String sessionId, [
    String path = '.',
  ]);
  Future<DshWorkspaceText> readWorkspaceText(
    String sessionId,
    String path, {
    int offset = 1,
    int limit = 400,
  });
  Future<DshFileStat> statWorkspaceFile(String sessionId, String path);
  Future<({Uint8List pdf, List<String> missingFonts})> renderOfficePdf(
    String sessionId,
    String path,
  );

  Future<GoalView> createGoal(
    String sessionId,
    String objective, {
    int? maxGoalRounds,
  });
  Future<GoalView> editGoal(
    String sessionId,
    GoalRef ref, {
    String? objective,
    int? maxGoalRounds,
  });
  Future<GoalView> pauseGoal(String sessionId, GoalRef ref);
  Future<GoalView> resumeGoal(String sessionId, GoalRef ref);
  Future<GoalView> completeGoal(String sessionId, GoalRef ref);
  Future<GoalRef> clearGoal(String sessionId, GoalRef ref);

  Future<List<SubagentCatalogEntry>> listSubagents(String sessionId);
  Future<String> promptSubagent(SubagentAddress route, String text);
  Future<void> interruptSubagent(SubagentAddress route);

  Stream<List<JobInfo>> watchJobs(String sessionId);
  Stream<JobFrame> followJob(String sessionId, String jobId, {int? from});

  Future<List<ScheduleTask>> scheduleCatalog();
  Future<ScheduleHistory> scheduleHistory(
    ScheduleTask task, {
    int limit = 20,
    String? before,
  });
  Future<ScheduleUpdate> updateSchedule(
    ScheduleTask task, {
    String? title,
    String? prompt,
  });
  Future<bool> deleteSchedule(ScheduleTask task);

  Future<List<SkillInfo>> listSkills(String sessionId);
  Future<AgentPresetDocument> readAgentPreset(String id);
  Future<void> setDefaultAgentPreset(String id);

  Future<List<PluginBundle>> listBundles();
  Future<List<PluginEntry>> listPlugins();
  Future<PluginInventory> pluginInventory();
  Future<PluginOperationResult> setBundleEnabled(String name, bool enabled);
  Future<PluginOperationResult> setPluginEnabled(String entryId, bool enabled);

  Future<List<({String id, String name})>> listProviders();
  Future<List<ConfigurableProvider>> listConfigurableProviders();
  Future<Map<String, CredentialStatus>> describeCredentials(List<String> refs);
  Future<void> setProviderKey(String apiKey, {String ref = 'DEEPSEEK_API_KEY'});
  Future<void> clearProviderKey({String ref = 'DEEPSEEK_API_KEY'});
  Future<SettingsDescription> describeSettings();
  Future<SettingsSection> mutateSettings(
    String ns,
    List<SettingsOp> ops, {
    int? expectedRevision,
  });

  Future<Uri> openDshWebUrl();
  Future<SessionTransferData?> exportSessionSnapshot(String sessionId);
  Future<String> transferTranscriptToHost({
    required RemoteHost targetHost,
    required String title,
    required String summaryPrompt,
    String? workspacePath,
  });
}

/// V1.6-W4 / W5 远控工作台声明调用的远端端点集合，测试静态断言其完全落在
/// `harnessRemoteAllowlist` 之内。
const Set<String> kRemoteWorkbenchUsedEndpoints = <String>{
  'session/list',
  'session/create',
  'session/follow',
  'session/page',
  'session/prompt',
  'session/cancel',
  'session/updateQueue',
  'session/rename',
  'session/fork',
  'session/search',
  'session/projections',
  'session/modelCatalog',
  'session/selectModel',
  'workspace/follow',
  'workspace/create',
  'workspace/rename',
  'workspace/delete',
  'workspace/pinSession',
  'workspace/unpinSession',
  'workspace/archiveSession',
  'workspace/unarchiveSession',
  'directoryPicker/list',
  'workspaceFiles/list',
  'workspaceFiles/read',
  'workspaceFiles/stat',
  'officeToPdf/render',
  'goals/create',
  'goals/edit',
  'goals/pause',
  'goals/resume',
  'goals/complete',
  'goals/clear',
  'subagents/list',
  'subagents/prompt',
  'subagents/interruptByParent',
  'job/list',
  'job/follow',
  'schedule/list',
  'schedule/catalog',
  'schedule/history',
  'schedule/update',
  'schedule/delete',
  'agentPresets/list',
  'agentPresets/read',
  'agentPresets/select',
  'skills/list',
  'pluginInventory/list',
  'pluginManager/listBundles',
  'pluginManager/listPlugins',
  'pluginManager/setBundleEnabled',
  'pluginManager/setPluginEnabled',
  'permissionPresets/catalog',
  'llm/listProviders',
  'llm/listConfigurableProviders',
  'credentials/describe',
  'credentials/set',
  'credentials/unset',
  'settings/describe',
  'settings/mutate',
  'settings/update',
  'fileReferences/list',
  'commands/list',
  'commands/execute',
  'messageFeedback/list',
  'messageFeedback/put',
  'messageFeedback/delete',
  'userQuestions/answer',
  '\$events/result',
};

/// 空白会话的 agent preset 切换能力（`agentPresets/select`）。
///
/// 单独成接口而不并入 [RemoteWorkbenchGateway]：本工程的网关测试假实现一律用
/// `implements`，往主接口新增成员会迫使 6 个测试假实现与 `lib/devtest` 的
/// `_DebugGateway` 同步补方法。页面按 `gateway is AgentPresetSwitcher` 探测能力，
/// 不支持时如实说明而不是假成功。
abstract class AgentPresetSwitcher {
  /// 把空白会话的 preset 切到 [preset]，返回宿主回执中真正生效的 preset id。
  Future<String> selectAgentPreset(String sessionId, String preset);
}

/// 历史消息图片像素的来源（`session/attachment`）。
///
/// 历史消息只带元数据，像素留在电脑上；气泡要画图就得回来取一次。单独一个
/// 窄接口而不是塞进 [RemoteWorkbenchGateway]：假实现与老宿主不必为此多实现
/// 一个方法，页面按 `is` 判断，取不到就退回文件胶囊。
abstract interface class RemoteImageBytesGateway {
  Future<Uint8List?> loadImageBytes(String sessionId, ImageAttachment image);
}

/// 按需单帧直取被 `smart_compact.v2` 截断的完整原始事件（`partner.session.readRawEvent`）。
///
/// 独立窄接口，老宿主与测试假实现不实现时页面自然退回预览态，不阻断既有流程。
abstract interface class RemoteRawEventGateway {
  Future<SessionLogEvent?> readRawEvent(String sessionId, int seq);
}

/// 原地多版本回复分叉能力（`forkAt(bumpTitle: false)`）。
abstract interface class RemoteForkAtGateway {
  Future<ForkOutcome> forkAt(
    String sessionId,
    int atSeq, {
    String? sourceTitle,
    bool bumpTitle = true,
  });
}

/// 支持预生成 `dshp:remote-user:<uuid>` 请求标识发送指令的窄接口。
abstract interface class RemoteRequestIdPromptGateway {
  Future<String> promptWithRequestId(
    String sessionId,
    String text, {
    required String requestId,
    List<PromptImage> images = const <PromptImage>[],
    PromptMode mode = PromptMode.queue,
  });
}

/// 发送后能回读消息真实落点的窄接口（支持时排队与插队分开回执）。
///
/// 不支持时网关只确认主机受理，不把请求模式当作实际落点。
abstract interface class RemotePlacementGateway {
  Future<DeliveryPlacement> inspectPromptPlacement(
    String sessionId,
    String requestId,
  );
}

/// 远端流预算的只读视图。工作台页面按需探测，假实现不实现时退化为「不显示额度」。
abstract interface class RemoteStreamBudgetGateway {
  StreamLeaseLedger get leaseLedger;
  int get streamGeneration;
  RemoteSessionCache? get sessionCache;
  int get leasedStreamCount;

  /// 等一个前台流空位（有界等待）。
  ///
  /// 返回 true 表示现在可以开流；false 表示等到了上限还没腾出位置。
  /// 默认实现不等待——只提供额度视图的假实现不必为它补逻辑。
  Future<bool> waitForStreamSlot({
    Duration timeout = const Duration(seconds: 3),
  }) async => true;
}
