/// T14 人物关系（契约 docs/spec/06-工具面.md §6.2.7；人物表本身见 04 §4.6）。
///
/// 五件工具：person_lookup（按名字 / 别名 / id 找人）、person_list（按关系
/// 标签分页列人）、person_upsert（唯一写入口）、person_delete（撤回一个人）、
/// person_merge（按显式 id 合并两个人）。
///
/// 五条不能含混的形状：
///
/// 1. 查不到不是失败：person_lookup 没命中回空数组 + reason:no_match。回 fail
///    会诱导模型重试或编一个人出来，而「表里没有这个人」本身就是结论。
/// 2. 摘要列表不进已读集合（W3）：person_list 只是分页摘要；要让
///    person_upsert 放行，得先 person_lookup 命中并通过 markReadAll。
/// 3. 写人格层数据必须带可回溯来源（任务书 §二.5）：sourceRef 是必填参数，
///    新建时落 first_seen，同时写进每条别名的 PersonFact.source。这一项是
///    §6.2.7 参数表尚未收录的，待主控补 spec。
/// 4. 人物间关系本期不存在：数据层没有关系子表，relations 非空一律
///    bad_argument:relations_unsupported——绝不静默丢弃，也绝不假装写过。
/// 5. revision 是 `person_relations.revision` 的**真实单调递增列**（W2 起）：
///    每次写该行 +1，不回退也不重置，存量行由前向迁移补默认 1。乐观锁比较的
///    就是这一列，所以「改了但提及次数没变」也拦得住——mentionCount 只在被提及
///    时变，回答不了「这一行的内容是哪一版」。
library;

import '../../data/db/databases.dart';
import '../../data/memory/person_table.dart';
import '../tool_api.dart';
import 'domain_ports.dart';
import 'tool_support.dart';

/// T14 人物关系端口。
///
/// 返回一律是 [DomainRecord] 投影（JSON 安全），不放 drift 行对象：工具结果
/// 要直接进模型上下文。写结果 [upsert] 的形状是工具与端口之间的约定：
///
///     {ok, personId?, revision?, created, reason, candidates[]}
///
/// reason 为空串表示成功；非空是数据层的稳定拒绝码，由工具层映射成
/// bad_argument / not_found 两类失败——不把不同拒绝原因压成同一个码。
abstract class PersonPort {
  /// 按 [by] 找人。[by] 闭集 name|alias|personId。
  Future<DomainRecord> lookup(
    String query, {
    required String by,
    required bool includeRelations,
  });

  /// 按关系标签分页列人。[filter] 是关系闭集成员才真正过滤。
  Future<DomainRecord> list({
    required int limit,
    String? cursor,
    String? filter,
  });

  /// 写人。[personId] 非空表示「更新这一行」，为空表示「按名字新建或更新」。
  ///
  /// [relation] 是必填命名参数、值可空：`null` 表示「这次没给关系标签」，
  /// 更新时沿用库里现值、新建时落 other。做成可空而不是用空串当哨兵，是因为
  /// 「没给」与「给了一个空关系」在语义上不同，混成一个值以后改不动。
  Future<DomainRecord> upsert({
    String? personId,
    required String name,
    required List<String> aliases,
    required String sourceRef,
    required int? expectedRevision,
    required String? relation,
  });

  /// 撤回一个人（不是物理删除）：置 `retracted`，退出注入与默认列表。
  Future<DomainRecord> retract(String personId, {required String reason});

  /// 按显式 id 合并：事实并入目标，源置 `merged` 且不可逆。
  Future<DomainRecord> merge({
    required String sourcePersonId,
    required String targetPersonId,
    String? reason,
  });
}

/// 未接端口时的缺席实现：五个方法一律抛 no_port:T14。
///
/// 不返回空列表：空列表会被读成「库里没有这个人」，而事实是「这一侧没接上」。
class AbsentPersonPort implements PersonPort {
  const AbsentPersonPort();

  Never _absent() => throw const DomainFailure('no_port:T14');

  @override
  Future<DomainRecord> lookup(
    String query, {
    required String by,
    required bool includeRelations,
  }) =>
      _absent();

