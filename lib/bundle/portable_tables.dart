/// 可携表注册表（契约 `10` §10.2.1 的 `伙伴/portable/<tableName>.jsonl`）。
///
/// ## 为什么需要这张注册表
///
/// 伙伴域库里有几张表装的是**用户会跨设备带走的状态**（人际关系、工作区选区、
/// 例行任务、承诺时刻、会话历史）。它们的共同点是写在 SQLite 里、与具体设备
/// 无关；换机之后如果没有它们，「还记得的人」「上次选的目录」「答应过几点叫
/// 你」全部消失，而心智 MD 与任务投影都在——现象是伙伴认得字、不认得事。
///
/// 所以这里把「哪些表可携」写成一个注册表：导出侧按它逐表收集，导入侧按它
/// 逐表还原。注册表是**唯一**的清单来源，导出、导入、manifest 计数与测试都
/// 读它，不各自维护一份表名列表。
///
/// ## 三条口径
///
/// 1. **全表全列、不做业务过滤**：可携包的语义是「把这张表原样搬过去」，
///    过滤条件留在导出侧会让「目标设备少了几行」变成一个查不出原因的现象。
///    软删策略只作用在任务与记录域（§10.2.4 的 `softDeletePolicy`），不作用于
///    这里。
/// 2. **一行一条 CanonicalJson**：键排序、无空白，两次导出同一份数据得到同一
///    份字节。JSONL 的每一行都是一个完整的行对象，外部审计可以逐行 diff。
/// 3. **DateTime 列按 drift 默认序列化口径**：写成 Unix 毫秒整数，还原时用
///    [DateTime.fromMillisecondsSinceEpoch]。不手写 ISO 串——两套时间口径
///    （库里存秒、包里存串）会让同一条记录在往返后差一个时区假设。
library;

import 'package:drift/drift.dart';

import '../data/db/databases.dart';

/// 注册表里的五个表名（与 SQLite 表名逐字一致）。
///
/// 单独列常量而不是散在五个类里：manifest 的 `portableTables` 键、包内路径
/// `伙伴/portable/<tableName>.jsonl`、导入侧的 fatal 文案都要用同一个串。
abstract final class PortableTableNames {
  static const String personRelations = 'person_relations';
  static const String partnerWorkspaces = 'partner_workspaces';
  static const String routines = 'routines';
  static const String speakPromises = 'speak_promises';
  static const String sessionHistory = 'session_history';

  /// 固定顺序（导出写出、导入还原都按它）。
  static const List<String> all = <String>[
    personRelations,
    partnerWorkspaces,
    routines,
    speakPromises,
    sessionHistory,
  ];
}

/// 可携缺口的原因闭集。
///
/// 三类的差别是**为什么带不走**，而处理方式完全不同：
/// - [volatileRuntime]：内容与本机运行态绑定，带到别的设备也指不到对象；
/// - [credential]：属于凭据，出包即泄密（§10.2.6 的脱敏边界）；
/// - [derived]：能从已携带的数据重算，带过去只会与本地计算结果分叉。
///
/// 闭集是给读者与机器共用的：`reason` 只有这三个值，断言可以逐值比对，
/// 新加一类必须同时改这里与派生句，不会出现「悄悄多出一个原因」。
abstract final class PortableGapReason {
  static const String volatileRuntime = 'volatileRuntime';
  static const String credential = 'credential';
  static const String derived = 'derived';

  static const List<String> all = <String>[
    volatileRuntime,
    credential,
    derived,
  ];
}

/// 一条可携缺口：哪张表、为什么带不走、对用户意味着什么。
///
/// **为什么不用一句裸字符串**：裸字符串能写进 `knownGaps` 却不能被断言
/// （「缺了什么」只能靠人读），也无法在机器人读包时按表名定位。这里保留
/// 结构化的三键，另提供一个 [sentence] 供 `knownGaps` 用。
class PortableGap {
  const PortableGap({
    required this.table,
    required this.reason,
    required this.impact,
  });

