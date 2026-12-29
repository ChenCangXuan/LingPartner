/// 笔记读取门禁（工单 29）：撤权、删除墓碑、范围限制统一阻断读取。
///
/// 门禁同时覆盖四类入口：
/// 1. 正文/单条读取；
/// 2. 列表与全文搜索结果；
/// 3. 封面/缩略图派生缓存；
/// 4. 模型上下文召回读取。
library;

import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../data/db/databases.dart';
import '../../data/db/record_tables_v2.dart';
import 'note_cover_preferences.dart';
import 'note_version_merge.dart';

/// 读取判定状态（闭集）。
enum NoteReadState {
  readable('readable'),
  deletedTombstone('deleted'),
  revoked('revoked'),
  scopeDenied('scope_denied');

  const NoteReadState(this.wire);

  final String wire;

  static NoteReadState fromWire(String? wire) {
    for (final NoteReadState value in values) {
      if (value.wire == wire) return value;
    }
    return NoteReadState.readable;
  }
}

/// 一次读取判定的结果。
class NoteReadDecision {
  const NoteReadDecision({required this.state, this.reason});

  const NoteReadDecision.readable()
    : state = NoteReadState.readable,
      reason = null;
  const NoteReadDecision.revoked([this.reason]) : state = NoteReadState.revoked;
  const NoteReadDecision.deleted([this.reason])
    : state = NoteReadState.deletedTombstone;
  const NoteReadDecision.scopeDenied([this.reason])
    : state = NoteReadState.scopeDenied;

  final NoteReadState state;
  final String? reason;

  bool get allowed => state == NoteReadState.readable;
}

/// 当前读取者的可见范围。默认是本人全量可读。
class NoteReadAccessScope {
  const NoteReadAccessScope({
    this.allowedScopes = const <NoteVisibilityScope>{
      NoteVisibilityScope.private,
      NoteVisibilityScope.shared,
      NoteVisibilityScope.public,
    },
    this.label = 'owner',
  });

  const NoteReadAccessScope.owner() : this();

  const NoteReadAccessScope.modelContext() : this(label: 'model_context');

  const NoteReadAccessScope.share()
    : allowedScopes = const <NoteVisibilityScope>{
        NoteVisibilityScope.shared,
        NoteVisibilityScope.public,
      },
      label = 'share';

  const NoteReadAccessScope.publicOnly()
    : allowedScopes = const <NoteVisibilityScope>{NoteVisibilityScope.public},
      label = 'public';

  final Set<NoteVisibilityScope> allowedScopes;
  final String label;

  bool allows(NoteVisibilityScope scope) => allowedScopes.contains(scope);
}

/// 笔记的门禁与版本登记元数据。
class NoteGuardMeta {
  const NoteGuardMeta({
    required this.noteId,
    this.state = NoteReadState.readable,
    this.scope,
    this.deviceId = '',
    this.version = 1,
    this.purposes = NotePurposes.all,
    this.sources = const <NoteVersionRegistration>[],
    this.reason,
    this.updatedAt,
  });

  final String noteId;
  final NoteReadState state;
  final NoteVisibilityScope? scope;
  final String deviceId;
  final int version;
  final Set<String> purposes;
  final List<NoteVersionRegistration> sources;
  final String? reason;
  final DateTime? updatedAt;

  NoteGuardMeta copyWith({
    NoteReadState? state,
    Object? scope = _absent,
    String? deviceId,
    int? version,
    Set<String>? purposes,
    List<NoteVersionRegistration>? sources,
    Object? reason = _absent,
    DateTime? updatedAt,
  }) => NoteGuardMeta(
    noteId: noteId,
    state: state ?? this.state,
    scope: scope == _absent ? this.scope : scope as NoteVisibilityScope?,
    deviceId: deviceId ?? this.deviceId,
    version: version ?? this.version,
    purposes: purposes ?? this.purposes,
    sources: sources ?? this.sources,
    reason: reason == _absent ? this.reason : reason as String?,
    updatedAt: updatedAt ?? this.updatedAt,
  );

