/// 会话窗口条目追加、事件号水位推进与历史库写回重试协作者。
library;

import 'dart:convert';

import '../../core/events/partner_domain_event_bus.dart';
import '../../core/logging/app_logger.dart';
import '../../core/partner/present_result.dart';
import '../../data/session_history_store.dart';
import '../router_loop.dart';
import '../session_entry_json.dart';
import '../session_window.dart';
import '../session_window_rehydrate.dart';
import '../session_window_session.dart';
import '../status_tag.dart';
import '../text_sanitize.dart';
import '../tool_api.dart';
import '../tools/record_tools.dart' show RecordToolNames;
import 'runner_models.dart';

/// 管理会话窗口写回、待重试条目队列与折叠产物写回状态。
class TurnWriteBackCoordinator {
  TurnWriteBackCoordinator({
    required this.window,
    required this.seqWatermark,
    required this.sessionId,
    required this.personaKey,
    required this._clock,
    required this._windowSessionGetter,
    required this._sanitizeDisplayReply,
    this.sessionHistoryStore,
    this.afterEntriesPersisted,
  });

  final SessionWindow window;
  final SessionSeqWatermark seqWatermark;
  final String sessionId;
  final String personaKey;
  final DateTime Function() _clock;
  final PartnerSessionWindowSession? Function() _windowSessionGetter;
  final String Function(TurnOutcome outcome) _sanitizeDisplayReply;
  final PartnerSessionHistoryStore? sessionHistoryStore;
  final Future<void> Function()? afterEntriesPersisted;

  /// 写回链路的进程内状态（优先由窗口持有物承载，确保跨 runner 补写）。
  late final SessionWriteBackState _writeBack =
      _windowSessionGetter()?.writeBack ?? writeBackStateForWindow(window);

  /// 本轮写回的结果（`null` 表示没有发生写库动作）。
  WriteBackReport? _lastWriteBack;
  WriteBackReport? get lastWriteBack => _lastWriteBack;

  /// 本轮折叠产物的写回结论：true 表示折了但没落库。
  bool _foldWriteBackFailed = false;
  bool get foldWriteBackFailed => _foldWriteBackFailed;

  int? _lastTurnUserSeq;
  int? _lastTurnReplySeq;
  List<SavedNoteRef> _savedNotes = const [];
  final List<int> _lastTurnProcessSeqs = <int>[];

  final Map<int, List<String>> _worklineIdsBySeq = <int, List<String>>{};
  final Map<int, List<String>> _proposalIdsBySeq = <int, List<String>>{};
  final Map<int, Map<String, Object?>> _metadataBySeq =
      <int, Map<String, Object?>>{};

  /// 每轮入口清零写回结论，避免报旧账。
  void resetForNewTurn() {
    _lastWriteBack = null;
    _foldWriteBackFailed = false;
    _lastTurnUserSeq = null;
    _lastTurnReplySeq = null;
    _savedNotes = const [];
    _lastTurnProcessSeqs.clear();
  }

  /// 释放前清空待重试条目（必须在调用方将 `windowSession` 置空之前调用）。
  void clearPendingRetries() {
    _writeBack.pendingRetryEntries.clear();
  }

  /// 取号之前先检查历史写门禁；被阻断时记录失败报告并返回稳定失败回复。
  PartnerReply? checkWriteGateBlocked() {
    final PartnerSessionHistoryStore? store = sessionHistoryStore;
    final SessionHistoryWriteGate? writeGate =
        store is SessionHistoryWriteGate ? store as SessionHistoryWriteGate : null;
    if (writeGate == null || !writeGate.historyWriteBlocked) {
      return null;
    }
    _lastWriteBack = const WriteBackReport.writeFailed(
      statusCode: SessionHistoryWriteBlocked.code,
      rows: 0,
    );
    AppLogger.instance.e(
      'session-history-write-blocked 回填未完成，本轮不取号、不写库',
      tag: LogTag.router,
    );
    return PartnerReply.failure(
      SessionHistoryWriteBlocked.code,
      '历史还没读回来，我先不敢往下记。等会儿再试，好吗？',
      writeBackFailed: true,
      writeBackStatusCode: SessionHistoryWriteBlocked.code,
    );
  }

