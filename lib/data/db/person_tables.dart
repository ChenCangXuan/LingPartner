/// 人物表 `person_relations`（契约 `04` §4.6.1）。
///
/// ## 为什么在库里而不是在心智树里
///
/// §4.2.1 的存储位归属表写得很直接：人物表落伙伴域库
/// `dshpartner_partner.db`，**不是** `MemoryArea` 下的 MD。它不是六类心智
/// 对象之一，是结构化事实源——要按 `mention_count` 排序、按 `relation` 过滤、
/// 按名字唯一，这些都不是文件树擅长的。
///
/// 与 `PartnerSessions` 同库的理由是事务：写人 + 记一条 mention 要一起成立，
/// 而跨库事务不存在（`09` §9.1.2）。
///
/// ## 十四列与三条索引
///
/// 列定义以 §4.6.1 的 DDL 为底，W2-3 补 `revision` 真列后共十四列。三条索引里 `ux_person_alive_name` 是**部分**
/// 唯一索引（带 `WHERE status='active'`），Drift 的表定义表达不出 `WHERE`，
/// 因此与 `worker_assignments` 的连续性索引一样手写在
/// `databases.dart` 的 `_createPersonIndexes()` 里。
///
/// `score` 不落列：它含 `now`，落列就有「什么时候算的」这个问题，
/// 而每次读都要重算（§4.6.1 最后一段）。
library;

import 'package:drift/drift.dart';

@DataClassName('PersonRelationRow')
class PersonRelations extends Table {
  /// `person-` + 26 位时间序（§4.6.1；分隔符口径见契约缺口清单 G2）。
  TextColumn get id => text()();

  TextColumn get personaKey => text()();

  /// 称呼，非空且 ≤40 字符。用户可改，改的是这一列不是 `id`。
  TextColumn get name => text()();

  /// 闭集 `family/friend/colleague/partner/pet/place/other`。
  TextColumn get relation => text()();

  /// 真名。用户没给就空着，**不从 `name` 猜**。
  TextColumn get realName => text().nullable()();

  /// `[{kind, value, source}]`，`kind ∈ {pet, place, contact, plain}`。
  /// 不拆子表：facts 从不单独查询，只随人一起读（§4.6.1）。
  TextColumn get factsJson => text().withDefault(const Constant('[]'))();

  /// 首次出现的 **episode ID**（不是时间戳）。
  TextColumn get firstSeen => text()();

  /// 最后被提及的 **ISO 时间戳**（不是 episode ID）。
  ///
  /// 与 `firstSeen` 的不对称是故意的：前者要一跳跳回证据，后者要算衰减。
  TextColumn get lastSeen => text()();

  IntColumn get mentionCount => integer().withDefault(const Constant(0))();

  /// 闭集 `active/merged/retracted`。合并与删除都**不删行**。
  TextColumn get status => text().withDefault(const Constant('active'))();

  /// 合并目标（`status='merged'` 时非空）。
  TextColumn get mergedInto => text().nullable()();

  TextColumn get createdAt => text()();

  TextColumn get updatedAt => text()();

  /// 行版本号，每次写该行单调递增（W2-3 条目 11）。
  /// 新行不写这一列，取默认值 1；存量行由前向迁移填 1。常驻摘要缓存键
  /// 直接读这一列，不再从 name/relation/mentionCount 派生。
  IntColumn get revision => integer().withDefault(const Constant(1))();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};

  @override
  List<String> get customConstraints => <String>[
        "CHECK (relation IN ('family','friend','colleague','partner','pet','place','other'))",
        "CHECK (status IN ('active','merged','retracted'))",
        'CHECK (mention_count >= 0)',
        'CHECK (length(name) > 0)',
      ];
}
