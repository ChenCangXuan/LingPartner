/// 改造版 `acp-kernel` 工作态与块结构的持久化存储（契约 `09` §9.1.2、`04` §4.7.10）。
///
/// 物理表为单数表名 `acp_compression_state`（主键
/// `(persona_key, generation_id, block_id)`）：
/// - `block_id = '__meta__'` 保存代际级的引用映射 `refs`（`mNNNNN` 永不复用）、
///   计数器 `nextBlockId` / `nextRefIndex`、`generationStartSeq` 与 `tokenSnapshot`；
/// - `block_id = 'bN'` 保存每个压缩块的区间 `seq_start..seq_end`、结构化成员、
///   层级 `tier`、状态位与含免责头的正文。
library;

import 'dart:convert';

import 'package:drift/drift.dart';

import 'databases.dart';
import 'tables.dart';

/// 持久化的一枚压缩块记录（中性 DTO，不反向依赖路由层算法类型）。
class AcpStoredBlock {
  const AcpStoredBlock({
    required this.generationId,
    required this.blockId,
    required this.sessionId,
    required this.seqStart,
    required this.seqEnd,
    required this.compressedBody,
    this.tier = 1,
    this.topic,
    this.active = true,
    this.retired = false,
    this.expanded = false,
    this.compressedTokens = 0,
    this.directMessageIds = const <String>[],
    this.effectiveMessageIds = const <String>[],
    this.directBlockIds = const <String>[],
    this.previousSummary,
    this.createdAtIso = '',
    this.updatedAtIso = '',
  });

  final int generationId;
  final String blockId;
  final String sessionId;
  final int seqStart;
  final int seqEnd;
  final String compressedBody;
  final int tier;
  final String? topic;
  final bool active;
  final bool retired;
  final bool expanded;
  final int compressedTokens;
  final List<String> directMessageIds;
  final List<String> effectiveMessageIds;
  final List<String> directBlockIds;
  final String? previousSummary;
  final String createdAtIso;
  final String updatedAtIso;

  AcpStoredBlock copyWith({
    int? generationId,
    String? blockId,
    String? sessionId,
    int? seqStart,
    int? seqEnd,
    String? compressedBody,
    int? tier,
    String? topic,
    bool? active,
    bool? retired,
    bool? expanded,
    int? compressedTokens,
    List<String>? directMessageIds,
    List<String>? effectiveMessageIds,
    List<String>? directBlockIds,
    String? previousSummary,
    String? createdAtIso,
    String? updatedAtIso,
  }) => AcpStoredBlock(
    generationId: generationId ?? this.generationId,
    blockId: blockId ?? this.blockId,
    sessionId: sessionId ?? this.sessionId,
    seqStart: seqStart ?? this.seqStart,
    seqEnd: seqEnd ?? this.seqEnd,
    compressedBody: compressedBody ?? this.compressedBody,
    tier: tier ?? this.tier,
    topic: topic ?? this.topic,
    active: active ?? this.active,
    retired: retired ?? this.retired,
    expanded: expanded ?? this.expanded,
    compressedTokens: compressedTokens ?? this.compressedTokens,
    directMessageIds: directMessageIds ?? this.directMessageIds,
    effectiveMessageIds: effectiveMessageIds ?? this.effectiveMessageIds,
    directBlockIds: directBlockIds ?? this.directBlockIds,
    previousSummary: previousSummary ?? this.previousSummary,
    createdAtIso: createdAtIso ?? this.createdAtIso,
    updatedAtIso: updatedAtIso ?? this.updatedAtIso,
  );
}

/// 一个代际完整持久化的工作上下文快照。
class AcpStoredGenerationState {
  const AcpStoredGenerationState({
    required this.generationId,
    required this.sessionId,
    this.generationStartSeq = 0,
    this.nextBlockId = 1,
    this.nextRefIndex = 1,
    this.byRaw = const <String, String>{},
    this.byRef = const <String, String>{},
    this.tokenSnapshot = const <String, int>{},
    this.blocks = const <AcpStoredBlock>[],
  });

