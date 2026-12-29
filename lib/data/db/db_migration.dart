/// 四库共用的保数据前向迁移器（契约 `09` §9.6.2、`04` §4.7.9）。
///
/// drift 的 `MigrationStrategy` 只有 onCreate / onUpgrade / beforeOpen 三个字段，
/// **不会**替 onUpgrade 开事务；所以这里自己用 `DatabaseConnectionUser.transaction`
/// 把「比结构 → 快照 → 建新表 → 回插 → 校验 → 外键收尾」整包进一个事务：任一步抛错，
/// drift 自动 ROLLBACK 并 rethrow，`PRAGMA user_version` 也不会推进。
///
/// **只重建结构真的变了的表**：逐表用 `PRAGMA table_info` 取旧列名集合，
/// 与 `GeneratedDatabase.allTables` 里同一张表的 `TableInfo.$columns`
/// 名字集合比对，相等即跳过（不建 TEMP、不 DROP、不回插）。表名与列名都取自
/// 生成的表定义，不写任何表名白名单——新增一张表不需要来这里登记，删一列也不会
/// 因为「忘了改清单」而被漏掉。
///
/// 为什么必须跳过：整库重建会把每张表都 DROP 再 CREATE，行虽然回插了，
/// 但 rowid 全变、大表白搬一遍、任何「结构没变」的库也要承担一次写放大；
/// 更要紧的是每次升级都动全表，等于把「迁移出错」的概率乘以表数。
///
/// 为什么不走 `ALTER TABLE ADD COLUMN`：契约 `04` §4.7.9 要求 session_history 的
/// origin「非空且无默认值」并带表级 CHECK；SQLite 给已有表 ADD COLUMN 时，
/// NOT NULL 列必须带 DEFAULT，且 ALTER 无法追加表级约束、也无法事后去掉默认值。
/// 因此结构变了的表走「TEMP 表快照 → 建新表 → 单条 `INSERT ... SELECT` 回插」的
/// 表重建，重建后的表由 `Migrator.createAll` 生成，与首建结构逐字一致。
///
/// **回插前先算「旧有新无」的列集**：按列交集回插会把旧表独有的列连同数据一起
/// 静默丢掉，那正是契约 `09` §9.6.2「不允许破坏性迁移 / 失败必须如实报错」要
/// 禁止的形态。因此默认**抛 StateError 让整包回滚**；只有调用方在
/// `allowedDroppedColumns` 里显式点名某个表的某几列，才按有意删列放行。
///
/// **收尾必须查外键**：整包迁移期间 `PRAGMA foreign_keys` 是 OFF（关掉才能
/// DROP 父表），所以 SQLite 不会在写入时拦下孤儿行；迁移结束前用
/// `PRAGMA foreign_key_check` 全库扫一遍，有违规行就抛错让事务回滚，
/// 否则一次迁移就能把引用完整性静默换成「看起来都成功」。
library;

import 'package:drift/drift.dart';

import '../../core/partner/persona_keys.dart';

/// 迁移步骤之间的故障注入钩子（单测用）。
///
/// 生产路径传 null。钩子抛出的异常会沿事务冒泡，触发整体回滚。
/// step 取值：snapshot（全部快照建完）/ recreate（新表建完）/ `batch:<表名>:<已回插行数>`
/// （该表回插完成，每张重建的表一次）。
typedef MigrationFaultHook = Future<void> Function(String step);

