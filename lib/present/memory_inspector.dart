/// 记忆巡检器：七项检查的唯一实现（契约 09-数据与写链.md §9.8.2/§9.8.3）。
///
/// ## 定位
///
/// 巡检是「只读 + 受限修复」。它有且只有三种允许的写：
/// 1. 第 1 项把确认孤儿标 stale（走 MemoryStore.write，不直接改文件）；
/// 2. 第 3 项补跑画像（走注入的 PortraitBackfillRunner，底层是画像阶段的结转）；
/// 3. 第 6 项崩溃恢复三档（走 MemoryStore.repairOnStartDetailed）。
///
/// 本文件没有任何一处 File.writeAsString 或 File.delete：对象正文只能经写链改，
/// 否则 §9.8.3「不产生业务写」就成了一句口号。
///
/// ## 为什么第 1 项必须拿到业务域上下文（审核 F1）
///
/// 「sources 能否解析」取决于已知 ID 集合。巡检器若凭空构造一个只有心智对象 ID
/// 的上下文，任何指向真实任务/记录/会话的 episode 都会被判成孤儿，然后被标
/// stale——那不是发现异常，那是把用户的记忆改坏。
///
/// 所以：
/// - contextProvider 为空或抛错 → 第 1 项整项记 unjudgeable（码
///   context_unavailable），不标 stale、不改任何文件；
/// - 上下文只从调用方注入（装配在 lib/main.dart），巡检器不猜、不从磁盘反推
///   业务域 ID；
/// - 原则一句话：宁可少报一条孤儿，也不能误标。
///
/// ## 第 1 项的「标 stale」与 sources 校验的冲突（裁定七，备选 A）
///
/// MemoryWriteValidator.validate 逐元素校验 sources，不可解析就抛
/// source_unresolved；而孤儿对象正因为有不可解析 source 才被判孤儿。两者直接
/// 冲突，路径只有一条：标 stale 前先剔除不可解析的 source，只留可解析项。剔除
/// 数量进 journal note（形如 inspector:orphan_source:dropped_ 后接剔除数量）。
///
/// 剔除后为空 → 该对象退化为只报，码 sources_all_unresolved。不许为了凑一条修复
/// 读数去放宽校验器（校验器不在本波白名单内，也不该为此开口）。
///
/// 代价必须写清楚：孤儿对象 front-matter 里那条坏引用被剔除了，历史坏引用只留
/// 在审计行与巡检记录里。
///
/// ## 第 4 项的口径（裁定三，本波按现数据模型定）
///
/// 人物表的 first_seen 是首次出现的 episode ID（不是时间戳），这就是桥：一侧看
/// 它指向的 episode 是否存在，另一侧用 PersonMentionExtractor 对磁盘上的
/// episode 文本重算提及次数。
///
/// 必须承认的边界：episode 正文不是写入时抽取人名的原文（任务来源的原文是任务
/// 标题与内容，正文只存标题与时间），所以重算值可能小于表里的 mention_count。
/// 因此本项的不变式是单向的：
/// - 重算值大于表值 → 树里确实有表里没记的提及，判 violation；
/// - 重算值小于表值 → 差额可由「原文未留存」解释，判 unjudgeable（如实说判不了，
///   而不是硬判一条不一致）；
/// - 无法桥接（first_seen 为空）→ unjudgeable。
///
/// 本项只报不修：人物表不在本波修复范围内。
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../business/logical_day.dart';
import '../data/memory/date_range.dart';
import '../data/memory/memory_document.dart';
import '../data/memory/memory_errors.dart';
import '../data/memory/memory_path_jail.dart';
import '../data/memory/memory_store.dart';
import '../data/memory/memory_types.dart';
import '../data/memory/memory_write_validator.dart';
import '../data/memory/person_table.dart';
import '../data/memory/portrait_store.dart';
import '../data/memory/portrait_types.dart';
import '../partner/write_permissions.dart';
import '../worker/person_mention_extractor.dart';
import 'inspector_record.dart';

/// 七项检查的 ID，顺序即契约 §9.8.2 表格顺序（字面量固定，改名等于改契约）。
const List<String> kInspectorCheckIds = <String>[
  'orphan_source',
  'l1_active_count',
  'portrait_gap',
  'person_mismatch',
  'whitelist_violation',
  'snapshot_mismatch',
  'section_key_unknown',
];

/// 每日档只跑第 1/5/6 项（§9.8.3 的节奏表）。
const List<String> kDailyCheckIds = <String>[
  'orphan_source',
  'whitelist_violation',
  'snapshot_mismatch',
];

/// 每周档跑全部七项，顺序与 kInspectorCheckIds 一致。
const List<String> kWeeklyCheckIds = kInspectorCheckIds;