  /// SQLite 表名（或等价的数据块名，如 `persona_prompt_asset`）。
  final String table;

  /// [PortableGapReason] 的闭集取值。
  final String reason;

  /// 一句话说清「用户会失去什么」。
  final String impact;

  Map<String, Object?> toJson() => <String, Object?>{
    'table': table,
    'reason': reason,
    'impact': impact,
  };

  /// 写进 `knownGaps` 的派生句（一行、带表名与原因）。
  String get sentence => '可携缺口 $table（原因 $reason）：$impact';
}

/// 本次实现已知的可携缺口。
///
/// 三张表都不是「忘了做」，而是**按口径不该带**（见 [PortableGapReason]）。
/// 落在这里的用处是：manifest 的 `knownGaps` 由它派生，读者不必去读代码
/// 才知道包里少了什么。
final List<PortableGap> kPortableGaps = <PortableGap>[
  const PortableGap(
    table: 'partner_sessions',
    reason: PortableGapReason.volatileRuntime,
    impact:
        '会话索引里的引擎 sessionId 与本机运行态绑定，换设备后指不到原会话；'
        '会话历史条目按原样进包，索引导入后按需重建。',
  ),
  const PortableGap(
    table: 'host_link_credentials',
    reason: PortableGapReason.credential,
    impact: '宿主配对凭据只存在本机 Keystore，不进任何可携包；换设备必须重新配对。',
  ),
  const PortableGap(
    table: 'standing_summary_cache',
    reason: PortableGapReason.derived,
    impact:
        '长期摘要缓存由本地会话历史重算；携带它会与目标设备的重算结果分叉，'
        '故只携带原始条目。',
  ),
];

/// 人格提示词资产读不到时的缺口表名（与 [PortableGap] 同形，不入 [kPortableGaps]）。
///
/// 它不是「按口径不该带」，而是**运行时读不到**：资产在 Flutter 的 asset
/// bundle 里，`lib/bundle/` 是纯 Dart 层不能 import Flutter，所以读取入口由
/// 装配处注入。注入缺失或读取失败时，包内就没有 `persona.md` 快照——这件事
/// 必须进 `knownGaps`，不能表现为「人格快照本来就是空的」。
const String kPersonaPromptAssetGapTable = 'persona_prompt_asset';

/// 可携表的行数据不合法（缺列、类型不符、列集不符）。
///
/// **必须抛而不是填默认值**：一行数据缺列时，静默补默认值会让导入报「成功」，
/// 而用户看到的是「这条人际关系怎么变空白了」。
class PortableTableException implements Exception {
  const PortableTableException(this.table, this.detail);

  final String table;
  final String detail;

  @override
  String toString() => 'PortableTableException($table): $detail';
}

/// 一张可携表的规格：名字、列、主键，以及在事务里怎么收、怎么还。
///
/// 用 sealed 类而不是配置 map：五个具体类的 collect/restore 各自写死列类型，
/// 「加一张表」就必然要写一个新的子类，编译期就会拦住「只写了一半」。
sealed class PortableTableSpec {
  const PortableTableSpec();

  /// SQLite 表名（[PortableTableNames] 的取值）。
  String get tableName;

  /// 全列名（顺序即 JSONL 行内的键序来源；CanonicalJson 会再排序）。
  List<String> get columns;

  /// 主键列（还原走 `insertOnConflictUpdate`，靠它做幂等）。
  List<String> get primaryKey;

  /// 在全表读取：**调用方必须在同一个 `db.transaction` 里逐表调用**。
  ///
  /// 参数是 [PartnerDatabase] 而不是 drift 的 `Transaction`：drift 的
  /// `transaction((...)` 是零参回调（事务是 zone 语义，事务内的一切调用
  /// 自动加入），`Transaction` 类并不从 `package:drift/drift.dart` 导出。
  /// 因此在事务回调里传数据库句柄即可，一致性由事务本身保证。
  Future<List<Map<String, Object?>>> Function(PartnerDatabase db) get collect;