  static const Object _absent = Object();
}

/// 笔记读取门禁与元数据登记。
class NoteReadGate {
  NoteReadGate({RecordsDatabase? database, DateTime Function()? clock})
    : _database = database,
      _store = database == null ? null : _NoteGuardStore(database),
      _clock = clock ?? DateTime.now;

  final RecordsDatabase? _database;
  final _NoteGuardStore? _store;
  final DateTime Function() _clock;
  final Map<String, NoteGuardMeta> _memory = <String, NoteGuardMeta>{};
  final Map<String, Object?> _derivedCache = <String, Object?>{};

  RecordsDatabase? get database => _database;

  /// 登记一次保存的来源设备、范围、用途与版本。
  Future<void> registerVersion(
    String noteId,
    NoteVersionRegistration registration, {
    List<NoteVersionRegistration>? registrations,
    int? version,
  }) async {
    final NoteGuardMeta? existing = await metaOf(noteId);
    final NoteGuardMeta next = NoteGuardMeta(
      noteId: noteId,
      state: existing?.state ?? NoteReadState.readable,
      scope: registration.scope,
      deviceId: registration.deviceId,
      version: version ?? registration.version,
      purposes: registration.purposes,
      sources: registrations ?? <NoteVersionRegistration>[registration],
      reason: existing?.reason,
      updatedAt: _clock(),
    );
    await _writeMeta(next);
  }

  /// 撤权：只写持久化撤权标记，绝不修改 `records_v2` 的任何列。
  Future<void> revoke(String noteId, {String? reason, String? deviceId}) async {
    final NoteGuardMeta existing =
        await metaOf(noteId) ?? NoteGuardMeta(noteId: noteId);
    await _writeMeta(
      existing.copyWith(
        state: NoteReadState.revoked,
        deviceId: deviceId ?? existing.deviceId,
        reason: reason,
        updatedAt: _clock(),
      ),
    );
    await _evictDerived(noteId);
  }

  /// 删除墓碑判定以 `records_v2.deleted_at` 为唯一真源；本方法只清内存派生缓存。
  /// 不额外写旁路墓碑表，避免跨端同步删除覆盖不到、且写后锁冲突。
  Future<void> markDeleted(String noteId) async {
    _derivedCache.remove(noteId);
  }

  /// 恢复撤权（只清门禁标记；绝不写回用户删除语义的 `records_v2.deleted_at`）。
  Future<void> restore(String noteId) async {
    final NoteGuardMeta? existing = await metaOf(noteId);
    if (existing == null) return;
    if (existing.state == NoteReadState.deletedTombstone) return;
    await _writeMeta(
      existing.copyWith(
        state: NoteReadState.readable,
        reason: null,
        updatedAt: _clock(),
      ),
    );
  }

  /// 调整笔记可见范围。
  Future<void> restrictScope(String noteId, NoteVisibilityScope scope) async {
    final NoteGuardMeta existing =
        await metaOf(noteId) ?? NoteGuardMeta(noteId: noteId);
    await _writeMeta(existing.copyWith(scope: scope, updatedAt: _clock()));
  }

  Future<NoteGuardMeta?> metaOf(String noteId) async {
    final _NoteGuardStore? store = _store;
    if (store != null) return store.readOne(noteId);
    return _memory[noteId];
  }

  Future<Map<String, NoteGuardMeta>> allMeta() async {
    final _NoteGuardStore? store = _store;
    if (store != null) return store.readAll();
    return Map<String, NoteGuardMeta>.of(_memory);
  }

  Future<NoteReadDecision> decide(
    String noteId, {
    RecordV2Row? row,
    NoteReadAccessScope access = const NoteReadAccessScope.owner(),
    String? purpose,
    bool includeDeleted = false,
  }) async {
    final NoteGuardMeta? meta = await metaOf(noteId);
    if (meta?.state == NoteReadState.revoked) {
      return NoteReadDecision.revoked(meta?.reason ?? 'revoked');
    }
    if (!includeDeleted &&
        await _isDeleted(noteId, knownDeleted: row?.deletedAt != null)) {
      return const NoteReadDecision.deleted('tombstone');
    }
    return _decide(meta, row, access, purpose, includeDeleted: includeDeleted);
  }

