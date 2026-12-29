/// 对话经历与线索六域抽取器（契约 `04` §4.7.10 B；V1.3-W5a）。
///
/// 职责：
/// 1. 按原发时刻和内容版本读尚未处理的当前可见伙伴原话，并保留连续位置与待补缺口；
/// 2. 经 `MemoryStore.write` 把对话事实覆盖写入全部六个 L3 分区
///    （`episodes` / `impressions` / `beliefs` / `work_context` /
///     `environment_facts` / `action_experience`），落盘状态由类型 × 状态矩阵决定
///    （episode / action_experience 落 active，其余四类落 candidate），
///    每条带 `session:<sessionId>@<seq>` 来源坐标；
/// 3. 同步运行人物提及抽取并写入 `person_relations`；
/// 4. 仅在写入成功且模型通道完成抽取后推进持久化水位线。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../business/logical_day.dart';
import '../core/logging/app_logger.dart';
import '../data/memory/candidate_promoter.dart';
import '../data/memory/memory_document.dart';
import '../data/memory/memory_errors.dart';
import '../data/memory/memory_path_jail.dart';
import '../data/memory/memory_store.dart';
import '../data/memory/memory_types.dart';
import '../data/memory/memory_write_validator.dart';
import '../data/memory/person_table.dart';
import '../data/memory/stamped_ids.dart';
import '../data/session_history_store.dart';
import '../router/model_client.dart';
import '../router/session_registry.dart';
import '../router/watermark.dart';
import 'person_mention_extractor.dart';

part 'conversation_extraction_checkpoint.dart';
part 'conversation_extraction_fingerprint.dart';
part 'conversation_extraction_parser.dart';

/// 单次对话抽取结果摘要（不含隐私正文）。
class ConversationExtractReport {
  const ConversationExtractReport({
    this.scannedTurns = 0,
    this.writtenCandidates = 0,
    this.personMentions = 0,
    this.reason = 'ok',
    this.countsByType = const <String, int>{},
  });

  final int scannedTurns;
  final int writtenCandidates;
  final int personMentions;
  final String reason;
  final Map<String, int> countsByType;

  @override
  String toString() =>
      'extract(scanned=$scannedTurns written=$writtenCandidates '
      'persons=$personMentions reason=$reason)';
}