  final int generationId;
  final String sessionId;
  final int generationStartSeq;
  final int nextBlockId;
  final int nextRefIndex;
  final Map<String, String> byRaw;
  final Map<String, String> byRef;
  final Map<String, int> tokenSnapshot;
  final List<AcpStoredBlock> blocks;

  AcpStoredGenerationState copyWith({
    int? generationId,
    String? sessionId,
    int? generationStartSeq,
    int? nextBlockId,
    int? nextRefIndex,
    Map<String, String>? byRaw,
    Map<String, String>? byRef,
    Map<String, int>? tokenSnapshot,
    List<AcpStoredBlock>? blocks,
  }) => AcpStoredGenerationState(
    generationId: generationId ?? this.generationId,
    sessionId: sessionId ?? this.sessionId,
    generationStartSeq: generationStartSeq ?? this.generationStartSeq,
    nextBlockId: nextBlockId ?? this.nextBlockId,
    nextRefIndex: nextRefIndex ?? this.nextRefIndex,
    byRaw: byRaw ?? this.byRaw,
    byRef: byRef ?? this.byRef,
    tokenSnapshot: tokenSnapshot ?? this.tokenSnapshot,
    blocks: blocks ?? this.blocks,
  );
}

/// `acp_compression_state` 表的读写存储。
///
/// **按人格隔离（批 W2-1）**：本表的每一行都归属某个 `persona_key`，
/// 所有读写都以人格键为第一条件。整表清空（跨人格脚枪）已删除，只提供
/// 「按人格清」与「按人格+会话清」两种收口。
class AcpCompressionStore {
  const AcpCompressionStore(this._db);

  /// 元数据保留行键（非真实压缩块）。
  static const String metaBlockId = '__meta__';

  /// 新格式物理键前缀。只有 `messageTagsJson.storageFormat` 也匹配时，
  /// 这个前缀才表示会话作用域键，避免旧逻辑块号被形状误判。
  static const String _sessionScopedPrefix = 'session-v2';

  /// 新格式标记。物理键与会话/逻辑块号都以 base64url 编码，标记用于区分
  /// 同形旧键。
  static const String _storageFormatTag = 'session-scoped-v2';

  final PartnerDatabase _db;