  Future<bool> canRead(
    String noteId, {
    RecordV2Row? row,
    NoteReadAccessScope access = const NoteReadAccessScope.owner(),
    String? purpose,
  }) async => (await decide(
    noteId,
    row: row,
    access: access,
    purpose: purpose,
  )).allowed;

  Future<List<RecordV2Row>> filterVisible(
    Iterable<RecordV2Row> rows, {
    NoteReadAccessScope access = const NoteReadAccessScope.owner(),
    String? purpose,
    bool includeDeleted = false,
  }) async {
    final Map<String, NoteGuardMeta> meta = await allMeta();
    return <RecordV2Row>[
      for (final RecordV2Row row in rows)
        if (_decide(
          meta[row.id],
          row,
          access,
          purpose,
          includeDeleted: includeDeleted,
        ).allowed)
          row,
    ];
  }

  Future<List<RecordV2Row?>> filterVisibleSlots(
    List<RecordV2Row?> slots, {
    NoteReadAccessScope access = const NoteReadAccessScope.owner(),
    String? purpose,
    bool includeDeleted = false,
  }) async {
    final Map<String, NoteGuardMeta> meta = await allMeta();
    return <RecordV2Row?>[
      for (final RecordV2Row? row in slots)
        if (row == null ||
            _decide(
              meta[row.id],
              row,
              access,
              purpose,
              includeDeleted: includeDeleted,
            ).allowed)
          row
        else
          null,
    ];
  }

  Future<List<T>> filterSearchHits<T>(
    Iterable<T> hits, {
    required String Function(T hit) idOf,
    NoteReadAccessScope access = const NoteReadAccessScope.owner(),
    String? purpose,
  }) async {
    final Map<String, NoteGuardMeta> meta = await allMeta();
    return <T>[
      for (final T hit in hits)
        if (_decide(meta[idOf(hit)], null, access, purpose).allowed) hit,
    ];
  }

  Future<Set<String>> blockedIds({
    NoteReadAccessScope access = const NoteReadAccessScope.owner(),
    String? purpose,
  }) async {
    final Map<String, NoteGuardMeta> meta = await allMeta();
    final Set<String> blocked = <String>{
      for (final MapEntry<String, NoteGuardMeta> entry in meta.entries)
        if (!_decide(entry.value, null, access, purpose).allowed) entry.key,
    };
    final RecordsDatabase? db = _database;
    if (db != null) {
      final List<QueryRow> deletedRows = await db
          .customSelect(
            'SELECT id FROM records_v2 WHERE deleted_at IS NOT NULL',
          )
          .get();
      for (final QueryRow r in deletedRows) {
        blocked.add(r.data['id']! as String);
      }
    }
    return blocked;
  }

  Future<bool> _isDeleted(String noteId, {bool knownDeleted = false}) async {
    if (knownDeleted) return true;
    final RecordsDatabase? db = _database;
    if (db == null) return false;
    final List<QueryRow> rows = await db
        .customSelect(
          'SELECT id FROM records_v2 WHERE id = ? AND deleted_at IS NOT NULL',
          variables: <Variable<Object>>[Variable<String>(noteId)],
        )
        .get();
    return rows.isNotEmpty;
  }

  /// 正文读取门禁。
  Future<String?> readContent(
    String noteId, {
    NoteReadAccessScope access = const NoteReadAccessScope.owner(),
    String? purpose,
  }) async {
    final RecordsDatabase? db = _database;
    if (db == null) return null;
    final List<QueryRow> rows = await db
        .customSelect(
          'SELECT content FROM records_v2 WHERE id = ? AND deleted_at IS NULL',
          variables: <Variable<Object>>[Variable<String>(noteId)],
        )
        .get();
    if (rows.isEmpty) return null;
    if (!(await decide(noteId, access: access, purpose: purpose)).allowed) {
      return null;
    }
    return rows.first.data['content'] as String?;
  }