  /// 窗口里下一个严格升序可用的事件号。
  int nextSeq() {
    seqWatermark.raiseTo(storedMaxSeqForWindow(window));
    return seqWatermark.next(window);
  }

  /// 追加单条用户发言条目并记入 [sink]（同时落真实发送时间戳 `metadata['createdAt']`）。
  void appendUserEntry(
    String text,
    List<SessionEntry> sink, {
    DateTime? createdAt,
    Map<String, Object?>? metadata,
  }) {
    final List<SessionEntry> entries = window.entries;
    final SessionEntry entry = SessionEntry(
      seq: nextSeq(),
      role: 'user',
      text: text,
      kind: SessionEntryKind.user,
    );
    final DateTime stamp = createdAt ?? _clock();
    final Map<String, Object?> merged = <String, Object?>{
      ...?metadata,
      'createdAt': stamp.toUtc().toIso8601String(),
    };
    _metadataBySeq[entry.seq] = Map<String, Object?>.unmodifiable(merged);
    _lastTurnUserSeq = entry.seq;
    entries.add(entry);
    sink.add(entry);
  }

  /// 为本轮追加全部待入窗的用户发言，返回用于过滤历史投影的最小 user seq。
  int? appendUserEntriesForTurn({
    required List<PendingUserMessage> entriesToAppend,
    required List<SessionEntry> sink,
    required int? seedMinExcludeSeq,
  }) {
    int? firstSeq;
    for (final message in entriesToAppend) {
      final ref = message.inputRef!;
      final anchor = ref.quotedItem;
      final attsForEntry = message.persistedAttachments;
      appendUserEntry(
        message.text,
        sink,
        createdAt: message.at,
        metadata: <String, Object?>{
          'inputRef': ref.toJson(),
          if (anchor != null) 'contextAnchor': anchor.toJson(),
          if (attsForEntry.isNotEmpty)
            'attachments': [for (final a in attsForEntry) a.toJson()],
        },
      );
      final int addedSeq = window.entries.last.seq;
      if (attsForEntry.isNotEmpty) {
        _windowSessionGetter()?.noteUserAttachments(addedSeq, attsForEntry);
      }
      firstSeq ??= addedSeq;
    }
    if (seedMinExcludeSeq != null && firstSeq != null) {
      return seedMinExcludeSeq < firstSeq ? seedMinExcludeSeq : firstSeq;
    }
    return seedMinExcludeSeq ?? firstSeq;
  }

  // Only the successful record_create return value identifies a new note.
  // Tool arguments, model prose, read results and edits are never receipts.
  static List<SavedNoteRef> savedNotesOf(TurnOutcome outcome, List<String> plans) {
    final ids = <String>{};
    final pending = <String>{};
    final notes = <SavedNoteRef>[];
    for (final call in outcome.toolCalls) {
      if (!call.result.ok) continue;
      final payload = call.result.payload;
      if (payload == null) continue;
      final plan = payload['proposalId'];
      if (plan is String && payload['status'] == 'pending_confirmation' &&
          plans.contains(plan)) {
        pending.add(plan);
      }
      if (call.name != RecordToolNames.create) continue;
      if (payload['record'] case {'typeKey': 'note', 'id': final String id}) {
        if (id.trim().isNotEmpty && ids.add(id)) {
          notes.add((id: id, afterPlans: pending.length));
        }
      }
    }
    return List.unmodifiable(notes);
  }

