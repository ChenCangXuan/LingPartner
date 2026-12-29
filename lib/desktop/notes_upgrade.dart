part of 'background_entry.dart';

typedef _NotesSnapshot = ({
  int version,
  int count,
  String contents,
  String indexes,
});

final class _Fingerprint implements Sink<Digest> {
  late final ByteConversionSink _hash = sha256.startChunkedConversion(this);
  late String _result;

  void append(Object? value) {
    _hash.add(utf8.encode(jsonEncode(value)));
    _hash.add(const [10]);
  }

  String finish() {
    _hash.close();
    return _result;
  }

  @override
  void add(Digest data) {
    _result = data.toString();
  }

  @override
  void close() {}
}

/// A preview binds approval to one registered source, one unchanged volume
/// and directory, and one complete file snapshot. Not a window RPC command.
final class DesktopNotesUpgrade {
  DesktopNotesUpgrade._(this._copy, this._before, this._expectedLayout);
  final RecordsUpgradeCopy _copy;
  final _NotesSnapshot _before;
  final Map<String, String> _expectedLayout;
  StorageEstimate get estimate => _copy.estimate;
  int get fromVersion => _before.version;
  int get toVersion => PartnerDb.records.schemaVersion;
  int get recordCount => _before.count;

  static Future<DesktopNotesUpgrade> preview({
    required DesktopChannel channel,
    required String accountId,
    required String deviceId,
    required Directory destinationParent,
    StorageHost? host,
    Directory? installationDirectory,
  }) async {
    ensureSqliteLibraryBinding();
    if (PartnerDb.records.schemaVersion != 7) {
      throw const StorageFailure('unsupported-records-upgrade');
    }
    final layout = await _layouts.putIfAbsent(
      PartnerDb.records,
      () => _expected(PartnerDb.records),
    );
    late final _NotesSnapshot before;
    final copy = await RecordsUpgradeCopy.preview(
      host: host ?? WindowsStorageHost(),
      channel: channel,
      accountId: accountId,
      deviceId: deviceId,
      parent: destinationParent,
      installationDirectory: installationDirectory,
      inspect: (source) async {
        before = _inspect(source, layout, legacy: true);
      },
    );
    return DesktopNotesUpgrade._(copy, before, layout);
  }

  Future<void> confirm({required bool approved}) => _copy.confirm(
    approved: approved,
    upgradeCopy: (copy) async {
      if (_inspect(copy, _expectedLayout, legacy: true) != _before) {
        throw const StorageFailure('copy-changed');
      }
      try {
        // readWrite never creates a database if the copy has disappeared.
        final sql = sqlite3.open(
          copy.databaseFile(PartnerDb.records).path,
          mode: OpenMode.readWrite,
        );
        try {
          sql.execute('PRAGMA temp_store=MEMORY');
          sql.execute('PRAGMA trusted_schema=OFF');
          final db = RecordsDatabase(
            NativeDatabase.opened(sql, closeUnderlyingOnClose: false),
          );
          try {
            // The existing RecordsDatabase migration is the only writer.
            await db.customSelect('SELECT 1').get();
            final checkpoint = sql.select('PRAGMA wal_checkpoint(TRUNCATE)');
            if (checkpoint.single.values.first != 0) {
              throw const StorageFailure('upgrade-checkpoint');
            }
          } finally {
            await db.close();
          }
        } finally {
          sql.dispose();
        }
      } on StorageFailure {
        rethrow;
      } on Object {
        // SQLite and migration errors can contain private paths or row values.
        throw const StorageFailure('upgrade-failed');
      }
    },
    verifyCopy: (copy) async {
      await checkDesktopDatabases(copy);
      final after = _inspect(copy, _expectedLayout, legacy: false);
      if (after.indexes != _before.indexes) {
        throw const StorageFailure('upgrade-index-changed');
      }
      if (after.contents != _before.contents || after.count != _before.count) {
        throw const StorageFailure('upgrade-data-changed');
      }
    },
  );