  @override
  Future<DomainRecord> list({
    required int limit,
    String? cursor,
    String? filter,
  }) =>
      _absent();

  @override
  Future<DomainRecord> upsert({
    String? personId,
    required String name,
    required List<String> aliases,
    required String sourceRef,
    required int? expectedRevision,
    required String? relation,
  }) =>
      _absent();

  @override
  Future<DomainRecord> retract(String personId, {required String reason}) =>
      _absent();

  @override
  Future<DomainRecord> merge({
    required String sourcePersonId,
    required String targetPersonId,
    String? reason,
  }) =>
      _absent();
}

/// 人物域的已读桶名（[ReadLedger] 的 domain 是自由字符串）。
///
/// 不并进 ReadDomains：那个文件不在本波白名单；桶名也不能与任务 / 记录混用。
abstract final class PersonReadDomain {
  static const String person = 'person';
}

/// T14 的五个工具名（稳定，改名即破坏历史 transcript 的兼容性）。
abstract final class PersonToolNames {
  static const String lookup = 'person_lookup';
  static const String list = 'person_list';
  static const String upsert = 'person_upsert';
  static const String delete = 'person_delete';
  static const String merge = 'person_merge';
}

/// person_lookup 的 by 闭集（§6.2.7 表）。
const List<String> kPersonLookupBys = <String>['name', 'alias', 'personId'];

/// person_upsert.sourceRef 的前缀闭集（任务书 §二.5：来源必须能一跳跳回证据）。
const List<String> kPersonSourceRefPrefixes = <String>[
  'episode:',
  'session:',
  'record:',
  'task:',
];

/// 人物 id 前缀（与 04 §4.6.1 的 id 形状一致）。
const String kPersonIdPrefix = 'person-';

/// 别名条数上限与单项长度上限（§6.2.7 表）。
const int kPersonAliasesMax = 20;
const int kPersonAliasMaxLength = 80;