  /// 将整份代际压缩态原子写盘。
  ///
  /// 只清理本伙伴、本代、本会话的旧行，再写入带格式标记的会话作用域键。
  /// 若目标物理键已归别的会话，整个事务显式失败，不覆盖对方数据。
  Future<void> saveGeneration(
    String personaKey,
    AcpStoredGenerationState state, {
    DateTime? now,
  }) async {
    final String sessionId = state.sessionId.trim();
    if (sessionId.isEmpty) {
      throw ArgumentError.value(
        state.sessionId,
        'state.sessionId',
        '压缩态必须有确切会话来源',
      );
    }
    final String persona = personaKey.trim();
    if (persona.isEmpty) {
      throw ArgumentError.value(personaKey, 'personaKey', '压缩态必须有确切伙伴来源');
    }
    for (final AcpStoredBlock block in state.blocks) {
      if (block.sessionId.trim().isEmpty || block.sessionId != sessionId) {
        throw ArgumentError.value(
          block.sessionId,
          'state.blocks[].sessionId',
          '压缩块与代际快照必须属于同一会话',
        );
      }
      if (block.blockId.trim().isEmpty) {
        throw ArgumentError.value(
          block.blockId,
          'state.blocks[].blockId',
          '压缩块编号不能为空',
        );
      }
      if (block.blockId == metaBlockId) {
        throw ArgumentError.value(
          block.blockId,
          'state.blocks[].blockId',
          '元信息保留键不能作为真实压缩块',
        );
      }
    }
    final Set<String> logicalBlockIds = <String>{};
    for (final AcpStoredBlock block in state.blocks) {
      if (!logicalBlockIds.add(block.blockId)) {
        throw ArgumentError.value(
          block.blockId,
          'state.blocks[].blockId',
          '同一压缩态不能包含重复块编号',
        );
      }
    }
    final String iso = (now ?? DateTime.now()).toUtc().toIso8601String();
    final Set<String> keepIds = <String>{
      _storageBlockId(sessionId, metaBlockId),
      for (final AcpStoredBlock block in state.blocks)
        _storageBlockId(sessionId, block.blockId),
    };
    await _db.transaction(() async {
      final List<AcpCompressionStateRow> sameSessionLegacy = await (_db.select(
        _db.acpCompressionStates,
      )..where(
        (AcpCompressionStates t) =>
            t.personaKey.equals(persona) &
            t.generationId.equals(state.generationId) &
            t.sessionId.equals(sessionId) &
            t.blockId.isIn(<String>[
              metaBlockId,
              for (int index = 1; index <= 20; index++) 'b$index',
            ]),
      ))
          .get();
      final bool needsMetaMigration = sameSessionLegacy.any(
        (AcpCompressionStateRow row) => row.blockId == metaBlockId,
      );
      final List<AcpCompressionStateRow> collisions =
          await (_db.select(_db.acpCompressionStates)..where(
                (AcpCompressionStates t) =>
                    t.personaKey.equals(persona) &
                    t.generationId.equals(state.generationId) &
                    t.blockId.isIn(keepIds),
              ))
              .get();
      final Iterable<AcpCompressionStateRow> foreign = collisions.where(
        (AcpCompressionStateRow row) => row.sessionId != sessionId,
      );
      final Iterable<AcpCompressionStateRow> foreignMetaOnly = foreign.where(
        (AcpCompressionStateRow row) =>
            _logicalBlockId(row) == metaBlockId &&
            !_isCurrentStorageRow(row),
      );
      final Iterable<AcpCompressionStateRow> foreignBlocks = foreign.where(
        (AcpCompressionStateRow row) =>
            !foreignMetaOnly.contains(row),
      );
      if (foreignBlocks.isNotEmpty) {
        throw StateError(
          'acp-compression-key-conflict:${foreignBlocks.first.sessionId}',
        );
      }

      if (needsMetaMigration) {
        await (_db.update(_db.acpCompressionStates)..where(
              (AcpCompressionStates t) =>
                  t.personaKey.equals(persona) &
                  t.generationId.equals(state.generationId) &
                  t.blockId.equals(metaBlockId) &
                  t.sessionId.equals(sessionId),
            ))
            .write(
              AcpCompressionStatesCompanion(
                blockId: Value<String>(
                  _storageBlockId(sessionId, metaBlockId),
                ),
              ),
            );
      }

      await (_db.delete(_db.acpCompressionStates)..where(
            (AcpCompressionStates t) =>
                t.personaKey.equals(persona) &
                t.generationId.equals(state.generationId) &
                t.sessionId.equals(sessionId) &
                t.blockId.isNotIn(keepIds),
          ))
          .go();

      for (final AcpStoredBlock block in state.blocks) {
        final Map<String, Object?> blockTags = <String, Object?>{
          'storageFormat': _storageFormatTag,
          'tier': block.tier,
          if (block.topic != null) 'topic': block.topic,
          'active': block.active,
          'retired': block.retired,
          'expanded': block.expanded,
          'compressedTokens': block.compressedTokens,
          'directMessageIds': block.directMessageIds,
          'effectiveMessageIds': block.effectiveMessageIds,
          'directBlockIds': block.directBlockIds,
          if (block.previousSummary != null)
            'previousSummary': block.previousSummary,
        };
        final Map<String, int> blockTokens = <String, int>{
          for (final MapEntry<String, int> e in state.tokenSnapshot.entries)
            if (e.key == block.blockId ||
                state.byRaw.entries.any(
                  (MapEntry<String, String> r) =>
                      r.value == e.key &&
                      block.effectiveMessageIds.contains(r.key),
                ))
              e.key: e.value,
        };
        await _db
            .into(_db.acpCompressionStates)
            .insertOnConflictUpdate(
              AcpCompressionStatesCompanion.insert(
                personaKey: persona,
                generationId: state.generationId,
                blockId: _storageBlockId(sessionId, block.blockId),
                sessionId: sessionId,
                seqStart: block.seqStart,
                seqEnd: block.seqEnd,
                messageTagsJson: jsonEncode(blockTags),
                tokenSnapshotJson: jsonEncode(blockTokens),
                compressedBody: block.compressedBody,
                createdAt: block.createdAtIso.isEmpty
                    ? iso
                    : block.createdAtIso,
                updatedAt: iso,
              ),
            );
      }

      final Map<String, Object?> metaTags = <String, Object?>{
        'storageFormat': _storageFormatTag,
        'generationStartSeq': state.generationStartSeq,
        'nextBlockId': state.nextBlockId,
        'nextRefIndex': state.nextRefIndex,
        'byRaw': state.byRaw,
        'byRef': state.byRef,
      };
      await _db
          .into(_db.acpCompressionStates)
          .insertOnConflictUpdate(
            AcpCompressionStatesCompanion.insert(
              personaKey: persona,
              generationId: state.generationId,
              blockId: _storageBlockId(sessionId, metaBlockId),
              sessionId: sessionId,
              seqStart: state.generationStartSeq,
              seqEnd: 0,
              messageTagsJson: jsonEncode(metaTags),
              tokenSnapshotJson: jsonEncode(state.tokenSnapshot),
              compressedBody: '',
              createdAt: iso,
              updatedAt: iso,
            ),
          );
    });
  }

