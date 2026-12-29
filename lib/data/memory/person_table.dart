/// 人物表（契约 `04` §4.6）——「这个人是谁」的真源。
///
/// ## 它不是什么
///
/// 人物表**不是**新的一层记忆（§4.6.2）：它是常驻摘要的事实源之一（另两个是
/// L2 关系状态与近期 episode）。它没有 `confidence`、不会 `candidate`，
/// 失效方式是 `merged` / `retracted`。
///
/// 与 `impression_relation` 的分工（§4.6.5）：人物表答「这个人是谁」
/// （称呼、关系、事实、宠物、地点）；`impression_relation` 答「伙伴怎么看他」。
///
/// ## 三条硬约束
///
/// 1. **`score` 不落列**（§4.6.1 末段）：它含 `now`，落列就有「什么时候算的」
///    这个问题。查询时现算。
/// 2. **命中多个并列返回，不擅自挑一个**（§4.6.6）：同名/同别名的人不止一个时，
///    写操作直接放弃并交回候选，由上层决定。
/// 3. **合并不可逆**（§4.6.6）：`merged` 不回 `active`，必须显式给
///    `mergeIntoId`，不做自动推断。
library;

import 'dart:convert';

import 'package:drift/drift.dart';

import '../../core/logging/app_logger.dart';
import '../db/databases.dart';
import 'stamped_ids.dart';

part 'person_fact.dart';

/// 衰减常数 τ 的初值：30 天（§4.6.1「一个月没提，权重减半」）。
///
/// 标定前的取值，已登记在 `docs/STATE.md` 的待标定项。标定方法：拿真实会话
/// 历史对 `mention_count` 前 20 的人用 τ∈{7,14,30,60,90} 排序，取与人工判断
/// 最接近的那个（§4.6.1）。
const double kPersonTauDays = 30;

/// 已知的误抽人名闭集（存量清理用）。
///
/// 两类来源：邮箱服务商域名被当成名字，以及「同事/领导/老板」这类泛称被当成
/// 某个具体的人。与 `lib/worker/person_mention_extractor.dart` 的拒绝表
/// （`kGenericMentionDeny`）**同源，改动须两处同步**：那边在采集侧拒绝，这里
/// 清理已经落库的历史行。
///
/// 为什么在数据层另写一份而不 import：依赖方向是 worker 依赖 data，数据层反向
/// 依赖 worker 会形成环。也正因为是两份，任何一侧改了条目都要同步另一侧。
const Set<String> kObviousBadPersonNames = <String>{
  'foxmail',
  'gmail',
  'qq',
  '163',
  '126',
  'outlook',
  'icloud',
  'hotmail',
  'yahoo',
  'sina',
  'live',
  'msn',
  'protonmail',
  '同事',
  '领导',
  '老板',
  '客户',
  '搭档',
  '朋友',
  '好友',
  '同学',
};

/// 存量清理写进审计的撤回理由（契约 `06` §6.2.7 的 reason 取值）。
///
/// 前缀 `auto:` 与用户手动撤回区分开：审计里看到这个前缀，就知道这行是启动期
/// 批量清理掉的，而不是用户点名撤回的。
const String kObviousBadRetractReason = 'auto:obvious-misextraction';

/// 关系闭集（与 §4.6.1 的 CHECK 约束同源）。
///
/// 名字不叫 `PersonRelations`——那是 Drift 表类，同文件内会撞名。
abstract final class PersonRelationKind {
  static const String family = 'family';
  static const String friend = 'friend';
  static const String colleague = 'colleague';
  static const String partner = 'partner';
  static const String pet = 'pet';
  static const String place = 'place';
  static const String other = 'other';

  static const List<String> all = <String>[
    family,
    friend,
    colleague,
    partner,
    pet,
    place,
    other,
  ];

  /// 不参与衰减的两类（§4.6.4 的补偿条款：权重恒 1.0）。
  ///
  /// 否则「家人一年没提」会被一个刚认识的同事挤掉。
  static bool noDecay(String relation) =>
      relation == family || relation == partner;
}


/// 人物表的一行（读取视图）。
class PersonRow {
  const PersonRow({
    required this.id,
    required this.personaKey,
    required this.name,
    required this.relation,
    required this.realName,
    required this.facts,
    required this.firstSeen,
    required this.lastSeen,
    required this.mentionCount,
    required this.status,
    required this.mergedInto,
    required this.createdAt,
    required this.updatedAt,
    required this.revision,
  });

  final String id;
  final String personaKey;
  final String name;
  final String relation;

  /// 真名。用户没给就是 null，**不从 `name` 猜**（§4.6.1）。
  final String? realName;

  final List<PersonFact> facts;

  /// 首次出现的 **episode ID**（不是时间戳）。
  final String firstSeen;

  /// 最后被提及的时刻（与 [firstSeen] 的不对称是故意的）。
  final DateTime lastSeen;