/// 构建 T14 族。
List<RouterTool> buildPersonTools({
  required PersonPort port,
  required ReadLedger ledger,
}) =>
    <RouterTool>[
      FnRouterTool(
        spec: ToolSpec(
          name: PersonToolNames.lookup,
          family: RouterToolFamilies.person,
          description: '按名字 / 别名 / 人物 id 找人（可带关系）。只读；命中即计入已读集合，'
              '是 person_upsert 更新前的前置。查不到回空数组 + reason:no_match，不伪造人物。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'query': param('string', '检索词（1–120 字符）'),
              'by': <String, Object?>{
                'type': 'string',
                'enum': kPersonLookupBys,
                'description': '按什么查：name | alias | personId，默认 name',
              },
              'includeRelations': param('boolean', '是否带人物间关系，默认 true'),
            },
            required: const <String>['query'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final String query = ToolArgs.needStringNamed(args, 'query', 'query');
          if (query.length > 120) {
            throw const ArgumentErrorLite(ToolErrorCodes.badArgument, 'query');
          }
          final String by =
              ToolArgs.optEnum(args, 'by', kPersonLookupBys, 'name')!;
          final bool includeRelations =
              ToolArgs.optBool(args, 'includeRelations', true);
          final DomainRecord page = await port.lookup(
            query,
            by: by,
            includeRelations: includeRelations,
          );
          final Object? raw = page['persons'];
          final List<Object?> persons =
              raw is List<Object?> ? raw : const <Object?>[];
          // W1：lookup 命中的是「这个人是谁」的全文投影，可以进已读集合；
          // 列表（person_list）只是摘要，不进（W3）。
          ledger.markReadAll(
            PersonReadDomain.person,
            <String>[
              for (final Object? item in persons)
                if (item is Map && item['personId'] != null)
                  '${item['personId']}',
            ],
          );
          if (persons.isEmpty) {
            // 查不到不是失败：空数组 + 原因码，模型应当如实说「表里没有」。
            return const ToolResult.ok(<String, Object?>{
              'persons': <Object?>[],
              'count': 0,
              'reason': 'no_match',
            });
          }
          return ToolResult.ok(<String, Object?>{
            'persons': persons,
            'count': persons.length,
          });
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: PersonToolNames.list,
          family: RouterToolFamilies.person,
          description: '按关系标签分页列人。只读；摘要不计入已读集合，'
              '要改哪一行先 person_lookup。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'limit': param('integer', '条数上限 1–100，默认 20'),
              'cursor': param('string', '上一页的 nextCursor（不透明串，原样回传）'),
              'filter': param(
                'string',
                '关系标签过滤：family | friend | colleague | partner | pet | place | other',
              ),
            },
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final int limit = _boundedInt(
            args,
            'limit',
            min: 1,
            max: 100,
            fallback: 20,
          );
          final String? cursor = ToolArgs.optString(args, 'cursor');
          final String? filter = _optBoundedString(args, 'filter', 200);

          // §6.2.7 把 filter 写成「≤200 字符」的自由串，而数据层只认关系闭集
          // （PersonRelationKind.all）。这里按闭集实现：非闭集成员回空列表并附
          // reason，不静默当成「无过滤」——那会让模型以为「按这个条件筛出了
          // 这么多人」，而实际是全表。
          if (filter != null && !PersonRelationKind.all.contains(filter)) {
            return const ToolResult.ok(<String, Object?>{
              'persons': <Object?>[],
              'nextCursor': null,
              'reason': 'bad_filter',
            });
          }
          // 摘要列表不 markRead（W3）：看过名字不等于读过这个人。
          final DomainRecord page = await port.list(
            limit: limit,
            cursor: cursor,
            filter: filter,
          );
          return ToolResult.ok(<String, Object?>{
            'persons': page['persons'] ?? const <Object?>[],
            'nextCursor': page['nextCursor'],
          });
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: PersonToolNames.upsert,
          family: RouterToolFamilies.person,
          description: '写一个人（新建或按名字更新）。sourceRef 必填且必须可回溯'
              '（episode: / session: / record: / task: 前缀）；新建时它落 first_seen，'
              '更新时不覆盖。relations 本期不支持（非空即拒）。更新前必须先 person_lookup，'
              '并带上等于当前 revision 的 expectedRevision（revision 是真实单调递增列，'
              '每次写该行 +1）。relation 是人物与用户的关系标签，不传时新建落 other、'
              '更新沿用库里现值。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'personId': param(
                'string',
                '人物 id（前缀 $kPersonIdPrefix）；不给表示新建',
              ),
              'name': param('string', '姓名（1–80 字符）'),
              'relation': <String, Object?>{
                'type': 'string',
                'enum': PersonRelationKind.all,
                'description': '人物与用户的关系标签，不传时新建落 other、更新沿用现值',
              },
              'aliases': <String, Object?>{
                'type': 'array',
                'items': <String, Object?>{'type': 'string'},
                'description': '别名，≤$kPersonAliasesMax 项、每项 ≤$kPersonAliasMaxLength 字符',
              },
              'sourceRef': param(
                'string',
                '可回溯来源（episode:<id> / session:<id> / record:<id> / task:<id>）',
              ),
              'relations': <String, Object?>{
                'type': 'array',
                'items': <String, Object?>{'type': 'object'},
                'description': '人物间关系 [{targetPersonId, kind, note}]；本期不支持，非空即拒',
              },
              'expectedRevision': param(
                'integer',
                '更新时必填：上次读到的 revision；新建时不得填',
              ),
            },
            required: const <String>['name', 'sourceRef'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final String? personId = ToolArgs.optString(args, 'personId');
          if (personId != null && !personId.startsWith(kPersonIdPrefix)) {
            throw const ArgumentErrorLite(ToolErrorCodes.badArgument, 'personId');
          }
          final String name = ToolArgs.needStringNamed(args, 'name', 'name');
          if (name.length > 80) {
            throw const ArgumentErrorLite(ToolErrorCodes.badArgument, 'name');
          }
          final String? relation =
              ToolArgs.optEnum(args, 'relation', PersonRelationKind.all, null);
          final List<String> aliases = _optAliases(args);
          final String sourceRef = _needSourceRef(args);
          _rejectRelations(args);
          final int? expectedRevision = _optRevision(args);
          if (personId == null && expectedRevision != null) {
            // 新建没有「当前状态」可比，带上 revision 说明模型把新建当成了更新。
            return const ToolResult.fail('bad_argument:expectedRevision');
          }
          if (personId != null && expectedRevision == null) {
            // 更新必须带 revision（§6.2.7：更新时必填）。
            return const ToolResult.fail('missing_argument:expectedRevision');
          }

          final WriteContext context = personId == null
              ? WriteContext.forCreate(PersonReadDomain.person, ledger)
              : WriteContext(
                  domain: PersonReadDomain.person,
                  targetIds: <String>[personId],
                  ledger: ledger,
                );
          final ToolResult? refusal = _guardPersonWrite(context);
          if (refusal != null) return refusal;

          final DomainRecord result = await port.upsert(
            personId: personId,
            name: name,
            aliases: aliases,
            sourceRef: sourceRef,
            expectedRevision: expectedRevision,
            relation: relation,
          );
          if (result['ok'] == true) {
            return ToolResult.ok(<String, Object?>{
              'personId': result['personId'],
              'revision': result['revision'],
              'created': result['created'] == true,
            });
          }
          return ToolResult.fail(_upsertFailure(result));
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: PersonToolNames.delete,
          family: RouterToolFamilies.person,
          description: '撤回一个人（不是物理删除）：行置 retracted，退出常驻注入与默认列表，'
              '事实保留可审计；已合并的行不许撤回。撤回前必须先 person_lookup 读过这一行，'
              '并带一句能说清理由的 reason。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'personId': param(
                'string',
                '人物 id（前缀 $kPersonIdPrefix）',
              ),
              'reason': param('string', '撤回理由（1–200 字符，进审计）'),
            },
            required: const <String>['personId', 'reason'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final String personId = _needPersonId(args, 'personId');
          final String reason = _needReason(args, 'reason', 200);
          // 读守卫照 §6.2.7 保留：显式 id 不等于「读过这个人」，撤回是不可逆的
          // 身份判定，必须基于一次真实读取（lookup 会把命中行计入已读集合）。
          final ToolResult? refusal = _guardPersonWrite(
            WriteContext(
              domain: PersonReadDomain.person,
              targetIds: <String>[personId],
              ledger: ledger,
            ),
          );
          if (refusal != null) return refusal;
          final DomainRecord result =
              await port.retract(personId, reason: reason);
          if (result['ok'] == true) {
            return ToolResult.ok(<String, Object?>{
              'personId': '${result['personId'] ?? personId}',
              'status': 'retracted',
            });
          }
          return ToolResult.fail(_writeFailure(result));
        },
      ),
      FnRouterTool(
        spec: ToolSpec(
          name: PersonToolNames.merge,
          family: RouterToolFamilies.person,
          description: '把 sourcePersonId 合并进 targetPersonId：事实按 kind + value 去重并入目标'
              '（目标原有事实在前），源行置 merged 并指向目标。合并不可逆。'
              '两个 id 都须先经 person_lookup 读过。',
          parameters: toolParams(
            <String, Map<String, Object?>>{
              'sourcePersonId': param(
                'string',
                '被合并的源人物 id（前缀 $kPersonIdPrefix）',
              ),
              'targetPersonId': param(
                'string',
                '合并到的目标人物 id（前缀 $kPersonIdPrefix，不得与源相同）',
              ),
              'reason': param('string', '合并理由（≤200 字符，可省略）'),
            },
            required: const <String>['sourcePersonId', 'targetPersonId'],
          ),
        ),
        handler: (Map<String, Object?> args) async {
          final String sourcePersonId = _needPersonId(args, 'sourcePersonId');
          final String targetPersonId = _needPersonId(args, 'targetPersonId');
          if (sourcePersonId == targetPersonId) {
            // 自合并没有意义，且会让「源置 merged、指向自己」这种死状态落库。
            throw const ArgumentErrorLite(
              ToolErrorCodes.badArgument,
              'targetPersonId(不得与 sourcePersonId 相同)',
            );
          }
          final String? reason = _optBoundedString(args, 'reason', 200);
          // 两端都进已读集合：合并会同时改写两行，只读过一端不足以判断该不该并。
          final ToolResult? refusal = _guardPersonWrite(
            WriteContext(
              domain: PersonReadDomain.person,
              targetIds: <String>[sourcePersonId, targetPersonId],
              ledger: ledger,
            ),
          );
          if (refusal != null) return refusal;
          final DomainRecord result = await port.merge(
            sourcePersonId: sourcePersonId,
            targetPersonId: targetPersonId,
            reason: reason,
          );
          if (result['ok'] == true) {
            return ToolResult.ok(<String, Object?>{
              'sourcePersonId': sourcePersonId,
              'targetPersonId': targetPersonId,
              'status': 'merged',
            });
          }
          return ToolResult.fail(_writeFailure(result));
        },
      ),
    ];

