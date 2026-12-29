/// 导入映射账本的**读写**（契约 `10` §10.5.1 第 5、6 条；§10.5.6；裁定 M4）。
///
/// ## 三库各一张，不是一张
///
/// 契约 `10:322` 原文：「**域内**导入账本与业务行**同事务**保存
/// `(domain, sourceNamespace, sourceId, localId, contentSha256, importedAt)`
/// 映射与唯一约束」。
///
/// `lib/data/db/tables.dart` 的纪律是硬事实：**跨库事务不存在**。
/// 一张表只能落在一个 `.db` 里，另外两个域的写入必然脱离事务——那会造出
/// 「账本说导入了、业务行没落」这类不可解释状态。所以：
///
/// | 表 | 库 |
/// |---|---|
/// | `import_ledger_task` | `dshpartner_task.db` |
/// | `import_ledger_records` | `dshpartner_records.db` |
/// | `import_ledger_partner` | `dshpartner_partner.db` |
///
/// 本文件是这三张表的**唯一读写入口**：业务侧不得直接 `into(importLedgerTask)`。
/// 理由与 `MemoryStore` 独占心智写入同理——多一条写入路径就多一处能绕过
/// 冲突判定（§10.5.6「不自动覆盖」）的地方。
///
/// ## 冲突判定是只读的
///
/// [ImportLedger.classify] 只读不写：它给出「新增 / 相同 / 冲突」的分类，
/// 这正是 §10.5.1 第 2 条的前半（「inspect 结果就是总确认卡摘要」）。
/// 真正的写入发生在 [ImportLedger.record] —— 而且**只对 `added` 调用**：
/// `conflict` 不得自动覆盖，`duplicate` 则无需再写一行。
library;

import 'package:drift/drift.dart';

import '../data/db/databases.dart';
import '../data/db/tables.dart';

/// 一个域在导入账本里的域键。
///
/// 用枚举而不是字符串：三张表的 `domain` 列有 CHECK 闭集
/// （`CHECK (domain IN ('task','records','partner'))`），
/// 写错一个字母会被库拒绝，而那时错误信息只会说「约束失败」。
enum ImportDomain {
  task('task'),
  records('records'),
  partner('partner');

  const ImportDomain(this.wire);

  final String wire;

  static ImportDomain? tryParse(String value) {
    for (final ImportDomain d in values) {
      if (d.wire == value) return d;
    }
    return null;
  }
}

/// 导入判定的三类结果（§10.5.1 第 6 条）。
enum ImportVerdict {
  /// 本地没有这个 `(sourceNamespace, sourceId)`：新建。
  added,

  /// 本地有，且 `contentSha256` 相同：跳过，计「相同」。
  duplicate,

  /// 本地有但内容不同：**可见冲突**，不自动覆盖。
  conflict,
}

/// 一条台账记录（与表行列一一对应）。
class ImportLedgerEntry {
  const ImportLedgerEntry({
    required this.domain,
    required this.sourceNamespace,
    required this.sourceId,
    required this.localId,
    required this.contentSha256,
    required this.importedAt,
    this.personaKey = '',
  });

  final ImportDomain domain;
  final String sourceNamespace;
  final String sourceId;

  /// 本地 ID；冲突时是**本地既有**的 ID（本地那份才是正本）。
  final String localId;
  final String contentSha256;
  final DateTime importedAt;

  /// 这行账本属于哪个伙伴人格；空串 = 「迁移前的旧行」或「该域不按人格分」
  /// （文件资产是全局实体）。**只用于清空某一个人格时连带删她的账本行**，
  /// 不参与判重（见 `tables.dart` 的 `ImportLedgerBase::personaKey`）。
  final String personaKey;

  @override
  String toString() =>
      'ImportLedgerEntry(${domain.wire}, $sourceNamespace/$sourceId → '
      '$localId)';
}

/// 一次分类的结果。
class LedgerClassification {
  const LedgerClassification({
    required this.verdict,
    this.existing,
    this.reason,
  });

  final ImportVerdict verdict;

  /// 命中既有行时的行（`duplicate` / `conflict` 才有值）。
  final ImportLedgerEntry? existing;

  /// `conflict` 时的稳定说明（给确认卡用，不含正文）。
  final String? reason;
}