/// 存量行里缺失的新列如何填值（表名 → 列名 → 常量）。
///
/// 契约 `04` §4.7.9：session_history 增列 origin 时，存量行一律填 remote
/// （它们本来就是远程宿主事件）。没有规则的 NOT NULL 新列会如实抛错，
/// 不会静默留空库，也不会降级成删库重建。
abstract final class MigrationColumnDefaults {
  static const Map<String, Map<String, Object>> perTable =
      <String, Map<String, Object>>{
        'session_history': <String, Object>{'origin': 'remote'},
        // 伙伴域按 personaKey 分键（批 W2-1）：两张表加 `persona_key` 并入主键，
        // 加列前写入的行只可能属于默认人格，旧行一律归 `PartnerPersonaKeys.dafeiyu`
        // （真源引用而不是裸字面量：`03` §3.9.2 的判据测试扫全仓）。
        'generation_bridge_state': <String, Object>{
          'persona_key': PartnerPersonaKeys.dafeiyu,
        },
        'acp_compression_state': <String, Object>{
          'persona_key': PartnerPersonaKeys.dafeiyu,
        },
        // W2-3 条目 11：`person_relations` 新增 `revision` 真列（默认 1）；
        // 存量行按建库新行的同一初值填 1，保证常驻摘要缓存键有确定起点。
        'person_relations': <String, Object>{'revision': 1},
      };
}

class _ColumnInfo {
  const _ColumnInfo(this.name, this.notNull, this.hasDefault);

  final String name;
  final bool notNull;
  final bool hasDefault;
}

class _Snapshot {
  const _Snapshot(this.tempName, this.columns);

  final String tempName;
  final List<String> columns;
}

/// 在单个事务里执行保数据的前向迁移。
///
/// [tableNames] 是该库全部表的实际表名（调用方一律传
/// `allTables.map((t) => t.actualTableName)`）；[afterCreateAll] 用于补建手写
/// 索引（伙伴域那几条部分唯一索引）；[faultHook] 只在测试里注入。
///
/// [allowedDroppedColumns] 是**有意删列**的唯一放行通道：键是表名，值是允许
/// 丢弃的旧列名。**默认空集，即默认任何「旧有新无」的列都会让整个迁移失败**。
/// 将来真要删列时，必须在这一处显式点名，删列才会变成一次有人签过字的动作，
/// 而不是「按列交集回插」顺手带走的副作用。
Future<void> runForwardMigration(
  GeneratedDatabase db,
  Migrator m, {
  required int from,
  required int to,
  required Iterable<String> tableNames,
  Future<void> Function()? afterCreateAll,
  Future<void> Function()? afterRestore,
  MigrationFaultHook? faultHook,
  Map<String, Set<String>> allowedDroppedColumns =
      const <String, Set<String>>{},
}) async {
  // PRAGMA foreign_keys 在事务内不可改，必须在开事务前关掉，恢复也必须
  // 留在事务之外。恢复放进 finally：迁移成功要 ON，失败更要 ON——失败分支
  // 若只写在事务后面那一行，异常会直接从 await 冒泡过去，ON 被跳过，连接
  // 带着 OFF 继续跑（外键从此形同虚设，且没有任何报错）。
  await db.customStatement('PRAGMA foreign_keys = OFF');
  try {
    await db.transaction(() async {
      final List<String> names = tableNames.toList(growable: false);

      // 新结构的列集合来自 drift 生成的表定义（真源），不硬编码任何表名：
      // 加表、改列、删列都只改表类，这里自动跟上。
      final Map<String, Set<String>> newColumns = <String, Set<String>>{
        for (final TableInfo table in db.allTables)
          table.actualTableName: <String>{
            for (final GeneratedColumn<Object> column in table.$columns)
              column.name,
          },
      };

      final Map<String, _Snapshot> snapshots = <String, _Snapshot>{};
      final List<String> rebuild = <String>[];

      // ① 只给「结构真的变了」的表建 TEMP 快照。表不存在（旧版本还没这张表）
      //    就跳过——新表由 createAll 补建，没有旧行要搬。
      for (final String name in names) {
        if (!await _tableExists(db, name)) continue;
        final Set<String>? target = newColumns[name];
        // 表名不在 allTables 里：createAll 不会重建它，DROP 掉就再也回不来。
        // 这种名字只可能来自调用方传错，按「不动它」处理比按「删了再说」安全。
        if (target == null) continue;
        final List<String> oldColumns = await _columnNames(db, name);
        if (_sameColumns(oldColumns, target)) continue;
        final String temp = '_mig_$name';
        await db.customStatement(
          'CREATE TEMP TABLE "${_quote(temp)}" AS '
          'SELECT * FROM "${_quote(name)}"',
        );
        snapshots[name] = _Snapshot(temp, oldColumns);
        rebuild.add(name);
      }
      await _inject(faultHook, 'snapshot');

      // ② 只删要重建的旧表。逆序是为了先删依赖方，配合外键关闭不触发约束。
      for (final String name in rebuild.reversed) {
        await db.customStatement('DROP TABLE IF EXISTS "${_quote(name)}"');
      }

      // ③ 按当前表定义重建。Migrator 的语句同样落在事务里（zone 路由），
      //    所以失败时 DDL 一并回滚。createAll 全是 `CREATE TABLE IF NOT EXISTS`，
      //    对没被 DROP 的表是 no-op，不会撞「表已存在」。
      await m.createAll();
      if (afterCreateAll != null) await afterCreateAll();
      await _inject(faultHook, 'recreate');

      // ④ 逐表单条回插，⑤ 行数校验，⑥ 清 TEMP 表。
      for (final MapEntry<String, _Snapshot> entry in snapshots.entries) {
        await _restoreTable(
          db,
          entry.key,
          entry.value,
          faultHook,
          from,
          to,
          allowedDroppedColumns[entry.key] ?? const <String>{},
        );
      }

      if (afterRestore != null) await afterRestore();
      await _inject(faultHook, 'restored');

      // ⑦ 收尾外键校验：迁移期间外键是 OFF，孤儿行不会被写入侧拦下，
      //    只能在这里全库扫一遍。有违规行就让事务回滚，宁可升级失败，
      //    也不能把「引用完整性已经破了」的库交给上层当成功。
      await _assertForeignKeys(db, from, to);
    });
  } finally {
    await db.customStatement('PRAGMA foreign_keys = ON');
  }
}

