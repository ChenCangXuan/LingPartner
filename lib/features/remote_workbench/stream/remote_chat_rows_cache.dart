/// 远控消息流行级衍生缓存（对标 `dsh-go` `ChatRowsCache`）。
///
/// 流式吐字期间，若仅尾部流式草稿（`AssistantChatItem(seq: null, streaming: true)` 或
/// `ToolChatItem(seq: null, streaming/running)`）发生文本增量，其余输入未变，则只原地替换
/// 对应的尾部行对象，保持全部历史行对象的 `identical` 身份与主键索引，配合外层 Widget
/// 构建缓存实现「长会话流式吐字只重建末尾单行」。
library;

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart' show listEquals, visibleForTesting;

import '../models/remote_turn_artifacts.dart';
import 'remote_stream_row_builder.dart';

/// 远控消息流的行级派生缓存。
class RemoteChatRowsCache {
  List<ChatItem> _previousItems = const <ChatItem>[];
  List<RemotePendingEcho> _echoes = const <RemotePendingEcho>[];
  List<ApprovalRequest> _approvals = const <ApprovalRequest>[];
  List<UserQuestionRequest> _questions = const <UserQuestionRequest>[];
  List<RemoteTurnArtifactsGroup> _artifacts = const <RemoteTurnArtifactsGroup>[];
  List<QueuedPrompt> _pendingPrompts = const <QueuedPrompt>[];
  List<RemoteRevokedNotice> _revokedNotices = const <RemoteRevokedNotice>[];
  String? _pageReceipt;
  String? _sendReceipt;
  String? _gapNotice;
  bool _hasMoreHistory = false;
  bool _running = false;
  int _turnsLength = -1;

  List<RemoteStreamRow> _rows = const <RemoteStreamRow>[];
  Map<String, int> _index = const <String, int>{};
  int? _unchangedPrefix;

  @visibleForTesting
  int debugFullDeriveCount = 0;

  @visibleForTesting
  int debugTailReuseCount = 0;

  List<RemoteStreamRow> get rows => _rows;
  Map<String, int> get index => _index;

  /// 最近一次 [update] 是否命中「仅尾部草稿变更」快路径。
  bool get onlyDraftChanged => _unchangedPrefix != null;

  /// 命中快路径时，此下标之前的所有行保持原有对象身份。
  int? get unchangedPrefix => _unchangedPrefix;