/// 先读守卫：新建直接放行（W4），更新按 [WriteContext.targetIds] 查已读。
///
/// 单独抽出来是为了让「新建不走 guardWrite」这件事在代码里显式——否则下一个
/// 人会把 forCreate 的空目标集当成漏校验，顺手补一个恒假的校验上去。
ToolResult? _guardPersonWrite(WriteContext context) {
  if (context.targetIds.isEmpty) return null;
  return guardWrite(context: context, ids: context.targetIds);
}

/// 数据层拒绝码 → 工具层稳定码（不许一律压成 not_found）。
///
/// 压扁的后果很具体：模型拿到 not_found 会去「先建一个」，而真实原因是
/// 「名字匹配到多个候选」或「关系标签不在闭集」——重建只会再多一条脏行。
String _upsertFailure(Map<String, Object?> result) {
  final String reason = '${result['reason'] ?? ''}';
  switch (reason) {
    case PersonWriteResult.reasonNameEmpty:
    case PersonWriteResult.reasonBadRelation:
    case PersonWriteResult.reasonBadFact:
      return 'bad_argument:$reason';
    case PersonWriteResult.reasonAmbiguous:
      return 'bad_argument:ambiguous';
    case PersonWriteResult.reasonMergeTargetMissing:
      return 'not_found:person';
  }
  // 只有「行没了、也没有候选、也没有原因」才是真的查不到；
  // 有候选却没给原因，只能是「命中多个」这类，不能报成查不到（会诱导重建）。
  if (reason.isEmpty) {
    final Object? candidates = result['candidates'];
    final bool hasCandidates = candidates is List && candidates.isNotEmpty;
    return hasCandidates ? 'bad_argument:ambiguous' : 'not_found:person';
  }
  return 'bad_argument:$reason';
}