/// 三张表的读写门面。
///
/// 每个实例**只服务一个域的一个库**：构造时把该域的句柄与表访问器绑定，
/// 调用方拿不到别的域的表。这是「域内账本」在类型层的落实——
/// 一个能同时写三个库的账本对象，迟早会被写成跨库事务的幻觉。
class ImportLedger {
  ImportLedger._({
    required this.domain,
    required this.database,
    required this.insert,
    required this.readAll,
    required this.readOne,
  });

  /// 任务域账本（`dshpartner_task.db`）。
  factory ImportLedger.forTask(TaskDatabase db) => ImportLedger._(
    domain: ImportDomain.task,
    database: db,
    insert: (ImportLedgerEntry e) => db.into(db.importLedgerTask).insert(
      ImportLedgerTaskCompanion.insert(
        domain: e.domain.wire,
        sourceNamespace: e.sourceNamespace,
        sourceId: e.sourceId,
        localId: e.localId,
        contentSha256: e.contentSha256,
        importedAt: e.importedAt.toUtc().toIso8601String(),
        personaKey: Value<String>(e.personaKey),
      ),
      mode: InsertMode.insertOrReplace,
    ),
    readAll: () async => <ImportLedgerEntry>[
      for (final ImportLedgerTaskRow r in await db.select(db.importLedgerTask).get())
        r.toEntry(),
    ],
    readOne: (String ns, String id) async {
      final ImportLedgerTaskRow? row =
          await (db.select(db.importLedgerTask)..where(
                (ImportLedgerTask t) =>
                    t.sourceNamespace.equals(ns) & t.sourceId.equals(id),
              ))
              .getSingleOrNull();
      return row?.toEntry();
    },
  );

  /// 记录域账本（`dshpartner_records.db`）。
  factory ImportLedger.forRecords(RecordsDatabase db) => ImportLedger._(
    domain: ImportDomain.records,
    database: db,
    insert: (ImportLedgerEntry e) => db.into(db.importLedgerRecords).insert(
      ImportLedgerRecordsCompanion.insert(
        domain: e.domain.wire,
        sourceNamespace: e.sourceNamespace,
        sourceId: e.sourceId,
        localId: e.localId,
        contentSha256: e.contentSha256,
        importedAt: e.importedAt.toUtc().toIso8601String(),
        personaKey: Value<String>(e.personaKey),
      ),
      mode: InsertMode.insertOrReplace,
    ),
    readAll: () async => <ImportLedgerEntry>[
      for (final ImportLedgerRecordsRow r in await db.select(db.importLedgerRecords).get())
        r.toEntry(),
    ],
    readOne: (String ns, String id) async {
      final ImportLedgerRecordsRow? row =
          await (db.select(db.importLedgerRecords)..where(
                (ImportLedgerRecords t) =>
                    t.sourceNamespace.equals(ns) & t.sourceId.equals(id),
              ))
              .getSingleOrNull();
      return row?.toEntry();
    },
  );

  /// 伙伴域账本（`dshpartner_partner.db`）。
  factory ImportLedger.forPartner(PartnerDatabase db) => ImportLedger._(
    domain: ImportDomain.partner,
    database: db,
    insert: (ImportLedgerEntry e) => db.into(db.importLedgerPartner).insert(
      ImportLedgerPartnerCompanion.insert(
        domain: e.domain.wire,
        sourceNamespace: e.sourceNamespace,
        sourceId: e.sourceId,
        localId: e.localId,
        contentSha256: e.contentSha256,
        importedAt: e.importedAt.toUtc().toIso8601String(),
        personaKey: Value<String>(e.personaKey),
      ),
      mode: InsertMode.insertOrReplace,
    ),
    readAll: () async => <ImportLedgerEntry>[
      for (final ImportLedgerPartnerRow r in await db.select(db.importLedgerPartner).get())
        r.toEntry(),
    ],
    readOne: (String ns, String id) async {
      final ImportLedgerPartnerRow? row =
          await (db.select(db.importLedgerPartner)..where(
                (ImportLedgerPartner t) =>
                    t.sourceNamespace.equals(ns) & t.sourceId.equals(id),
              ))
              .getSingleOrNull();
      return row?.toEntry();
    },
  );

  final ImportDomain domain;

  /// 该域所属的库（用于「账本与业务行同事务」——调用方在同一个
  /// `database.transaction` 里写业务行与账本行）。
  final GeneratedDatabase database;

