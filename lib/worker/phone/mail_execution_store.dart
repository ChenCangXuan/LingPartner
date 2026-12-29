part of 'mail_execution_ledger.dart';

/// 一次外发动作的不可变身份。
class MailActionIntent {
  const MailActionIntent({
    required this.actionId,
    required this.accountId,
    required this.deviceId,
    required this.verb,
    required this.recipientDigest,
    required this.contentVersion,
  });

  final String actionId;
  final String accountId;
  final String deviceId;
  final String verb;
  final String recipientDigest;
  final String contentVersion;

  String get dedupeKey =>
      '$accountId\u0000$verb\u0000$recipientDigest\u0000$contentVersion';

  bool sameContent(MailActionRecord record) =>
      record.accountId == accountId &&
      record.verb == verb &&
      record.recipientDigest == recipientDigest &&
      record.contentVersion == contentVersion;
}

class MailExecutionTransaction {
  MailExecutionTransaction(Map<String, MailActionRecord> records)
    : _records = records;

  final Map<String, MailActionRecord> _records;
  final Set<String> _dirtyActionIds = <String>{};
  bool dirty = false;

  Iterable<MailActionRecord> get records => _records.values;

  Iterable<String> get dirtyActionIds => _dirtyActionIds;

  MailActionRecord? find(String actionId) => _records[actionId];

  void put(MailActionRecord record) {
    _records[record.actionId] = record;
    _dirtyActionIds.add(record.actionId);
    dirty = true;
  }
}

/// 持久存储边界。生产使用应用私有伙伴库的事务表，测试可注入隔离实现。
abstract class MailExecutionStore {
  Future<String> deviceId();

  Future<T> transact<T>(
    FutureOr<T> Function(MailExecutionTransaction transaction) action,
  );
}

class InMemoryMailExecutionStore implements MailExecutionStore {
  InMemoryMailExecutionStore({this.fixedDeviceId = 'memory-device'});

  final String fixedDeviceId;
  final Map<String, MailActionRecord> _records = <String, MailActionRecord>{};
  Future<void> _tail = Future<void>.value();

  @override
  Future<String> deviceId() async => fixedDeviceId;

  @override
  Future<T> transact<T>(
    FutureOr<T> Function(MailExecutionTransaction transaction) action,
  ) async {
    final Completer<void> gate = Completer<void>();
    final Future<void> previous = _tail;
    _tail = gate.future;
    await previous;
    try {
      final MailExecutionTransaction transaction = MailExecutionTransaction(
        Map<String, MailActionRecord>.of(_records),
      );
      final T result = await action(transaction);
      if (transaction.dirty) {
        _records
          ..clear()
          ..addAll(transaction._records);
      }
      return result;
    } finally {
      gate.complete();
    }
  }
}

class SharedPreferencesMailExecutionStore implements MailExecutionStore {
  SharedPreferencesMailExecutionStore({
    this.storageKey = 'phone.mail.execution.actions.v1',
    this.deviceKey = 'phone.mail.execution.device.v1',
  });

  final String storageKey;
  final String deviceKey;

  static final Map<String, Future<void>> _tails = <String, Future<void>>{};

  Future<T> _serial<T>(String lockKey, Future<T> Function() body) async {
    final Future<void> previous = _tails[lockKey] ?? Future<void>.value();
    final Completer<void> gate = Completer<void>();
    final Future<void> next = gate.future;
    _tails[lockKey] = next;
    await previous;
    try {
      return await body();
    } finally {
      gate.complete();
      if (identical(_tails[lockKey], next)) {
        _tails.remove(lockKey);
      }
    }
  }