  /// 按 `TurnOutcome.timeline` 真实时序追加本轮过程正文、工具调用/结果与终态结论。
  void appendTurnEntries(
    TurnOutcome outcome,
    List<SessionEntry> sink, {
    List<String> worklineIds = const <String>[],
    List<String> proposalIds = const <String>[],
    Map<String, String> promiseChannels = const <String, String>{},
  }) {
    final List<SessionEntry> entries = window.entries;
    // 终态正文与中间发言共用同一条清洗链：`_sanitizeDisplayReply` 由装配层注入
    // （`ConversationRunner._sanitizeOutcomeDisplayReply` → `sanitizeUserFacingText`），
    // 尾部 `[[SILENT]]` 就在那里剥掉。这里再兜一层纯函数，防注入实现漏剥：
    // 模型把静默标记追加在正文尾巴上时，判静默（精确相等）不成立，整段会当正文落库。
    final String reply = stripTrailingSilentMarker(_sanitizeDisplayReply(outcome));
    _savedNotes = savedNotesOf(outcome, proposalIds);
    final String effectiveReply = reply.isNotEmpty
        ? reply
        : proposalIds.isNotEmpty
            ? '请确认以下事项：'
            : _savedNotes.isNotEmpty ? '已保存笔记。' : '';

    void writeSpoken(String raw, {DateTime? at}) {
      final String spoken = sanitizeUserFacingText(stripStatusBlocks(raw));
      if (spoken.isEmpty) return;
      final SessionEntry entry = SessionEntry(
        seq: nextSeq(),
        role: 'assistant',
        text: spoken,
        kind: SessionEntryKind.intermediate,
      );
      _metadataBySeq[entry.seq] = Map<String, Object?>.unmodifiable(
        <String, Object?>{
          'createdAt': (at ?? _clock()).toUtc().toIso8601String(),
        },
      );
      _lastTurnProcessSeqs.add(entry.seq);
      entries.add(entry);
      sink.add(entry);
    }

    void writeToolCall(ToolCallRecord call) {
      final SessionEntry callEntry = SessionEntry(
        seq: nextSeq(),
        role: 'assistant',
        text: '${call.name} ${call.argumentsJson}',
        kind: SessionEntryKind.toolCall,
      );
      entries.add(callEntry);
      sink.add(callEntry);
      final SessionEntry resultEntry = SessionEntry(
        seq: nextSeq(),
        role: 'tool',
        text: _toolResultText(call.result),
        kind: SessionEntryKind.toolResult,
      );
      entries.add(resultEntry);
      sink.add(resultEntry);
    }

    final List<TurnLedgerItem> timeline = outcome.timeline;
    if (timeline.isEmpty) {
      for (final String piece in outcome.intermediateReplies) {
        writeSpoken(piece);
      }
      for (final ToolCallRecord call in outcome.toolCalls) {
        writeToolCall(call);
      }
    } else {
      for (final TurnLedgerItem item in timeline) {
        final ToolCallRecord? call = item.call;
        if (call != null) {
          writeToolCall(call);
        } else {
          writeSpoken(item.text ?? '', at: item.at);
        }
      }
    }

    if (effectiveReply.isNotEmpty) {
      final SessionEntry assistant = SessionEntry(
        seq: nextSeq(),
        role: 'assistant',
        text: effectiveReply,
        kind: SessionEntryKind.assistant,
      );
      _metadataBySeq[assistant.seq] = Map<String, Object?>.unmodifiable(
        <String, Object?>{
          'createdAt': _clock().toUtc().toIso8601String(),
          if (_savedNotes.isNotEmpty)
            'savedNotes': [
              for (final note in _savedNotes)
                {'id': note.id, 'afterPlans': note.afterPlans},
            ],
          if (promiseChannels.isNotEmpty)
            'promiseDeliveries': <Map<String, Object?>>[
              for (final MapEntry<String, String> entry
                  in promiseChannels.entries)
                <String, Object?>{
                  'promiseId': entry.key,
                  'channel': entry.value,
                },
            ],
        },
      );
      if (worklineIds.isNotEmpty) {
        _worklineIdsBySeq[assistant.seq] = List<String>.unmodifiable(
          worklineIds,
        );
      }
      if (proposalIds.isNotEmpty) {
        _proposalIdsBySeq[assistant.seq] = List<String>.unmodifiable(
          proposalIds,
        );
      }
      _lastTurnReplySeq = assistant.seq;
      entries.add(assistant);
      sink.add(assistant);
    }
  }

