/// 远控电脑对话流的单行分发渲染器：把 [RemoteStreamRow] 映射到对应气泡、工具卡、改动卡、产物卡或横幅组件。
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;

import '../models/remote_diff_models.dart';
import '../models/remote_file_preview_request.dart';
import '../models/remote_reply_versions.dart';
import '../models/remote_turn_artifacts.dart';
import 'remote_artifact_card.dart';
import 'remote_change_card.dart';
import 'remote_question_approval_card.dart';
import 'remote_stream_banners.dart';
import 'remote_stream_bubbles.dart';
import 'remote_stream_empty_and_headers.dart';
import 'remote_stream_live_dot.dart';
import 'remote_stream_row_builder.dart';
import 'remote_tool_group_block.dart';

typedef RemoteStreamBubbleSeams = ({bool above, bool below});

/// Uses immediate visible neighbors; intervening non-user rows break the run.
RemoteStreamBubbleSeams remoteStreamBubbleSeams(
  List<RemoteStreamRow> rows,
  int index,
) {
  if (index < 0 || index >= rows.length || !_isUserBubble(rows[index])) {
    return (above: false, below: false);
  }
  return (
    above: index > 0 && _sharesUserSeam(rows[index], rows[index - 1]),
    below:
        index + 1 < rows.length && _sharesUserSeam(rows[index], rows[index + 1]),
  );
}

bool _isUserBubble(RemoteStreamRow row) => row is UserRow || row is EchoRow;

bool _sharesUserSeam(RemoteStreamRow row, RemoteStreamRow neighbor) {
  if (!_isUserBubble(neighbor)) return false;
  final DateTime? a = _userBubbleTime(row);
  final DateTime? b = _userBubbleTime(neighbor);
  // Pending echoes do not have a date divider until they are acknowledged.
  return a == null ||
      b == null ||
      remoteStreamLocalDay(a) == remoteStreamLocalDay(b);
}

DateTime? _userBubbleTime(RemoteStreamRow row) => switch (row) {
  UserRow(:final UserChatItem item) => item.time,
  EchoRow(:final RemotePendingEcho echo) => echo.createdAt,
  _ => null,
};