  final int mentionCount;
  final String status;
  final String? mergedInto;
  final DateTime createdAt;
  final DateTime updatedAt;

  /// 行版本号，每次写该行单调递增（W2-3 条目 11）。
  /// 与 `updatedAt` 不同：它回答「这一行的内容是哪一版」，供常驻摘要缓存键使用。
  final int revision;

  /// §4.6.4 的排序分：`mention_count / (1 + age_days / τ)`。
  ///
  /// 分母用 `1 +` 避免 `age_days = 0` 时除零。`family` / `partner` 不参与
  /// 衰减（权重恒 1.0，即分数就是 `mention_count`）。
  ///
  /// 只算被提及不算被查询（§4.6.4）：`mention_count` 单调递增不衰减，
  /// 衰减只体现在分母的 `age_days` 上。
  double score(DateTime now, {double tauDays = kPersonTauDays}) {
    if (PersonRelationKind.noDecay(relation)) return mentionCount.toDouble();
    final double ageDays = now.difference(lastSeen).inMilliseconds / 86400000.0;
    final double age = ageDays < 0 ? 0 : ageDays;
    return mentionCount / (1 + age / tauDays);
  }

  /// §4.6.4 的确定性排序：分数降序 → `last_seen` 降序 → `id` 字典序升序。
  ///
  /// 三级比较都要有：只按分数排，同分时的顺序取决于查询计划的偶然性，
  /// 同一份数据两次注入会给出不同顺序——而第一级注入要求代际内字节固定。
  static int compare(PersonRow a, PersonRow b, DateTime now) {
    final int byScore = b.score(now).compareTo(a.score(now));
    if (byScore != 0) return byScore;
    final int bySeen = b.lastSeen.compareTo(a.lastSeen);
    if (bySeen != 0) return bySeen;
    return a.id.compareTo(b.id);
  }

  List<PersonFact> factsOfKind(String kind) =>
      facts.where((PersonFact f) => f.kind == kind).toList(growable: false);

  List<String> get pets =>
      factsOfKind('pet').map((PersonFact f) => f.value).toList(growable: false);

  List<String> get places =>
      factsOfKind('place').map((PersonFact f) => f.value).toList(growable: false);

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'persona_key': personaKey,
        'name': name,
        'relation': relation,
        'real_name': realName,
        'facts': facts.map((PersonFact f) => f.toJson()).toList(growable: false),
        'first_seen': firstSeen,
        'last_seen': lastSeen.toUtc().toIso8601String(),
        'mention_count': mentionCount,
        'status': status,
        'merged_into': mergedInto,
        'created_at': createdAt.toUtc().toIso8601String(),
        'updated_at': updatedAt.toUtc().toIso8601String(),
      };
}

/// 写人的入参。
class PersonDraft {
  const PersonDraft({
    required this.name,
    required this.relation,
    this.realName,
    this.facts = const <PersonFact>[],
    this.mentionedAt,
    this.firstSeenEpisodeId,
  });

  final String name;
  final String relation;
  final String? realName;
  final List<PersonFact> facts;

  /// 这次提及发生的时刻。缺省用注入的 clock。
  final DateTime? mentionedAt;

  /// 首次出现时的 episode ID（新建行时写进 `first_seen`）。
  ///
  /// 已有行再出现时**不覆盖**——`first_seen` 记的是「第一次」，被后来的提及
  /// 改写就失去了「一跳跳回最早证据」的意义。
  final String? firstSeenEpisodeId;
}

/// 写人的结果。
///
/// [row] 与 [candidates] 互斥：唯一命中或新建时给 [row]；命中多个时给
/// [candidates] 且**不写库**（§4.6.6「命中多个并列返回，不擅自挑一个」）。
class PersonWriteResult {
  const PersonWriteResult({
    this.row,
    this.created = false,
    this.candidates = const <PersonRow>[],
    this.reason = '',
  });

  final PersonRow? row;
  final bool created;
  final List<PersonRow> candidates;

  /// 拒绝码（空串表示成功）。
  final String reason;

  bool get ok => row != null && reason.isEmpty;
  bool get ambiguous => candidates.length > 1;

  static const String reasonNameEmpty = 'name-empty';
  static const String reasonBadRelation = 'relation-not-in-set';
  static const String reasonBadFact = 'fact-invalid';
  static const String reasonAmbiguous = 'ambiguous-candidates';
  static const String reasonMergeTargetMissing = 'merge-target-missing';
  static const String reasonMergeSelf = 'merge-into-self';
  static const String reasonNotFound = 'not-found';
  static const String reasonAlreadyRetracted = 'already-retracted';
  static const String reasonAlreadyMerged = 'already-merged';
  static const String reasonBadArgument = 'bad-argument';

  Map<String, Object?> toJson() => <String, Object?>{
        'ok': ok,
        'created': created,
        'reason': reason,
        'row': row?.toJson(),
        'candidates':
            candidates.map((PersonRow r) => r.toJson()).toList(growable: false),
      };
}