  /// 读取某人格指定代际的完整快照；不存在任何行时返回 null。
  Future<AcpStoredGenerationState?> loadGeneration(
    String personaKey,
    int generationId, {
    String? sessionId,
  }) async {
    final List<AcpCompressionStateRow> rows =
        await (_db.select(_db.acpCompressionStates)
              ..where((AcpCompressionStates t) {
                final Expression<bool> byGen =
                    t.personaKey.equals(personaKey) &
                    t.generationId.equals(generationId);
                if (sessionId == null) return byGen;
                return byGen & t.sessionId.equals(sessionId);
              })
              ..orderBy(<OrderClauseGenerator<AcpCompressionStates>>[
                (AcpCompressionStates t) => OrderingTerm.asc(t.seqStart),
                (AcpCompressionStates t) => OrderingTerm.asc(t.blockId),
              ]))
            .get();
    if (rows.isEmpty) return null;
    final Set<String> rowSessions = <String>{
      for (final AcpCompressionStateRow row in rows) row.sessionId,
    };
    if (rowSessions.length != 1) return null;
    final List<AcpCompressionStateRow> currentRows = rows
        .where(_isCurrentStorageRow)
        .toList(growable: false);
    final String? currentSessionId = currentRows.isEmpty
        ? null
        : currentRows.first.sessionId;
    final String legacySessionId =
        sessionId ?? currentSessionId ?? rows.first.sessionId;
    final Set<String> currentSessions = <String>{
      for (final AcpCompressionStateRow row in currentRows) row.sessionId,
    };
    if (currentSessions.length > 1) return null;
    final Set<String> currentLogicalMetaKeys = <String>{
      for (final AcpCompressionStateRow row in currentRows)
        if (_logicalBlockId(row) == metaBlockId) row.blockId,
    };
    final List<String> currentLogicalBlockIds = <String>[
      for (final AcpCompressionStateRow row in currentRows)
        if (_logicalBlockId(row) != metaBlockId) _logicalBlockId(row),
    ];
    if (currentLogicalMetaKeys.length > 1 ||
        currentLogicalBlockIds.toSet().length != currentLogicalBlockIds.length) {
      return null;
    }
    final List<AcpCompressionStateRow> compatibleRows = rows
        .where(
          (AcpCompressionStateRow row) =>
              currentSessionId == null ||
              _isLegacyBlockId(row.blockId, legacySessionId) ||
              row.sessionId == currentSessionId,
        )
        .toList(growable: false);
    return _decodeRows(generationId, compatibleRows, legacySessionId);
  }