  /// 更新缓存并返回最新行列表。
  List<RemoteStreamRow> update({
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
    final bool sameAux =
        _rows.isNotEmpty &&
        transcript.hasMoreHistory == _hasMoreHistory &&
        transcript.running == _running &&
        transcript.turns.length == _turnsLength &&
        pageReceipt == _pageReceipt &&
        sendReceipt == _sendReceipt &&
        gapNotice == _gapNotice &&
        listEquals(echoes, _echoes) &&
        listEquals(approvals, _approvals) &&
        listEquals(questions, _questions) &&
        listEquals(artifactGroups, _artifacts) &&
        listEquals(pendingPrompts, _pendingPrompts) &&
        listEquals(revokedNotices, _revokedNotices);

    List<RemoteStreamRow>? reused;
    if (sameAux) {
      reused = _tryReuseTail(_previousItems, items, running: transcript.running);
    }

    _previousItems = List<ChatItem>.of(items, growable: false);
    _echoes = List<RemotePendingEcho>.of(echoes, growable: false);
    _approvals = List<ApprovalRequest>.of(approvals, growable: false);
    _questions = List<UserQuestionRequest>.of(questions, growable: false);
    _artifacts = List<RemoteTurnArtifactsGroup>.of(
      artifactGroups,
      growable: false,
    );
    _pendingPrompts = List<QueuedPrompt>.of(pendingPrompts, growable: false);
    _revokedNotices = List<RemoteRevokedNotice>.of(
      revokedNotices,
      growable: false,
    );
    _pageReceipt = pageReceipt;
    _sendReceipt = sendReceipt;
    _gapNotice = gapNotice;
    _hasMoreHistory = transcript.hasMoreHistory;
    _running = transcript.running;
    _turnsLength = transcript.turns.length;

    if (reused != null) {
      debugTailReuseCount += 1;
      _rows = reused;
      return _rows;
    }

    debugFullDeriveCount += 1;
    _unchangedPrefix = null;
    _rows = buildRemoteStreamRows(
      transcript: transcript,
      items: items,
      echoes: echoes,
      approvals: approvals,
      questions: questions,
      artifactGroups: artifactGroups,
      pendingPrompts: pendingPrompts,
      revokedNotices: revokedNotices,
      pageReceipt: pageReceipt,
      sendReceipt: sendReceipt,
      gapNotice: gapNotice,
    );
    _index = <String, int>{
      for (int i = 0; i < _rows.length; i += 1) remoteStreamRowKey(_rows[i]): i,
    };
    return _rows;
  }

  List<RemoteStreamRow>? _tryReuseTail(
    List<ChatItem> previous,
    List<ChatItem> items, {
    required bool running,
  }) {
    if (previous.length != items.length) return null;
    int start = 0;
    while (start < items.length && identical(previous[start], items[start])) {
      start += 1;
    }
    if (start == items.length) {
      _unchangedPrefix = running && items.isNotEmpty && _isDraft(items.last)
          ? _rows.length
          : _rows.length;
      return _rows;
    }
    if (!running) return null;

    List<RemoteStreamRow> nextRows = _rows;
    int prefix = _rows.length;
    for (int i = start; i < items.length; i += 1) {
      final ChatItem before = previous[i];
      final ChatItem after = items[i];
      if (!_isDraft(before) || !_isDraft(after) || before.key != after.key) {
        return null;
      }
      if (_sameDraft(before, after)) continue;
      final ({List<RemoteStreamRow> rows, int changedAt})? updated =
          _replaceDraftRow(nextRows, before, after);
      if (updated == null) return null;
      nextRows = updated.rows;
      if (updated.changedAt < prefix) prefix = updated.changedAt;
    }
    _unchangedPrefix = prefix;
    return nextRows;
  }

  static bool _isDraft(ChatItem item) => switch (item) {
    AssistantChatItem(:final int? seq, :final bool streaming) =>
      seq == null && streaming,
    ToolChatItem(:final int? seq, :final ToolStatus status) =>
      seq == null &&
          (status == ToolStatus.streaming || status == ToolStatus.running) &&
          item.resultParts.isEmpty &&
          item.meta == null &&
          item.pendingApproval == null,
    _ => false,
  };

  static bool _sameDraft(ChatItem a, ChatItem b) => switch ((a, b)) {
    (final AssistantChatItem a, final AssistantChatItem b) =>
      a.id == b.id &&
          a.key == b.key &&
          a.text == b.text &&
          a.reasoning == b.reasoning &&
          a.streaming == b.streaming,
    (final ToolChatItem a, final ToolChatItem b) =>
      a.callId == b.callId &&
          a.name == b.name &&
          a.arguments == b.arguments &&
          a.status == b.status,
    _ => false,
  };

  ({List<RemoteStreamRow> rows, int changedAt})? _replaceDraftRow(
    List<RemoteStreamRow> rows,
    ChatItem before,
    ChatItem after,
  ) {
    final int? at = _index[before.key];
    if (at != null && at < rows.length) {
      final RemoteStreamRow current = rows[at];
      switch ((current, after)) {
        case (final AssistantRow row, final AssistantChatItem next)
            when _sameDraft(row.item, before):
          final List<RemoteStreamRow> copy = List<RemoteStreamRow>.of(rows);
          copy[at] = AssistantRow(
            next,
            gapBefore: row.gapBefore,
            forkSeq: row.forkSeq,
          );
          return (rows: copy, changedAt: at);
        case (final ToolRow row, final ToolChatItem next)
            when _sameDraft(row.item, before):
          final List<RemoteStreamRow> copy = List<RemoteStreamRow>.of(rows);
          copy[at] = ToolRow(next, row.span, gapBefore: row.gapBefore);
          return (rows: copy, changedAt: at);
        default:
          return null;
      }
    }
    if (after is! ToolChatItem) return null;
    for (int i = rows.length - 1; i >= 0; i -= 1) {
      final RemoteStreamRow row = rows[i];
      if (row is ToolGroupRow) {
        final int j = row.entries.indexWhere(
          (RemoteToolStepEntry e) => e.item.key == before.key,
        );
        if (j < 0) continue;
        if (!_sameDraft(row.entries[j].item, before)) return null;
        final List<RemoteToolStepEntry> nextEntries =
            List<RemoteToolStepEntry>.of(row.entries);
        nextEntries[j] = RemoteToolStepEntry(
          item: after,
          span: row.entries[j].span,
        );
        final List<RemoteStreamRow> copy = List<RemoteStreamRow>.of(rows);
        copy[i] = ToolGroupRow(nextEntries, gapBefore: row.gapBefore);
        return (rows: copy, changedAt: i);
      }
    }
    return null;
  }

  void clear() {
    _previousItems = const <ChatItem>[];
    _rows = const <RemoteStreamRow>[];
    _index = const <String, int>{};
    _unchangedPrefix = null;
  }
}