  /// 中止轮只保留用户句并收口（丢弃回答侧与本轮新折叠产物）。
  Future<PartnerReply> abortKeepingUser(
    List<SessionEntry> newEntries,
    String reasonLog,
  ) async {
    await persistNewEntries(newEntries, includeDigests: false);
    AppLogger.instance.i(reasonLog, tag: LogTag.router);
    return withWriteBack(PartnerReply.cancelled());
  }

  /// 把本轮新增条目、上轮写失败重试条目与尚未落库的折叠产物统一写入历史库。
  Future<void> persistNewEntries(
    List<SessionEntry> newEntries, {
    bool includeDigests = true,
  }) async {
    final Set<int> stored = await _rowsKnownStored();
    final Map<int, Map<String, Object?>> payloads =
        <int, Map<String, Object?>>{};
    final List<SessionEntry> pending = <SessionEntry>[
      ..._writeBack.pendingRetryEntries,
      ...newEntries,
    ];
    for (final SessionEntry entry in pending) {
      final int rowKey = historyRowKeyOf(entry);
      if (stored.contains(rowKey)) continue;
      final List<String>? worklineIds = _worklineIdsBySeq[rowKey];
      final List<String>? proposalIds = _proposalIdsBySeq[rowKey];
      final Map<String, Object?>? metadata = _metadataBySeq[rowKey];
      final bool hasWorklines = worklineIds != null && worklineIds.isNotEmpty;
      final bool hasProposals = proposalIds != null && proposalIds.isNotEmpty;
      final bool hasMeta = metadata != null && metadata.isNotEmpty;
      payloads[rowKey] = (!hasWorklines && !hasProposals && !hasMeta)
          ? encodeSessionEntry(entry)
          : encodeSessionEntryWithMetadata(
              entry,
              worklineIds: worklineIds ?? const <String>[],
              proposalIds: proposalIds ?? const <String>[],
              metadata: metadata,
            );
    }
    final Map<int, Map<String, Object?>> digests = includeDigests
        ? _pendingDigestPayloads(stored)
        : const <int, Map<String, Object?>>{};
    payloads.addAll(digests);
    if (payloads.isEmpty) {
      _lastWriteBack = const WriteBackReport.writeSkipped();
      _foldWriteBackFailed = false;
      return;
    }
    await _writePayloads(payloads, digestRowKeys: digests.keys.toSet());
    if (_lastWriteBack?.failed ?? false) {
      for (final SessionEntry entry in pending) {
        if (entry.kind == SessionEntryKind.digest) continue;
        if (_writeBack.pendingRetryEntries.contains(entry)) continue;
        _writeBack.pendingRetryEntries.add(entry);
      }
    } else {
      _writeBack.pendingRetryEntries.clear();
      for (final int rowKey in payloads.keys) {
        _worklineIdsBySeq.remove(rowKey);
        _proposalIdsBySeq.remove(rowKey);
        _metadataBySeq.remove(rowKey);
      }
    }
  }

  /// 把本轮写回结论与真实条目序号挂到返回值上（唯一一处转述）。
  PartnerReply withWriteBack(PartnerReply reply) {
    final WriteBackReport? report = _lastWriteBack;
    final bool failed = report?.failed ?? false;
    return reply.withWriteBack(
      writeBackFailed: failed,
      writeBackStatusCode: failed ? report!.statusCode : null,
      foldWriteBackFailed: _foldWriteBackFailed,
      userSeq: _lastTurnUserSeq,
      replySeq: _lastTurnReplySeq,
      savedNotes: _savedNotes,
      processSeqs: _lastTurnProcessSeqs.isEmpty
          ? const <int>[]
          : List<int>.unmodifiable(_lastTurnProcessSeqs),
    );
  }

  Map<int, Map<String, Object?>> _pendingDigestPayloads(Set<int> stored) {
    final Map<int, Map<String, Object?>> payloads =
        <int, Map<String, Object?>>{};
    for (final SessionEntry entry in window.entries) {
      if (entry.kind != SessionEntryKind.digest) continue;
      final int rowKey = digestHistoryRowKey(entry.seq);
      if (stored.contains(rowKey)) continue;
      payloads[rowKey] = encodeSessionEntry(entry);
    }
    return payloads;
  }