  /// 把行写回去（幂等覆盖；同样要求在调用方的事务内执行）。
  Future<void> Function(PartnerDatabase db, List<Map<String, Object?>> rows)
  get restore;
}

/// 人际关系的可携规格（`person_relations`）。
///
/// 这张表决定「伙伴还记不记得这个人」。换设备后它若为空，用户看到的是
/// 「认识三个月的人被当成陌生人」——比丢设置严重得多，所以它是本注册表的
/// 第一张表。
final class PersonRelationsPortable extends PortableTableSpec {
  const PersonRelationsPortable();

  @override
  String get tableName => PortableTableNames.personRelations;

  @override
  List<String> get columns => const <String>[
    'id',
    'personaKey',
    'name',
    'relation',
    'realName',
    'factsJson',
    'firstSeen',
    'lastSeen',
    'mentionCount',
    'status',
    'mergedInto',
    'createdAt',
    'updatedAt',
    'revision',
  ];

  @override
  List<String> get primaryKey => const <String>['id'];

  @override
  Future<List<Map<String, Object?>>> Function(PartnerDatabase db) get collect =>
      _collectPersonRelations;

  @override
  Future<void> Function(PartnerDatabase db, List<Map<String, Object?>> rows)
  get restore => _restorePersonRelations;
}

/// 伙伴选区（`partner_workspaces`）的可携规格。
///
/// 选区是用户亲手划出来的目录与职责，重建成本最高（要重新跟伙伴解释一遍
/// 「这个目录是干什么的」）。
final class PartnerWorkspacesPortable extends PortableTableSpec {
  const PartnerWorkspacesPortable();

  @override
  String get tableName => PortableTableNames.partnerWorkspaces;

  @override
  List<String> get columns => const <String>[
    'id',
    'personaKey',
    'key',
    'backendKind',
    'hostId',
    'engineWorkspaceId',
    'path',
    'duty',
    'triggers',
    'isDefault',
    'createdAt',
    'updatedAt',
  ];

  @override
  List<String> get primaryKey => const <String>['id'];

  @override
  Future<List<Map<String, Object?>>> Function(PartnerDatabase db) get collect =>
      _collectPartnerWorkspaces;

  @override
  Future<void> Function(PartnerDatabase db, List<Map<String, Object?>> rows)
  get restore => _restorePartnerWorkspaces;
}

/// 例行任务（`routines`）的可携规格。
///
/// 含 `cancelledAt` 非空的历史行：取消是用户做过的决定，历史行留着可查
/// （见 `lib/data/db/tables.dart::Routines` 的注释），带走时一并带走。
final class RoutinesPortable extends PortableTableSpec {
  const RoutinesPortable();

  @override
  String get tableName => PortableTableNames.routines;

  @override
  List<String> get columns => const <String>[
    'id',
    'personaKey',
    'title',
    'prompt',
    'rrule',
    'target',
    'enabled',
    'active',
    'nextOccurrenceUtc',
    'createdAt',
    'cancelledAt',
    'cancelReason',
    'lastRunAt',
    'runCount',
  ];

  @override
  List<String> get primaryKey => const <String>['id'];

  @override
  Future<List<Map<String, Object?>>> Function(PartnerDatabase db) get collect =>
      _collectRoutines;

  @override
  Future<void> Function(PartnerDatabase db, List<Map<String, Object?>> rows)
  get restore => _restoreRoutines;
}

/// 承诺时刻（`speak_promises`）的可携规格。
///
/// 「我十分钟后叫你」这类承诺扛不住换设备，等于承诺落空；未兑现的行
/// （`keptAtUtc` 为空）必须一起走。
final class SpeakPromisesPortable extends PortableTableSpec {
  const SpeakPromisesPortable();

  @override
  String get tableName => PortableTableNames.speakPromises;