  /// 读取某人格库里最新一代压缩态（供冷重启恢复最新代际工作态）。
  ///
  /// **排序只在本人格内**（批 W2-1）：否则别人格的更大代号会盖掉本人格的代际。
  Future<AcpStoredGenerationState?> loadLatestGeneration(
    String personaKey, {
    String? sessionId,
  }) async {
    final SimpleSelectStatement<
      $AcpCompressionStatesTable,
      AcpCompressionStateRow
    >
    query = _db.select(_db.acpCompressionStates)
      ..where((AcpCompressionStates t) => t.personaKey.equals(personaKey));
    if (sessionId != null) {
      query.where((AcpCompressionStates t) => t.sessionId.equals(sessionId));
    }
    query
      ..orderBy(<OrderClauseGenerator<AcpCompressionStates>>[
        (AcpCompressionStates t) => OrderingTerm.desc(t.generationId),
      ])
      ..limit(1);
    final AcpCompressionStateRow? latest = await query.getSingleOrNull();
    if (latest == null) return null;
    return loadGeneration(
      personaKey,
      latest.generationId,
      sessionId: sessionId,
    );
  }

  /// 列举某人格在库中存在的全部代际号（按升序去重）。
  Future<List<int>> listGenerationIds(String personaKey) async {
    final List<AcpCompressionStateRow> rows =
        await (_db.select(_db.acpCompressionStates)..where(
              (AcpCompressionStates t) => t.personaKey.equals(personaKey),
            ))
            .get();
    final List<int> ids =
        rows.map((AcpCompressionStateRow r) => r.generationId).toSet().toList()
          ..sort();
    return ids;
  }

  /// 读取某人格库中全部代际的压缩态快照（按代际号与会话号升序，供无损恢复扫库使用）。
  Future<List<AcpStoredGenerationState>> loadAllGenerations(
    String personaKey,
  ) async {
    final List<AcpCompressionStateRow> rows =
        await (_db.select(_db.acpCompressionStates)..where(
              (AcpCompressionStates t) => t.personaKey.equals(personaKey),
            ))
            .get();
    final Set<String> seen = <String>{};
    final List<({int generationId, String sessionId})> keys =
        <({int generationId, String sessionId})>[];
    for (final AcpCompressionStateRow row in rows) {
      final String composite = '${row.generationId}\u0000${row.sessionId}';
      if (seen.add(composite)) {
        keys.add((generationId: row.generationId, sessionId: row.sessionId));
      }
    }
    keys.sort((a, b) {
      final int cmp = a.generationId.compareTo(b.generationId);
      return cmp != 0 ? cmp : a.sessionId.compareTo(b.sessionId);
    });
    final List<AcpStoredGenerationState> out = <AcpStoredGenerationState>[];
    for (final ({int generationId, String sessionId}) key in keys) {
      final AcpStoredGenerationState? snap = await loadGeneration(
        personaKey,
        key.generationId,
        sessionId: key.sessionId,
      );
      if (snap != null) out.add(snap);
    }
    return out;
  }

  /// 清空某人格指定代际（用于跨代或局部重置）。
  Future<int> clearGeneration(String personaKey, int generationId) =>
      (_db.delete(_db.acpCompressionStates)..where(
            (AcpCompressionStates t) =>
                t.personaKey.equals(personaKey) &
                t.generationId.equals(generationId),
          ))
          .go();

  /// 清空某人格的全部压缩工作态（跨代、跨会话，但绝不碰别人格）。
  ///
  /// **为什么没有整表清**：整表清是跨人格脚枪——一个人格的遗忘会把另一个人格
  /// 的压缩块一起抹掉。批 W2-1 起只保留按人格的收口。
  Future<int> clearByPersona(String personaKey) => (_db.delete(
    _db.acpCompressionStates,
  )..where((AcpCompressionStates t) => t.personaKey.equals(personaKey))).go();

  /// 清空某人格某会话的全部压缩块（只清本会话本 人格，跨代也清）。
  Future<int> clearForSession(String personaKey, String sessionId) =>
      (_db.delete(_db.acpCompressionStates)..where(
            (AcpCompressionStates t) =>
                t.personaKey.equals(personaKey) & t.sessionId.equals(sessionId),
          ))
          .go();