/// 人物表的读写门面。
///
/// 表在 `dshpartner_partner.db`（与 `PartnerSessions` 同库，§4.2.1 的存储位
/// 归属表），**不在**心智树里，因此这里不经过 `MemoryStore` 与路径 jail。
class PersonTable {
  PersonTable({
    required this.partnerDatabase,
    DateTime Function()? clock,
    this.sharedUserScope = true,
  }) : _clock = clock ?? DateTime.now;

  final PartnerDatabase partnerDatabase;
  final DateTime Function() _clock;

  /// 是否按用户共享域读写客观人物事实（默认 true，跨伙伴共享；personaKey 保留为来源归属）。
  final bool sharedUserScope;

  final Map<String, int> _writeVersions = <String, int>{};
  final List<void Function(String personaKey)> _writeListeners =
      <void Function(String personaKey)>[];
  static final Expando<List<void Function(String personaKey)>> _dbWriteListeners =
      Expando<List<void Function(String personaKey)>>('personTableDbWriteListeners');

  static void addDatabaseWriteListener(
    PartnerDatabase db,
    void Function(String personaKey) listener,
  ) {
    final List<void Function(String personaKey)> list = _dbWriteListeners[db] ??=
        <void Function(String personaKey)>[];
    if (!list.contains(listener)) {
      list.add(listener);
    }
  }

  int writeVersion(String personaKey) => _writeVersions[personaKey] ?? 0;

  void addWriteListener(void Function(String personaKey) listener) {
    if (!_writeListeners.contains(listener)) {
      _writeListeners.add(listener);
    }
  }

  void removeWriteListener(void Function(String personaKey) listener) {
    _writeListeners.remove(listener);
  }

  void _notifyWrite(String personaKey) {
    _writeVersions[personaKey] = (_writeVersions[personaKey] ?? 0) + 1;
    for (final void Function(String) listener in List<void Function(String)>.of(
      _writeListeners,
    )) {
      listener(personaKey);
    }
    final List<void Function(String personaKey)>? dbList =
        _dbWriteListeners[partnerDatabase];
    if (dbList != null) {
      for (final void Function(String) listener
          in List<void Function(String)>.of(dbList)) {
        listener(personaKey);
      }
    }
  }

  static const int defaultLimit = 20;

  /// 按姓名 / 别名 / 号码查（§4.6 接口表）。
  ///
  /// 共享域（`sharedUserScope == true`）下，跨伙伴出现的同名且身份兼容行会在
  /// 查询视图中合并计数与去重事实；身份冲突或无法确定为同一人时并列保留不丢行。
  Future<List<PersonRow>> lookup(
    String personaKey, {
    required String query,
    int limit = defaultLimit,
  }) async {
    final String rawQuery = query.trim();
    final String needle = rawQuery.toLowerCase();
    if (needle.isEmpty) return const <PersonRow>[];
    final List<PersonRow> rawAll = await _activeRows(personaKey);
    final List<PersonRow> exactById = rawAll
        .where((PersonRow row) => row.id == rawQuery)
        .toList(growable: false);
    if (exactById.isNotEmpty) {
      return exactById.length > limit ? exactById.sublist(0, limit) : exactById;
    }
    final List<PersonRow> all = sharedUserScope
        ? _consolidateCrossPersonaView(rawAll)
        : rawAll;
    final List<PersonRow> hits = all.where((PersonRow row) {
      if (row.name.toLowerCase() == needle) return true;
      if (row.id == rawQuery) return true;
      if (row.realName != null && row.realName!.toLowerCase() == needle) {
        return true;
      }
      return row.facts.any((PersonFact f) =>
          f.kind == 'plain' && f.value.toLowerCase() == needle);
    }).toList();
    hits.sort((PersonRow a, PersonRow b) => PersonRow.compare(a, b, _clock()));
    return hits.length > limit ? hits.sublist(0, limit) : hits;
  }

  /// 按关系标签列人，分页（§4.6 接口表）。
  ///
  /// 游标是上一页最后一行的 `id`：排序键含现算的 `score`，用偏移量当游标会在
  /// 两次调用之间错位（中间有人被提及，分数变了，第 2 页就会漏人或重人）。
  Future<List<PersonRow>> list(
    String personaKey, {
    String? relation,
    int limit = defaultLimit,
    String? cursor,
  }) async {
    if (relation != null && !PersonRelationKind.all.contains(relation)) {
      return const <PersonRow>[];
    }
    final List<PersonRow> rawRows = await _activeRows(personaKey);
    List<PersonRow> rows = sharedUserScope
        ? _consolidateCrossPersonaView(rawRows)
        : rawRows;
    if (relation != null) {
      rows = rows.where((PersonRow r) => r.relation == relation).toList();
    }
    final DateTime now = _clock();
    rows.sort((PersonRow a, PersonRow b) => PersonRow.compare(a, b, now));
    if (cursor != null && cursor.isNotEmpty) {
      final int at = rows.indexWhere((PersonRow r) => r.id == cursor);
      if (at >= 0) rows = rows.sublist(at + 1);
    }
    return rows.length > limit ? rows.sublist(0, limit) : rows;
  }