/// 对话 L3 六域抽取器。
class ConversationMemoryExtractor {
  ConversationMemoryExtractor({
    required this.store,
    required this.historyStore,
    required this.watermarks,
    required this.personaKey,
    this.personTable,
    this.clientProvider,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final MemoryStore store;
  final PartnerSessionHistoryStore historyStore;
  final WatermarkStore watermarks;
  final String personaKey;
  final PersonTable? personTable;
  final RouterModelClient? Function()? clientProvider;
  final DateTime Function() _clock;

  /// 单轮最多送检多少条对话行，避免积压过长撑爆抽提上下文。
  static const int maxTurnsPerBatch = 60;

  String get _extractWatermarkScope => 'extract:$personaKey';
  String get _mentionWatermarkScope => 'extract_mentions:$personaKey';
  _ExtractionCheckpointStore get _extractCheckpoints =>
      _ExtractionCheckpointStore(
        kv: watermarks.kv,
        namespace: 'l3:$personaKey',
      );
  _ExtractionCheckpointStore get _mentionCheckpoints =>
      _ExtractionCheckpointStore(
        kv: watermarks.kv,
        namespace: 'mentions:$personaKey',
      );

  /// 抽取未处理对话（[sessionIds] 缺省扫描当前伙伴主对话；[beforeExclusive] 限制只抽该日界前的记录）。
  Future<ConversationExtractReport> extractPending({
    List<String>? sessionIds,
    DateTime? beforeExclusive,
  }) async {
    final List<String> resolvedSessionIds = <String>[];
    for (final String sessionId
        in sessionIds ??
            <String>[PartnerSessionIds.mainConversationFor(personaKey)]) {
      if (sessionId.isNotEmpty && !resolvedSessionIds.contains(sessionId)) {
        resolvedSessionIds.add(sessionId);
      }
    }
    final _ExtractionCheckpointStore l3Store = _extractCheckpoints;
    final List<_PendingL3Session> pendingBatches = <_PendingL3Session>[];
    int pendingTurnCount = 0;

    for (final String sessionId in resolvedSessionIds) {
      final List<PartnerHistoryRowSnapshot> rows = await historyStore
          .payloadsWithUpdatedAtOf(sessionId);
      if (rows.isEmpty) continue;
      final Set<int> shadowedSeqs = _shadowedSeqs(rows);
      final _SessionExtractionCursor cursor = await _loadOrMigrateCursor(
        store: l3Store,
        sessionId: sessionId,
        rows: rows,
        shadowedSeqs: shadowedSeqs,
        beforeExclusive: beforeExclusive,
        watermarkKey: watermarks.keyFor(_extractWatermarkScope),
        watermarkScope: _extractWatermarkScope,
      );
      bool dirty = false;
      final List<({PartnerHistoryRowSnapshot row, String digest})> candidates =
          <({PartnerHistoryRowSnapshot row, String digest})>[];
      for (final PartnerHistoryRowSnapshot row in rows) {
        if (row.seq <= 0 || shadowedSeqs.contains(row.seq)) continue;
        final String digest = _payloadDigest(row.payload);
        if (!_isExtractableTurn(row.payload)) {
          if (!cursor.covers(row.seq, digest)) {
            cursor.versions[row.seq] = digest;
            dirty = true;
          }
          continue;
        }
        if (beforeExclusive != null &&
            !row.updatedAt.isBefore(beforeExclusive)) {
          continue;
        }
        if (cursor.covers(row.seq, digest)) continue;
        candidates.add((row: row, digest: digest));
      }
      candidates.sort((a, b) {
        final int byTime = a.row.updatedAt.compareTo(b.row.updatedAt);
        return byTime != 0 ? byTime : a.row.seq.compareTo(b.row.seq);
      });
      final List<({PartnerHistoryRowSnapshot row, String digest})> selected =
          candidates.length > maxTurnsPerBatch
          ? candidates.sublist(0, maxTurnsPerBatch)
          : candidates;
      if (selected.isNotEmpty) {
        pendingTurnCount += selected.length;
        pendingBatches.add(
          _PendingL3Session(
            sessionId: sessionId,
            rows: rows,
            shadowedSeqs: shadowedSeqs,
            cursor: cursor,
            turns: selected,
            dirty: dirty,
          ),
        );
      } else if (dirty) {
        await _saveAndSyncL3(
          l3Store,
          sessionId: sessionId,
          rows: rows,
          shadowedSeqs: shadowedSeqs,
          cursor: cursor,
        );
      }
    }

    int persons = 0;
    if (resolvedSessionIds.isNotEmpty) {
      persons = await _extractAndAdvanceMentions(
        sessionIds: resolvedSessionIds,
        beforeExclusive: beforeExclusive,
      );
    }

    if (pendingBatches.isEmpty) {
      return ConversationExtractReport(
        scannedTurns: 0,
        writtenCandidates: 0,
        personMentions: persons,
        reason: 'no_pending_turns',
      );
    }

    final RouterModelClient? client = clientProvider?.call();
    if (client == null) {
      for (final _PendingL3Session pending in pendingBatches) {
        if (pending.dirty) {
          await _saveAndSyncL3(
            l3Store,
            sessionId: pending.sessionId,
            rows: pending.rows,
            shadowedSeqs: pending.shadowedSeqs,
            cursor: pending.cursor,
          );
        }
      }
      return ConversationExtractReport(
        scannedTurns: pendingTurnCount,
        writtenCandidates: 0,
        personMentions: persons,
        reason: 'no-model-channel',
      );
    }

    int scanned = 0;
    int written = 0;
    int failedBatches = 0;
    final Map<String, int> counts = <String, int>{};

    for (final _PendingL3Session batch in pendingBatches) {
      scanned += batch.turns.length;
      final List<_ExtractedItem>? parsed = await _invokeModel(
        client: client,
        sessionId: batch.sessionId,
        turns: <PartnerHistoryRowSnapshot>[
          for (final ({PartnerHistoryRowSnapshot row, String digest}) turn
              in batch.turns)
            turn.row,
        ],
      );
      if (parsed == null) {
        // 模型调用失败时不推进该会话的水位，留待下一轮重抽。
        failedBatches += 1;
        if (batch.dirty) {
          await _saveAndSyncL3(
            l3Store,
            sessionId: batch.sessionId,
            rows: batch.rows,
            shadowedSeqs: batch.shadowedSeqs,
            cursor: batch.cursor,
          );
        }
        continue;
      }
      final Map<int, DateTime> turnTimeBySeq = <int, DateTime>{
        for (final ({PartnerHistoryRowSnapshot row, String digest}) turn
            in batch.turns)
          turn.row.seq: turn.row.updatedAt,
      };
      final Map<int, String> digestBySeq = <int, String>{
        for (final ({PartnerHistoryRowSnapshot row, String digest}) turn
            in batch.turns)
          turn.row.seq: turn.digest,
      };
      final Set<int> validSeqs = turnTimeBySeq.keys.toSet();
      final int maxBatchSeq = batch.turns
          .map(
            (({PartnerHistoryRowSnapshot row, String digest}) turn) =>
                turn.row.seq,
          )
          .reduce((int a, int b) => a > b ? a : b);
      final DateTime fallbackTurnTime = batch.turns
          .map(
            (({PartnerHistoryRowSnapshot row, String digest}) turn) =>
                turn.row.updatedAt,
          )
          .reduce((DateTime a, DateTime b) => a.isAfter(b) ? a : b);
      bool allWritesOk = true;
      for (final _ExtractedItem item in parsed) {
        final List<int> itemSeqs = item.seqs
            .where(validSeqs.contains)
            .toSet()
            .toList(growable: false);
        final List<String> sources = itemSeqs.isEmpty
            ? <String>['session:${batch.sessionId}@$maxBatchSeq']
            : <String>[
                for (final int seq in itemSeqs)
                  'session:${batch.sessionId}@$seq',
              ];
        DateTime itemTime = fallbackTurnTime;
        if (itemSeqs.isNotEmpty) {
          itemTime = itemSeqs
              .map((int seq) => turnTimeBySeq[seq]!)
              .reduce((DateTime a, DateTime b) => a.isAfter(b) ? a : b);
        }
        final List<int> versionSeqs = itemSeqs.isEmpty
            ? <int>[maxBatchSeq]
            : itemSeqs;
        final String versionKey = _sourceVersionKey([
          for (final int seq in versionSeqs)
            (seq: seq, digest: digestBySeq[seq]),
        ]);
        final bool ok = await _writeCandidate(
          item: item,
          sources: sources,
          sessionId: batch.sessionId,
          occurredAt: itemTime,
          sourceVersionKey: versionKey,
        );
        if (ok) {
          written += 1;
          counts[item.type.wire] = (counts[item.type.wire] ?? 0) + 1;
        } else {
          allWritesOk = false;
        }
      }
      if (allWritesOk) {
        for (final ({PartnerHistoryRowSnapshot row, String digest}) turn
            in batch.turns) {
          batch.cursor.versions[turn.row.seq] = turn.digest;
        }
        batch.dirty = true;
      } else {
        failedBatches += 1;
      }
      if (batch.dirty) {
        await _saveAndSyncL3(
          l3Store,
          sessionId: batch.sessionId,
          rows: batch.rows,
          shadowedSeqs: batch.shadowedSeqs,
          cursor: batch.cursor,
        );
      }
    }

    final String reportReason = failedBatches > 0 ? 'model-failed' : 'ok';
    AppLogger.instance.i(
      '对话六域抽取完成 scanned=$scanned written=$written persons=$persons reason=$reportReason',
      tag: LogTag.router,
    );
    return ConversationExtractReport(
      scannedTurns: scanned,
      writtenCandidates: written,
      personMentions: persons,
      reason: reportReason,
      countsByType: counts,
    );
  }

  Future<int> _extractAndAdvanceMentions({
    required List<String> sessionIds,
    DateTime? beforeExclusive,
  }) async {
    int total = 0;
    // 同一批次跨轮重名只写一次：同一段会话里反复提到同一个人，是他被提了多次，
    // 不是「又出现了一个新人」；逐轮 upsert 会把 mention_count 按轮数抬高。
    final _ExtractionCheckpointStore checkpointStore = _mentionCheckpoints;
    final PersonTable? table = personTable;
    for (final String sessionId in sessionIds) {
      final List<PartnerHistoryRowSnapshot> rows = await historyStore
          .payloadsWithUpdatedAtOf(sessionId);
      if (rows.isEmpty) continue;
      final Set<int> shadowedSeqs = _shadowedSeqs(rows);
      final _SessionExtractionCursor cursor = await _loadOrMigrateCursor(
        store: checkpointStore,
        sessionId: sessionId,
        rows: rows,
        shadowedSeqs: shadowedSeqs,
        beforeExclusive: beforeExclusive,
        watermarkKey: watermarks.keyFor(_mentionWatermarkScope),
        watermarkScope: _mentionWatermarkScope,
      );
      final List<({PartnerHistoryRowSnapshot row, String digest})> fresh =
          <({PartnerHistoryRowSnapshot row, String digest})>[];
      for (final PartnerHistoryRowSnapshot row in rows) {
        if (row.seq <= 0 || shadowedSeqs.contains(row.seq)) continue;
        final String digest = _payloadDigest(row.payload);
        if (cursor.covers(row.seq, digest)) continue;
        if (beforeExclusive != null &&
            !row.updatedAt.isBefore(beforeExclusive)) {
          continue;
        }
        if (_isUserMentionTurn(row.payload)) {
          fresh.add((row: row, digest: digest));
        }
      }
      fresh.sort((a, b) {
        final int byTime = a.row.updatedAt.compareTo(b.row.updatedAt);
        return byTime != 0 ? byTime : a.row.seq.compareTo(b.row.seq);
      });
      final Set<String> mentionedThisSession = <String>{};
      if (table != null) {
        for (final ({PartnerHistoryRowSnapshot row, String digest}) entry
            in fresh) {
          final PartnerHistoryRowSnapshot row = entry.row;
          final String text = '${row.payload['text'] ?? ''}'.trim();
          if (text.isEmpty) continue;
          final String refId = 'session:$sessionId@${row.seq}';
          final List<PersonDraft> drafts = PersonMentionExtractor.extract(
            text: text,
            episodeId: refId,
            mentionedAt: row.updatedAt,
          );
          for (final PersonDraft draft in drafts) {
            if (!mentionedThisSession.add(draft.name)) continue;
            final PersonWriteResult result = await table.upsert(
              personaKey,
              draft,
            );
            // 只有真正落库的才计数：命中多个候选时 upsert 不写库，那不是一次提及。
            if (result.ok) total += 1;
          }
        }
      }
      bool dirty = false;
      for (final PartnerHistoryRowSnapshot row in rows) {
        if (row.seq <= 0 || shadowedSeqs.contains(row.seq)) continue;
        if (beforeExclusive != null &&
            !row.updatedAt.isBefore(beforeExclusive)) {
          continue;
        }
        final String digest = _payloadDigest(row.payload);
        if (!cursor.covers(row.seq, digest)) {
          cursor.versions[row.seq] = digest;
          dirty = true;
        }
      }
      final int throughSeq = _contiguousThrough(
        rows: rows,
        shadowedSeqs: shadowedSeqs,
        cursor: cursor,
      );
      if (throughSeq != cursor.throughSeq) {
        cursor.throughSeq = throughSeq;
        dirty = true;
      }
      if (dirty) {
        await checkpointStore.saveSession(sessionId, cursor);
      }
      await _advanceContiguousWatermark(
        scope: _mentionWatermarkScope,
        sessionId: sessionId,
        rows: rows,
        shadowedSeqs: shadowedSeqs,
        cursor: cursor,
      );
    }
    return total;
  }

  Future<_SessionExtractionCursor> _loadOrMigrateCursor({
    required _ExtractionCheckpointStore store,
    required String sessionId,
    required List<PartnerHistoryRowSnapshot> rows,
    required Set<int> shadowedSeqs,
    required DateTime? beforeExclusive,
    required String watermarkKey,
    required String watermarkScope,
  }) async {
    final _SessionExtractionCursor? existing = await store.loadSession(
      sessionId,
    );
    if (existing != null) return existing;

    final _SessionExtractionCursor cursor = _SessionExtractionCursor();
    final int? legacyMax = await store.loadLegacyCoveredRevision(
      watermarkKey: watermarkKey,
      watermarkScope: watermarkScope,
      sessionId: sessionId,
    );
    if (legacyMax != null && legacyMax > 0) {
      for (final PartnerHistoryRowSnapshot row in rows) {
        if (row.seq <= 0 ||
            row.seq > legacyMax ||
            shadowedSeqs.contains(row.seq)) {
          continue;
        }
        if (beforeExclusive != null &&
            !row.updatedAt.isBefore(beforeExclusive)) {
          continue;
        }
        cursor.versions[row.seq] = _payloadDigest(row.payload);
      }
    }
    cursor.throughSeq = _contiguousThrough(
      rows: rows,
      shadowedSeqs: shadowedSeqs,
      cursor: cursor,
    );
    await store.saveSession(sessionId, cursor);
    return cursor;
  }

  Future<void> _saveAndSyncL3(
    _ExtractionCheckpointStore store, {
    required String sessionId,
    required List<PartnerHistoryRowSnapshot> rows,
    required Set<int> shadowedSeqs,
    required _SessionExtractionCursor cursor,
  }) async {
    final int throughSeq = _contiguousThrough(
      rows: rows,
      shadowedSeqs: shadowedSeqs,
      cursor: cursor,
    );
    cursor.throughSeq = throughSeq;
    await store.saveSession(sessionId, cursor);
    await _advanceContiguousWatermark(
      scope: _extractWatermarkScope,
      sessionId: sessionId,
      rows: rows,
      shadowedSeqs: shadowedSeqs,
      cursor: cursor,
    );
  }

  Future<void> _advanceContiguousWatermark({
    required String scope,
    required String sessionId,
    required List<PartnerHistoryRowSnapshot> rows,
    required Set<int> shadowedSeqs,
    required _SessionExtractionCursor cursor,
  }) async {
    final int throughSeq = _contiguousThrough(
      rows: rows,
      shadowedSeqs: shadowedSeqs,
      cursor: cursor,
    );
    if (throughSeq > 0) {
      await watermarks.advance(scope, <WatermarkEntry>[
        WatermarkEntry(objectId: sessionId, revision: throughSeq),
      ]);
    }
  }

  static int _contiguousThrough({
    required List<PartnerHistoryRowSnapshot> rows,
    required Set<int> shadowedSeqs,
    required _SessionExtractionCursor cursor,
  }) {
    final List<int> rowSeqs = <int>{
      for (final PartnerHistoryRowSnapshot row in rows)
        if (row.seq > 0) row.seq,
    }.toList()..sort();
    int throughSeq = 0;
    for (final int seq in rowSeqs) {
      if (shadowedSeqs.contains(seq) || cursor.versions.containsKey(seq)) {
        throughSeq = seq;
      } else {
        break;
      }
    }
    return throughSeq;
  }

  Future<List<_ExtractedItem>?> _invokeModel({
    required RouterModelClient client,
    required String sessionId,
    required List<PartnerHistoryRowSnapshot> turns,
  }) async {
    final Set<int> validSeqs = <int>{
      for (final PartnerHistoryRowSnapshot row in turns) row.seq,
    };
    final String prompt = jsonEncode(<String, Object?>{
      'task': 'extract_conversation_l3_candidates',
      'personaKey': personaKey,
      'sessionId': sessionId,
      'maxSummaryLength': MemoryLimits.maxSummaryLength,
      'targetTypes': const <String>[
        'episode',
        'impression_relation',
        'belief',
        'work_context',
        'environment_fact',
        'action_experience',
      ],
      'messages': <Map<String, Object?>>[
        for (final PartnerHistoryRowSnapshot row in turns)
          <String, Object?>{
            'seq': row.seq,
            'role': row.payload['role'],
            'text': '${row.payload['text'] ?? ''}'.trim(),
            'at': row.updatedAt.toUtc().toIso8601String(),
          },
      ],
    });
    final List<ModelMessage> messages = <ModelMessage>[
      ModelMessage.system(_conversationExtractSystemPrompt),
      ModelMessage.user(prompt),
    ];
    try {
      List<String> latestIssues = const <String>[];
      for (
        int attempt = 1;
        attempt <= _maxExtractValidationAttempts;
        attempt++
      ) {
        final ModelResponse response = await client.complete(
          ModelRequest(messages: List<ModelMessage>.unmodifiable(messages)),
        );
        final _ExtractParseOutcome outcome =
            _parseAndValidateExtractionResponse(
              response.content,
              validSeqs: validSeqs,
            );
        if (outcome.issues.isEmpty) {
          return outcome.items;
        }
        latestIssues = outcome.issues;
        if (attempt < _maxExtractValidationAttempts) {
          messages.add(ModelMessage.assistant(response.content));
          messages.add(
            ModelMessage.user(
              _buildExtractionRetryPrompt(attempt, outcome.issues),
            ),
          );
        }
      }
      AppLogger.instance.w(
        '对话抽取硬校验失败 attempts=$_maxExtractValidationAttempts '
        'issues=${latestIssues.length}',
        tag: LogTag.router,
      );
      return null;
    } on Object catch (error) {
      AppLogger.instance.w(
        '对话六域抽取模型失败 type=${error.runtimeType}',
        tag: LogTag.router,
      );
      return null;
    }
  }

  Future<bool> _writeCandidate({
    required _ExtractedItem item,
    required List<String> sources,
    required String sessionId,
    required DateTime occurredAt,
    required String sourceVersionKey,
  }) async {
    final MemoryArea? area = MemoryArea.areaOfType(item.type);
    if (area == null) return false;
    final DateTime now = _clock();
    final String nowIso = now.toUtc().toIso8601String();
    final String occurredIso = occurredAt.toUtc().toIso8601String();
    // 编号由身份、来源版本和内容稳定派生，重试命中同一路径可直接幂等确认；
    // episode 使用独立的 `ep-` 前缀，不占用日汇总的 `StampedIds.episodeForPersona` 槽位。
    final ({DateTime dayStart, DateTime dayEnd}) period = LogicalDay.boundaryAt(
      occurredAt,
    );
    final String identity = <String>[
      personaKey,
      sessionId,
      sourceVersionKey,
      item.type.wire,
      sources.join(','),
      item.summary,
      item.body,
      item.counterparty,
    ].join('\u0000');
    final int identitySalt = _stableSalt(identity);
    final int identitySequence = _stableSequence(identity);
    final String prefix = item.type == MemoryType.episode
        ? 'ep'
        : item.type.prefix;
    final String objectId =
        '$prefix-${StampedIds.timeSorted(occurredAt, identitySequence, salt: identitySalt)}';
    // 落盘状态由类型 × 状态矩阵决定：episode / action_experience 不接受
    // candidate，直接落 active；其余四类维持 candidate。
    final MemoryStatus status =
        MemoryStateMatrix.allows(item.type, MemoryStatus.candidate)
        ? MemoryStatus.candidate
        : MemoryStatus.active;
    final String relativePath = '${area.segment}/$objectId.md';

    final String summary = item.summary;

    final Map<String, Object?> frontMatter = <String, Object?>{
      'id': objectId,
      'persona_key': personaKey,
      'type': item.type.wire,
      'revision': 1,
      'summary': summary,
      'created_at': nowIso,
      'updated_at': occurredIso,
      'sources': sources,
      'confidence': item.type.requiresConfidence ? item.confidence : null,
      'status': status.wire,
      'backing_mode': BackingMode.retiring.wire,
      if (item.type == MemoryType.episode ||
          item.type == MemoryType.workContext ||
          item.type == MemoryType.environmentFact ||
          item.type == MemoryType.actionExperience)
        'occurred_at': occurredIso,
      if (item.type == MemoryType.episode ||
          item.type == MemoryType.workContext ||
          item.type == MemoryType.environmentFact ||
          item.type == MemoryType.actionExperience)
        'salience': item.salience,
      if (item.type == MemoryType.episode)
        'period': <String, Object?>{
          'start': period.dayStart.toIso8601String(),
          'end': period.dayEnd.toIso8601String(),
        },
      if (item.type == MemoryType.impressionRelation)
        'counterparty': item.counterparty,
    };

    try {
      final String? existingRaw = await store.readRaw(personaKey, relativePath);
      if (existingRaw != null) {
        final MemoryDocument? existing = MemoryDocument.tryParse(existingRaw);
        return existing != null &&
            existing.frontMatter['summary'] == summary &&
            existing.body == item.body;
      }
      await store.write(
        personaKey: personaKey,
        relativePath: relativePath,
        frontMatter: frontMatter,
        body: item.body,
        existingRevision: 0,
        extra: MemoryValidationContextExtra(
          knownSessionIds: <String>{
            sessionId,
            for (final String src in sources)
              if (src.startsWith('session:')) src.substring('session:'.length),
          },
        ),
        actorKind: 'conversation_extractor',
        note: 'l3_conversation_extract',
      );
      if (item.verifiedSingleSource && status == MemoryStatus.candidate) {
        await CandidatePromoter(store: store, clock: _clock).promoteObject(
          personaKey: personaKey,
          relativePath: relativePath,
          verifiedSingleSource: true,
        );
      }
      return true;
    } on MemoryWriteException catch (error) {
      AppLogger.instance.w(
        '对话抽取写入被拒 type=${item.type.wire} reason=${error.code.name}',
        tag: LogTag.db,
      );
      return false;
    }
  }
}