  /// 统计某人格的真实压缩块数（不含 `__meta__` 行）。
  Future<int> countBlocks(String personaKey, {int? generationId}) async {
    final SimpleSelectStatement<
      $AcpCompressionStatesTable,
      AcpCompressionStateRow
    >
    query = _db.select(_db.acpCompressionStates)
      ..where((AcpCompressionStates t) {
        final Expression<bool> byPersona = t.personaKey.equals(personaKey);
        if (generationId == null) return byPersona;
        return byPersona & t.generationId.equals(generationId);
      });
    final List<AcpCompressionStateRow> rows = await query.get();
    return rows
        .where(
          (AcpCompressionStateRow row) => _logicalBlockId(row) != metaBlockId,
        )
        .length;
  }

  AcpStoredGenerationState _decodeRows(
    int generationId,
    List<AcpCompressionStateRow> rows,
    String legacySessionId,
  ) {
    String sessionId = rows.first.sessionId;
    int generationStartSeq = 0;
    int nextBlockId = 1;
    int nextRefIndex = 1;
    final Map<String, String> byRaw = <String, String>{};
    final Map<String, String> byRef = <String, String>{};
    final Map<String, int> tokenSnapshot = <String, int>{};
    final Map<String, ({AcpCompressionStateRow row, bool current})> blockRows =
        <String, ({AcpCompressionStateRow row, bool current})>{};
    AcpCompressionStateRow? legacyMeta;
    AcpCompressionStateRow? currentMeta;

    for (final AcpCompressionStateRow row in rows) {
      final String logicalBlockId = _isCurrentStorageRow(row)
          ? _logicalBlockId(row)
          : row.blockId;
      if (row.blockId == metaBlockId &&
          row.sessionId != legacySessionId &&
          currentMeta != null) {
        continue;
      }
      final bool current = _isCurrentStorageRow(row);
      if (logicalBlockId == metaBlockId) {
        if (current) {
          currentMeta = row;
        } else {
          if (legacyMeta == null || row.sessionId == legacySessionId) {
            legacyMeta = row;
          }
        }
        continue;
      }

      final ({AcpCompressionStateRow row, bool current})? existing =
          blockRows[logicalBlockId];
      if (existing == null || (current && !existing.current)) {
        blockRows[logicalBlockId] = (row: row, current: current);
      }
    }

    final AcpCompressionStateRow? meta = currentMeta ?? legacyMeta;
    if (meta != null) {
      sessionId = meta.sessionId;
      generationStartSeq = meta.seqStart;
      final Map<String, Object?> tags = _decodeJsonMap(meta.messageTagsJson);
      if (tags['generationStartSeq'] is int) {
        generationStartSeq = tags['generationStartSeq']! as int;
      }
      if (tags['nextBlockId'] is int) {
        nextBlockId = tags['nextBlockId']! as int;
      }
      if (tags['nextRefIndex'] is int) {
        nextRefIndex = tags['nextRefIndex']! as int;
      }
      _copyStringMap(tags['byRaw'], byRaw);
      _copyStringMap(tags['byRef'], byRef);
      final Map<String, Object?> snap = _decodeJsonMap(meta.tokenSnapshotJson);
      for (final MapEntry<String, Object?> e in snap.entries) {
        if (e.value is int) tokenSnapshot[e.key] = e.value! as int;
      }
    }

    final List<AcpStoredBlock> blocks = blockRows.values.map((
      ({AcpCompressionStateRow row, bool current}) selected,
    ) {
      final AcpCompressionStateRow row = selected.row;
      final Map<String, Object?> tags = _decodeJsonMap(row.messageTagsJson);
      final Map<String, Object?> rowSnap = _decodeJsonMap(
        row.tokenSnapshotJson,
      );
      for (final MapEntry<String, Object?> e in rowSnap.entries) {
        if (e.value is int) {
          tokenSnapshot.putIfAbsent(e.key, () => e.value! as int);
        }
      }
      return AcpStoredBlock(
        generationId: row.generationId,
        blockId: _logicalBlockId(row),
        sessionId: row.sessionId,
        seqStart: row.seqStart,
        seqEnd: row.seqEnd,
        compressedBody: row.compressedBody,
        tier: tags['tier'] is int ? tags['tier']! as int : 1,
        topic: tags['topic'] is String ? tags['topic']! as String : null,
        active: tags['active'] is bool ? tags['active']! as bool : true,
        retired: tags['retired'] is bool ? tags['retired']! as bool : false,
        expanded: tags['expanded'] is bool ? tags['expanded']! as bool : false,
        compressedTokens: tags['compressedTokens'] is int
            ? tags['compressedTokens']! as int
            : 0,
        directMessageIds: _stringList(tags['directMessageIds']),
        effectiveMessageIds: _stringList(tags['effectiveMessageIds']),
        directBlockIds: _stringList(tags['directBlockIds']),
        previousSummary: tags['previousSummary'] is String
            ? tags['previousSummary']! as String
            : null,
        createdAtIso: row.createdAt,
        updatedAtIso: row.updatedAt,
      );
    }).toList();
    blocks.sort((AcpStoredBlock a, AcpStoredBlock b) {
      final int cmp = a.seqStart.compareTo(b.seqStart);
      return cmp != 0 ? cmp : a.blockId.compareTo(b.blockId);
    });
    return AcpStoredGenerationState(
      generationId: generationId,
      sessionId: sessionId,
      generationStartSeq: generationStartSeq,
      nextBlockId: nextBlockId,
      nextRefIndex: nextRefIndex,
      byRaw: byRaw,
      byRef: byRef,
      tokenSnapshot: tokenSnapshot,
      blocks: blocks,
    );
  }