  /// Standing needs an owner-only projection if permission changes while a
  /// response is being assembled. Derive it from the same raw query, before
  /// shared same-name consolidation adds facts from other profiles.
  Future<({List<PersonRow> scoped, List<PersonRow> own})> listForStanding(
    String personaKey,
  ) async {
    final List<PersonRow> raw = await _activeRows(personaKey);
    final DateTime now = _clock();
    List<PersonRow> ordered(List<PersonRow> rows) {
      rows.sort((PersonRow a, PersonRow b) => PersonRow.compare(a, b, now));
      return rows.length > defaultLimit ? rows.sublist(0, defaultLimit) : rows;
    }
    if (!sharedUserScope) {
      final List<PersonRow> own = ordered(raw);
      return (scoped: own, own: own);
    }
    return (
      scoped: ordered(_consolidateCrossPersonaView(raw)),
      own: ordered(raw.where((PersonRow row) => row.personaKey == personaKey).toList()),
    );
  }

  /// 写人（§4.6.6）。
  ///
  /// 三个分支：
  /// 1. 给 `mergeIntoId` → 把命中行置 `merged` 并指向目标；
  /// 2. 唯一命中 → 更新（`mention_count + 1`、`last_seen` 刷新、**不新建行**）；
  /// 3. 未命中 → 新建（`first_seen` = 当前 episode ID、`mention_count = 1`）。
  ///
  /// 命中多个 → 不写库，交回 [PersonWriteResult.candidates]。
  Future<PersonWriteResult> upsert(
    String personaKey,
    PersonDraft draft, {
    String? mergeIntoId,
  }) async {
    final String name = draft.name.trim();
    if (name.isEmpty) {
      return const PersonWriteResult(reason: PersonWriteResult.reasonNameEmpty);
    }
    if (!PersonRelationKind.all.contains(draft.relation)) {
      return const PersonWriteResult(
        reason: PersonWriteResult.reasonBadRelation,
      );
    }
    if (draft.facts.any((PersonFact f) => !f.isValid)) {
      return const PersonWriteResult(reason: PersonWriteResult.reasonBadFact);
    }

    final DateTime now = _clock();
    final DateTime mentionedAt = draft.mentionedAt ?? now;
    final List<PersonRow> hits = await _matchByNameOrAlias(personaKey, name);

    if (mergeIntoId != null) {
      return _merge(
        personaKey: personaKey,
        hits: hits,
        mergeIntoId: mergeIntoId,
      );
    }

    if (hits.length > 1) {
      return PersonWriteResult(
        reason: PersonWriteResult.reasonAmbiguous,
        candidates: hits,
      );
    }

    if (hits.length == 1) {
      final PersonRow existing = hits.single;
      final List<PersonFact> mergedFacts =
          _mergeFacts(existing.facts, draft.facts);
      final DateTime lastSeen =
          mentionedAt.isAfter(existing.lastSeen) ? mentionedAt : existing.lastSeen;
      await (partnerDatabase.update(partnerDatabase.personRelations)
            ..where((t) => t.id.equals(existing.id)))
          .write(
        PersonRelationsCompanion(
          relation: Value<String>(draft.relation),
          realName: draft.realName == null
              ? const Value<String?>.absent()
              : Value<String?>(draft.realName),
          factsJson: Value<String>(_encodeFacts(mergedFacts)),
          lastSeen: Value<String>(lastSeen.toUtc().toIso8601String()),
          mentionCount: Value<int>(existing.mentionCount + 1),
          updatedAt: Value<String>(now.toUtc().toIso8601String()),
          revision: Value<int>(existing.revision + 1),
        ),
      );
      final PersonRow? row = await _readById(existing.id);
      _notifyWrite(personaKey);
      return PersonWriteResult(row: row, created: false);
    }

    final String id = StampedIds.person(now);
    await partnerDatabase.into(partnerDatabase.personRelations).insert(
          PersonRelationsCompanion.insert(
            id: id,
            personaKey: personaKey,
            name: name,
            relation: draft.relation,
            realName: Value<String?>(draft.realName),
            factsJson: Value<String>(_encodeFacts(draft.facts)),
            firstSeen: draft.firstSeenEpisodeId ?? '',
            lastSeen: mentionedAt.toUtc().toIso8601String(),
            mentionCount: const Value<int>(1),
            status: const Value<String>('active'),
            createdAt: now.toUtc().toIso8601String(),
            updatedAt: now.toUtc().toIso8601String(),
          ),
        );
    final PersonRow? row = await _readById(id);
    _notifyWrite(personaKey);
    return PersonWriteResult(row: row, created: true);
  }

