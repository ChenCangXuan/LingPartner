/// 远控工作台主体壳层、离线抽屉占位、未连接与空会话状态视图。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';

import '../remote_editorial_tokens.dart';

import 'package:path_provider/path_provider.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/tts/tts_read_aloud_controller.dart';
import '../../../core/tts/tts_settings_store.dart' show TtsSettings;
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/app_top_bar_geometry.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../devtest/automation_keys.dart';
import '../../../devtest/remote_workbench_debug_scenes.dart';
import '../../../ui/partner/tts_quick_settings_sheet.dart';
import '../../../widgets/common/app_button.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../widgets/common/app_overflow_menu.dart';
import '../../../widgets/common/app_toast.dart';
import '../../../widgets/common/app_top_bar.dart';
import '../../../widgets/common/chat_reading_edges.dart';
import '../preview/remote_file_preview_wiring.dart';
import '../remote_composer.dart';
import '../remote_composer_parts.dart';
import '../remote_message_stream.dart';
import '../remote_workbench_models.dart';
import 'remote_new_session_draft_view.dart';
import 'remote_workbench_archived_notice.dart';
import 'remote_workbench_controller.dart';
import 'remote_workbench_top_bar.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

part 'remote_workbench_body_layers.dart';

/// 远控工作台主内容壳层：顶栏 + 追尾线 + 消息流/空态 + 输入栏。
class RemoteWorkbenchBody extends StatelessWidget {
  const RemoteWorkbenchBody({
    super.key,
    required this.controller,
    required this.connected,
    required this.sessionId,
    this.liveTranscriptEdges = false,
    required this.onOpenDrawer,
    required this.onTapConnect,
    required this.onTapSessionPicker,
    required this.onLongPressDebug,
    required this.onOpenNetworkDetails,
    required this.onOpenModelPicker,
    required this.topBarMenuItems,
    required this.onOpenConnectionPage,
    required this.onCreateSessionQuick,
    required this.onToggleFeedback,
    required this.onForkFromSeq,
    required this.onRegenerateFrom,
    this.onOpenFilePreview,
  });

  final RemoteWorkbenchController controller;
  final bool connected;
  final String? sessionId;
  final bool liveTranscriptEdges;
  final VoidCallback onOpenDrawer;
  final VoidCallback onTapConnect;
  final VoidCallback onTapSessionPicker;
  final VoidCallback? onLongPressDebug;
  final VoidCallback onOpenNetworkDetails;
  final Future<void> Function() onOpenModelPicker;

  /// 顶栏右槽「更多」的菜单项。由页面组装，正文只负责摆位。
  final List<AppOverflowMenuItem> topBarMenuItems;
  final VoidCallback onOpenConnectionPage;
  final VoidCallback onCreateSessionQuick;
  final Future<void> Function(String messageId, FeedbackRating rating)
  onToggleFeedback;
  final Future<void> Function(int seq) onForkFromSeq;
  final Future<void> Function(int assistantSeq) onRegenerateFrom;
  final RemoteOpenFilePreview? onOpenFilePreview;