/// 旧列名与新列名集合是否一致（顺序不参与判定）。
bool _sameColumns(List<String> oldColumns, Set<String> newColumns) {
  if (oldColumns.length != newColumns.length) return false;
  for (final String column in oldColumns) {
    if (!newColumns.contains(column)) return false;
  }
  return true;
}

Future<void> _inject(MigrationFaultHook? hook, String step) async {
  if (hook != null) await hook(step);
}

String _quote(String identifier) => identifier.replaceAll('"', '""');

String _literal(String value) {
  final String q = String.fromCharCode(39);
  return '$q${value.replaceAll(q, q + q)}$q';
}

/// 把 `MigrationColumnDefaults` 的常量渲染成 SQL 字面量。
///
/// 数值直接写（SQLite 的 REAL/INTEGER 亲和按字面量类型判定），其余一律按
/// 文本走 `_literal` 的单引号转义——**绝不拼进占位符**：占位符只在
/// 逐行 INSERT 里能用，单条 `INSERT ... SELECT` 的 SELECT 列表必须是字面量。
String _sqlLiteral(Object value) {
  if (value is num) return value.toString();
  if (value is bool) return value ? '1' : '0';
  return _literal(value.toString());
}

Future<bool> _tableExists(GeneratedDatabase db, String name) async {
  final List<QueryRow> rows = await db
      .customSelect(
        "SELECT name FROM sqlite_master WHERE type = 'table' "
        'AND name = ${_literal(name)}',
      )
      .get();
  return rows.isNotEmpty;
}

Future<List<_ColumnInfo>> _columnInfo(
  GeneratedDatabase db,
  String table, {
  String schema = 'main',
}) async {
  final List<QueryRow> rows = await db
      .customSelect('PRAGMA $schema.table_info(${_literal(table)})')
      .get();
  return rows
      .map(
        (QueryRow row) => _ColumnInfo(
          row.data['name'] as String,
          (row.data['notnull'] as int? ?? 0) != 0,
          row.data['dflt_value'] != null,
        ),
      )
      .toList(growable: false);
}