  Future<SharedPreferences> _freshPreferences() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    return prefs;
  }

  Future<void> _discardCachedWrite(SharedPreferences prefs) async {
    try {
      await prefs.reload();
    } on Object {
      // 后续读写仍会先重读，避免把仅存于缓存的值当成已落盘。
    }
  }

  Future<void> _writeVerified(
    SharedPreferences prefs,
    String key,
    String value,
  ) async {
    final bool written;
    try {
      written = await prefs.setString(key, value);
    } on Object {
      await _discardCachedWrite(prefs);
      rethrow;
    }
    if (!written) {
      await _discardCachedWrite(prefs);
      throw StateError('mail_execution_store_write_failed:$key');
    }
    await prefs.reload();
    final Object? persisted = prefs.get(key);
    if (persisted is! String || persisted != value) {
      throw StateError('mail_execution_store_write_unverified:$key');
    }
  }

  @override
  Future<String> deviceId() => _serial<String>(deviceKey, () async {
    final SharedPreferences prefs = await _freshPreferences();
    if (prefs.containsKey(deviceKey)) {
      final Object? existing = prefs.get(deviceKey);
      if (existing is! String || existing.trim().isEmpty) {
        throw StateError('mail_execution_ledger_corrupt:deviceId');
      }
      return existing;
    }
    final String generated = const Uuid().v4();
    await _writeVerified(prefs, deviceKey, generated);
    return generated;
  });

  @override
  Future<T> transact<T>(
    FutureOr<T> Function(MailExecutionTransaction transaction) action,
  ) => _serial<T>(storageKey, () async {
    final SharedPreferences prefs = await _freshPreferences();
    final Map<String, MailActionRecord> current = <String, MailActionRecord>{};
    if (prefs.containsKey(storageKey)) {
      final Object? raw = prefs.get(storageKey);
      if (raw is! String || raw.isEmpty) {
        throw StateError('mail_execution_ledger_corrupt:json');
      }
      final Object? decoded;
      try {
        decoded = jsonDecode(raw);
      } on FormatException {
        throw StateError('mail_execution_ledger_corrupt:json');
      }
      if (decoded is! Map) {
        throw StateError('mail_execution_ledger_corrupt:root');
      }
      for (final MapEntry<Object?, Object?> entry in decoded.entries) {
        if (entry.key is! String) {
          throw StateError('mail_execution_ledger_corrupt:key');
        }
        final MailActionRecord record = MailActionRecord.fromJson(entry.value);
        if (record.actionId != entry.key) {
          throw StateError('mail_execution_ledger_corrupt:actionId');
        }
        current[record.actionId] = record;
      }
    }
    final MailExecutionTransaction transaction = MailExecutionTransaction(
      current,
    );
    final T result = await action(transaction);
    if (transaction.dirty) {
      final Map<String, Object?> encoded = <String, Object?>{
        for (final MailActionRecord record in transaction.records)
          record.actionId: record.toJson(),
      };
      await _writeVerified(prefs, storageKey, jsonEncode(encoded));
    }
    return result;
  });
}

/// 用应用私有伙伴库中的独立表记录动作与设备号。
///
/// 每次操作通过 SQLite `BEGIN IMMEDIATE` 取得写事务，跨实例、跨进程共用
/// 同一份持久事实；提交成功后调用方才可继续外发。
class SqliteMailExecutionStore implements MailExecutionStore {
  SqliteMailExecutionStore({String? filesDir}) : this._(null, filesDir);

  SqliteMailExecutionStore._(this._databasePath, this._filesDir);

  SqliteMailExecutionStore.databaseFile(String databasePath)
    : _databasePath = databasePath,
      _filesDir = null;

  static const String _actionsTable = 'mail_execution_actions_v1';
  static const String _metaTable = 'mail_execution_meta_v1';

  final String? _databasePath;
  final String? _filesDir;

  Future<String> _resolveDatabasePath() async {
    final String? fixed = _databasePath;
    if (fixed != null) return fixed;
    final String filesDir =
        _filesDir ?? (await getApplicationSupportDirectory()).path;
    return p.join(filesDir, PartnerDb.partner.relativePath);
  }

  Future<T> _transact<T>(FutureOr<T> Function(Database db) body) async {
    ensureSqliteLibraryBinding();
    final String databasePath = await _resolveDatabasePath();
    final File file = File(databasePath);
    file.parent.createSync(recursive: true);
    final Database db = sqlite3.open(databasePath);
    bool begun = false;
    try {
      db.execute('PRAGMA busy_timeout = 5000');
      db.execute('PRAGMA synchronous = FULL');
      db.execute('BEGIN IMMEDIATE');
      begun = true;
      _ensureSchema(db);
      final FutureOr<T> pending = body(db);
      final T result;
      if (pending is Future<T>) {
        result = await pending;
      } else {
        result = pending;
      }
      db.execute('COMMIT');
      begun = false;
      return result;
    } catch (_) {
      if (begun) {
        try {
          db.execute('ROLLBACK');
        } on Object {
          // 原错误保留；连接在 finally 中关闭。
        }
      }
      rethrow;
    } finally {
      db.dispose();
    }
  }