  static String _storageBlockId(String sessionId, String logicalBlockId) {
    final String encodedSession = base64Url.encode(utf8.encode(sessionId));
    final String encodedBlock = base64Url.encode(utf8.encode(logicalBlockId));
    return '$_sessionScopedPrefix:$encodedSession:$encodedBlock';
  }

  static bool _isLegacyBlockId(String raw, String sessionId) =>
      _legacyBlockIds(sessionId).contains(raw) ||
      (!raw.startsWith('$_sessionScopedPrefix:') &&
          RegExp(r'^b\d+$').hasMatch(raw));

  static Set<String> _legacyBlockIds(String sessionId) {
    return <String>{
      metaBlockId,
      for (int index = 1; index <= 20; index++) 'b$index',
    };
  }

  static bool _isCurrentStorageRow(AcpCompressionStateRow row) {
    final Map<String, Object?> tags = _decodeJsonMap(row.messageTagsJson);
    return tags['storageFormat'] == _storageFormatTag;
  }

  static String _logicalBlockId(AcpCompressionStateRow row) {
    if (!_isCurrentStorageRow(row)) return row.blockId;
    final String prefix =
        '$_sessionScopedPrefix:${base64Url.encode(utf8.encode(row.sessionId))}:';
    if (!row.blockId.startsWith(prefix)) return row.blockId;
    try {
      return utf8.decode(
        base64Url.decode(row.blockId.substring(prefix.length)),
      );
    } catch (_) {
      return row.blockId;
    }
  }

  static Map<String, Object?> _decodeJsonMap(String raw) {
    if (raw.trim().isEmpty) return const <String, Object?>{};
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is Map) return Map<String, Object?>.from(decoded);
    } catch (_) {}
    return const <String, Object?>{};
  }

  static void _copyStringMap(Object? raw, Map<String, String> out) {
    if (raw is! Map) return;
    for (final MapEntry<Object?, Object?> e in raw.entries) {
      if (e.key is String && e.value is String) {
        out[e.key! as String] = e.value! as String;
      }
    }
  }

  static List<String> _stringList(Object? raw) {
    if (raw is! List) return const <String>[];
    return <String>[
      for (final Object? item in raw)
        if (item is String) item,
    ];
  }
}
