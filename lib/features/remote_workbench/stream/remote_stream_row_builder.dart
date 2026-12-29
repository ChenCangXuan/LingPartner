/// 远控电脑对话流的行模型、行装配纯逻辑与审批卡稳定窗口控制器。
library;

import 'dart:math' as math;

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart';

import '../../../core/theme/partner_chat_metrics.dart';
import '../models/remote_diff_models.dart';
import '../models/remote_turn_artifacts.dart';
import 'remote_approval_hold_controller.dart';
import 'remote_fork_points.dart';

export 'remote_fork_points.dart' show remoteForkSeqFor;

export 'remote_approval_hold_controller.dart'
    show RemoteApprovalHoldController, RemoteRevokedNotice;

/// 预生成 `dshp:remote-user:<uuid>` 请求标识，使发送前 [EchoRow] 与回显后 [UserRow] 严格同键。
String generateRemoteUserRequestId([math.Random? random]) {
  final math.Random rng = random ?? math.Random.secure();
  final List<int> bytes = List<int>.generate(16, (_) => rng.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  String hex(int start, int end) => bytes
      .sublist(start, end)
      .map((int b) => b.toRadixString(16).padLeft(2, '0'))
      .join();
  final String uuid =
      '${hex(0, 4)}-${hex(4, 6)}-${hex(6, 8)}-${hex(8, 10)}-${hex(10, 16)}';
  return 'dshp:remote-user:$uuid';
}

/// 本地乐观回显：发送后立刻出现的用户气泡；服务端同一 requestId 到达后原地无缝接管。
@immutable
class RemotePendingEcho {
  const RemotePendingEcho({
    required this.localId,
    required this.text,
    required this.createdAt,
    this.images = const <ImageAttachment>[],
    this.files = const <FileAttachment>[],
    this.imageBytes = const <String, Uint8List>{},
    this.requestId,
  });

  final String localId;
  final String text;
  final List<ImageAttachment> images;
  final List<FileAttachment> files;

  /// 回显自带的图片像素（键是 [ImageAttachment.attachmentId]）。
  final Map<String, Uint8List> imageBytes;

  final String? requestId;
  final DateTime createdAt;

  RemotePendingEcho withRequestId(String? value) => RemotePendingEcho(
    localId: localId,
    text: text,
    createdAt: createdAt,
    images: images,
    files: files,
    imageBytes: imageBytes,
    requestId: value,
  );
}

/// 列表行：日期分隔、脚注与卡片统一成一种可排序行，避免下标错位。
sealed class RemoteStreamRow {
  const RemoteStreamRow({required this.gapBefore});

  /// 本行上方间距：换轮 24、同轮 8、连发接缝 8。
  final double gapBefore;

  /// 是否可作为双向中心锚定的稳定分界锚点。
  ///
  /// 日期分隔条（[DateDividerRow]）、流式草稿与临时回执绝不充当分界锚点，
  /// 避免上翻历史合并同日消息时发生跨 `center` 锚点失效。
  bool get isStableSplitAnchor => false;

  /// 该行对应的最小事件 seq（用于限制不跨越正在进行的轮次切分）。
  int? get anchorSeq => null;
}

/// 聚合工具组里的单步条目。
class RemoteToolStepEntry {
  const RemoteToolStepEntry({required this.item, required this.span});
  final ToolChatItem item;
  final TraceSpan? span;
}

class HistoryHeaderRow extends RemoteStreamRow {
  const HistoryHeaderRow({super.gapBefore = 0});
}

/// Calendar day for the displayed divider and for pending bubbles without one.
DateTime remoteStreamLocalDay(DateTime time) {
  final DateTime local = time.toLocal();
  return DateTime(local.year, local.month, local.day);
}

class DateDividerRow extends RemoteStreamRow {
  const DateDividerRow(
    this.time, {
    super.gapBefore = PartnerChatMetrics.remoteTurnGap,
  });
  final DateTime time;
}

class EchoRow extends RemoteStreamRow {
  const EchoRow(this.echo, {required super.gapBefore});
  final RemotePendingEcho echo;
}

class UserRow extends RemoteStreamRow {
  const UserRow(this.item, {required super.gapBefore});
  final UserChatItem item;

  @override
  bool get isStableSplitAnchor => true;

  @override
  int? get anchorSeq => item.seq;
}

class AssistantRow extends RemoteStreamRow {
  const AssistantRow(this.item, {required super.gapBefore, this.forkSeq});
  final AssistantChatItem item;

  /// 这一条能分支时，切在所属轮次的 `turn/end` 序号上；为空表示这一轮不能分支。
  ///
  /// 为空时整行动作不出现：中间说明、工具之后的后续步骤、错误结束、
  /// 未结束的轮次都不该给出一个点了会失败的「分支」。
  final int? forkSeq;

  @override
  bool get isStableSplitAnchor => !item.streaming && item.seq != null;

  @override
  int? get anchorSeq => item.seq;
}

class ToolRow extends RemoteStreamRow {
  const ToolRow(this.item, this.span, {required super.gapBefore});
  final ToolChatItem item;

  /// 工具单步 span：工具结果到达后才进 trace，用于耗时与进单步详情。
  final TraceSpan? span;

  @override
  int? get anchorSeq => item.seq;
}

class ToolGroupRow extends RemoteStreamRow {
  const ToolGroupRow(this.entries, {required super.gapBefore});
  final List<RemoteToolStepEntry> entries;

  @override
  int? get anchorSeq => entries.last.item.seq;
}

class NoticeRow extends RemoteStreamRow {
  const NoticeRow(this.item, {required super.gapBefore});
  final NoticeChatItem item;

  @override
  bool get isStableSplitAnchor => true;

  @override
  int? get anchorSeq => item.seq;
}

/// 整轮代码改动汇总卡（点击进多文件横滑双列行号 `RemoteChangeDiffPage`）。
class ChangeCardRow extends RemoteStreamRow {
  const ChangeCardRow({
    required this.turn,
    required this.anchorCallId,
    required this.files,
    required super.gapBefore,
  });

  final int turn;
  final String anchorCallId;
  final List<RemoteChangedFile> files;
}

/// 轮次下方产物直览卡（按轮次绑定，不再堆在会话最底部）。
class ArtifactRow extends RemoteStreamRow {
  const ArtifactRow(this.group, {required super.gapBefore});
  final RemoteTurnArtifactsGroup group;

  @override
  int? get anchorSeq => group.anchorSeq;
}

class ApprovalRow extends RemoteStreamRow {
  const ApprovalRow(this.request, {required super.gapBefore});
  final ApprovalRequest request;
}

class QuestionRow extends RemoteStreamRow {
  const QuestionRow(this.request, {required super.gapBefore});
  final UserQuestionRequest request;
}

class SendReceiptRow extends RemoteStreamRow {
  const SendReceiptRow({super.gapBefore = 0});
}

class PendingRow extends RemoteStreamRow {
  const PendingRow(this.prompts, {required super.gapBefore});
  final List<QueuedPrompt> prompts;
}

class GapRow extends RemoteStreamRow {
  const GapRow({super.gapBefore = 0});
}

class RevokedRow extends RemoteStreamRow {
  const RevokedRow(this.notice, {required super.gapBefore});
  final RemoteRevokedNotice notice;
}

/// 电脑已接手、正文还没到的一行提示。
class AwaitingReplyRow extends RemoteStreamRow {
  const AwaitingReplyRow({required super.gapBefore});
}

class FootnoteRow extends RemoteStreamRow {
  const FootnoteRow(this.data, {required super.gapBefore});
  final RemoteFootnoteData data;

  @override
  bool get isStableSplitAnchor => true;

  @override
  int? get anchorSeq => data.anchorSeq;
}

/// 回合脚注：第 N 轮、模型短名与用时（用时缺失时省略，不编造）。
@immutable
class RemoteFootnoteData {
  const RemoteFootnoteData({
    required this.turn,
    this.model,
    this.duration,
    this.anchorSeq,
  });
  final int turn;
  final String? model;
  final Duration? duration;
  final int? anchorSeq;
}

/// 提取工具组内最晚的稳定 `callId` 作为主键（防止上翻加载把更早工具并入组头时主键漂移）。
String toolGroupStableCallId(List<RemoteToolStepEntry> entries) {
  for (int i = entries.length - 1; i >= 0; i -= 1) {
    final ToolChatItem item = entries[i].item;
    if (item.seq != null && item.callId.isNotEmpty) {
      return item.callId;
    }
  }
  return entries.last.item.callId;
}

/// 全部 7 处主键已修齐的稳定行键（完全不依赖列表下标 `index`）：
/// 1. [ArtifactRow] 绑定轮次；
/// 2. [RevokedRow] 绑定 `eventId`；
/// 3. [AssistantRow] 用跨流式与持久化恒定的 `item.key`；
/// 4. [EchoRow] 与 [UserRow] 共享预生成的 `dshp:remote-user:<uuid>`；
/// 5. [FootnoteRow] 移除 `index` 依赖，仅绑轮次；
/// 6. [ToolGroupRow] 锚定组内最晚稳定 `callId`；
/// 7. [DateDividerRow] 按日历日定键，配合跨 `center` 补偿。
String remoteStreamRowKey(RemoteStreamRow row, [int index = 0]) => switch (row) {
  HistoryHeaderRow() => 'history-header',
  DateDividerRow(:final DateTime time) =>
    'date-${time.year}-${time.month}-${time.day}',
  EchoRow(:final RemotePendingEcho echo) =>
    (echo.requestId != null && echo.requestId!.isNotEmpty)
        ? 'user-req-${echo.requestId}'
        : 'echo-${echo.localId}',
  UserRow(:final UserChatItem item) =>
    (item.requestId != null && item.requestId!.isNotEmpty)
        ? 'user-req-${item.requestId}'
        : item.key,
  AwaitingReplyRow() => 'awaiting-reply',
  AssistantRow(:final AssistantChatItem item) => item.key,
  ToolRow(:final ToolChatItem item) => item.key,
  ToolGroupRow(:final List<RemoteToolStepEntry> entries) =>
    'tool-group-${toolGroupStableCallId(entries)}',
  NoticeRow(:final NoticeChatItem item) => item.key,
  ChangeCardRow(:final int turn, :final String anchorCallId) =>
    'change-turn-$turn-$anchorCallId',
  ArtifactRow(:final RemoteTurnArtifactsGroup group) =>
    group.turn > 0
        ? 'artifact-turn-${group.turn}'
        : 'artifact-turn-0-${group.anchorSeq}',
  ApprovalRow(:final ApprovalRequest request) => 'approval-${request.eventId}',
  QuestionRow(:final UserQuestionRequest request) =>
    'question-${request.eventId}',
  SendReceiptRow() => 'send-receipt',
  PendingRow() => 'pending-prompts',
  GapRow() => 'gap-notice',
  RevokedRow(:final RemoteRevokedNotice notice) => 'revoked-${notice.eventId}',
  FootnoteRow(:final RemoteFootnoteData data) => 'footnote-turn-${data.turn}',
};

/// 隐藏 `plugin:partner-sender-tag` 及非人类插件合成通知，保持双端气泡纯净。
bool isRemoteSyntheticHiddenItem(ChatItem item) => switch (item) {
  UserChatItem(:final String sourceKind) =>
    sourceKind == 'plugin:partner-sender-tag' ||
        sourceKind.startsWith('plugin:') ||
        sourceKind == 'synthetic' ||
        sourceKind == 'system-notice',
  NoticeChatItem(:final String kind) =>
    kind == 'plugin:partner-sender-tag' || kind.startsWith('plugin:'),
  _ => false,
};

int remoteStreamUnseenCount(
  List<ChatItem> items, {
  required bool atBottom,
  required int seenNewestSeq,
}) {
  if (atBottom) return 0;
  int count = 0;
  for (final ChatItem item in items) {
    if (isRemoteSyntheticHiddenItem(item)) continue;
    final int? seq = chatItemSeqOf(item);
    if (seq != null && seq > seenNewestSeq) {
      count += 1;
    }
  }
  return count;
}

/// 读取任意 [ChatItem] 的事件 seq。
int? chatItemSeqOf(ChatItem item) => switch (item) {
  UserChatItem(:final int seq) => seq,
  AssistantChatItem(:final int? seq) => seq,
  ToolChatItem(:final int? seq) => seq,
  NoticeChatItem(:final int seq) => seq,
};

/// 按 callId 反查工具单步 span：工具 span 在工具结果到达后才进 trace。
TraceSpan? remoteToolSpanFor(ChatTranscript transcript, ToolChatItem item) {
  for (final TurnTrace trace in transcript.turns) {
    for (final TraceSpan span in trace.spans) {
      if (span.callId == item.callId) return span;
    }
  }
  return null;
}

RemoteFootnoteData? remoteFootnoteFor(
  ChatTranscript transcript,
  AssistantChatItem item,
) {
  final int? seq = item.seq;
  if (seq == null || item.streaming) return null;
  if (!item.isFinalAnswer && !item.interrupted) return null;
  TurnTrace? trace;
  for (final TurnTrace t in transcript.turns) {
    if (t.startSeq <= seq && (t.endSeq == null || seq <= t.endSeq!)) {
      trace = t;
      break;
    }
  }
  if (trace == null) return null;
  return RemoteFootnoteData(
    turn: trace.turn,
    model: item.model ?? trace.lastModel.model,
    duration: trace.duration,
    anchorSeq: trace.endSeq ?? seq,
  );
}

bool hasToolForRemoteApproval(List<ChatItem> items, ApprovalRequest req) {
  for (final ChatItem item in items) {
    if (item is ToolChatItem && item.pendingApproval?.eventId == req.eventId) {
      return true;
    }
  }
  return false;
}

/// 审批结果权威来源是 ToolChatItem.approvalOutcome，不读 ApprovalRequest.raw。
Object? remoteApprovalOutcomeFor(
  List<ChatItem> items,
  ApprovalRequest request,
) {
  for (final ChatItem item in items) {
    if (item is! ToolChatItem || item.approvalOutcome == null) continue;
    if (item.pendingApproval?.eventId == request.eventId ||
        (request.callId != null && item.callId == request.callId)) {
      return item.approvalOutcome;
    }
  }
  return null;
}

/// 将对话流条目、回显、按轮改动卡与产物卡、审批、提问与收尾提示统一装配为有序行列表。
List<RemoteStreamRow> buildRemoteStreamRows({
  required ChatTranscript transcript,
  required List<ChatItem> items,
  required List<RemotePendingEcho> echoes,
  required List<ApprovalRequest> approvals,
  required List<UserQuestionRequest> questions,
  required List<RemoteTurnArtifactsGroup> artifactGroups,
  required List<QueuedPrompt> pendingPrompts,
  required List<RemoteRevokedNotice> revokedNotices,
  required String? pageReceipt,
  required String? sendReceipt,
  required String? gapNotice,
}) {
  final List<RemoteStreamRow> rows = <RemoteStreamRow>[];
  final List<TurnTrace> turns = transcript.turns;

  // 每轮只给「最后一段有正文的回复」留分支入口，中间说明不给。
  final Map<int, int> lastAssistantSeqOfTurn = remoteLastAssistantSeqOfTurn(
    items,
    turns,
  );

  int turnCursor = 0;
  TurnTrace? turnAt(int seq) {
    if (turns.isEmpty) return null;
    while (turnCursor + 1 < turns.length &&
        turns[turnCursor + 1].startSeq <= seq) {
      turnCursor += 1;
    }
    while (turnCursor > 0 && turns[turnCursor].startSeq > seq) {
      turnCursor -= 1;
    }
    final TurnTrace t = turns[turnCursor];
    if (t.startSeq > seq) return null;
    if (t.endSeq != null && seq > t.endSeq!) return null;
    return t;
  }

  int nextArtifactIdx = 0;
  void emitArtifactsUpTo(int? beforeSeq) {
    while (nextArtifactIdx < artifactGroups.length) {
      final RemoteTurnArtifactsGroup group = artifactGroups[nextArtifactIdx];
      if (beforeSeq != null && group.anchorSeq >= beforeSeq) break;
      rows.add(
        ArtifactRow(group, gapBefore: PartnerChatMetrics.remoteTurnItemGap),
      );
      nextArtifactIdx += 1;
    }
  }

  TurnTrace? currentTurn;
  List<ToolChatItem> turnTools = <ToolChatItem>[];
  RemoteStreamRow? previousContent;
  DateTime? lastDividerDay;

  void flushTurnChangeAndArtifacts({int? beforeSeq}) {
    if (turnTools.isNotEmpty) {
      final List<RemoteChangedFile> changed = extractChangedFilesFromTools(
        turnTools,
      );
      if (changed.isNotEmpty) {
        String anchorCallId = turnTools.first.callId;
        for (final ToolChatItem t in turnTools) {
          if (extractRemoteDiffs(t.meta, t.resultText).isNotEmpty) {
            anchorCallId = t.callId;
            break;
          }
        }
        rows.add(
          ChangeCardRow(
            turn: currentTurn?.turn ?? 0,
            anchorCallId: anchorCallId,
            files: changed,
            gapBefore: PartnerChatMetrics.remoteTurnItemGap,
          ),
        );
      }
      turnTools = <ToolChatItem>[];
    }
    emitArtifactsUpTo(beforeSeq);
  }

  for (int i = 0; i < items.length; i += 1) {
    final ChatItem item = items[i];
    if (isRemoteSyntheticHiddenItem(item)) continue;
    final int? itemSeq = chatItemSeqOf(item);
    if (itemSeq != null) {
      final TurnTrace? owner = turnAt(itemSeq);
      if (!identical(owner, currentTurn)) {
        final int boundary =
            (currentTurn?.endSeq != null ? currentTurn!.endSeq! + 1 : itemSeq);
        flushTurnChangeAndArtifacts(beforeSeq: boundary);
        currentTurn = owner;
      }
    }

    if (item is UserChatItem) {
      // 用户新发一轮（即使缺失 turn/start 的缓存半截轮也按用户消息自然切轮）
      flushTurnChangeAndArtifacts(beforeSeq: item.seq);
    }

    final DateTime? time = switch (item) {
      UserChatItem(:final DateTime time) => time,
      AssistantChatItem(:final DateTime? time) => time,
      _ => null,
    };
    if (time != null) {
      final DateTime day = remoteStreamLocalDay(time);
      if (lastDividerDay == null || day != lastDividerDay) {
        lastDividerDay = day;
        rows.add(DateDividerRow(time.toLocal()));
      }
    }

    final bool isUser = item is UserChatItem;
    final bool prevIsUser =
        previousContent is UserRow || previousContent is EchoRow;
    final double gap;
    if (previousContent == null) {
      gap = 0;
    } else if (isUser && prevIsUser) {
      gap = PartnerChatMetrics.remoteTurnItemGap;
    } else if (isUser && !prevIsUser) {
      gap = PartnerChatMetrics.remoteTurnGap;
    } else {
      gap = PartnerChatMetrics.remoteTurnItemGap;
    }

    switch (item) {
      case UserChatItem():
        rows.add(UserRow(item, gapBefore: gap));
      case AssistantChatItem():
        final TurnTrace? owner = item.seq == null
            ? null
            : remoteOwnerTurnOf(turns, item.seq!);
        final bool lastOfTurn =
            owner != null && lastAssistantSeqOfTurn[owner.turn] == item.seq;
        rows.add(
          AssistantRow(
            item,
            gapBefore: gap,
            forkSeq: lastOfTurn
                ? remoteForkSeqFor(transcript, item, owner)
                : null,
          ),
        );
        final RemoteFootnoteData? footnote = remoteFootnoteFor(
          transcript,
          item,
        );
        if (footnote != null) {
          rows.add(
            FootnoteRow(
              footnote,
              gapBefore: PartnerChatMetrics.remoteTurnItemGap,
            ),
          );
        }
      case ToolChatItem():
        if (item.pendingApproval != null) {
          turnTools.add(item);
          rows.add(
            ToolRow(item, remoteToolSpanFor(transcript, item), gapBefore: gap),
          );
        } else {
          final List<RemoteToolStepEntry> grouped = <RemoteToolStepEntry>[
            RemoteToolStepEntry(
              item: item,
              span: remoteToolSpanFor(transcript, item),
            ),
          ];
          turnTools.add(item);
          while (i + 1 < items.length) {
            final ChatItem next = items[i + 1];
            if (next is! ToolChatItem || next.pendingApproval != null) {
              break;
            }
            grouped.add(
              RemoteToolStepEntry(
                item: next,
                span: remoteToolSpanFor(transcript, next),
              ),
            );
            turnTools.add(next);
            i += 1;
          }
          if (grouped.length >= 2) {
            rows.add(ToolGroupRow(grouped, gapBefore: gap));
          } else {
            rows.add(
              ToolRow(
                grouped.first.item,
                grouped.first.span,
                gapBefore: gap,
              ),
            );
          }
        }
      case NoticeChatItem():
        rows.add(NoticeRow(item, gapBefore: gap));
    }
    previousContent = rows.last;
    if (rows.last is FootnoteRow) {
      previousContent = AssistantRow(
        item as AssistantChatItem,
        gapBefore: gap,
      );
    }
  }

  // 收尾最后一轮（包含提问挂起未完结轮次与缺失 turn/start 的半截缓存轮）：
  // 改动卡仅在非运行中或挂起等拍板时挂载，产物卡无论完结与否只要有交付物立即挂载在轮末！
  final bool hasPendingAsk = approvals.isNotEmpty || questions.isNotEmpty;
  if (!transcript.running || hasPendingAsk) {
    flushTurnChangeAndArtifacts();
  } else {
    emitArtifactsUpTo(null);
  }

  // 本地乐观回显：只补发还没被服务端项接住的那几条，按 requestId 或文本计数配对。
  final Map<String, int> echoConsumed = <String, int>{};
  for (final RemotePendingEcho echo in echoes) {
    final String trimmedText = echo.text.trim();
    final String pairKey = echo.requestId ?? 'text:$trimmedText';
    final int used = echoConsumed[pairKey] ?? 0;
    final int available = items.whereType<UserChatItem>().where((
      UserChatItem item,
    ) {
      if (echo.requestId != null && echo.requestId!.isNotEmpty) {
        return item.requestId == echo.requestId;
      }
      return trimmedText.isNotEmpty && item.text.trim() == trimmedText;
    }).length;
    if (available > used) {
      echoConsumed[pairKey] = used + 1;
      continue;
    }
    final bool prevIsUser =
        previousContent is UserRow || previousContent is EchoRow;
    rows.add(
      EchoRow(
        echo,
        gapBefore: prevIsUser
            ? PartnerChatMetrics.remoteTurnItemGap
            : PartnerChatMetrics.remoteTurnGap,
      ),
    );
    previousContent = rows.last;
  }
  // 电脑已接手、正文还没到：在用户那条下面补一行「等待回应」，
  // 不用空白或省略号冒充有内容。
  final bool hasStreamingAssistant = items.any(
    (ChatItem i) => i is AssistantChatItem && i.streaming,
  );
  if (transcript.running &&
      !hasPendingAsk &&
      !hasStreamingAssistant &&
      (previousContent is UserRow || previousContent is EchoRow)) {
    rows.add(
      const AwaitingReplyRow(gapBefore: PartnerChatMetrics.remoteTurnItemGap),
    );
    previousContent = rows.last;
  }
  if (sendReceipt != null) {
    rows.add(
      const SendReceiptRow(gapBefore: PartnerChatMetrics.remoteTurnItemGap),
    );
  }
  for (final ApprovalRequest req in approvals) {
    rows.add(ApprovalRow(req, gapBefore: PartnerChatMetrics.remoteTurnGap));
  }
  for (final RemoteRevokedNotice notice in revokedNotices) {
    rows.add(
      RevokedRow(notice, gapBefore: PartnerChatMetrics.remoteTurnItemGap),
    );
  }
  for (final UserQuestionRequest req in questions) {
    rows.add(QuestionRow(req, gapBefore: PartnerChatMetrics.remoteTurnGap));
  }
  if (pendingPrompts.isNotEmpty) {
    rows.add(
      PendingRow(
        pendingPrompts,
        gapBefore: PartnerChatMetrics.remoteTurnItemGap,
      ),
    );
  }
  if (gapNotice != null) {
    rows.add(const GapRow(gapBefore: PartnerChatMetrics.remoteTurnItemGap));
  }
  return rows;
}