  @override
  List<String> get columns => const <String>[
    'id',
    'personaKey',
    'atUtc',
    'reason',
    'registeredAtUtc',
    'worklineId',
    'keptAtUtc',
  ];

  @override
  List<String> get primaryKey => const <String>['id'];

  @override
  Future<List<Map<String, Object?>>> Function(PartnerDatabase db) get collect =>
      _collectSpeakPromises;

  @override
  Future<void> Function(PartnerDatabase db, List<Map<String, Object?>> rows)
  get restore => _restoreSpeakPromises;
}

/// 会话历史（`session_history`）的可携规格。
///
/// 主键是 `(sessionId, seq)`：同一会话的不同事件落在不同行，还原时必须靠
/// 两列的联合主键做幂等，单靠 `sessionId` 会把整段历史压成一行。
final class SessionHistoryPortable extends PortableTableSpec {
  const SessionHistoryPortable();

  @override
  String get tableName => PortableTableNames.sessionHistory;

  @override
  List<String> get columns => const <String>[
    'sessionId',
    'seq',
    'origin',
    'payload',
    'updatedAt',
  ];

  @override
  List<String> get primaryKey => const <String>['sessionId', 'seq'];

  @override
  Future<List<Map<String, Object?>>> Function(PartnerDatabase db) get collect =>
      _collectSessionHistory;

  @override
  Future<void> Function(PartnerDatabase db, List<Map<String, Object?>> rows)
  get restore => _restoreSessionHistory;
}

/// 可携表注册表（顺序固定，导出与导入共用）。
///
/// 用 `final` 而不是 `const`：闭包不是编译期常量，「把函数塞进注册表」这件事
/// 本身就要求运行期构造。
final List<PortableTableSpec> kPortableTables = <PortableTableSpec>[
  const PersonRelationsPortable(),
  const PartnerWorkspacesPortable(),
  const RoutinesPortable(),
  const SpeakPromisesPortable(),
  const SessionHistoryPortable(),
];

/// 按表名取规格（导入侧按包内文件名找规格用）。
PortableTableSpec? portableTableByName(String tableName) {
  for (final PortableTableSpec spec in kPortableTables) {
    if (spec.tableName == tableName) return spec;
  }
  return null;
}

/// 校验一行的列集与 [PortableTableSpec.columns] 完全一致。
///
/// 多列与少列都不放行：多列意味着包是别的版本生成的，少列意味着数据被裁剪过，
/// 两种情况都不该由导入侧「尽力而为」。
void verifyPortableColumns(PortableTableSpec spec, Map<String, Object?> row) {
  final List<String> actual = row.keys.toList(growable: false)..sort();
  final List<String> expected = List<String>.of(spec.columns)..sort();
  bool same = actual.length == expected.length;
  for (int i = 0; same && i < actual.length; i++) {
    if (actual[i] != expected[i]) same = false;
  }
  if (!same) {
    throw PortableTableException(
      spec.tableName,
      '列集不符：包内=${actual.join(',')} 期望=${expected.join(',')}',
    );
  }
}

/// 把 drift 的数据类行转成可 JSON 化的 map（DateTime 转 Unix 毫秒）。
Map<String, Object?> canonicalPortableRow(DataClass row) =>
    normalisePortableRow(row.toJson());

/// 把行内的值收成 CanonicalJson 能编码的形态。
///
/// drift 的默认序列化把 DateTime 写成 Unix 毫秒整数；这里只兜住嵌套容器与
/// 意外类型，不改变既有取值——改口径会让同一份数据在升级前后导出不同字节。
Map<String, Object?> normalisePortableRow(Map<String, Object?> row) {
  return <String, Object?>{
    for (final MapEntry<String, Object?> e in row.entries)
      e.key: _normaliseValue(e.value),
  };
}

Object? _normaliseValue(Object? value) {
  if (value == null || value is String || value is bool || value is int) {
    return value;
  }
  if (value is double) return value;
  if (value is DateTime) return value.millisecondsSinceEpoch;
  if (value is List) {
    return <Object?>[for (final Object? item in value) _normaliseValue(item)];
  }
  if (value is Map) {
    return <String, Object?>{
      for (final MapEntry<Object?, Object?> e in value.entries)
        '${e.key}': _normaliseValue(e.value),
    };
  }
  return value;
}