  static _NotesSnapshot _inspect(
    DesktopPaths root,
    Map<String, String> expected, {
    required bool legacy,
  }) {
    try {
      final file = root.databaseFile(PartnerDb.records);
      final sql = sqlite3.open(
        file.uri.replace(query: 'immutable=1').toString(),
        uri: true,
        mode: OpenMode.readOnly,
      );
      try {
        sql.execute('PRAGMA temp_store=MEMORY');
        sql.execute('PRAGMA trusted_schema=OFF');
        sql.execute('PRAGMA query_only=ON');
        final version =
            sql.select('PRAGMA user_version').single.values.single as int;
        if (legacy
            ? !const {5, 6}.contains(version)
            : version != PartnerDb.records.schemaVersion) {
          throw const StorageFailure('unsupported-records-upgrade');
        }
        final integrity = sql.select('PRAGMA integrity_check');
        if (integrity.length != 1 ||
            integrity.single.values.single != 'ok' ||
            sql.select('PRAGMA foreign_key_check').isNotEmpty) {
          throw const StorageFailure('invalid-database');
        }
        final tables = sql
            .select("SELECT name FROM sqlite_master WHERE type='table'")
            .map((row) => row['name'] as String)
            .toSet();
        // These two retired tables may still contain historical material.
        // Drift retains them. Include every row in the comparison as well.
        const retained = {
          'section_events',
          'idempotency_entries_records',
          'sqlite_sequence',
        };
        if (!tables.containsAll(expected.keys) ||
            tables.any(
              (name) => !expected.containsKey(name) && !retained.contains(name),
            ) ||
            sql
                .select(
                  "SELECT 1 FROM sqlite_master WHERE type NOT IN ('table','index') OR upper(sql) LIKE 'CREATE VIRTUAL TABLE%' LIMIT 1",
                )
                .isNotEmpty) {
          throw const StorageFailure('unexpected-database');
        }

        if (sql
            .select(
              "SELECT 1 FROM import_ledger_records WHERE domain IS NULL OR domain <> 'records' LIMIT 1",
            )
            .isNotEmpty) {
          throw const StorageFailure('unexpected-database');
        }
        final rows = _Fingerprint();
        final indexes = _Fingerprint();
        var count = 0;
        for (final table in tables.toList()..sort()) {
          final required = expected[table];
          final noPersona = version == 5 && table == 'import_ledger_records';
          final columns = sql
              .select('PRAGMA table_info("$table")')
              .map((r) => r['name'] as String)
              .toList();
          if (columns.isEmpty ||
              sql.select('PRAGMA table_xinfo("$table")').length !=
                  columns.length ||
              columns.any((key) => !RegExp(r'^[a-zA-Z0-9_]+$').hasMatch(key))) {
            throw const StorageFailure('unexpected-database');
          }
          if (required != null) {
            final shape = noPersona
                ? required
                      .split(',')
                      .where((v) => !v.startsWith('persona_key:'))
                      .join(',')
                : required;
            if (_layout(sql, table) != shape) {
              throw const StorageFailure('unexpected-database');
            }
          }
          // Normalise the one added field to its declared migration default.
          if (noPersona) columns.add('persona_key');
          columns.sort();
          rows.append([table, columns]);
          // Compare text as bytes, including embedded NULs and original
          // whitespace. Keep SQL types distinct from an equal byte sequence.
          final names = columns
              .map((key) {
                final value = noPersona && key == 'persona_key'
                    ? "''"
                    : '"$key"';
                return "typeof($value),CASE WHEN typeof($value)='text' THEN hex($value) ELSE $value END";
              })
              .join(',');
          final order = List.generate(
            columns.length * 2,
            (i) => i + 1,
          ).join(',');
          final statement = sql.prepare(
            'SELECT $names FROM "$table" ORDER BY $order',
          );
          try {
            final cursor = statement.selectCursor();
            while (cursor.moveNext()) {
              rows.append(cursor.current.values.toList());
              if (table == 'records_v2') count++;
            }
          } finally {
            statement.dispose();
          }
          for (final index in sql.select(
            "SELECT name,sql FROM sqlite_master WHERE type='index' AND tbl_name=? ORDER BY name",
            [table],
          )) {
            final name = index['name'] as String;
            indexes.append([table, name, index['sql']]);
            for (final part in sql.select(
              'SELECT name,"desc",coll,"key" FROM pragma_index_xinfo(?) ORDER BY seqno',
              [name],
            )) {
              indexes.append(part.values.toList());
            }
          }
        }
        return (
          version: version,
          count: count,
          contents: rows.finish(),
          indexes: indexes.finish(),
        );
      } finally {
        sql.dispose();
      }
    } on StorageFailure {
      rethrow;
    } on Object {
      throw const StorageFailure('invalid-database');
    }
  }
}