/// 根据行类型分发渲染对话流中的单行视图。
Widget buildRemoteStreamRowWidget({
  required RemoteStreamRow row,
  required RemoteStreamBubbleSeams bubbleSeams,
  required ChatTranscript transcript,
  required Map<String, MessageFeedback> feedbackByMessageId,
  required bool loadingMore,
  required String? pageReceipt,
  required String? sendReceipt,
  required String? gapNotice,
  required String? readOnlyReason,
  required Future<Uint8List?> Function(ImageAttachment image)? imageLoader,
  required Future<void> Function() onLoadMore,
  required VoidCallback? onRetryPage,
  required VoidCallback? onRetrySend,
  required VoidCallback? onFillGap,
  required Future<void> Function(
    ApprovalRequest request,
    ApprovalDecision decision,
  )
  onDecideApproval,
  required Future<void> Function(
    UserQuestionRequest request,
    List<QuestionAnswer> answers,
  )
  onAnswerQuestion,
  required Future<void> Function(UserQuestionRequest request) onRejectQuestion,
  required Future<void> Function(String messageId, FeedbackRating rating)
  onToggleFeedback,
  required Future<void> Function(int seq) onForkFromSeq,
  required Future<void> Function(String itemId) onSteerPending,
  required Future<void> Function(String itemId) onRemovePending,
  required Future<void> Function(int assistantSeq)? onRegenerate,
  required ValueChanged<String>? onQuote,
  required void Function(TraceSpan span) onOpenStepDetail,
  required void Function(String eventId) onMarkApprovalDecided,
  String sessionId = '',
  String hostId = '',
  RemoteOpenFilePreview? onOpenFilePreview,
  Future<bool> Function(String path)? verifyBarePath,
  Future<bool> Function(int seq)? onExpandTruncatedTool,
  RemoteReplyVersionSelection? Function(int assistantSeq)? versionSelectionFor,
  Future<void> Function(String sessionId)? onSwitchReplyVersion,
}) {
  final String? cwd = transcript.header?.cwd;
  return switch (row) {
    HistoryHeaderRow() => RemoteStreamHistoryHeader(
      pageReceipt: pageReceipt,
      hasMoreHistory: transcript.hasMoreHistory,
      loadingMore: loadingMore,
      onRetryPage: onRetryPage,
      onLoadMore: onLoadMore,
    ),
    DateDividerRow(:final DateTime time) => RemoteDateDivider(
      label: formatRemoteTimeDivider(time, now: DateTime.now()),
    ),
    EchoRow(:final RemotePendingEcho echo) => RemoteUserMessageBubble(
      text: echo.text,
      images: echo.images,
      files: echo.files,
      sessionId: sessionId,
      hostId: hostId,
      cwd: cwd,
      seamAbove: bubbleSeams.above,
      seamBelow: bubbleSeams.below,
      sending: true,
      timestamp: echo.createdAt,
      imageLoader: imageLoader,
      localImageBytes: echo.imageBytes,
      onOpenFilePreview: onOpenFilePreview,
      onQuote: onQuote,
    ),
    UserRow(:final UserChatItem item) => RemoteUserMessageBubble(
      text: item.text,
      images: item.images,
      files: item.files,
      sessionId: sessionId,
      hostId: hostId,
      cwd: cwd,
      seamAbove: bubbleSeams.above,
      seamBelow: bubbleSeams.below,
      timestamp: item.time,
      imageLoader: imageLoader,
      onOpenFilePreview: onOpenFilePreview,
      onQuote: onQuote,
    ),
    AwaitingReplyRow() => const RemoteAwaitingReplyRow(),
    AssistantRow(:final AssistantChatItem item, :final int? forkSeq) =>
      RemoteAssistantMessageCard(
        item: item,
        feedback: feedbackByMessageId[item.id],
        sessionId: sessionId,
        hostId: hostId,
        cwd: cwd,
        onToggleFeedback: (FeedbackRating r) =>
            unawaited(onToggleFeedback(item.id, r)),
        onCopy: () =>
            unawaited(Clipboard.setData(ClipboardData(text: item.text))),
        onRegenerate: onRegenerate == null || item.seq == null
            ? null
            : () => unawaited(onRegenerate(item.seq!)),
        onQuote: onQuote == null ? null : () => onQuote(item.text),
        onQuoteText: onQuote,
        // 只在电脑允许分支的轮末出现：切点用轮末序号，不是这条回复的序号。
        onFork: forkSeq == null
            ? null
            : () => unawaited(onForkFromSeq(forkSeq)),
        onOpenFilePreview: onOpenFilePreview,
        verifyBarePath: verifyBarePath,
        versionSelection: item.seq == null || versionSelectionFor == null
            ? null
            : versionSelectionFor(item.seq!),
        onSwitchReplyVersion: onSwitchReplyVersion,
      ),
    ToolRow(:final ToolChatItem item, :final TraceSpan? span) =>
      RemoteToolExecutionCard(
        item: item,
        span: span,
        sessionId: sessionId,
        hostId: hostId,
        cwd: cwd,
        readOnlyReason: readOnlyReason,
        onOpenDetail: span == null ? null : () => onOpenStepDetail(span),
        onDecideApproval: item.pendingApproval == null
            ? null
            : (ApprovalDecision d) async {
                onMarkApprovalDecided(item.pendingApproval!.eventId);
                await onDecideApproval(item.pendingApproval!, d);
              },
        imageLoader: imageLoader,
        onOpenFilePreview: onOpenFilePreview,
        truncationInfo: extractToolTruncationInfo(transcript, item),
        onExpandTruncatedTool: onExpandTruncatedTool,
        onQuote: onQuote,
      ),
    ToolGroupRow(:final List<RemoteToolStepEntry> entries) =>
      RemoteToolGroupBlock(
        entries: entries,
        sessionId: sessionId,
        hostId: hostId,
        onOpenDetail: onOpenStepDetail,
        transcript: transcript,
        imageLoader: imageLoader,
        onOpenFilePreview: onOpenFilePreview,
        onExpandTruncatedTool: onExpandTruncatedTool,
        onQuote: onQuote,
      ),
    NoticeRow(:final NoticeChatItem item) => RemoteNoticeBanner(item: item),
    ChangeCardRow(:final int turn, :final List<RemoteChangedFile> files) =>
      RemoteChangeCard(
        sessionId: sessionId,
        hostId: hostId,
        turn: turn,
        files: files,
        onOpenFilePreview: onOpenFilePreview,
      ),
    ArtifactRow(:final RemoteTurnArtifactsGroup group) => RemoteArtifactCard(
      sessionId: sessionId,
      hostId: hostId,
      group: group,
      onOpenFilePreview: onOpenFilePreview,
    ),
    ApprovalRow(:final ApprovalRequest request) => RemoteApprovalCard(
      request: request,
      approvalOutcome: remoteApprovalOutcomeFor(transcript.items, request),
      readOnlyReason: readOnlyReason,
      onDecide: (ApprovalDecision d) async {
        onMarkApprovalDecided(request.eventId);
        await onDecideApproval(request, d);
      },
    ),
    QuestionRow(:final UserQuestionRequest request) => RemoteQuestionCard(
      request: request,
      readOnlyReason: readOnlyReason,
      onAnswer: (List<QuestionAnswer> answers) =>
          onAnswerQuestion(request, answers),
      onReject: () => onRejectQuestion(request),
    ),
    SendReceiptRow() => RemoteSendReceiptBar(
      text: sendReceipt!,
      onRetry: () async => onRetrySend?.call(),
    ),
    PendingRow(:final List<QueuedPrompt> prompts) => RemotePendingPromptsStrip(
      prompts: prompts,
      readOnlyReason: readOnlyReason,
      onSteer: (String id) => onSteerPending(id),
      onRemove: (String id) => onRemovePending(id),
    ),
    GapRow() => RemoteGapNoticeCard(
      text: gapNotice!,
      onFillGap: () async => onFillGap?.call(),
    ),
    RevokedRow(:final RemoteRevokedNotice notice) => RemoteRevokedNoticeBar(
      text: notice.text,
    ),
    FootnoteRow(:final RemoteFootnoteData data) => RemoteTurnFootnote(
      data: data,
    ),
  };
}