// ---------------------------------------------------------------------------
// 收集（全表全列，不做业务过滤）
// ---------------------------------------------------------------------------

Future<List<Map<String, Object?>>> _collectPersonRelations(
  PartnerDatabase db,
) async {
  final List<PersonRelationRow> rows = await db
      .select(db.personRelations)
      .get();
  return <Map<String, Object?>>[
    for (final PersonRelationRow row in rows) canonicalPortableRow(row),
  ];
}

Future<List<Map<String, Object?>>> _collectPartnerWorkspaces(
  PartnerDatabase db,
) async {
  final List<PartnerWorkspaceRow> rows = await db
      .select(db.partnerWorkspaces)
      .get();
  return <Map<String, Object?>>[
    for (final PartnerWorkspaceRow row in rows) canonicalPortableRow(row),
  ];
}

Future<List<Map<String, Object?>>> _collectRoutines(PartnerDatabase db) async {
  final List<RoutineRow> rows = await db.select(db.routines).get();
  return <Map<String, Object?>>[
    for (final RoutineRow row in rows) canonicalPortableRow(row),
  ];
}

Future<List<Map<String, Object?>>> _collectSpeakPromises(
  PartnerDatabase db,
) async {
  final List<SpeakPromiseRow> rows = await db.select(db.speakPromises).get();
  return <Map<String, Object?>>[
    for (final SpeakPromiseRow row in rows) canonicalPortableRow(row),
  ];
}

Future<List<Map<String, Object?>>> _collectSessionHistory(
  PartnerDatabase db,
) async {
  final List<SessionHistoryRow> rows = await db.select(db.sessionHistory).get();
  return <Map<String, Object?>>[
    for (final SessionHistoryRow row in rows) canonicalPortableRow(row),
  ];
}

// ---------------------------------------------------------------------------
// 还原（幂等覆盖）
// ---------------------------------------------------------------------------

Future<void> _restorePersonRelations(
  PartnerDatabase db,
  List<Map<String, Object?>> rows,
) async {
  for (final Map<String, Object?> row in rows) {
    await db
        .into(db.personRelations)
        .insertOnConflictUpdate(
          PersonRelationsCompanion(
            id: Value<String>(
              _requiredString(PortableTableNames.personRelations, row, 'id'),
            ),
            personaKey: Value<String>(
              _requiredString(
                PortableTableNames.personRelations,
                row,
                'personaKey',
              ),
            ),
            name: Value<String>(
              _requiredString(PortableTableNames.personRelations, row, 'name'),
            ),
            relation: Value<String>(
              _requiredString(
                PortableTableNames.personRelations,
                row,
                'relation',
              ),
            ),
            realName: Value<String?>(
              _optionalString(
                PortableTableNames.personRelations,
                row,
                'realName',
              ),
            ),
            factsJson: Value<String>(
              _requiredString(
                PortableTableNames.personRelations,
                row,
                'factsJson',
              ),
            ),
            firstSeen: Value<String>(
              _requiredString(
                PortableTableNames.personRelations,
                row,
                'firstSeen',
              ),
            ),
            lastSeen: Value<String>(
              _requiredString(
                PortableTableNames.personRelations,
                row,
                'lastSeen',
              ),
            ),
            mentionCount: Value<int>(
              _requiredInt(
                PortableTableNames.personRelations,
                row,
                'mentionCount',
              ),
            ),
            status: Value<String>(
              _requiredString(
                PortableTableNames.personRelations,
                row,
                'status',
              ),
            ),
            mergedInto: Value<String?>(
              _optionalString(
                PortableTableNames.personRelations,
                row,
                'mergedInto',
              ),
            ),
            createdAt: Value<String>(
              _requiredString(
                PortableTableNames.personRelations,
                row,
                'createdAt',
              ),
            ),
            updatedAt: Value<String>(
              _requiredString(
                PortableTableNames.personRelations,
                row,
                'updatedAt',
              ),
            ),
            revision: Value<int>(
              _requiredInt(PortableTableNames.personRelations, row, 'revision'),
            ),
          ),
        );
  }
}