  Future<void> _toggleReadAloud(BuildContext context) async {
    final TtsReadAloudController tts = TtsReadAloudController.shared;
    await tts.initialize();
    await tts.setEnabled(!tts.settings.value.enabled);
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final RemoteWorkbenchGateway? gw = controller.gateway;
    final String? sid = sessionId;
    final bool composingNew =
        connected && sid == null && controller.isComposingNewSession;
    // 只读原因：归档优先于离线。输入栏与预设锁都读这一个值，避免两处判定走偏。
    final bool archivedReadOnly = controller.activeSessionArchived;
    final String? readOnlyReason = controller.readOnlyReason;
    Object inlineSource() => (
      controller.modelPickerScope,
      gw is DshRemoteWorkbenchGateway ? gw.port.storageScope : gw?.activeHostId,
      gw is DshRemoteWorkbenchGateway && gw.port.isStorageScopeTemporary,
    );
    final String? composerSid =
        sid ?? (composingNew ? kRemoteNewSessionDraftKey : null);
    final Widget? composerDock = buildRemoteComposerDock(
      tokens,
      controller.transcript,
    );

    final overlaysTranscript = liveTranscriptEdges && connected && sid != null;
    final header = Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
    ValueListenableBuilder<TtsSettings>(
      valueListenable: TtsReadAloudController.shared.settings,
      builder:
          (BuildContext context, TtsSettings ttsSettings, Widget? _) {
            return RemoteWorkbenchTopBar(
              connected: connected,
              connecting: controller.connecting,
              sessionId: sid,
              sessionTitle: controller.currentSessionTitle(),
              statusWord: controller.statusWord(connected),
              transportPath: controller.transportPath,
              pathPillLabel: controller.pathPillText(),
              modelPillLabel: controller.modelPillLabel(),
              onOpenDrawer: onOpenDrawer,
              onTapConnect: onTapConnect,
              onTapSessionPicker: onTapSessionPicker,
              onLongPressDebug: onLongPressDebug,
              onOpenNetworkDetails: onOpenNetworkDetails,
              onOpenModelPicker: () => unawaited(onOpenModelPicker()),
              menuItems: [
                 if (liveTranscriptEdges && connected && sid != null && readOnlyReason != null)
                   AppOverflowMenuItem(
                     icon: AppIcons.aiSpark, label: '切换模型',
                     onTap: () => unawaited(onOpenModelPicker()),
                   ),
                 ...topBarMenuItems,
               ],
              readAloudActive: ttsSettings.enabled,
              onToggleReadAloud: () =>
                  unawaited(_toggleReadAloud(context)),
              onOpenReadAloudSettings: () =>
                  showTtsQuickSettingsSheet(context),
            );
          },
    ),
    RemoteWorkbenchChaseIndicator(
      mountedLine: controller.chaseLineMounted,
      chasing: controller.streamChasing,
      onFadeEnded: controller.onChaseFadeEnded,
    ),
    if (archivedReadOnly)
      RemoteArchivedNoticeBar(
        background: tokens.statusWarningTint,
        // 提示条用的是浅染底，不是实心警示底。文字和图标用主题正文墨色。
        foreground: tokens.textPrimary,
        onUnarchive: () => _unarchiveArchivedSession(context),
      ),
    if (controller.bannerError != null)
      Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.pageMargin,
          vertical: AppSpacing.xs,
        ),
        color: tokens.surfaceCard,
        child: Text(
          controller.bannerError!,
          style: TextStyle(
            fontSize: PartnerTypography.caption,
            color: context.colorScheme.error,
          ),
        ),
      ),
      ],
    );

    return Scaffold(
      body: KeyedSubtree(
        key: AutomationKeys.partnerRemoteScreen,
        child: Column(
          children: <Widget>[
            if (!overlaysTranscript) header,
            Expanded(
              child: _RemoteStreamComposerOverlay(
                header: overlaysTranscript
                    ? AppTopBarConversationOverlay(child: header)
                    : null,
                hasBottomOverlay:
                    composerDock != null ||
                    (gw != null && composerSid != null) ||
                    controller.receipts[RemoteFailureSlot.upload] != null,
                streamBuilder: (
                  totalOverlayH,
                  legacyOpaqueDockH,
                  topChromeH,
                  topFadeRecoveryBottom,
                ) =>
                    !connected
                    ? _buildDisconnectedState()
                    : composingNew
                    ? _buildNewSessionDraftState()
                    : sid == null
                    ? _buildNoSessionState()
                    : RemoteMessageStream(
                        key: ValueKey<String>(sid),
                        sessionId: sid,
                        hostId: gw?.activeHostId ?? '',
                        awaitingLiveSnapshot: controller.awaitingLiveSnapshot,
                        transcript: controller.transcript,
                        onRowsBuilt: controller.onRowsBuilt,
                        feedbackByMessageId: controller.feedbackByMessageId,
                        loadingMore: controller.loadingMore,
                        onLoadMore: controller.loadMoreHistory,
                        bottomOverlayInset: totalOverlayH,
                        bottomOpaqueDockHeight: legacyOpaqueDockH,
                        topOverlayInset: overlaysTranscript ? topChromeH : null,
                        topFadeRecoveryBottom: topFadeRecoveryBottom,
                        onDecideApproval: (request, decision) async {
                          await gw!.respondApproval(request, decision);
                          controller.emitMissionUserAction(
                            sid,
                            RemoteMissionActionKind.approve,
                          );
                        },
                        onAnswerQuestion: (request, answers) async {
                          await gw!.answerQuestion(request, answers);
                          controller.emitMissionUserAction(
                            sid,
                            RemoteMissionActionKind.answer,
                          );
                        },
                        onRejectQuestion: (UserQuestionRequest req) async {
                          await gw!.rejectQuestion(req);
                          controller.emitMissionUserAction(
                            sid,
                            RemoteMissionActionKind.answer,
                          );
                        },
                        onToggleFeedback: onToggleFeedback,
                        onForkFromSeq: onForkFromSeq,
                        onRegenerate: onRegenerateFrom,
                        onQuote: (String text) =>
                            controller.composer.quoteIntoComposer(sid, text),
                        echoes: controller.composer.echoes,
                        onDismissEcho: controller.composer.dismissEcho,
                        onSteerPending: (String id) =>
                            gw!.updateQueuedPrompt(sid, id, steer: true),
                        onRemovePending: (String id) =>
                            gw!.updateQueuedPrompt(sid, id, remove: true),
                        phase: controller.streamPhase,
                        streamDetail: controller.streamDetail,
                        onRetryStream: controller.retryStream,
                        onCancelConnect: controller.cancelConnect,
                        onOpenLinkDetails: onOpenNetworkDetails,
                        gapNotice: controller.gapNotice,
                        onFillGap: controller.fillGap,
                        pageReceipt:
                            controller.receipts[RemoteFailureSlot.page]?.text,
                        onRetryPage: controller.loadMoreHistory,
                        readOnlyReason: controller.readOnlyReason,
                        sendReceipt:
                            controller.receipts[RemoteFailureSlot.send]?.text,
                        onRetrySend: controller.retrySendReceipt,
                        imageLoader: controller.composer.loadImageBytes,
                        onExpandTruncatedTool:
                            controller.expandTruncatedToolEvent,
                        onOpenFilePreview:
                            onOpenFilePreview ??
                            RemoteFilePreviewBridge.defaultOpener ??
                            buildDefaultRemoteFilePreviewOpener(
                              portProvider: controller.portProvider,
                            ),
                        verifyBarePath: controller.verifyWorkspaceFileExists,
                        versionSelectionFor:
                            controller.versionSelectionForAssistant,
                        onSwitchReplyVersion: controller.openSession,
                      ),
                overlayBuilder: (receiptKey, contextKey, inputMeasured) => Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    if (controller.receipts[RemoteFailureSlot.upload] != null)
                      Container(
                        key: receiptKey,
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(
                          horizontal: AppSpacing.pageMargin,
                          vertical: AppSpacing.xs,
                        ),
                        color: tokens.surfaceCard,
                        child: Text(
                          controller.receipts[RemoteFailureSlot.upload]!.text,
                          style: TextStyle(
                            fontSize: PartnerTypography.caption,
                            color: context.colorScheme.error,
                          ),
                        ),
                      ),
                    if (composerDock != null)
                      contextKey == null
                          ? composerDock
                          : KeyedSubtree(key: contextKey, child: composerDock),
                    if (gw != null && composerSid != null)
                      RemoteComposer(
                        onMeasureOpaqueSurface: inputMeasured,
                        inlineSource: liveTranscriptEdges ? inlineSource : null,
                        inlineModel: liveTranscriptEdges ? controller.currentModelSelection() : null,
                        inlineCatalog: liveTranscriptEdges ? controller.modelCatalog : null,
                        sessionId: composerSid,
                        sourceKey: controller.composer.sourceHostIdentity,
                        shape: RemoteComposerShapeResolver.of(
                          connected: connected,
                          running:
                              !composingNew && controller.transcript.running,
                          queuedCount: composingNew
                              ? 0
                              : controller.transcript.inbox.length,
                          disabledReason: !connected
                              ? '电脑还没连上，连上后可以继续输入'
                              : readOnlyReason,
                        ),
                        connected: connected,
                        supportsWorkspaceUpload: gw.supportsWorkspaceUpload,
                        supportsScopedUpload: composingNew
                            ? false
                            : gw.supportsScopedUpload,
                        draft: controller.composer.draftOf(composerSid),
                        onDraftChanged: (RemoteComposerDraft draft) =>
                            controller.composer.onDraftChanged(
                              composerSid,
                              draft,
                            ),
                        onUpdateSessionAttachment:
                            controller.composer.updateAttachment,
                        queuedCount: composingNew
                            ? 0
                            : controller.transcript.inbox.length,
                        disabledReason: !connected
                            ? '电脑还没连上，连上后可以继续输入'
                            : archivedReadOnly
                            ? '取消归档后可输入'
                            : readOnlyReason,
                        agentPresets: controller.composer.agentPresets,
                        activeAgentPreset: controller.composer
                            .activeAgentPreset(composerSid),
                        presetLocked: controller.composer.isPresetLocked(
                          composerSid,
                        ),
                        focusRequestRevision:
                            controller.composer.focusRequestRevision,
                        onPresetSelected: liveTranscriptEdges && !composingNew && gw is! AgentPresetSwitcher
                            ? null
                            : (String id) {
                                 final scope = inlineSource();
                                 return controller.composer.selectAgentPreset(
                                   composerSid, id,
                                   liveTranscriptEdges ? () => inlineSource() == scope : null,
                                 );
                               },
                        onListWorkspaceFiles: composingNew
                            ? null
                            : (String path) =>
                                  gw.listWorkspaceFiles(sid!, path),
                        onPreviewAttachment: (RemoteAttachmentDraft att) =>
                            unawaited(
                              _previewDraftAttachment(
                                context,
                                composerSid,
                                gw,
                                att,
                              ),
                            ),
                        onSend:
                            (
                              String text,
                              List<PromptImage> images,
                              PromptMode mode,
                            ) async {
                              final String targetSid = composingNew
                                  ? await controller.materializeNewSession()
                                  : sid!;
                              // 会话真正建出来之后才上传草稿里暂存的文件，并把占位引用换成真实路径。
                              final String finalText = await _flushStaged(
                                targetSid,
                                gw,
                                text,
                              );
                              // 先把真正随这条消息发出去的文件标成「已发出」，再发消息：
                              // 迟到的撤销请求到电脑时会被直接挡下，不会删掉刚发出去的材料。
                              // 只标正文里确实引用了的那些，没引用的留给撤销按凭证回收。
                              await controller.composer.cleanup
                                  .markAttachmentsSent(
                                    controller.composer
                                        .draftOf(targetSid)
                                        .attachments,
                                    sentText: finalText,
                                  );
                              await controller.composer.sendFromComposer(
                                targetSid,
                                finalText,
                                images,
                                mode,
                              );
                            },
                        onExecuteCommand: (String line) async {
                          final String targetSid = composingNew
                              ? await controller.materializeNewSession()
                              : sid!;
                          return gw.executeCommand(targetSid, line);
                        },
                        onCancel: () async {
                          if (sid == null) return;
                          controller.markStopping();
                          await gw.cancel(sid);
                          controller.emitMissionUserAction(
                            sid,
                            RemoteMissionActionKind.cancel,
                          );
                        },
                        onLoadFileReferences: (String q) => composingNew
                            ? Future<List<FileReferenceCandidate>>.value(
                                const <FileReferenceCandidate>[],
                              )
                            : gw.fileReferences(sid!, q),
                        onLoadCommands: () => composingNew
                            ? Future<List<RemoteSlashCommand>>.value(
                                const <RemoteSlashCommand>[],
                              )
                            : gw.listCommands(sid!),
                        onUploadWorkspaceFile:
                            (
                              Uint8List bytes,
                              String name, {
                              String? ownerId,
                            }) async {
                              if (composingNew) {
                                // 草稿态电脑端还没有会话：只暂存在内存里，绝不为此提前建空会话。
                                return controller.composer.stageDraftUpload(
                                  bytes,
                                  name,
                                  ownerId: ownerId,
                                );
                              }
                              try {
                                return await gw.uploadWorkspaceFile(
                                  sid!,
                                  bytes,
                                  name: name,
                                  ownerId: ownerId,
                                  placement: gw.supportsScopedUpload
                                      ? 'scoped'
                                      : null,
                                );
                              } on Object catch (e) {
                                controller.recordUploadFailure(e);
                                rethrow;
                              }
                            },
                        onDiscardAttachment: (RemoteAttachmentDraft removed) {
                          unawaited(
                            controller.composer.cleanup.discardDraftAttachment(
                              removed,
                              hostId: gw.activeHostId ?? '',
                            ),
                          );
                        },
                        onRemoveWorkspaceAttachment:
                            (String targetSid, String path) async {
                              final String? effectiveSid =
                                  targetSid == kRemoteNewSessionDraftKey
                                  ? controller.activeSessionId
                                  : targetSid;
                              if (effectiveSid == null ||
                                  effectiveSid.isEmpty) {
                                return;
                              }
                              await gw.removeSessionAttachment(
                                effectiveSid,
                                path,
                              );
                            },
                        modelPillLabel: controller.modelPillLabel(),
                        onOpenModelPicker: onOpenModelPicker,
                        todoPillLabel: liveTranscriptEdges && composerDock != null
                            ? null : _todoPillLabel(),
                      ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// 上传草稿里暂存的文件并把正文里的占位引用换成真实路径；失败保留草稿可原地重试。
  Future<String> _flushStaged(
    String targetSid,
    RemoteWorkbenchGateway gw,
    String text,
  ) async {
    try {
      return await controller.composer.flushDraftUploadsForSend(
        targetSid,
        gw,
        text,
      );
    } on Object catch (e) {
      controller.recordUploadFailure(e);
      rethrow;
    }
  }

  Future<void> _previewDraftAttachment(
    BuildContext context,
    String sid,
    RemoteWorkbenchGateway gw,
    RemoteAttachmentDraft att,
  ) async {
    final RemoteOpenFilePreview opener =
        onOpenFilePreview ?? buildDefaultRemoteFilePreviewOpener();
    final String hostId = gw.activeHostId ?? '';
    final Uint8List? localBytes =
        att.bytes ??
        controller.composer.resolveDraftAttachmentBytes(att.workspacePath) ??
        (att.image == null ? null : base64Decode(att.image!.base64Data));
    // 草稿态暂存件电脑端还没有：直接拿内存里的字节本地预览。
    if (localBytes != null && localBytes.isNotEmpty) {
      await _previewLocalBytes(context, opener, att, sid, hostId, localBytes);
      return;
    }
    final String? wsPath = att.workspacePath?.trim();
    if (att.kind != RemoteComposerAttachmentKind.workspaceFile ||
        wsPath == null ||
        wsPath.isEmpty) {
      return;
    }
    await opener(
      context,
      RemoteFilePreviewRequest(
        sessionId: sid,
        hostId: hostId,
        path: wsPath,
        displayName: att.name,
        label: att.name,
      ),
    );
  }

  /// 把本机字节写成临时文件再交给预览器（草稿态附件与内联图片共用）。
  Future<void> _previewLocalBytes(
    BuildContext context,
    RemoteOpenFilePreview opener,
    RemoteAttachmentDraft att,
    String sid,
    String hostId,
    Uint8List bytes,
  ) async {
    final Directory tmp = await getTemporaryDirectory();
    final Directory dir = Directory('${tmp.path}/dshpartner_draft_preview');
    await dir.create(recursive: true);
    final String safeName = att.name.replaceAll(
      RegExp(r'[^A-Za-z0-9._\-\u4e00-\u9fff]'),
      '_',
    );
    final File local = File('${dir.path}/${att.id}_$safeName');
    await local.writeAsBytes(bytes, flush: true);
    if (!context.mounted) return;
    await opener(
      context,
      RemoteFilePreviewRequest(
        sessionId: sid,
        hostId: hostId,
        path: att.name,
        displayName: att.name,
        label: att.name,
        mimeType: att.image?.mediaType,
        initialLocalFile: local,
      ),
    );
  }

  /// 待办摘要：只有当前会话确实有待办时才给一句话，没有就返回空让胶囊不出现。
  String? _todoPillLabel() {
    final List<TodoItem> todos =
        controller.transcript.todos ?? const <TodoItem>[];
    if (todos.isEmpty) {
      return null;
    }
    final int done = todos
        .where((TodoItem t) => t.status == 'completed')
        .length;
    return '待办 $done/${todos.length}';
  }

  /// 取消归档：走既有网关通道，成功后刷新抽屉快照，归档标记消失即恢复可写。
  Future<void> _unarchiveArchivedSession(BuildContext context) async {
    final RemoteWorkbenchGateway? gw = controller.gateway;
    final String? sid = controller.activeSessionId;
    if (gw == null || sid == null) return;
    try {
      await gw.unarchiveSession(sid);
      await controller.refreshDrawerAndNetwork();
      if (!context.mounted) return;
      AppToast.show(context, message: '已取消归档');
    } on Object {
      if (!context.mounted) return;
      AppToast.show(context, message: '没取消归档成功，稍后再试', type: ToastType.error);
    }
  }

  Widget _buildDisconnectedState() {
    return _RemoteOpeningPage(
      icon: AppIcons.monitorOff,
      title: '还没有连上电脑',
      description: '连接电脑后，可以直接在这里发起会话、实时查看改动与批准工具调用。',
      actionLabel: controller.connecting ? '正在连接…' : '前往连接与配对',
      onAction: controller.connecting ? null : onOpenConnectionPage,
    );
  }

  Widget _buildNewSessionDraftState() =>
      RemoteNewSessionDraftView(controller: controller);

  Widget _buildNoSessionState() {
    return _RemoteOpeningPage(
      icon: AppIcons.messages,
      title: '电脑已连上，还没有会话',
      description: '新建一条会话，就能在手机上直接给电脑下指令。',
      actionLabel: '新建电脑会话',
      onAction: onCreateSessionQuick,
    );
  }
}

/// 没有可用网关时的抽屉占位（未注入端口 / 尚未配置电脑）。
class RemoteWorkbenchOfflineDrawer extends StatelessWidget {
  const RemoteWorkbenchOfflineDrawer({
    super.key,
    required this.onOpenConnection,
  });

  final VoidCallback onOpenConnection;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Material(
      color: tokens.drawerSurface,
      child: SafeArea(
        right: false,
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.pageMargin),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                '未选定电脑',
                style: TextStyle(
                  fontSize: PartnerTypography.bodyLarge,
                  fontWeight: FontWeight.w600,
                  color: tokens.textPrimary,
                ),
              ),
              const SizedBox(height: AppSpacing.sm),
              Text(
                '先连上一台电脑，这里才会出现会话列表。',
                style: TextStyle(
                  fontSize: PartnerTypography.bodySmall,
                  color: tokens.textSecondary,
                ),
              ),
              const SizedBox(height: AppSpacing.lg),
              AppButton(
                label: '前往连接与配对',
                icon: AppIcons.plug,
                variant: AppButtonVariant.primary,
                onPressed: onOpenConnection,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