  /// 模型上下文读取门禁。未通过同样返回 null，不返回正文/摘要。
  Future<RecordV2Row?> readForModelContext(
    String noteId, {
    NoteReadAccessScope access = const NoteReadAccessScope.modelContext(),
    String purpose = NotePurposes.modelContext,
  }) async {
    final RecordV2Row? row = await _readRow(noteId);
    if (row == null) return null;
    final NoteReadDecision decision = await decide(
      noteId,
      row: row,
      access: access,
      purpose: purpose,
    );
    return decision.allowed ? row : null;
  }

  /// 缩略图/封面读取门禁：被阻断时返回 null，并清掉派生缓存与封面偏好。
  Future<Uint8List?> readThumbnail(
    String noteId, {
    required Future<Uint8List?> Function() loader,
    NoteReadAccessScope access = const NoteReadAccessScope.owner(),
  }) async {
    final NoteReadDecision decision = await decide(noteId, access: access);
    if (!decision.allowed) {
      await _evictDerived(noteId);
      return null;
    }
    final Object? cached = _derivedCache[noteId];
    if (cached is Uint8List) return cached;
    final Uint8List? loaded = await loader();
    if (loaded != null) _derivedCache[noteId] = loaded;
    return loaded;
  }

  void putDerivedCache(String noteId, Object? value) {
    _derivedCache[noteId] = value;
  }

  Object? peekDerivedCache(String noteId) => _derivedCache[noteId];

  Future<void> _evictDerived(String noteId) async {
    _derivedCache.remove(noteId);
    await _clearCoverPreferences();
  }

  Future<void> _clearCoverPreferences() async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      final List<String> keys = prefs
          .getKeys()
          .where((String key) => key.startsWith(NoteCoverPreferences.keyPrefix))
          .toList(growable: false);
      for (final String key in keys) {
        await prefs.remove(key);
      }
    } catch (_) {
      // 偏好后端不可用时不影响门禁本身：正文与列表仍被阻断。
    }
  }

  Future<RecordV2Row?> _readRow(String noteId) async {
    final RecordsDatabase? db = _database;
    if (db == null) return null;
    return (db.select(
      db.recordsV2,
    )..where((RecordsV2 t) => t.id.equals(noteId))).getSingleOrNull();
  }

  Future<void> _writeMeta(NoteGuardMeta meta) async {
    final _NoteGuardStore? store = _store;
    if (store != null) {
      await store.write(meta);
      return;
    }
    _memory[meta.noteId] = meta;
  }

  static NoteReadDecision _decide(
    NoteGuardMeta? meta,
    RecordV2Row? row,
    NoteReadAccessScope access,
    String? purpose, {
    bool includeDeleted = false,
  }) {
    if (meta?.state == NoteReadState.revoked) {
      return NoteReadDecision.revoked(meta?.reason ?? 'revoked');
    }
    if (!includeDeleted &&
        (meta?.state == NoteReadState.deletedTombstone ||
            row?.deletedAt != null)) {
      return const NoteReadDecision.deleted('tombstone');
    }
    final NoteVisibilityScope? scope = meta?.scope;
    if (scope != null && !access.allows(scope)) {
      return NoteReadDecision.scopeDenied('scope:${scope.wire}');
    }
    if (purpose != null &&
        meta != null &&
        meta.purposes.isNotEmpty &&
        !meta.purposes.contains(purpose)) {
      return NoteReadDecision.scopeDenied('purpose:$purpose');
    }
    return const NoteReadDecision.readable();
  }
}

class _NoteGuardStore {
  _NoteGuardStore(this.database);

  final RecordsDatabase database;
  bool _schemaReady = false;