Future<void> _restorePartnerWorkspaces(
  PartnerDatabase db,
  List<Map<String, Object?>> rows,
) async {
  for (final Map<String, Object?> row in rows) {
    await db
        .into(db.partnerWorkspaces)
        .insertOnConflictUpdate(
          PartnerWorkspacesCompanion(
            id: Value<String>(
              _requiredString(PortableTableNames.partnerWorkspaces, row, 'id'),
            ),
            personaKey: Value<String>(
              _requiredString(
                PortableTableNames.partnerWorkspaces,
                row,
                'personaKey',
              ),
            ),
            key: Value<String>(
              _requiredString(PortableTableNames.partnerWorkspaces, row, 'key'),
            ),
            backendKind: Value<String>(
              _requiredString(
                PortableTableNames.partnerWorkspaces,
                row,
                'backendKind',
              ),
            ),
            hostId: Value<String>(
              _requiredString(
                PortableTableNames.partnerWorkspaces,
                row,
                'hostId',
              ),
            ),
            engineWorkspaceId: Value<String>(
              _requiredString(
                PortableTableNames.partnerWorkspaces,
                row,
                'engineWorkspaceId',
              ),
            ),
            path: Value<String>(
              _requiredString(
                PortableTableNames.partnerWorkspaces,
                row,
                'path',
              ),
            ),
            duty: Value<String>(
              _requiredString(
                PortableTableNames.partnerWorkspaces,
                row,
                'duty',
              ),
            ),
            triggers: Value<String>(
              _requiredString(
                PortableTableNames.partnerWorkspaces,
                row,
                'triggers',
              ),
            ),
            isDefault: Value<int>(
              _requiredInt(
                PortableTableNames.partnerWorkspaces,
                row,
                'isDefault',
              ),
            ),
            createdAt: Value<String>(
              _requiredString(
                PortableTableNames.partnerWorkspaces,
                row,
                'createdAt',
              ),
            ),
            updatedAt: Value<String>(
              _requiredString(
                PortableTableNames.partnerWorkspaces,
                row,
                'updatedAt',
              ),
            ),
          ),
        );
  }
}

Future<void> _restoreRoutines(
  PartnerDatabase db,
  List<Map<String, Object?>> rows,
) async {
  for (final Map<String, Object?> row in rows) {
    await db
        .into(db.routines)
        .insertOnConflictUpdate(
          RoutinesCompanion(
            id: Value<String>(
              _requiredString(PortableTableNames.routines, row, 'id'),
            ),
            personaKey: Value<String>(
              _requiredString(PortableTableNames.routines, row, 'personaKey'),
            ),
            title: Value<String>(
              _requiredString(PortableTableNames.routines, row, 'title'),
            ),
            prompt: Value<String>(
              _requiredString(PortableTableNames.routines, row, 'prompt'),
            ),
            rrule: Value<String>(
              _requiredString(PortableTableNames.routines, row, 'rrule'),
            ),
            target: Value<String>(
              _requiredString(PortableTableNames.routines, row, 'target'),
            ),
            enabled: Value<int>(
              _requiredInt(PortableTableNames.routines, row, 'enabled'),
            ),
            active: Value<int>(
              _requiredInt(PortableTableNames.routines, row, 'active'),
            ),
            nextOccurrenceUtc: Value<String>(
              _requiredString(
                PortableTableNames.routines,
                row,
                'nextOccurrenceUtc',
              ),
            ),
            createdAt: Value<String>(
              _requiredString(PortableTableNames.routines, row, 'createdAt'),
            ),
            cancelledAt: Value<String?>(
              _optionalString(PortableTableNames.routines, row, 'cancelledAt'),
            ),
            cancelReason: Value<String>(
              _requiredString(PortableTableNames.routines, row, 'cancelReason'),
            ),
            lastRunAt: Value<String?>(
              _optionalString(PortableTableNames.routines, row, 'lastRunAt'),
            ),
            runCount: Value<int>(
              _requiredInt(PortableTableNames.routines, row, 'runCount'),
            ),
          ),
        );
  }
}