Future<List<String>> _columnNames(
  GeneratedDatabase db,
  String table, {
  String schema = 'main',
}) async {
  final List<_ColumnInfo> info = await _columnInfo(db, table, schema: schema);
  return info.map((_ColumnInfo column) => column.name).toList(growable: false);
}

Future<void> _restoreTable(
  GeneratedDatabase db,
  String table,
  _Snapshot snapshot,
  MigrationFaultHook? faultHook,
  int from,
  int to,
  Set<String> allowedDropped,
) async {
  final String tempTable = 'temp."${_quote(snapshot.tempName)}"';

  final List<_ColumnInfo> newColumns = await _columnInfo(db, table);
  final Set<String> newColumnNames = newColumns
      .map((_ColumnInfo c) => c.name)
      .toSet();

  // ⓪ 破坏性删列闸门：按列交集回插时，旧表有、新表没有的列会被连同数据
  //    一起静默丢弃——那正是契约 09 §9.6.2「不允许破坏性迁移」要禁止的形态
  //    （本次 12→13 只增列不会触发，但下次真删列就会）。默认必须失败；
  //    有意删列时由调用方在 allowedDroppedColumns 里逐表逐列显式点名。
  //
  //    这一关按**表结构**判，不按行数判：旧表 0 行时确实没有数据会丢，但
  //    「列被删掉」这件事照样会静默落库，之后谁也查不到它曾经存在过。
  //    让空表也走同一条路，比给出一条「有时不报错」的豁免更可预测。
  final List<String> dropped = snapshot.columns
      .where((String c) => !newColumnNames.contains(c))
      .toList(growable: false);
  final List<String> unexpectedDropped = dropped
      .where((String c) => !allowedDropped.contains(c))
      .toList(growable: false);
  if (unexpectedDropped.isNotEmpty) {
    throw StateError(
      '前向迁移 $from→$to 拒绝破坏性删列：表 $table 的旧列 '
      '${unexpectedDropped.map((String c) => '"$c"').join(', ')} '
      '在新表结构里不存在，按列交集回插会把它们的存量数据静默丢弃。'
      '若确为有意删列，请在 allowedDroppedColumns 里逐表逐列显式登记；'
      '否则请恢复该列或改为只增不删（契约 09 §9.6.2）。',
    );
  }

  final int snapshotCount = await _count(db, tempTable);

  // 0 行的旧表不需要填任何值：新列非空且无默认值也不再是「无法回插」，
  // 因为没有任何行要写。这里必须先判行数再判列，否则「旧版本里表存在但
  // 从没写过行」会被误判成迁移失败，等于拿一个空表把整库升级卡死。
  if (snapshotCount == 0) {
    await db.customStatement('DROP TABLE IF EXISTS $tempTable');
    return;
  }

  final Set<String> oldColumns = snapshot.columns.toSet();
  final Map<String, Object> rules =
      MigrationColumnDefaults.perTable[table] ?? const <String, Object>{};

  final List<String> common = <String>[];
  final List<String> filled = <String>[];
  final List<Object?> fillValues = <Object?>[];
  for (final _ColumnInfo column in newColumns) {
    if (oldColumns.contains(column.name)) {
      common.add(column.name);
      continue;
    }
    final Object? rule = rules[column.name];
    if (rule != null) {
      filled.add(column.name);
      fillValues.add(rule);
    } else if (column.notNull && !column.hasDefault) {
      throw StateError(
        '前向迁移 $from→$to 无法为表 $table 的新列 ${column.name} 提供取值：'
        '存量行没有该列，且它非空又无默认值。'
        '请在 MigrationColumnDefaults.perTable 补一条规则，'
        '或为该版本写显式的迁移步骤。',
      );
    }
    // 其余新列（可空或带默认值）不进 INSERT 列清单，由 SQLite 补值。
  }

  final List<String> insertColumns = <String>[...common, ...filled];
  if (insertColumns.isEmpty) {
    throw StateError('前向迁移 $from→$to 在表 $table 上找不到任何可回插的列，无法保数据。');
  }

  final String columnList = insertColumns
      .map((String c) => '"${_quote(c)}"')
      .join(', ');
  // 回插是**一条** `INSERT INTO main."<表>" (...) SELECT ... FROM temp."<快照>"`：
  // 行不在 Dart 堆里过一遍，由 SQLite 自己搬，65 MB 级的表也不吃内存；
  // 常量列（MigrationColumnDefaults 的规则）在 SELECT 列表里写字面量，
  // 与旧实现逐行绑定的取值等价。
  final String selectList = <String>[
    for (final String c in common) '"${_quote(c)}"',
    for (final Object? value in fillValues) _sqlLiteral(value!),
  ].join(', ');
  // 表名显式落到 main：COUNT 与 INSERT 只可能命中重建后的真表；temp 库里
  // 即使有同名对象（SQLite 对不带 schema 的名字先查 temp）也抢不走。
  final String qualifiedTable = 'main."${_quote(table)}"';
  final String insertSql =
      'INSERT INTO $qualifiedTable ($columnList) '
      'SELECT $selectList FROM $tempTable';

  // 基线必须取在插入之前：新表可能已经带了行（afterCreateAll 补索引时的
  // 种子、或某些建表逻辑自带的默认行）。拿「新表总行数」去和快照行数比，
  // 会把这些既有的行算进本次回插，既有行越多越会掩盖真实丢失。
  final int before = await _count(db, qualifiedTable);

  await db.customStatement(insertSql);
  await _inject(faultHook, 'batch:$table:$snapshotCount');

  final int after = await _count(db, qualifiedTable);
  if (after - before != snapshotCount) {
    throw StateError(
      '前向迁移 $from→$to 回插行数不一致：表 $table 快照 $snapshotCount 行，'
      '新表回插前 $before 行、回插后 $after 行，本次回插 ${after - before} 行。',
    );
  }
  await db.customStatement('DROP TABLE IF EXISTS $tempTable');
}