  /// 撤回一个人（契约 `06` §6.2.7）：把行置 `retracted`，**不物理删行**。
  ///
  /// 为什么保留行与事实：撤回回答的是「这个身份不再成立」，事实回答的是「当时
  /// 从哪段对话读出来的」——删行就把那次误判的证据一起删了，事后无法回溯。
  /// 行退出注入与默认列表靠 `status` 过滤（[knownObjectIds]、[_activeRows]），
  /// 不靠删除。
  ///
  /// 已 `merged` 的行拒绝撤回：合并已经把它的身份与事实交给了目标，单独撤回
  /// 源行等于只撤掉一半，方向是错的；要撤销合并只能改目标。
  ///
  /// [reason] 只用于调用侧与审计，**不写进 `factsJson`**：事实的 kind 闭集里
  /// 没有 audit 一类，写成 plain 会污染按别名检索的面（lookup 会把 plain 事实
  /// 当别名比对），撤回理由不是别名。
  Future<PersonWriteResult> retract(
    String personaKey,
    String personId, {
    required String reason,
  }) async {
    final String id = personId.trim();
    if (id.isEmpty || reason.trim().isEmpty) {
      return const PersonWriteResult(
        reason: PersonWriteResult.reasonBadArgument,
      );
    }
    final PersonRow? row = await byId(personaKey, id);
    if (row == null) {
      return const PersonWriteResult(reason: PersonWriteResult.reasonNotFound);
    }
    if (row.status == 'merged') {
      return PersonWriteResult(
        row: row,
        reason: PersonWriteResult.reasonAlreadyMerged,
      );
    }
    if (row.status == 'retracted') {
      return PersonWriteResult(
        row: row,
        reason: PersonWriteResult.reasonAlreadyRetracted,
      );
    }
    final DateTime now = _clock();
    await partnerDatabase.transaction(() async {
      await (partnerDatabase.update(partnerDatabase.personRelations)
            ..where((t) => t.id.equals(row.id)))
          .write(
        PersonRelationsCompanion(
          status: const Value<String>('retracted'),
          updatedAt: Value<String>(now.toUtc().toIso8601String()),
          revision: Value<int>(row.revision + 1),
        ),
      );
    });
    final PersonRow? refreshed = await byId(personaKey, row.id);
    _notifyWrite(personaKey);
    return PersonWriteResult(row: refreshed, created: false);
  }

  /// 按显式 ID 合并两个人（契约 `06` §6.2.7）。
  ///
  /// 与 [upsert] 的 `mergeIntoId` 分支是同一套口径（那一条已委托到这里）：
  /// 事实按 `kind + value` 去重并入目标（**目标原有事实在前**，先来的 source
  /// 优先），源行置 `merged` 并指向目标。合并**不可逆**：`merged` 不回
  /// `active`（§4.6.6）。
  ///
  /// 一次合并只发一次写通知：常驻摘要的缓存失效按「一次事务一次失效」算，
  /// 源与目标分开通知会让同一份快照被算两遍。
  ///
  /// 注意口径：这里说的「一次合并」是**一个源并进一个目标**。[_merge]（按名字
  /// 命中后合并）会逐个源调本方法，因此多源时按源数各发一次通知——那是多个
  /// 独立事务，各自失效一次才是对的。
  Future<PersonWriteResult> merge(
    String personaKey,
    String sourceId,
    String targetId, {
    String? reason,
  }) async {
    final String source = sourceId.trim();
    final String target = targetId.trim();
    if (source.isEmpty || target.isEmpty) {
      return const PersonWriteResult(
        reason: PersonWriteResult.reasonBadArgument,
      );
    }
    if (source == target) {
      return const PersonWriteResult(reason: PersonWriteResult.reasonMergeSelf);
    }
    final PersonRow? targetRow = await byId(personaKey, target);
    if (targetRow == null || targetRow.status != 'active') {
      return const PersonWriteResult(
        reason: PersonWriteResult.reasonMergeTargetMissing,
      );
    }
    final PersonRow? sourceRow = await byId(personaKey, source);
    if (sourceRow == null || sourceRow.status == 'retracted') {
      // 已撤回的行不是可合并的身份：它已经退出人物表，再并进来等于把撤回
      // 又撤销了一次。与「不存在」同一个码，调用方的处理也一样。
      return const PersonWriteResult(reason: PersonWriteResult.reasonNotFound);
    }
    if (sourceRow.status == 'merged') {
      return PersonWriteResult(
        row: targetRow,
        reason: PersonWriteResult.reasonAlreadyMerged,
      );
    }
    final DateTime now = _clock();
    final String stamp = now.toUtc().toIso8601String();
    final List<PersonFact> facts = _mergeFacts(targetRow.facts, sourceRow.facts);
    await partnerDatabase.transaction(() async {
      await (partnerDatabase.update(partnerDatabase.personRelations)
            ..where((t) => t.id.equals(targetRow.id)))
          .write(
        PersonRelationsCompanion(
          factsJson: Value<String>(_encodeFacts(facts)),
          updatedAt: Value<String>(stamp),
          revision: Value<int>(targetRow.revision + 1),
        ),
      );
      await (partnerDatabase.update(partnerDatabase.personRelations)
            ..where((t) => t.id.equals(sourceRow.id)))
          .write(
        PersonRelationsCompanion(
          status: const Value<String>('merged'),
          mergedInto: Value<String?>(targetRow.id),
          updatedAt: Value<String>(stamp),
          revision: Value<int>(sourceRow.revision + 1),
        ),
      );
    });
    final PersonRow? refreshed = await byId(personaKey, targetRow.id);
    _notifyWrite(personaKey);
    return PersonWriteResult(row: refreshed, created: false);
  }