/// 项名（进记录头，不参与机器判定）。
const Map<String, String> kInspectorCheckTitles = <String, String>{
  'orphan_source': '孤儿对象：sources 逐个可解析',
  'l1_active_count': 'L1 段 active 数量',
  'portrait_gap': 'L4 画像快照断档',
  'person_mismatch': '人物表与经历提及一致',
  'whitelist_violation': 'persona 目录白名单越界',
  'snapshot_mismatch': '版本快照与 journal 一致',
  'section_key_unknown': '段级状态表越界',
};

/// 第 1/4/7 项扫描的对象域：七个目录型区域。
///
/// 排除三类：
/// - journal：它是账本不是对象；
/// - portrait：画像有独立写入口与独立证据规则（由第 3 项与第 6 项覆盖）；
/// - 顶层三文件（SOUL.md / MEMORY.md / self_state.md）：它们不是「靠 sources
///   指向别处」的证据型对象，拿对象规则套会制造噪声。
///
/// 排除是有意的窄口径：宁可少报，也不拿不适用的规则去改人格资产。
const List<MemoryArea> kInspectorObjectAreas = <MemoryArea>[
  MemoryArea.selfNarrative,
  MemoryArea.episodes,
  MemoryArea.impressions,
  MemoryArea.beliefs,
  MemoryArea.workContext,
  MemoryArea.environmentFacts,
  MemoryArea.actionExperience,
];

/// 补跑一天的画像（实现落在装配层，底层复用画像阶段的结转）。
///
/// 抽成接口而不是直接调画像阶段：巡检器只需要「补一天、告诉我成没成」，具体怎么
/// 结转不属于巡检的职责；接口也让单测能注入失败，验证「失败不写今天」。
abstract class PortraitBackfillRunner {
  /// 补 day 当天的那份画像。返回是否真的写下去了。
  Future<PortraitBackfillOutcome> backfillDay(DateTime day);
}

/// 一次补跑的结果（只带稳定码，不带异常串与正文）。
class PortraitBackfillOutcome {
  const PortraitBackfillOutcome({
    required this.written,
    this.code = '',
    this.reason = '',
  });

  final bool written;

  /// 稳定码（例如 carried、carried_chain_exceeded、write-rejected）。
  final String code;

  /// 人读原因（写进巡检记录时只取稳定码，不取这里）。
  final String reason;
}