/// 撤回 / 合并的拒绝码映射（§6.2.7 失败码：missing_argument / bad_argument /
/// not_found / no_port）。
///
/// 与 [_upsertFailure] 分开而不是合并：撤回与合并没有「候选多个」这种分支，
/// 硬塞进同一个 switch 会让两条语义互相污染（比如 ambiguous 在合并里不存在）。
String _writeFailure(Map<String, Object?> result) {
  final String reason = '${result['reason'] ?? ''}';
  switch (reason) {
    case PersonWriteResult.reasonNotFound:
    case PersonWriteResult.reasonMergeTargetMissing:
      return 'not_found:person';
    case PersonWriteResult.reasonBadArgument:
    case PersonWriteResult.reasonMergeSelf:
      return 'bad_argument:$reason';
    case PersonWriteResult.reasonAlreadyRetracted:
    case PersonWriteResult.reasonAlreadyMerged:
      // 「已经是这个状态」不是参数错，也不是找不到：如实回稳定码，让模型知道
      // 不用再试一次（重试同一个动作永远不会成功）。
      return 'bad_argument:$reason';
  }
  if (reason.isEmpty) return 'not_found:person';
  return 'bad_argument:$reason';
}

/// 别名：≤20 项、每项 ≤80 字符（§6.2.7 表）。
List<String> _optAliases(Map<String, Object?> args) {
  final List<String> aliases = ToolArgs.optIds(args, 'aliases');
  if (aliases.length > kPersonAliasesMax) {
    throw const ArgumentErrorLite(ToolErrorCodes.badArgument, 'aliases');
  }
  for (final String alias in aliases) {
    if (alias.length > kPersonAliasMaxLength) {
      throw const ArgumentErrorLite(ToolErrorCodes.badArgument, 'aliases');
    }
  }
  return aliases;
}