  Future<void> _ensure() async {
    if (_schemaReady) return;
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS note_guard_meta ('
      'note_id TEXT PRIMARY KEY, '
      'state TEXT NOT NULL DEFAULT \'readable\', '
      'scope TEXT, '
      'device_id TEXT NOT NULL DEFAULT \'\', '
      'version INTEGER NOT NULL DEFAULT 1, '
      'purposes_json TEXT NOT NULL DEFAULT \'[]\', '
      'sources_json TEXT NOT NULL DEFAULT \'[]\', '
      'reason TEXT, '
      'updated_at INTEGER NOT NULL DEFAULT 0)',
    );
    _schemaReady = true;
  }

  Future<NoteGuardMeta?> readOne(String noteId) async {
    await _ensure();
    final List<QueryRow> rows = await database
        .customSelect(
          'SELECT * FROM note_guard_meta WHERE note_id = ?',
          variables: <Variable<Object>>[Variable<String>(noteId)],
        )
        .get();
    if (rows.isEmpty) return null;
    return _fromRow(rows.first.data);
  }

  Future<Map<String, NoteGuardMeta>> readAll() async {
    await _ensure();
    final List<QueryRow> rows = await database
        .customSelect('SELECT * FROM note_guard_meta')
        .get();
    return <String, NoteGuardMeta>{
      for (final QueryRow row in rows)
        if (_fromRow(row.data) case final NoteGuardMeta meta) meta.noteId: meta,
    };
  }

  Future<void> write(NoteGuardMeta meta) async {
    await _ensure();
    await database.customStatement(
      'INSERT OR REPLACE INTO note_guard_meta '
      '(note_id, state, scope, device_id, version, purposes_json, '
      'sources_json, reason, updated_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        meta.noteId,
        meta.state.wire,
        meta.scope?.wire,
        meta.deviceId,
        meta.version,
        jsonEncode((meta.purposes.toList()..sort())),
        jsonEncode(<Object?>[
          for (final NoteVersionRegistration registration in meta.sources)
            registration.toJson(),
        ]),
        meta.reason,
        (meta.updatedAt ?? DateTime.fromMillisecondsSinceEpoch(0))
            .millisecondsSinceEpoch,
      ],
    );
  }

  static NoteGuardMeta _fromRow(Map<String, Object?> data) {
    final Object? rawUpdated = data['updated_at'];
    return NoteGuardMeta(
      noteId: data['note_id'] as String? ?? '',
      state: NoteReadState.fromWire(data['state'] as String?),
      scope: data['scope'] == null
          ? null
          : NoteVisibilityScope.fromWire(data['scope'] as String?),
      deviceId: data['device_id'] as String? ?? '',
      version: (data['version'] as num?)?.round() ?? 1,
      purposes: _decodePurposes(data['purposes_json'] as String?),
      sources: _decodeSources(data['sources_json'] as String?),
      reason: data['reason'] as String?,
      updatedAt: rawUpdated is num
          ? DateTime.fromMillisecondsSinceEpoch(rawUpdated.round())
          : null,
    );
  }

  static Set<String> _decodePurposes(String? raw) {
    if (raw == null || raw.trim().isEmpty) return NotePurposes.all;
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! List) return NotePurposes.all;
      return <String>{
        for (final Object? item in decoded)
          if (item is String && item.trim().isNotEmpty) item.trim(),
      };
    } catch (_) {
      return NotePurposes.all;
    }
  }

  static List<NoteVersionRegistration> _decodeSources(String? raw) {
    if (raw == null || raw.trim().isEmpty) {
      return const <NoteVersionRegistration>[];
    }
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! List) return const <NoteVersionRegistration>[];
      return <NoteVersionRegistration>[
        for (final Object? item in decoded)
          if (item is Map)
            NoteVersionRegistration.fromJson(<String, Object?>{
              for (final MapEntry<Object?, Object?> entry in item.entries)
                '${entry.key}': entry.value,
            }),
      ];
    } catch (_) {
      return const <NoteVersionRegistration>[];
    }
  }
}