  void _ensureSchema(Database db) {
    db.execute(
      'CREATE TABLE IF NOT EXISTS $_actionsTable ('
      'action_id TEXT PRIMARY KEY NOT NULL, '
      'record_json TEXT NOT NULL)',
    );
    db.execute(
      'CREATE TABLE IF NOT EXISTS $_metaTable ('
      'meta_key TEXT PRIMARY KEY NOT NULL, '
      'meta_value TEXT NOT NULL)',
    );
  }

  @override
  Future<String> deviceId() => _transact<String>((Database db) {
    final ResultSet rows = db.select(
      'SELECT meta_value FROM $_metaTable WHERE meta_key = ?',
      <Object?>['device_id'],
    );
    if (rows.length > 1) {
      throw StateError('mail_execution_ledger_corrupt:deviceId');
    }
    if (rows.length == 1) {
      final Object? value = rows.single['meta_value'];
      if (value is! String || value.trim().isEmpty) {
        throw StateError('mail_execution_ledger_corrupt:deviceId');
      }
      return value;
    }
    final String generated = const Uuid().v4();
    db.execute(
      'INSERT INTO $_metaTable (meta_key, meta_value) VALUES (?, ?)',
      <Object?>['device_id', generated],
    );
    final ResultSet persisted = db.select(
      'SELECT meta_value FROM $_metaTable WHERE meta_key = ?',
      <Object?>['device_id'],
    );
    if (persisted.length != 1 || persisted.single['meta_value'] != generated) {
      throw StateError('mail_execution_store_write_unverified:deviceId');
    }
    return generated;
  });

  Map<String, MailActionRecord> _readRecords(Database db) {
    final ResultSet rows = db.select(
      'SELECT action_id, record_json FROM $_actionsTable',
    );
    final Map<String, MailActionRecord> current = <String, MailActionRecord>{};
    for (final row in rows) {
      final Object? actionId = row['action_id'];
      final Object? raw = row['record_json'];
      if (actionId is! String ||
          actionId.isEmpty ||
          raw is! String ||
          raw.isEmpty) {
        throw StateError('mail_execution_ledger_corrupt:entry');
      }
      final Object? decoded;
      try {
        decoded = jsonDecode(raw);
      } on FormatException {
        throw StateError('mail_execution_ledger_corrupt:json');
      }
      final MailActionRecord record = MailActionRecord.fromJson(decoded);
      if (record.actionId != actionId || current.containsKey(actionId)) {
        throw StateError('mail_execution_ledger_corrupt:actionId');
      }
      current[actionId] = record;
    }
    return current;
  }

  @override
  Future<T> transact<T>(
    FutureOr<T> Function(MailExecutionTransaction transaction) action,
  ) => _transact<T>((Database db) {
    final MailExecutionTransaction transaction = MailExecutionTransaction(
      _readRecords(db),
    );
    final FutureOr<T> pending = action(transaction);
    if (pending is Future<T>) {
      return pending.then<T>((T result) {
        _persistDirty(db, transaction);
        return result;
      });
    }
    _persistDirty(db, transaction);
    return pending;
  });

  void _persistDirty(Database db, MailExecutionTransaction transaction) {
    if (!transaction.dirty) return;
    for (final String actionId in transaction.dirtyActionIds) {
      final MailActionRecord record = transaction.find(actionId)!;
      final String encoded = jsonEncode(record.toJson());
      db.execute(
        'INSERT OR REPLACE INTO $_actionsTable '
        '(action_id, record_json) VALUES (?, ?)',
        <Object?>[record.actionId, encoded],
      );
      final ResultSet persisted = db.select(
        'SELECT record_json FROM $_actionsTable WHERE action_id = ?',
        <Object?>[record.actionId],
      );
      if (persisted.length != 1 || persisted.single['record_json'] != encoded) {
        throw StateError('mail_execution_store_write_unverified:$actionId');
      }
    }
  }
}

enum MailExecutionClaimKind {
  created,
  existing,
  conflict,
  ownerMismatch,
  blockedByUnresolved,
}

class MailExecutionClaim {
  const MailExecutionClaim(this.kind, this.record, {this.code});

  final MailExecutionClaimKind kind;
  final MailActionRecord record;
  final String? code;
}

class MailLedgerTransition {
  const MailLedgerTransition(this.record, {this.code});

  final MailActionRecord record;
  final String? code;

  bool get ok => code == null;
}