/// 来源位：必填、≤120、前缀命中闭集。
///
/// 「缺」与「给了但不合法」必须分开：前者是模型漏参数（补上就好），后者是
/// 它编了一个回溯不到的来源（要换一个真实来源）。
String _needSourceRef(Map<String, Object?> args) {
  if (args['sourceRef'] == null) {
    throw const ArgumentErrorLite(ToolErrorCodes.missingArgument, 'sourceRef');
  }
  final String sourceRef =
      ToolArgs.needStringNamed(args, 'sourceRef', 'sourceRef');
  if (sourceRef.length > 120) {
    throw const ArgumentErrorLite(ToolErrorCodes.badArgument, 'sourceRef');
  }
  final bool known = kPersonSourceRefPrefixes.any(
    (String prefix) => sourceRef.startsWith(prefix),
  );
  if (!known) {
    throw const ArgumentErrorLite(ToolErrorCodes.badArgument, 'sourceRef');
  }
  return sourceRef;
}

/// 人物间关系：本期数据层没有关系子表，非空即拒（绝不静默丢弃）。
void _rejectRelations(Map<String, Object?> args) {
  if (args['relations'] == null) return;
  final List<Map<String, Object?>> relations =
      ToolArgs.needMapList(args, 'relations');
  if (relations.length > 20) {
    throw const ArgumentErrorLite(ToolErrorCodes.badArgument, 'relations');
  }
  if (relations.isNotEmpty) {
    throw const ArgumentErrorLite(
      ToolErrorCodes.badArgument,
      'relations_unsupported',
    );
  }
}

/// expectedRevision：给了就必须是整数；解析不出整数也是形状错，不能当成「没给」。
int? _optRevision(Map<String, Object?> args) {
  if (args['expectedRevision'] == null) return null;
  final int? revision = ToolArgs.optInt(args, 'expectedRevision');
  if (revision == null) {
    throw const ArgumentErrorLite(
      ToolErrorCodes.badArgument,
      'expectedRevision',
    );
  }
  return revision;
}

/// personId：必填、非空、前缀命中（§6.2.7 表）。
///
/// 前缀只做形状校验，不代替存在性：格式对但库里没有，是 not_found，不是
/// bad_argument——两者的补救动作完全不同（换个 id vs 先去 lookup 拿 id）。
String _needPersonId(Map<String, Object?> args, String name) {
  if (args[name] == null) {
    throw ArgumentErrorLite(ToolErrorCodes.missingArgument, name);
  }
  final String raw = ToolArgs.needStringNamed(args, name, name).trim();
  if (raw.isEmpty || !raw.startsWith(kPersonIdPrefix)) {
    throw ArgumentErrorLite(
      ToolErrorCodes.badArgument,
      '$name(前缀 $kPersonIdPrefix)',
    );
  }
  return raw;
}

/// reason：必填、1–200 字符（§6.2.7 表）。空串按缺失处理。
String _needReason(Map<String, Object?> args, String name, int maxLength) {
  if (args[name] == null) {
    throw ArgumentErrorLite(ToolErrorCodes.missingArgument, name);
  }
  final String raw = ToolArgs.needStringNamed(args, name, name).trim();
  if (raw.isEmpty || raw.length > maxLength) {
    throw ArgumentErrorLite(
      ToolErrorCodes.badArgument,
      '$name(1–$maxLength 字符)',
    );
  }
  return raw;
}

/// 可选字符串 + 长度上限；超长是 bad_argument，不截断。
String? _optBoundedString(
  Map<String, Object?> args,
  String name,
  int maxLength,
) {
  final String? value = ToolArgs.optString(args, name);
  if (value == null) return null;
  if (value.length > maxLength) {
    throw ArgumentErrorLite(
      ToolErrorCodes.badArgument,
      '$name(≤$maxLength 字符)',
    );
  }
  return value;
}