/// 全库外键校验：迁移期间 `foreign_keys=OFF`，写入侧不会拦孤儿行。
///
/// `PRAGMA foreign_key_check` 不受 `foreign_keys` 开关影响（它自己按
/// 表定义扫），所以这里拿到的是「迁移后的真实状态」。返回空集才算通过；
/// 有行即抛 `StateError` 让事务回滚，并在文案里按表统计行数，方便现场定位。
Future<void> _assertForeignKeys(GeneratedDatabase db, int from, int to) async {
  final List<QueryRow> rows = await db
      .customSelect('PRAGMA foreign_key_check')
      .get();
  if (rows.isEmpty) return;
  final Map<String, int> perTable = <String, int>{};
  for (final QueryRow row in rows) {
    final String table = row.data['table'] as String? ?? '?';
    perTable[table] = (perTable[table] ?? 0) + 1;
  }
  final String summary = perTable.entries
      .map((MapEntry<String, int> e) => '${e.key}(${e.value} 行)')
      .join(', ');
  throw StateError(
    'foreign_key_violation_after_migration: $from→$to 迁移后外键校验不通过，'
    '违规行按表统计：$summary。迁移期间外键是 OFF，孤儿行不会被写入侧拦下；'
    '整包已回滚，请先修复引用它的行再升级（契约 09 §9.6.2）。',
  );
}

Future<int> _count(GeneratedDatabase db, String from) async {
  final List<QueryRow> rows = await db
      .customSelect('SELECT COUNT(*) AS c FROM $from')
      .get();
  return rows.single.data['c'] as int;
}