/// 七项检查的执行者。
///
/// 依赖全部构造注入（不做全局单例）：这样单测能用一个临时 persona 根跑完全部
/// 七项，而不必起数据库或模拟器。
class MemoryInspector {
  MemoryInspector({
    required this.personaKey,
    required this.store,
    required this.personaDir,
    required this.personTable,
    required this.portraitStore,
    this.backfill,
    this.contextProvider,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final String personaKey;
  final MemoryStore store;

  /// persona 根目录（白名单扫描的第 5 项要它）。
  final Directory personaDir;

  final PersonTable personTable;
  final PortraitStore portraitStore;

  /// 第 3 项的补跑执行者；为空时该项记 unjudgeable。
  final PortraitBackfillRunner? backfill;

  /// 第 1 项的业务域上下文来源（审核 F1）；为空或抛错时该项记 unjudgeable。
  final Future<MemoryValidationContextExtra> Function()? contextProvider;

  final DateTime Function() _clock;

  /// 跑一轮：按范围选检查项，逐项执行。
  ///
  /// 单项异常不外抛：一项炸了不该让整轮没有记录（记录本身就是巡检的产物）。
  /// 失败项记 failed + 稳定码，其余项照跑。
  Future<InspectorRecord> run({
    required InspectorScope scope,
    required String dateKey,
  }) async {
    final DateTime startedAt = _clock();
    final List<String> ids = scope == InspectorScope.daily
        ? kDailyCheckIds
        : kWeeklyCheckIds;
    final List<InspectorCheckResult> checks = <InspectorCheckResult>[];
    for (final String id in ids) {
      checks.add(await _runOne(id));
    }
    return InspectorRecord(
      personaKey: personaKey,
      dateKey: dateKey,
      scope: scope,
      startedAt: startedAt,
      finishedAt: _clock(),
      checks: checks,
    );
  }

  Future<InspectorCheckResult> _runOne(String id) async {
    try {
      return switch (id) {
        'orphan_source' => await checkOrphanSource(),
        'l1_active_count' => await checkL1ActiveCount(),
        'portrait_gap' => await checkPortraitGap(),
        'person_mismatch' => await checkPersonMismatch(),
        'whitelist_violation' => await checkWhitelistViolation(),
        'snapshot_mismatch' => await checkSnapshotMismatch(),
        'section_key_unknown' => await checkSectionKeyUnknown(),
        _ => _result(
          id,
          verdict: InspectorVerdict.failed,
          findings: <InspectorFinding>[
            InspectorFinding(code: 'unknown_check_id:$id'),
          ],
        ),
      };
    } on Object catch (error) {
      return _result(
        id,
        verdict: InspectorVerdict.failed,
        findings: <InspectorFinding>[
          // 只记类型，不记原始异常串（硬约束：日志无凭据/原始异常）。
          InspectorFinding(code: 'check_failed:${error.runtimeType}'),
        ],
      );
    }
  }

  // ---------------------------------------------------------------------------
  // 第 1 项：孤儿对象
  // ---------------------------------------------------------------------------

  /// 第 1 项：sources 逐个可解析才算有据可查。
  ///
  /// 判定顺序与修复边界写在文件头注释里（F1 与裁定七）。只对目录型对象域生效，
  /// 见 kInspectorObjectAreas。
  Future<InspectorCheckResult> checkOrphanSource() async {
    final List<_ScannedObject> objects = await _scanAreas(
      kInspectorObjectAreas,
    );
    final MemoryValidationContextExtra? base = await _loadContext();
    if (base == null) {
      return _result(
        'orphan_source',
        verdict: InspectorVerdict.unjudgeable,
        findings: const <InspectorFinding>[
          InspectorFinding(code: 'context_unavailable'),
        ],
      );
    }
    final Set<String> discoveredIds = <String>{
      for (final _ScannedObject object in objects)
        if (object.id != null && object.id!.isNotEmpty) object.id!,
    };
    // 对象 ID 以磁盘为准（巡检器自己扫到的那部分必须进上下文，否则所有同层引用
    // 都会解析失败）。业务域 ID 只来自 provider。
    final MemoryValidationContextExtra context = MemoryValidationContextExtra(
      hasOtherActiveForSection: base.hasOtherActiveForSection,
      knownObjectIds: <String>{...base.knownObjectIds, ...discoveredIds},
      knownCauseIds: base.knownCauseIds,
      knownTaskIds: base.knownTaskIds,
      knownRecordIds: base.knownRecordIds,
      knownFilePaths: base.knownFilePaths,
      knownSessionIds: base.knownSessionIds,
    );

    final List<InspectorFinding> findings = <InspectorFinding>[];
    int reported = 0;
    int repaired = 0;

    for (final _ScannedObject object in objects) {
      final MemoryDocument? doc = object.doc;
      if (doc == null) continue; // 解析不出：归第 6 项域，不参与孤儿判定（F3）
      final int revision = doc.revision ?? 0;
      final MemoryValidationContext validationContext = context.toContext(
        revision,
      );

      // 临时合法化拷贝：只把 revision 推到「下一版」，其余字段一字不改，这样
      // 校验器不会因为 revision_not_next 提前拒，而 sources 的真伪照旧被查。
      final Map<String, Object?> probe = Map<String, Object?>.of(
        doc.frontMatter,
      );
      probe['revision'] = revision + 1;

      String rejection = '';
      try {
        await MemoryWriteValidator.validate(
          MemoryWriteRequest(
            personaKey: personaKey,
            relativePath: object.relativePath,
            frontMatter: probe,
            body: doc.body,
          ),
          context: validationContext,
          jail: store.jail,
        );
      } on MemoryWriteException catch (error) {
        rejection = error.detail;
      } on Object {
        rejection = 'validator_threw';
      }

      if (rejection.isEmpty) continue; // 全部通过：不是孤儿
      if (!rejection.startsWith('source_unresolved:')) {
        // 别的拒因进记录但不进孤儿判定：它不是「有坏引用」，是「对象本身不合
        // 规」，修它需要另一套语义（本波不做）。
        findings.add(
          InspectorFinding(
            code: 'validator_rejected:${_token(rejection)}',
            objectId: object.id,
            relativePath: object.relativePath,
          ),
        );
        continue;
      }

      // 确认孤儿：先本地按同一规则算出「哪些还能解析」。
      final List<String> sources = doc.sources ?? const <String>[];
      final List<String> kept = <String>[
        for (final String source in sources)
          if (MemoryWriteValidator.isResolvableSource(source, validationContext))
            source,
      ];
      final int dropped = sources.length - kept.length;
      final String firstKind = _kindOf(
        rejection.substring('source_unresolved:'.length),
      );
      reported += 1;
      findings.add(
        InspectorFinding(
          code: 'orphan_source',
          objectId: object.id,
          relativePath: object.relativePath,
          count: dropped,
        ),
      );
      findings.add(
        InspectorFinding(
          code: 'first_unresolved_kind:$firstKind',
          objectId: object.id,
          relativePath: object.relativePath,
        ),
      );

      if (kept.isEmpty) {
        // 裁定七：剔除后为空 → 只报不修。绝不为了凑读数去放宽校验器。
        findings.add(
          InspectorFinding(
            code: 'sources_all_unresolved',
            objectId: object.id,
            relativePath: object.relativePath,
          ),
        );
        continue;
      }

      final Map<String, Object?> fixed = Map<String, Object?>.of(
        doc.frontMatter,
      );
      fixed['sources'] = kept;
      fixed['revision'] = revision + 1;
      fixed['updated_at'] = _clock().toIso8601String();
      fixed['status'] = MemoryStatus.stale.name;
      try {
        final MemoryWriteResult written = await store.write(
          personaKey: personaKey,
          relativePath: object.relativePath,
          frontMatter: fixed,
          body: doc.body,
          existingRevision: revision,
          extra: context,
          actorKind: 'system',
        );
        // 裁定八：修复只写对象文件那一次，审计另起一行。只写审计行，不碰对象
        // 文件、不建 revision 快照；note 必须以 inspector: 开头，好让读日志的
        // 人分得清「巡检审计」与「崩溃修复」。
        await store.recordInspectionAudit(
          personaKey: personaKey,
          objectId: written.objectId,
          relativePath: object.relativePath,
          revision: written.revision,
          contentHash: written.contentHash,
          note: 'inspector:orphan_source:dropped_$dropped',
        );
        repaired += 1;
      } on MemoryWriteException catch (error) {
        findings.add(
          InspectorFinding(
            code: 'repair_rejected:${_token(error.detail)}',
            objectId: object.id,
            relativePath: object.relativePath,
          ),
        );
      } on Object catch (error) {
        findings.add(
          InspectorFinding(
            code: 'repair_failed:${error.runtimeType}',
            objectId: object.id,
            relativePath: object.relativePath,
          ),
        );
      }
    }

    return _result(
      'orphan_source',
      verdict: reported > 0
          ? InspectorVerdict.violation
          : InspectorVerdict.pass,
      reported: reported,
      repaired: repaired,
      mutated: repaired,
      findings: _sorted(findings),
    );
  }

  // ---------------------------------------------------------------------------
  // 第 2 项：L1 段 active 数量
  // ---------------------------------------------------------------------------

  /// 第 2 项：每个 L1 段必须恰好一条 active。
  ///
  /// 只报不修：L1 是人格层，改它的状态等于改「伙伴是谁」，必须由巩固管线或人工
  /// 提案决定，巡检器没有这个权限。
  Future<InspectorCheckResult> checkL1ActiveCount() async {
    final List<_ScannedObject> objects = await _scanAreas(
      const <MemoryArea>[MemoryArea.selfNarrative],
    );
    final List<InspectorFinding> findings = <InspectorFinding>[];
    int reported = 0;

    final Map<String, List<_ScannedObject>> bySection =
        <String, List<_ScannedObject>>{};
    final List<NarrativeSegmentState> states = <NarrativeSegmentState>[];
    for (final _ScannedObject object in objects) {
      final MemoryDocument? doc = object.doc;
      if (doc == null) {
        findings.add(
          InspectorFinding(
            code: 'l1_unparsable',
            relativePath: object.relativePath,
          ),
        );
        reported += 1;
        continue;
      }
      final String? section = doc.sectionKey;
      if (section == null || section.isEmpty) continue; // 归第 8 项
      if (!NarrativeSection.isKnown(section)) continue; // 归第 8 项
      final String status = doc.status?.name ?? '';
      final String objectId = doc.id ?? object.relativePath;
      bySection.putIfAbsent(section, () => <_ScannedObject>[]).add(object);
      states.add(
        NarrativeSegmentState(
          sectionKey: section,
          objectId: objectId,
          status: status,
        ),
      );
    }

    // 复用段级状态表：它在重建时就会把「同一段两条 active」按字典序收敛成一条，
    // 所以「表里的 active」与「磁盘上的 active」不一致本身即重复信号。
    final NarrativeSectionIndex index = NarrativeSectionIndex()
      ..rebuild(personaKey, states);

    final List<String> sections = bySection.keys.toList()..sort();
    for (final String section in sections) {
      final List<_ScannedObject> group = bySection[section]!;
      final List<_ScannedObject> active = <_ScannedObject>[
        for (final _ScannedObject object in group)
          if ((object.doc?.status?.name ?? '') == 'active') object,
      ];
      if (active.isEmpty) {
        findings.add(
          InspectorFinding(
            code: 'l1_no_active',
            objectId: group.first.doc?.id,
            relativePath: group.first.relativePath,
            count: group.length,
          ),
        );
        reported += 1;
        continue;
      }
      if (active.length > 1) {
        active.sort(
          (_ScannedObject a, _ScannedObject b) =>
              (a.doc?.id ?? '').compareTo(b.doc?.id ?? ''),
        );
        findings.add(
          InspectorFinding(
            code: 'l1_duplicate_active',
            objectId: active[1].doc?.id,
            relativePath: active[1].relativePath,
            count: active.length,
          ),
        );
        reported += 1;
        continue;
      }
      // 交叉核对：重建后的索引必须认这一条为该段的 active。不一致说明建表路径与
      // 磁盘分叉，记一条（fail-closed，不当作通过）。
      final String? indexed = index.activeObjectId(personaKey, section);
      if (indexed != active.first.doc?.id) {
        findings.add(
          InspectorFinding(
            code: 'l1_index_mismatch',
            objectId: active.first.doc?.id,
            relativePath: active.first.relativePath,
          ),
        );
        reported += 1;
      }
    }

    return _result(
      'l1_active_count',
      verdict: reported > 0
          ? InspectorVerdict.violation
          : InspectorVerdict.pass,
      reported: reported,
      findings: _sorted(findings),
    );
  }

  // ---------------------------------------------------------------------------
  // 第 3 项：L4 画像快照断档
  // ---------------------------------------------------------------------------

  /// 第 3 项：首份快照日期到「今天前一天」必须每天一份。
  ///
  /// 修复 = 逐日从旧到新补跑（F4）：某天没有证据就走结转，正文逐字复制上一份；
  /// 禁跳日、禁并日。今天缺失只记 today_pending，不补跑（今天的快照由正常日
  /// rollup 在当天稍晚产出，巡检不该抢它的活）。
  Future<InspectorCheckResult> checkPortraitGap() async {
    final DateTime now = _clock();
    final DateTime todayLogical = LogicalDay.logicalTodayAt(now);
    // 上界必须是「明天」而不是 todayLogical：`DateRange` 左闭右开，给 todayLogical
    // 会把今天排除在 existing 外，导致 todayMissing 恒真；遍历历史断档仍停在 todayLogical。
    final DateTime tomorrowLogical = DateTime(
      todayLogical.year,
      todayLogical.month,
      todayLogical.day + 1,
    );
    final List<DateTime> existing = await portraitStore.list(
      DateRange(DateTime(2000, 1, 1), tomorrowLogical),
    );
    final Set<String> present = <String>{
      for (final DateTime day in existing) portraitDateKey(day),
    };
    final String todayKey = portraitDateKey(todayLogical);
    final bool todayMissing = !present.contains(todayKey);

    final List<InspectorFinding> findings = <InspectorFinding>[];
    if (todayMissing) {
      findings.add(
        InspectorFinding(
          code: 'today_pending',
          relativePath: portraitRelativePath(todayKey),
        ),
      );
    }

    if (existing.isEmpty) {
      // 从没生成过快照：没有「首份日期」，断档窗口无从定义。
      return _result(
        'portrait_gap',
        verdict: InspectorVerdict.pass,
        findings: _sorted(findings),
      );
    }

    final List<DateTime> missing = <DateTime>[];
    for (
      DateTime day = existing.first;
      day.isBefore(todayLogical);
      day = DateTime(day.year, day.month, day.day + 1)
    ) {
      if (!present.contains(portraitDateKey(day))) missing.add(day);
    }

    for (final DateTime day in missing) {
      findings.add(
        InspectorFinding(
          code: 'portrait_gap',
          relativePath: portraitRelativePath(portraitDateKey(day)),
          count: 1,
        ),
      );
    }
    if (missing.isEmpty) {
      return _result(
        'portrait_gap',
        verdict: InspectorVerdict.pass,
        findings: _sorted(findings),
      );
    }

    final PortraitBackfillRunner? runner = backfill;
    if (runner == null) {
      findings.add(const InspectorFinding(code: 'backfill_unavailable'));
      return _result(
        'portrait_gap',
        verdict: InspectorVerdict.unjudgeable,
        reported: missing.length,
        findings: _sorted(findings),
      );
    }

    int repaired = 0;
    bool failed = false;
    for (final DateTime day in missing) {
      if (failed) break; // 断一天就停：后面的结转链已经不可信
      try {
        final PortraitBackfillOutcome outcome = await runner.backfillDay(day);
        if (outcome.written) {
          repaired += 1;
        } else {
          failed = true;
          findings.add(
            InspectorFinding(
              code: 'portrait_backfill_failed:${_token(outcome.code)}',
              relativePath: portraitRelativePath(portraitDateKey(day)),
              count: 1,
            ),
          );
        }
      } on Object catch (error) {
        failed = true;
        findings.add(
          InspectorFinding(
            code: 'portrait_backfill_failed:${error.runtimeType}',
            relativePath: portraitRelativePath(portraitDateKey(day)),
            count: 1,
          ),
        );
      }
    }

    return _result(
      'portrait_gap',
      verdict: InspectorVerdict.violation,
      reported: missing.length,
      repaired: repaired,
      mutated: repaired,
      findings: _sorted(findings),
    );
  }

  // ---------------------------------------------------------------------------
  // 第 4 项：人物表与经历提及
  // ---------------------------------------------------------------------------

  /// 第 4 项：人物表与经历提及的一致性（口径见文件头注释）。只报不修。
  Future<InspectorCheckResult> checkPersonMismatch() async {
    final List<PersonRow> persons = await personTable.list(
      personaKey,
      limit: 1000,
    );
    final List<_ScannedObject> episodes = await _scanAreas(
      const <MemoryArea>[MemoryArea.episodes],
    );

    final Set<String> episodeIds = <String>{};
    final Map<String, int> episodesByPersonName = <String, int>{};
    for (final _ScannedObject episode in episodes) {
      final MemoryDocument? doc = episode.doc;
      if (doc == null) continue;
      if (doc.id != null && doc.id!.isNotEmpty) episodeIds.add(doc.id!);
      final String text = '${doc.summary ?? ''}\n${doc.body}';
      final List<PersonDraft> drafts = PersonMentionExtractor.extract(
        text: text,
      );
      final Set<String> names = <String>{
        for (final PersonDraft draft in drafts) draft.name,
      };
      for (final String name in names) {
        episodesByPersonName[name] = (episodesByPersonName[name] ?? 0) + 1;
      }
    }

    final List<InspectorFinding> findings = <InspectorFinding>[];
    int reported = 0;

    final Set<String> knownNames = <String>{
      for (final PersonRow person in persons) person.name,
    };
    final List<String> missingRows = episodesByPersonName.keys
        .where((String name) => !knownNames.contains(name))
        .toList()
      ..sort();

    if (persons.isEmpty && missingRows.isNotEmpty) {
      // 表里一个人都没有，而经历里能抽出人：无法区分「新装未迁移」与「写入
      // 丢了」，这种时候判不了就如实记判不了。
      return _result(
        'person_mismatch',
        verdict: InspectorVerdict.unjudgeable,
        reported: missingRows.length,
        findings: const <InspectorFinding>[
          InspectorFinding(code: 'person_table_empty'),
        ],
      );
    }

    persons.sort((PersonRow a, PersonRow b) => a.id.compareTo(b.id));
    for (final PersonRow person in persons) {
      final String firstSeen = person.firstSeen;
      if (firstSeen.isEmpty) {
        findings.add(
          InspectorFinding(
            code: 'person_first_seen_absent',
            objectId: person.id,
          ),
        );
        reported += 1;
        continue;
      }
      if (!episodeIds.contains(firstSeen)) {
        findings.add(
          InspectorFinding(
            code: 'person_first_seen_missing',
            objectId: person.id,
            count: 1,
          ),
        );
        reported += 1;
        continue;
      }
      final int recounted = episodesByPersonName[person.name] ?? 0;
      if (recounted > person.mentionCount) {
        findings.add(
          InspectorFinding(
            code: 'person_mention_count_lower',
            objectId: person.id,
            count: recounted - person.mentionCount,
          ),
        );
        reported += 1;
      } else if (recounted < person.mentionCount) {
        findings.add(
          InspectorFinding(
            code: 'person_mention_count_untraceable',
            objectId: person.id,
            count: person.mentionCount - recounted,
          ),
        );
        reported += 1;
      }
    }

    if (missingRows.isNotEmpty) {
      // 不写人名：记录里出现人名等于把用户数据带出私有域（F8）。
      findings.add(
        InspectorFinding(
          code: 'person_mention_missing_row',
          count: missingRows.length,
        ),
      );
      reported += missingRows.length;
    }

    final bool anyViolation = findings.any(
      (InspectorFinding f) =>
          f.code.startsWith('person_first_seen_missing') ||
          f.code.startsWith('person_mention_count_lower') ||
          f.code == 'person_mention_missing_row',
    );
    final InspectorVerdict verdict = anyViolation
        ? InspectorVerdict.violation
        : (findings.isEmpty
              ? InspectorVerdict.pass
              : InspectorVerdict.unjudgeable);
    return _result(
      'person_mismatch',
      verdict: verdict,
      reported: reported,
      findings: _sorted(findings),
    );
  }

  // ---------------------------------------------------------------------------
  // 第 5 项：白名单越界
  // ---------------------------------------------------------------------------

  /// 第 5 项：persona 目录顶层与 journal 子项的白名单（§9.7.2）。
  ///
  /// 本波只报不处置（裁定二）：.trash 尚未实现、路径 jail 拒点开头段，自动移回
  /// 回收站在当前实现里无处可移。文件一字节不动。
  Future<InspectorCheckResult> checkWhitelistViolation() async {
    if (!await personaDir.exists()) {
      return _result(
        'whitelist_violation',
        verdict: InspectorVerdict.unjudgeable,
        findings: const <InspectorFinding>[
          InspectorFinding(code: 'persona_dir_missing'),
        ],
      );
    }
    final List<String> violations = MemoryWhitelist.scanViolations(personaDir);
    final List<InspectorFinding> findings = <InspectorFinding>[
      for (final String name in violations)
        InspectorFinding(code: 'whitelist_violation', relativePath: name),
    ];
    return _result(
      'whitelist_violation',
      verdict: violations.isEmpty
          ? InspectorVerdict.pass
          : InspectorVerdict.violation,
      reported: violations.length,
      findings: _sorted(findings),
    );
  }

  // ---------------------------------------------------------------------------
  // 第 6 项：版本快照与 journal
  // ---------------------------------------------------------------------------

  /// 第 6 项：journal 最后一条 hash 必须等于磁盘 sha256（完整 64 位）。
  ///
  /// 不一致就走三档恢复（§9.4.4）：修复后回读修复后正文重算哈希，否则下次启动
  /// 会再回退一次，system_repair 会无限增长。
  Future<InspectorCheckResult> checkSnapshotMismatch() async {
    final List<_ScannedObject> objects = await _scanAllAreas();
    final List<JournalEvent> events = await store.readJournal(personaKey);
    final Map<String, String> lastHashByPath = <String, String>{};
    for (final JournalEvent event in events) {
      if (event.path.isEmpty || event.afterHash.isEmpty) continue;
      lastHashByPath[event.path] = event.afterHash;
    }

    final List<String> mismatched = <String>[];
    for (final _ScannedObject object in objects) {
      final String? recorded = lastHashByPath[object.relativePath];
      if (recorded == null) continue; // 账本里没有它：无从比对，不当作不一致
      if (_sha256(object.raw) != recorded) mismatched.add(object.relativePath);
    }

    if (objects.isNotEmpty && lastHashByPath.isEmpty) {
      return _result(
        'snapshot_mismatch',
        verdict: InspectorVerdict.unjudgeable,
        findings: const <InspectorFinding>[
          InspectorFinding(code: 'journal_absent'),
        ],
      );
    }
    if (mismatched.isEmpty) {
      return _result('snapshot_mismatch', verdict: InspectorVerdict.pass);
    }

    mismatched.sort();
    final MemoryRepairReport report = await store.repairOnStartDetailed(
      personaKey,
      mismatched,
    );
    final List<InspectorFinding> findings = <InspectorFinding>[
      for (final MemoryRepairOutcome outcome in report.outcomes)
        InspectorFinding(
          code: outcome.tier.wire,
          objectId: outcome.objectId,
          relativePath: outcome.relativePath,
          count: 1,
        ),
    ];

    // 回读复验：修复报告说 hash 是多少，磁盘就必须是多少。
    for (final MemoryRepairOutcome outcome in report.outcomes) {
      final String? raw = await store.readRaw(personaKey, outcome.relativePath);
      final String current = raw == null ? _sha256('') : _sha256(raw);
      if (current != outcome.hashAfter) {
        findings.add(
          InspectorFinding(
            code: 'repair_readback_mismatch',
            objectId: outcome.objectId,
            relativePath: outcome.relativePath,
          ),
        );
      }
    }

    // repaired 保留原语义（报告给了几条就记几条）；mutated 只数真写盘的档位，
    // kept_unsnapshotted 只补审计行，对象文件一个字节都没动。
    final int mutated = report.outcomes.fold<int>(
      0,
      (int sum, MemoryRepairOutcome outcome) =>
          sum +
          (outcome.tier == MemoryRepairTier.restoredFromSnapshot ||
                  outcome.tier == MemoryRepairTier.quarantinedCorrupt
              ? 1
              : 0),
    );
    return _result(
      'snapshot_mismatch',
      verdict: InspectorVerdict.violation,
      reported: mismatched.length,
      repaired: report.outcomes.length,
      mutated: mutated,
      findings: _sorted(findings),
    );
  }

  // ---------------------------------------------------------------------------
  // 第 7 项：段级状态表越界
  // ---------------------------------------------------------------------------

  /// 第 7 项：self_narrative/ 的 section_key 必须在闭集内。
  ///
  /// 只报不修（段级状态表越界是人格结构被改坏的信号，必须人工看）。
  Future<InspectorCheckResult> checkSectionKeyUnknown() async {
    final List<_ScannedObject> objects = await _scanAreas(
      const <MemoryArea>[MemoryArea.selfNarrative],
    );
    final List<InspectorFinding> findings = <InspectorFinding>[];
    int reported = 0;
    for (final _ScannedObject object in objects) {
      final MemoryDocument? doc = object.doc;
      if (doc == null) continue;
      final String? section = doc.sectionKey;
      if (section == null || section.isEmpty) {
        findings.add(
          InspectorFinding(
            code: 'section_key_missing',
            objectId: doc.id,
            relativePath: object.relativePath,
          ),
        );
        reported += 1;
        continue;
      }
      if (!NarrativeSection.isKnown(section)) {
        findings.add(
          InspectorFinding(
            code: 'section_key_unknown',
            objectId: doc.id,
            relativePath: object.relativePath,
            count: 1,
          ),
        );
        reported += 1;
      }
    }
    return _result(
      'section_key_unknown',
      verdict: reported > 0
          ? InspectorVerdict.violation
          : InspectorVerdict.pass,
      reported: reported,
      findings: _sorted(findings),
    );
  }

  // ---------------------------------------------------------------------------
  // 内部工具
  // ---------------------------------------------------------------------------

  Future<MemoryValidationContextExtra?> _loadContext() async {
    final Future<MemoryValidationContextExtra> Function()? provider =
        contextProvider;
    if (provider == null) return null;
    try {
      return await provider();
    } on Object {
      return null;
    }
  }

  /// 扫指定区域的对象（传进文件型区域时用路径本身）。
  Future<List<_ScannedObject>> _scanAreas(List<MemoryArea> areas) async {
    final List<_ScannedObject> out = <_ScannedObject>[];
    for (final MemoryArea area in areas) {
      final List<String> paths = area.isFile
          ? <String>[area.segment]
          : await store.listArea(personaKey, area);
      for (final String relativePath in paths) {
        final _ScannedObject? object = await _readObject(relativePath);
        if (object != null) out.add(object);
      }
    }
    out.sort(
      (_ScannedObject a, _ScannedObject b) =>
          a.relativePath.compareTo(b.relativePath),
    );
    return out;
  }

  /// 扫全部有账本的对象（含顶层文件与画像，排除 journal 自身）。
  Future<List<_ScannedObject>> _scanAllAreas() async {
    final List<MemoryArea> areas = <MemoryArea>[
      for (final MemoryArea area in MemoryArea.values)
        if (area != MemoryArea.journal) area,
    ];
    return _scanAreas(areas);
  }

  Future<_ScannedObject?> _readObject(String relativePath) async {
    String? raw;
    try {
      raw = await store.readRaw(personaKey, relativePath);
    } on Object {
      raw = null;
    }
    if (raw == null) return null;
    final MemoryDocument? doc = MemoryDocument.tryParse(raw);
    return _ScannedObject(
      relativePath: relativePath,
      raw: raw,
      doc: doc,
      id: doc?.id,
    );
  }

  /// 稳定码字符集：只有两段都完全由这些字符组成时，才保留第二段。
  static final RegExp _stableCodePattern = RegExp(r'^[a-z0-9_-]+$');

  /// 从 detail 取稳定码：两段都符合稳定码字符集时保留冒号后的第二段，
  /// 否则退回只留第一段——引用值（路径、ID、异常类名）仍不进记录。
  static String _token(String detail) {
    if (detail.isEmpty) return 'unknown';
    final int colon = detail.indexOf(':');
    final String head = colon < 0 ? detail : detail.substring(0, colon);
    final String first = head.isEmpty ? 'unknown' : head;
    if (colon < 0) return first;
    final String tail = detail.substring(colon + 1);
    final int secondColon = tail.indexOf(':');
    final String second = secondColon < 0 ? tail : tail.substring(0, secondColon);
    if (_stableCodePattern.hasMatch(head) &&
        _stableCodePattern.hasMatch(second)) {
      return '$first:$second';
    }
    return first;
  }

  /// 取引用种类（task/record/file/object），只留种类不留值。
  static String _kindOf(String source) {
    final int colon = source.indexOf(':');
    if (colon <= 0) return 'object';
    final String kind = source.substring(0, colon);
    final StringBuffer buffer = StringBuffer();
    for (final int rune in kind.runes) {
      final bool ok =
          (rune >= 0x61 && rune <= 0x7A) ||
          (rune >= 0x41 && rune <= 0x5A) ||
          (rune >= 0x30 && rune <= 0x39) ||
          rune == 0x5F;
      if (ok) buffer.writeCharCode(rune);
    }
    return buffer.isEmpty ? 'other' : buffer.toString();
  }

  static String _sha256(String content) =>
      sha256.convert(utf8.encode(content)).toString();

  static List<InspectorFinding> _sorted(List<InspectorFinding> input) {
    final List<InspectorFinding> out = List<InspectorFinding>.of(input)
      ..sort((InspectorFinding a, InspectorFinding b) {
        final int byCode = a.code.compareTo(b.code);
        if (byCode != 0) return byCode;
        final int byPath = (a.relativePath ?? '').compareTo(
          b.relativePath ?? '',
        );
        if (byPath != 0) return byPath;
        return (a.objectId ?? '').compareTo(b.objectId ?? '');
      });
    return out;
  }

  InspectorCheckResult _result(
    String id, {
    required InspectorVerdict verdict,
    int reported = 0,
    int repaired = 0,
    int mutated = 0,
    List<InspectorFinding> findings = const <InspectorFinding>[],
  }) {
    return InspectorCheckResult(
      id: id,
      title: kInspectorCheckTitles[id] ?? id,
      verdict: verdict,
      reported: reported,
      repaired: repaired,
      mutated: mutated,
      findings: findings,
    );
  }
}

/// 一个已读出的对象（原文 + 解析结果 + 路径）。
class _ScannedObject {
  const _ScannedObject({
    required this.relativePath,
    required this.raw,
    required this.doc,
    required this.id,
  });

  final String relativePath;
  final String raw;
  final MemoryDocument? doc;
  final String? id;
}