  /// 存量脏数据的一次性温和清理（问题 F）：只撤回闭集**精确匹配**的误抽行。
  ///
  /// 为什么用闭集而不是规则：误抽出来的名字是邮箱域名与「同事/领导」这类泛称，
  /// 它们本身没有信息量；而「像不像人名」没有可靠阈值，任何模糊匹配、子串或
  /// 相似度判断都会误删真实的人。宁可按已知名单少删，也不猜。
  ///
  /// [extraNames] 给调用方补名单的入口（比较前统一 trim + 小写）。
  /// 幂等：已撤回的行不再出现在 active 集合里，重复调用返回 0。
  Future<int> retractObviousBadRows(
    String personaKey, {
    Set<String>? extraNames,
  }) async {
    final Set<String> closed = <String>{
      ...kObviousBadPersonNames,
      ...?extraNames,
    }.map((String name) => name.trim().toLowerCase()).toSet();
    final List<PersonRow> rows = await _activeRows(personaKey);
    final List<String> retracted = <String>[];
    for (final PersonRow row in rows) {
      if (!closed.contains(row.name.trim().toLowerCase())) continue;
      final PersonWriteResult result = await retract(
        personaKey,
        row.id,
        reason: kObviousBadRetractReason,
      );
      if (result.ok) retracted.add(row.id);
    }
    if (retracted.isNotEmpty) {
      // 审计只记行 ID 与理由：名字本身就是被清理掉的内容，日志里再抄一遍
      // 等于把它留在另一个地方（§13.3 的日志禁记正文）。
      AppLogger.instance.i(
        'person.cleanup reason=$kObviousBadRetractReason '
        'count=${retracted.length} ids=${retracted.join(',')}',
        tag: LogTag.db,
      );
    }
    return retracted.length;
  }

  /// 闸一引用存在性校验的口径来源（§4.6 接口表）。
  ///
  /// 只给 `active` 行：`merged` 的行已经「不是这个人了」，把它的 ID 当合法
  /// 引用会让引用图指向一个被撤销的身份。`retracted` 同理。
  Future<Set<String>> knownObjectIds(String personaKey) async {
    final List<PersonRow> rows = await _activeRows(personaKey);
    return rows.map((PersonRow r) => r.id).toSet();
  }

  /// 按 ID 取一行（含 `merged` / `retracted`；内部与工具面共用）。
  Future<PersonRow?> byId(String personaKey, String id) async {
    final PersonRelationRow? row = await (partnerDatabase.select(
      partnerDatabase.personRelations,
    )..where(
        (t) => sharedUserScope
            ? t.id.equals(id)
            : (t.id.equals(id) & t.personaKey.equals(personaKey)),
      ))
        .getSingleOrNull();
    return row == null ? null : _toRow(row);
  }

  /// 统计某位伙伴归属创建且活跃的人物条数（局部清档范围展示用）。
  Future<int> countForPersona(String personaKey) async {
    final List<PersonRelationRow> rows = await (partnerDatabase.select(
      partnerDatabase.personRelations,
    )..where((t) => t.personaKey.equals(personaKey) & t.status.equals('active')))
        .get();
    return rows.length;
  }

  /// 一次提及的记账（episode 正文里引用到的人走这里）。
  ///
  /// 与 [upsert] 的差别只有一条：**不新建**。episode 里出现的人名如果表里没有，
  /// 说明这一轮没有采集到足够信息（关系、事实都缺），凭空建一行只会得到
  /// 一条 `relation='other'`、`first_seen` 指向 episode 的半成品。
  /// 采集侧应当先 upsert，episode 侧只负责刷新 `mention_count` / `last_seen`。
  Future<bool> touchMention(
    String personaKey, {
    required String name,
    required DateTime at,
  }) async {
    final List<PersonRow> hits =
        await _matchByNameOrAlias(personaKey, name.trim());
    if (hits.length != 1) return false;
    final PersonRow existing = hits.single;
    final DateTime lastSeen =
        at.isAfter(existing.lastSeen) ? at : existing.lastSeen;
    await (partnerDatabase.update(partnerDatabase.personRelations)
          ..where((t) => t.id.equals(existing.id)))
        .write(
      PersonRelationsCompanion(
        lastSeen: Value<String>(lastSeen.toUtc().toIso8601String()),
        mentionCount: Value<int>(existing.mentionCount + 1),
        updatedAt: Value<String>(_clock().toUtc().toIso8601String()),
        revision: Value<int>(existing.revision + 1),
      ),
    );
    return true;
  }