  /// 插入一行的装配点（由 factory 注入；调用方只经 [record] 写账本，不直调）。
  final Future<int> Function(ImportLedgerEntry entry) insert;

  /// 全量读的装配点（由 factory 注入；调用方走 [all] / [count]）。
  final Future<List<ImportLedgerEntry>> Function() readAll;

  /// 读一行的装配点（由 factory 注入；调用方走 [find] / [classify]）。
  final Future<ImportLedgerEntry?> Function(String ns, String id) readOne;

  /// 读一行（判重的**唯一**依据）。
  Future<ImportLedgerEntry?> find(String sourceNamespace, String sourceId) =>
      readOne(sourceNamespace, sourceId);

  /// 全部行（交叉核对与审计用）。
  Future<List<ImportLedgerEntry>> all() => readAll();

  /// 行数（负例判据「三库行数前后不变」用的就是它）。
  ///
  /// **为什么不用 `SELECT COUNT(*)`**：Drift 的 count 表达式要引入
  /// `countAll()` 依赖；而本表规模是「一次导入的对象数」（百级），
  /// 全量读再取长度在测试里足够，且不引入第二套计数口径。
  Future<int> count() async => (await readAll()).length;

  /// 分类：**只读**，不写任何东西（§10.5.1 第 1 条「inspect 是只读阶段」）。
  ///
  /// [contentSha256] 是**包内**正文的 hash。
  Future<LedgerClassification> classify({
    required String sourceNamespace,
    required String sourceId,
    required String contentSha256,
  }) async {
    final ImportLedgerEntry? existing = await readOne(
      sourceNamespace,
      sourceId,
    );
    if (existing == null) {
      return const LedgerClassification(verdict: ImportVerdict.added);
    }
    if (existing.contentSha256 == contentSha256) {
      return LedgerClassification(
        verdict: ImportVerdict.duplicate,
        existing: existing,
      );
    }
    return LedgerClassification(
      verdict: ImportVerdict.conflict,
      existing: existing,
      // **不含正文差异**：差异展示由确认卡给（需要两侧正文），
      // 账本只负责判「它们不同」。把正文塞进这里会让账本变成第二个正文库
      // （§10.5.1 第 5 条末句「不引入第二份正文」）。
      reason: 'content_sha256_differs',
    );
  }

  /// 记一行。**只对 [ImportVerdict.added] 调用**。
  ///
  /// 对 `duplicate` 调用是幂等的空操作（覆盖同一行同样的 hash）；
  /// 对 `conflict` 调用会**覆盖既有行的 hash**——那等于把冲突洗成「已同步」，
  /// 所以这里直接拒绝，而不是靠调用方自律。
  Future<void> record(ImportLedgerEntry entry) async {
    if (entry.domain != domain) {
      throw ArgumentError(
        '域不匹配：账本是 ${domain.wire}，传入 ${entry.domain.wire}',
      );
    }
    final ImportLedgerEntry? existing = await readOne(
      entry.sourceNamespace,
      entry.sourceId,
    );
    if (existing != null && existing.contentSha256 != entry.contentSha256) {
      throw StateError(
        'conflict_not_overwritable:${entry.sourceNamespace}/${entry.sourceId}',
      );
    }
    await insert(entry);
  }

  /// 与业务行**同事务**记一行。
  ///
  /// 这是契约 `10:322` 的实际执行点：调用方把业务写入与账本写入包在
  /// `database.transaction(...)` 里，两者同生共死。
  ///
  /// **不在这里自己开事务**：账本对象拿不到「调用方的业务写入」，
  /// 它只能在调用方已经开的那个事务里执行。自己开一个事务会让
  /// 「业务行回滚了、账本行留着」重新变成可能——那正是本方法存在的理由。
  Future<void> recordInTransaction(ImportLedgerEntry entry) => record(entry);