/// 有界整数：越界一律 bad_argument，不夹取（夹取会让模型把截断当完整）。
int _boundedInt(
  Map<String, Object?> args,
  String name, {
  required int min,
  required int max,
  required int fallback,
}) {
  final int? raw = ToolArgs.optInt(args, name);
  if (raw == null) return fallback;
  if (raw < min || raw > max) {
    throw ArgumentErrorLite(
      ToolErrorCodes.badArgument,
      '$name(需 $min–$max)',
    );
  }
  return raw;
}

/// T14 人物端口的生产实现（直接包 [PersonTable]，与既有 *_port_impl 同形）。
///
/// 数据层的能力边界决定了两处降级，都在注释里写明，不假装：
/// - 没有按 id 改名：PersonTable.upsert 只按「姓名 / 别名」匹配，所以带
///   personId 的更新先 byId 定位，再要求入参 name 与库里一致；不一致就
///   bad_argument:personId，不交给 upsert 去猜（猜错就是给另一个人加事实）。
/// - revision 是真实列：乐观锁比 `person_relations.revision`，是强锁（W2 起）。
class PersonToolPortImpl implements PersonPort {
  PersonToolPortImpl({
    required PartnerDatabase partnerDatabase,
    required this.personaKey,
    this.defaultSharedUserScope = true,
    bool Function()? readSharedUserScope,
  }) : _db = partnerDatabase,
       _scopeReader = readSharedUserScope;

  final PartnerDatabase _db;
  final bool defaultSharedUserScope;
  final bool Function()? _scopeReader;

  PersonTable get _table => PersonTable(
    partnerDatabase: _db,
    sharedUserScope: _scopeReader?.call() ?? defaultSharedUserScope,
  );

  /// 伙伴键（人物行按 persona_key 隔离）。
  final String personaKey;

  @override
  Future<DomainRecord> lookup(
    String query, {
    required String by,
    required bool includeRelations,
  }) async {
    switch (by) {
      case 'personId':
        final PersonRow? row = await _table.byId(personaKey, query.trim());
        return <String, Object?>{
          'persons': <Object?>[
            if (row != null) _personRecord(row, includeRelations: includeRelations),
          ],
        };
      case 'name':
      case 'alias':
        // 数据层的 lookup 是「姓名 / 真名 / id / 别名」的并集；by 要把口径收窄，
        // 否则 by:name 会把只命中别名的人也算成同名人（假阳性比查不到更危险）。
        final List<PersonRow> hits =
            await _table.lookup(personaKey, query: query);
        final String needle = query.trim().toLowerCase();
        final List<PersonRow> filtered = hits.where((PersonRow row) {
          if (by == 'name') return row.name.toLowerCase() == needle;
          return row.facts.any(
            (PersonFact fact) =>
                fact.kind == 'plain' && fact.value.toLowerCase() == needle,
          );
        }).toList(growable: false);
        return <String, Object?>{
          'persons': <Object?>[
            for (final PersonRow row in filtered)
              _personRecord(row, includeRelations: includeRelations),
          ],
        };
      default:
        throw DomainFailure('bad_argument:by', by);
    }
  }

  @override
  Future<DomainRecord> list({
    required int limit,
    String? cursor,
    String? filter,
  }) async {
    if (filter != null && !PersonRelationKind.all.contains(filter)) {
      // 闭集外的过滤词如实回空，不当成「无过滤」（那等于把全表当成命中）。
      return <String, Object?>{
        'persons': const <Object?>[],
        'nextCursor': null,
        'reason': 'bad_filter',
      };
    }
    final List<PersonRow> rows = await _table.list(
      personaKey,
      relation: filter,
      limit: limit,
      cursor: cursor,
    );
    // 游标口径与数据层一致：上一页最后一行的 id。只有整页取满才给游标——
    // 未取满说明后面没有了，给一个游标会让模型多跑一次空页。
    final String? nextCursor = rows.length < limit ? null : rows.last.id;
    return <String, Object?>{
      'persons': <Object?>[
        for (final PersonRow row in rows)
          _personRecord(row, includeRelations: false),
      ],
      'nextCursor': nextCursor,
    };
  }