  Future<Set<int>> _rowsKnownStored() async {
    final Set<int>? cached = _writeBack.storedRowKeys;
    if (cached != null) return cached;
    final PartnerSessionHistoryStore? store = sessionHistoryStore;
    if (store == null) {
      return _writeBack.storedRowKeys = <int>{..._writeBack.writtenRowKeys};
    }
    Set<int> keys;
    try {
      final List<Map<String, Object?>> payloads =
          await store.payloadsOf(sessionId);
      keys = <int>{};
      for (final Map<String, Object?> payload in payloads) {
        final SessionEntry? entry = decodeSessionEntry(payload);
        if (entry == null) {
          final Object? rawSeq = payload['seq'];
          if (rawSeq is int) keys.add(rawSeq);
          continue;
        }
        keys.add(historyRowKeyOf(entry));
      }
    } catch (error) {
      AppLogger.instance.w(
        'session-history-rowkeys-failed（退回本地已知） '
        'type=${error.runtimeType}',
        tag: LogTag.router,
      );
      keys = <int>{..._writeBack.writtenRowKeys};
    }
    return _writeBack.storedRowKeys = <int>{
      ...keys,
      ..._writeBack.writtenRowKeys,
    };
  }

  Future<void> _writePayloads(
    Map<int, Map<String, Object?>> payloads, {
    required Set<int> digestRowKeys,
  }) async {
    final PartnerSessionHistoryStore? store = sessionHistoryStore;
    if (store == null) return;
    if (payloads.isEmpty) return;
    try {
      await store.putAll(sessionId, payloads);
      _writeBack.writtenRowKeys.addAll(payloads.keys);
      _windowSessionGetter()?.noteStoredMaxSeq(_maxEventSeqIn(payloads));
      _writeBack.storedRowKeys = <int>{
        ...?_writeBack.storedRowKeys,
        ...payloads.keys,
      };
      _lastWriteBack = WriteBackReport.writeSucceeded(rows: payloads.length);
      _foldWriteBackFailed = false;
      PartnerDomainEventBus.shared.emit(
        PartnerConversationUpdatedEvent(
          sessionId: sessionId,
          personaKey: personaKey,
          source: 'persist',
          occurredAt: _clock(),
        ),
      );
    } catch (error) {
      final bool foldFailed = digestRowKeys.isNotEmpty;
      final String code = error is SessionHistoryWriteBlocked
          ? SessionHistoryWriteBlocked.code
          : 'session-history-write-failed';
      _lastWriteBack = WriteBackReport.writeFailed(
        statusCode: code,
        rows: payloads.length,
        errorType: error.runtimeType.toString(),
      );
      _foldWriteBackFailed = foldFailed;
      AppLogger.instance.e(
        'session-history-write-failed code=$code rows=${payloads.length} '
        'fold=${foldFailed ? 'failed' : 'ok'}',
        tag: LogTag.router,
        error: error,
      );
      return;
    }
    final Future<void> Function()? after = afterEntriesPersisted;
    if (after != null) {
      try {
        await after();
      } catch (error) {
        AppLogger.instance.w(
          'session-history-refresh-failed type=${error.runtimeType}',
          tag: LogTag.router,
        );
      }
    }
  }

  static int _maxEventSeqIn(Map<int, Map<String, Object?>> payloads) {
    int max = 0;
    for (final Map<String, Object?> payload in payloads.values) {
      final SessionEntry? entry = decodeSessionEntry(payload);
      final int seq =
          entry?.seq ?? (payload['seq'] is int ? payload['seq']! as int : 0);
      if (seq > max) max = seq;
      for (final int lineage in entry?.lineage ?? const <int>[]) {
        if (lineage > max) max = lineage;
      }
    }
    return max;
  }

  static String _toolResultText(ToolResult result) {
    final String? error = result.error;
    if (error != null) return 'error: $error';
    final Map<String, Object?>? payload = result.payload;
    if (payload != null && payload.isNotEmpty) {
      try {
        return jsonEncode(payload);
      } catch (_) {
        return '（无正文）';
      }
    }
    return '（无正文）';
  }
}