  // -------------------------------------------------------------------------
  // 内部
  // -------------------------------------------------------------------------

  /// 按名字命中后合并：这里只做「命中集合 → 显式 ID」的翻译。
  ///
  /// 真正的写库在 [merge]，两处共用一套口径：否则「按名字合并」与「按 ID 合并」
  /// 迟早会在事实并法、revision 递增或通知次数上分叉。
  Future<PersonWriteResult> _merge({
    required String personaKey,
    required List<PersonRow> hits,
    required String mergeIntoId,
  }) async {
    final PersonRow? target = await byId(personaKey, mergeIntoId);
    if (target == null || target.status != 'active') {
      return const PersonWriteResult(
        reason: PersonWriteResult.reasonMergeTargetMissing,
      );
    }
    final List<PersonRow> sources =
        hits.where((PersonRow r) => r.id != mergeIntoId).toList();
    if (sources.isEmpty) {
      // 只命中自己：合并是空操作，但仍要如实回一条。
      return PersonWriteResult(
        reason: PersonWriteResult.reasonMergeSelf,
        row: target,
      );
    }
    for (final PersonRow source in sources) {
      final PersonWriteResult result =
          await merge(personaKey, source.id, mergeIntoId);
      if (!result.ok) return PersonWriteResult(reason: result.reason);
    }
    final PersonRow? refreshed = await byId(personaKey, mergeIntoId);
    return PersonWriteResult(row: refreshed, created: false);
  }

  Future<List<PersonRow>> _activeRows(String personaKey) async {
    final List<PersonRelationRow> rows = await (partnerDatabase.select(
      partnerDatabase.personRelations,
    )..where(
        (t) => sharedUserScope
            ? t.status.equals('active')
            : (t.personaKey.equals(personaKey) & t.status.equals('active')),
      ))
        .get();
    return rows.map(_toRow).toList(growable: false);
  }

  Future<List<PersonRow>> _matchByNameOrAlias(
    String personaKey,
    String name,
  ) async {
    final String needle = name.toLowerCase();
    final List<PersonRow> all = await _activeRows(personaKey);
    return all.where((PersonRow row) {
      if (row.name.toLowerCase() == needle) return true;
      return row.facts.any((PersonFact f) =>
          f.kind == 'plain' && f.value.toLowerCase() == needle);
    }).toList(growable: false);
  }

  Future<PersonRow?> _readById(String id) async {
    final PersonRelationRow? row = await (partnerDatabase.select(
      partnerDatabase.personRelations,
    )..where((t) => t.id.equals(id)))
        .getSingleOrNull();
    return row == null ? null : _toRow(row);
  }

  static PersonRow _toRow(PersonRelationRow row) => PersonRow(
        id: row.id,
        personaKey: row.personaKey,
        name: row.name,
        relation: row.relation,
        realName: row.realName,
        facts: _decodeFacts(row.factsJson),
        firstSeen: row.firstSeen,
        lastSeen:
            DateTime.tryParse(row.lastSeen)?.toUtc() ?? DateTime.utc(1970),
        mentionCount: row.mentionCount,
        status: row.status,
        mergedInto: row.mergedInto,
        createdAt:
            DateTime.tryParse(row.createdAt)?.toUtc() ?? DateTime.utc(1970),
        updatedAt:
            DateTime.tryParse(row.updatedAt)?.toUtc() ?? DateTime.utc(1970),
        revision: row.revision,
      );