  @override
  Future<DomainRecord> upsert({
    String? personId,
    required String name,
    required List<String> aliases,
    required String sourceRef,
    required int? expectedRevision,
    required String? relation,
  }) async {
    // 别名在数据层就是 kind:plain 的事实条目（表里没有独立 aliases 列），
    // 每条都带本次的 sourceRef——否则别名回溯不到证据（§4.6.1 的 I3）。
    final List<PersonFact> facts = <PersonFact>[
      for (final String alias in aliases)
        PersonFact(kind: 'plain', value: alias, source: sourceRef),
    ];

    if (personId != null) {
      // ① 只读定位：数据层没有「按 id 写」的入口，personId 只能用来定位 + 校验。
      final PersonRow? existing = await _table.byId(personaKey, personId);
      if (existing == null) {
        throw const DomainFailure('not_found:person');
      }
      // ② 不支持按 id 改名：入参 name 与库里不一致就明确拒。
      if (existing.name != name.trim()) {
        throw const DomainFailure('bad_argument', 'personId');
      }
      // ③ 乐观锁比真实 revision 列（W2 起）：mentionCount 只在被提及时变，
      //    回答不了「这一行的内容是哪一版」。
      if (expectedRevision != existing.revision) {
        throw const DomainFailure('bad_argument', 'expectedRevision');
      }
      // ④ relation：显式给了就用，没给才沿用库里现值——写死 other 会把用户
      //    标注的 family 静默改掉，而写死 existing 又会让显式改关系失效。
      //    firstSeenEpisodeId 不传：first_seen 记的是「第一次」，更新不覆盖。
      final PersonWriteResult updated = await _table.upsert(
        personaKey,
        PersonDraft(
          name: name,
          relation: relation ?? existing.relation,
          facts: facts,
        ),
      );
      return _writeRecord(updated);
    }

    // 新建：firstSeenEpisodeId 就是可回溯来源，落 person_relations.first_seen。
    final PersonWriteResult created = await _table.upsert(
      personaKey,
      PersonDraft(
        name: name,
        relation: relation ?? PersonRelationKind.other,
        facts: facts,
        firstSeenEpisodeId: sourceRef,
      ),
    );
    return _writeRecord(created);
  }

  @override
  Future<DomainRecord> retract(String personId, {required String reason}) async {
    final PersonWriteResult result = await _table.retract(
      personaKey,
      personId,
      reason: reason,
    );
    return _writeRecord(result);
  }

  @override
  Future<DomainRecord> merge({
    required String sourcePersonId,
    required String targetPersonId,
    String? reason,
  }) async {
    final PersonWriteResult result = await _table.merge(
      personaKey,
      sourcePersonId,
      targetPersonId,
      reason: reason,
    );
    return _writeRecord(result);
  }

  /// 一行人物的投影（§6.2.7 的返回字段：personId / name / aliases[] / revision / relations[]）。
  Map<String, Object?> _personRecord(
    PersonRow row, {
    required bool includeRelations,
  }) =>
      <String, Object?>{
        'personId': row.id,
        'name': row.name,
        'aliases': <String>[
          for (final PersonFact fact in row.factsOfKind('plain')) fact.value,
        ],
        // revision 是真实单调递增列（W2 起）：每次写该行 +1，不回退。
        'revision': row.revision,
        // 本期没有人物间关系子表：空数组只表示「这次没问 / 本期不支持」，
        // 绝不能读成「这个人没有关系」——工具描述里也写了一遍。
        if (includeRelations) 'relations': const <Object?>[],
      };

  /// 写结果 → 端口约定形状（reason 空串表示成功）。
  Map<String, Object?> _writeRecord(PersonWriteResult result) {
    final PersonRow? row = result.row;
    return <String, Object?>{
      'ok': result.ok,
      'reason': result.reason,
      'personId': row?.id,
      'revision': row?.revision,
      'created': result.created,
      'candidates': <Object?>[
        for (final PersonRow candidate in result.candidates)
          <String, Object?>{
            'personId': candidate.id,
            'name': candidate.name,
            'revision': candidate.revision,
          },
      ],
    };
  }
}