  /// 删掉某个伙伴人格在 [sourceNamespace] 下的账本行，返回删掉的行数。
  ///
  /// ## 为什么收窄到人格（D92）
  ///
  /// 清空某人的记忆时，此前只按命名空间删（`WHERE source_namespace = ?`），
  /// 而这张表里躺着**所有**人格的心智账本行：清一个人，把别人的导入记录一起
  /// 抹掉了。另一个人下次导入同一份包会判成「没导过」而重复写入。
  ///
  /// ## 为什么连空串旧行一起删
  ///
  /// 加人格列之前写入的行没有这个维度（迁移时补空串）。那些行恰恰是本机的
  /// 旧记忆：留着会让「清空后重新导入同一份包」被判 duplicate 跳过，界面表现为
  /// 「导入成功、记忆还是空的」。代价是同表里别的历史人格的旧行也会被清掉——
  /// 旧行无法区分归属，而「清空之后能重新导入」是这条流程唯一的正确方向。
  ///
  /// **只用于按人格隔离的伙伴域**（任务/记录库跨人格共享，清空记忆不动它们）。
  Future<int> deletePersonaNamespace({
    required String sourceNamespace,
    required String personaKey,
  }) async {
    const String where =
        'WHERE source_namespace = ? AND (persona_key = ? OR persona_key = \'\')';
    final List<Variable<Object>> vars = <Variable<Object>>[
      Variable<String>(sourceNamespace),
      Variable<String>(personaKey),
    ];
    // `customSelect` 收 `Variable`，`customStatement` 收裸值——两个 API 不共用
    // 参数形状，别把它们混成一个列表。
    final List<Object?> args = <Object?>[sourceNamespace, personaKey];
    final List<QueryRow> hit = await database
        .customSelect(
          'SELECT COUNT(*) AS n FROM $_tableName $where',
          variables: vars,
        )
        .get();
    final int before = hit.isEmpty ? 0 : hit.first.read<int>('n');
    await database.customStatement('DELETE FROM $_tableName $where', args);
    return before;
  }

  /// 该域账本的物理表名（`customSelect/customStatement` 用）。
  String get _tableName => switch (domain) {
    ImportDomain.task => 'import_ledger_task',
    ImportDomain.records => 'import_ledger_records',
    ImportDomain.partner => 'import_ledger_partner',
  };
}

/// 行 → 领域对象。
extension on ImportLedgerTaskRow {
  ImportLedgerEntry toEntry() => ImportLedgerEntry(
    domain: ImportDomain.task,
    sourceNamespace: sourceNamespace,
    sourceId: sourceId,
    localId: localId,
    contentSha256: contentSha256,
    personaKey: personaKey,
    importedAt:
        DateTime.tryParse(importedAt) ??
        DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
  );
}

extension on ImportLedgerRecordsRow {
  ImportLedgerEntry toEntry() => ImportLedgerEntry(
    domain: ImportDomain.records,
    sourceNamespace: sourceNamespace,
    sourceId: sourceId,
    localId: localId,
    contentSha256: contentSha256,
    personaKey: personaKey,
    importedAt:
        DateTime.tryParse(importedAt) ??
        DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
  );
}

extension on ImportLedgerPartnerRow {
  ImportLedgerEntry toEntry() => ImportLedgerEntry(
    domain: ImportDomain.partner,
    sourceNamespace: sourceNamespace,
    sourceId: sourceId,
    localId: localId,
    contentSha256: contentSha256,
    personaKey: personaKey,
    importedAt:
        DateTime.tryParse(importedAt) ??
        DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
  );
}

/// 三库账本的**联合视图**（只读汇总，不提供跨库写入）。
///
/// 存在的理由：inspect 要给出「三库合计新增/相同/冲突」的确认卡摘要。
/// 而写入必须逐域、逐库、逐事务——所以这里刻意**只有读方法**，
/// 没有 `record`。类型层就堵掉「一次写三个库」的写法。
class ImportLedgerSet {
  const ImportLedgerSet({
    required this.task,
    required this.records,
    required this.partner,
  });

  final ImportLedger task;
  final ImportLedger records;
  final ImportLedger partner;

  ImportLedger forDomain(ImportDomain domain) => switch (domain) {
    ImportDomain.task => task,
    ImportDomain.records => records,
    ImportDomain.partner => partner,
  };

  /// 三表总行数（负例判据用）。
  Future<int> totalRows() async =>
      await task.count() + await records.count() + await partner.count();

  /// 逐库行数（报告用：三库各一张，不是一张）。
  Future<Map<String, int>> rowsByDb() async => <String, int>{
    'import_ledger_task': await task.count(),
    'import_ledger_records': await records.count(),
    'import_ledger_partner': await partner.count(),
  };
}