  static List<PersonFact> _decodeFacts(String raw) {
    if (raw.trim().isEmpty) return const <PersonFact>[];
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! List) return const <PersonFact>[];
      return decoded
          .map(PersonFact.tryParse)
          .whereType<PersonFact>()
          .toList(growable: false);
    } on FormatException {
      // 读取侧 fail-open（§4.2.5 的同一口径）：坏 JSON 当作没有事实，
      // 不让人物行整条读不出来。
      return const <PersonFact>[];
    }
  }

  static String _encodeFacts(List<PersonFact> facts) => jsonEncode(
        facts.map((PersonFact f) => f.toJson()).toList(growable: false),
      );

  /// 跨伙伴只读视图归并：不同伙伴各自建出的同名 `active` 行，在关系兼容且真名不冲突时
  /// 于查询投影中合并提及计数与去重事实；若关系或真名冲突（无法确认同一人），并列保留不丢行。
  ///
  /// **不写库、不改物理行**：不可逆的数据库 `merged` 仍由显式 [merge] / `mergeIntoId` 负责。
  static List<PersonRow> _consolidateCrossPersonaView(List<PersonRow> rows) {
    if (rows.length <= 1) return rows;
    final Map<String, List<PersonRow>> byName = <String, List<PersonRow>>{};
    for (final PersonRow row in rows) {
      final String key = row.name.trim().toLowerCase();
      byName.putIfAbsent(key, () => <PersonRow>[]).add(row);
    }
    final List<PersonRow> out = <PersonRow>[];
    for (final List<PersonRow> group in byName.values) {
      if (group.length == 1) {
        out.add(group.single);
        continue;
      }
      final List<PersonRow> sorted = List<PersonRow>.of(group)
        ..sort((PersonRow a, PersonRow b) {
          final int byCount = b.mentionCount.compareTo(a.mentionCount);
          if (byCount != 0) return byCount;
          final int bySeen = b.lastSeen.compareTo(a.lastSeen);
          if (bySeen != 0) return bySeen;
          return a.id.compareTo(b.id);
        });
      final List<List<PersonRow>> clusters = <List<PersonRow>>[];
      for (final PersonRow candidate in sorted) {
        bool placed = false;
        for (final List<PersonRow> cluster in clusters) {
          if (_canMergeCrossPersonaCluster(cluster, candidate)) {
            cluster.add(candidate);
            placed = true;
            break;
          }
        }
        if (!placed) {
          clusters.add(<PersonRow>[candidate]);
        }
      }
      for (final List<PersonRow> cluster in clusters) {
        out.add(
          cluster.length == 1 ? cluster.single : _mergeProjectedCluster(cluster),
        );
      }
    }
    return out;
  }

  static bool _canMergeCrossPersonaCluster(
    List<PersonRow> cluster,
    PersonRow candidate,
  ) {
    for (final PersonRow member in cluster) {
      if (member.personaKey == candidate.personaKey) return false;
      final bool relationCompatible =
          member.relation == candidate.relation ||
          member.relation == PersonRelationKind.other ||
          candidate.relation == PersonRelationKind.other;
      if (!relationCompatible) return false;
      final String? aReal = member.realName?.trim();
      final String? bReal = candidate.realName?.trim();
      if (aReal != null &&
          aReal.isNotEmpty &&
          bReal != null &&
          bReal.isNotEmpty &&
          aReal.toLowerCase() != bReal.toLowerCase()) {
        return false;
      }
    }
    return true;
  }

  static PersonRow _mergeProjectedCluster(List<PersonRow> cluster) {
    final PersonRow primary = cluster.first;
    String relation = primary.relation;
    String? realName = primary.realName;
    List<PersonFact> facts = List<PersonFact>.of(primary.facts);
    String firstSeen = primary.firstSeen;
    DateTime earliestCreated = primary.createdAt;
    DateTime latestSeen = primary.lastSeen;
    DateTime latestUpdated = primary.updatedAt;
    int totalMentions = primary.mentionCount;
    int totalRevision = primary.revision;

    for (int i = 1; i < cluster.length; i++) {
      final PersonRow row = cluster[i];
      if (relation == PersonRelationKind.other &&
          row.relation != PersonRelationKind.other) {
        relation = row.relation;
      }
      if ((realName == null || realName.trim().isEmpty) &&
          row.realName != null &&
          row.realName!.trim().isNotEmpty) {
        realName = row.realName;
      }
      facts = _mergeFacts(facts, row.facts);
      totalMentions += row.mentionCount;
      totalRevision += row.revision;
      if (row.lastSeen.isAfter(latestSeen)) latestSeen = row.lastSeen;
      if (row.updatedAt.isAfter(latestUpdated)) latestUpdated = row.updatedAt;
      if (row.createdAt.isBefore(earliestCreated)) {
        earliestCreated = row.createdAt;
        if (row.firstSeen.isNotEmpty) firstSeen = row.firstSeen;
      } else if (firstSeen.isEmpty && row.firstSeen.isNotEmpty) {
        firstSeen = row.firstSeen;
      }
    }

    return PersonRow(
      id: primary.id,
      personaKey: primary.personaKey,
      name: primary.name,
      relation: relation,
      realName: realName,
      facts: List<PersonFact>.unmodifiable(facts),
      firstSeen: firstSeen,
      lastSeen: latestSeen,
      mentionCount: totalMentions,
      status: primary.status,
      mergedInto: primary.mergedInto,
      createdAt: earliestCreated,
      updatedAt: latestUpdated,
      revision: totalRevision,
    );
  }

  /// 合并事实：按 `kind + value` 去重，保留先来的 source。
  static List<PersonFact> _mergeFacts(
    List<PersonFact> existing,
    List<PersonFact> incoming,
  ) {
    final List<PersonFact> out = <PersonFact>[...existing];
    for (final PersonFact fact in incoming) {
      final bool seen = out.any((PersonFact f) =>
          f.kind == fact.kind &&
          f.value.toLowerCase() == fact.value.toLowerCase());
      if (!seen) out.add(fact);
    }
    return out;
  }
}