Future<void> _restoreSpeakPromises(
  PartnerDatabase db,
  List<Map<String, Object?>> rows,
) async {
  for (final Map<String, Object?> row in rows) {
    await db
        .into(db.speakPromises)
        .insertOnConflictUpdate(
          SpeakPromisesCompanion(
            id: Value<String>(
              _requiredString(PortableTableNames.speakPromises, row, 'id'),
            ),
            personaKey: Value<String>(
              _requiredString(
                PortableTableNames.speakPromises,
                row,
                'personaKey',
              ),
            ),
            atUtc: Value<String>(
              _requiredString(PortableTableNames.speakPromises, row, 'atUtc'),
            ),
            reason: Value<String>(
              _requiredString(PortableTableNames.speakPromises, row, 'reason'),
            ),
            registeredAtUtc: Value<String>(
              _requiredString(
                PortableTableNames.speakPromises,
                row,
                'registeredAtUtc',
              ),
            ),
            worklineId: Value<String?>(
              _optionalString(
                PortableTableNames.speakPromises,
                row,
                'worklineId',
              ),
            ),
            keptAtUtc: Value<String?>(
              _optionalString(
                PortableTableNames.speakPromises,
                row,
                'keptAtUtc',
              ),
            ),
          ),
        );
  }
}

Future<void> _restoreSessionHistory(
  PartnerDatabase db,
  List<Map<String, Object?>> rows,
) async {
  for (final Map<String, Object?> row in rows) {
    await db
        .into(db.sessionHistory)
        .insertOnConflictUpdate(
          SessionHistoryCompanion(
            sessionId: Value<String>(
              _requiredString(
                PortableTableNames.sessionHistory,
                row,
                'sessionId',
              ),
            ),
            seq: Value<int>(
              _requiredInt(PortableTableNames.sessionHistory, row, 'seq'),
            ),
            origin: Value<String>(
              _requiredString(PortableTableNames.sessionHistory, row, 'origin'),
            ),
            payload: Value<String>(
              _requiredString(
                PortableTableNames.sessionHistory,
                row,
                'payload',
              ),
            ),
            updatedAt: Value<DateTime>(
              _requiredDateTime(
                PortableTableNames.sessionHistory,
                row,
                'updatedAt',
              ),
            ),
          ),
        );
  }
}

// ---------------------------------------------------------------------------
// 取值助手：类型不符即抛，不填默认值
// ---------------------------------------------------------------------------

String _requiredString(String table, Map<String, Object?> row, String key) {
  final Object? value = row[key];
  if (value is String) return value;
  throw PortableTableException(table, '列 $key 应为字符串：$value');
}

String? _optionalString(String table, Map<String, Object?> row, String key) {
  final Object? value = row[key];
  if (value == null) return null;
  if (value is String) return value;
  throw PortableTableException(table, '列 $key 应为字符串或 null：$value');
}

int _requiredInt(String table, Map<String, Object?> row, String key) {
  final Object? value = row[key];
  if (value is int) return value;
  throw PortableTableException(table, '列 $key 应为整数：$value');
}

DateTime _requiredDateTime(String table, Map<String, Object?> row, String key) {
  final Object? value = row[key];
  if (value is int) return DateTime.fromMillisecondsSinceEpoch(value);
  if (value is String) {
    final DateTime? parsed = DateTime.tryParse(value);
    if (parsed != null) return parsed;
  }
  throw PortableTableException(table, '列 $key 应为时间值：$value');
}
