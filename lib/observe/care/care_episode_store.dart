/// 主动关怀状态的持久化存储。
///
/// 只保存设备本地的必要状态：计划版本、冷却截止、暂停截止、已展示次数、
/// 候选决定、更正范围与本地提醒；不保存原始活动区间与画面证据。
/// 状态以 JSON 值按 key 存取，写入即落库，重启后可恢复。
library;

import 'dart:convert';
import 'dart:io';

import 'package:sqlite3/sqlite3.dart';

import '../../data/db/sqlite_binding.dart';

/// 关怀状态存储接口（同步读写，便于状态机在任意时刻立即持久化）。
abstract interface class CareEpisodeStore {
  Map<String, Object?>? readJson(String key);
  void writeJson(String key, Map<String, Object?> value);
  void delete(String key);
  List<Map<String, Object?>> readByPrefix(String prefix);
  void close();
}

/// 进程内存储（单测与无持久化依赖的运行时缺省）。
class InMemoryCareEpisodeStore implements CareEpisodeStore {
  final Map<String, String> _rows = <String, String>{};
  bool _closed = false;

  @override
  Map<String, Object?>? readJson(String key) {
    final String? raw = _rows[key];
    if (raw == null) return null;
    final Object? decoded = jsonDecode(raw);
    if (decoded is Map) return Map<String, Object?>.from(decoded);
    return null;
  }

  @override
  void writeJson(String key, Map<String, Object?> value) {
    if (_closed) return;
    _rows[key] = jsonEncode(value);
  }

  @override
  void delete(String key) {
    _rows.remove(key);
  }

  @override
  List<Map<String, Object?>> readByPrefix(String prefix) {
    final List<String> keys =
        _rows.keys.where((String k) => k.startsWith(prefix)).toList()..sort();
    final List<Map<String, Object?>> out = <Map<String, Object?>>[];
    for (final String key in keys) {
      final Object? decoded = jsonDecode(_rows[key]!);
      if (decoded is Map) out.add(Map<String, Object?>.from(decoded));
    }
    return out;
  }

  @override
  void close() {
    _closed = true;
    _rows.clear();
  }
}

/// 独立 SQLite 状态表（`care_state(key TEXT PRIMARY KEY, value TEXT, updated_at INTEGER)`）。
///
/// 使用 `package:sqlite3` 直接读写独立状态文件，不新增 Drift 表，
/// 避免改动观察库的 schema 版本与既有迁移链。
class SqliteCareEpisodeStore implements CareEpisodeStore {
  SqliteCareEpisodeStore._(this._db, this.path);

  final Database _db;
  final String? path;
  bool _closed = false;

  static const String _table = 'care_state';

  /// 内存库（单测与逐案重放）。
  factory SqliteCareEpisodeStore.openInMemory() {
    ensureSqliteLibraryBinding();
    final Database db = sqlite3.openInMemory();
    _ensureSchema(db);
    return SqliteCareEpisodeStore._(db, null);
  }

  /// 文件库（生产持久化；重启后重新打开同一路径即可恢复）。
  factory SqliteCareEpisodeStore.open({required String path}) {
    ensureSqliteLibraryBinding();
    final File file = File(path);
    if (!file.parent.existsSync()) {
      file.parent.createSync(recursive: true);
    }
    final Database db = sqlite3.open(path);
    _ensureSchema(db);
    return SqliteCareEpisodeStore._(db, path);
  }

  static void _ensureSchema(Database db) {
    db.execute(
      'CREATE TABLE IF NOT EXISTS $_table ('
      'key TEXT PRIMARY KEY NOT NULL, '
      'value TEXT NOT NULL, '
      'updated_at INTEGER NOT NULL)',
    );
  }

  @override
  Map<String, Object?>? readJson(String key) {
    if (_closed) return null;
    final ResultSet result = _db.select(
      'SELECT value FROM $_table WHERE key = ? LIMIT 1',
      <Object?>[key],
    );
    if (result.isEmpty) return null;
    final Object? raw = result.first['value'];
    if (raw is! String) return null;
    final Object? decoded = jsonDecode(raw);
    if (decoded is Map) return Map<String, Object?>.from(decoded);
    return null;
  }

  @override
  void writeJson(String key, Map<String, Object?> value) {
    if (_closed) return;
    _db.execute(
      'INSERT OR REPLACE INTO $_table (key, value, updated_at) VALUES (?, ?, ?)',
      <Object?>[key, jsonEncode(value), DateTime.now().millisecondsSinceEpoch],
    );
  }

  @override
  void delete(String key) {
    if (_closed) return;
    _db.execute('DELETE FROM $_table WHERE key = ?', <Object?>[key]);
  }

  @override
  List<Map<String, Object?>> readByPrefix(String prefix) {
    if (_closed) return const <Map<String, Object?>>[];
    final ResultSet result = _db.select(
      'SELECT value FROM $_table WHERE substr(key, 1, ?) = ? ORDER BY key',
      <Object?>[prefix.length, prefix],
    );
    final List<Map<String, Object?>> out = <Map<String, Object?>>[];
    for (final Row row in result) {
      final Object? raw = row['value'];
      if (raw is! String) continue;
      final Object? decoded = jsonDecode(raw);
      if (decoded is Map) out.add(Map<String, Object?>.from(decoded));
    }
    return out;
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _db.dispose();
  }
}
