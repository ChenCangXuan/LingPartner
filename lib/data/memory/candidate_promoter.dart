/// 候选提升器（契约 `04` §4.7.10 B「候选不是结论」与 §4.1.2「两类不设 `candidate`」）。
///
/// **它补的是哪条断链**：抽取器按 §4.7.10 B 把产物一律以 `status: candidate`
/// 落盘，契约原文写的是「由下一轮巩固核验后转 active」。此前没有任何一步做这
/// 件事，抽出来的对象就永远停在 candidate 上——而召回只认 active（§4.8.1 第 2
/// 道过滤），于是用户在对话里看到的是「记了但没记住」。本类是那个缺席的转正
/// 步骤，判据只有「有没有攒够独立证据」，不做语义判断，也不写 L1/L2/L4。
///
/// ## 三条「整条忽略、不计入任何计数」的口径
///
/// 1. **非 L3 类型**（`self_narrative` / `self_state` / `index` / `portrait` /
///    `anchor`）：类型 × 状态矩阵只对六类 L3 生效（§4.1.2 与
///    `memory_write_validator.dart::MemoryStateMatrix.appliesTo`），这五类是
///    「层与载体」不是第七类心智对象；画像草稿（`status: draft`）转正走
///    §5.3.1 的画像写链，与 L3 的候选期不是同一条路。把它们算进来只会让
///    计数看起来有进展而实际什么都没转。
/// 2. **`status != candidate`**：已经是 active / stale / retracted / archived 的
///    对象没有「待转正」这回事。**忽略而不算 skipped** 是幂等的实现前提——
///    同一批连跑两次，第二次只剩「第一次就没攒够证据的那些」还是候选，
///    于是 promoted 归零、skipped 与第一次相同；若把已转正的也算进 skipped，
///    第二次的 skipped 会凭空多出来，调用方就没法用一次比较判断「这轮有没
///    有变化」。
/// 3. 解析不出的原文归 failed 而不是 ignored（见 [promote] 第 3 条）。
///
/// ## 提升条件
///
/// - `episode` / `action_experience`：**无条件提升**。这两类不设候选期
///   （§4.1.2：发生过就是发生过），留在 candidate 本身就是非法态——它是旧写入
///   方或手工编辑留下的盘上事实，而写链矩阵（`MemoryStateMatrix`）从此不再
///   接受这种状态，只能由本类把它抬回 active。
/// - 其余四类：`sources` 的**独立来源数 >= [CandidatePromoter.minIndependentEvidence]**
///   （缺省 2，与 §4.9.4「判断在攒够独立证据之前不许进投影」一致）。
///   不足是 `skipped` 而不是 `failed`：这不是失败，是「还没到时候」，
///   下一轮攒够了自然会转。
library;

import '../../core/logging/app_logger.dart';
import 'memory_document.dart';
import 'memory_errors.dart';
import 'memory_store.dart';
import 'memory_types.dart';

/// 一轮候选提升的合计（三个计数互斥且覆盖全部被处理的对象）。
///
/// 为什么用计数而不是清单：调用方（下一轮巩固）只需要知道「这轮有没有变化、
/// 有没有卡住的东西」，逐条正文与路径属于日志与诊断面，不该塞进这条调用的
/// 返回里——那会让每次巩固都回传一份对象清单。
class CandidatePromotionResult {
  const CandidatePromotionResult({
    required this.promoted,
    required this.failed,
    required this.skipped,
  });

  /// 真的从 candidate 写成了 active 的条数。
  final int promoted;

  /// 读取、解析或写回失败的条数（单条失败不中断整批）。
  final int failed;

  /// 证据还不够、留在 candidate 等下一轮的条数。
  final int skipped;

  @override
  String toString() =>
      'CandidatePromotionResult(promoted=$promoted, failed=$failed, '
      'skipped=$skipped)';
}

/// 候选 → active 的唯一执行者。
///
/// **不自己加锁**：写回只走 [MemoryStore.write]，串行链在 store 里（§4.3.4 的
/// 锁粒度是 persona），本类在外层再包一把锁就会与 store 的锁叠成两套顺序，
/// 两处都要维护「谁是第一」。
///
/// **不另开写路径**：转正必须走同一个校验器与同一条落盘链，否则「写进去的
/// active」与「校验器认可的 active」会分叉。本类只做三件事：挑对象、算证据、
/// 把 status 换成 active 后交给 store。
class CandidatePromoter {
  /// 参数字面固定叫 `store`（派发方按这个名字传），字段却是私有的 `_store`；
  /// Dart 的命名参数不许以下划线开头，`required this._store` 根本写不出来，
  /// 所以只能走初始化列表。`prefer_initializing_formals` 在这处形状上是误报，
  /// 就地忽略而不是改参数名：改名等于改派发契约。
  CandidatePromoter({
    required MemoryStore store,
    DateTime Function()? clock,
    this.minIndependentEvidence = 2,
    this.verifiedSingleSource = false,
  }) : _store = store, // ignore: prefer_initializing_formals
       _clock = clock ?? DateTime.now;

  final MemoryStore _store;

  /// 写入 `updated_at` 用的时钟。测试注入固定时刻，生产跟随系统。
  final DateTime Function() _clock;

  /// 判断类候选转正所需的最少独立来源数（§4.9.4）。
  final int minIndependentEvidence;

  /// 默认是否放行「单源核实」即时晋升（用户当面陈述或工具实测回执）。
  ///
  /// 保持缺省 `false`，未核实推测类候选仍须攒够 [minIndependentEvidence] 条独立来源；
  /// 当单条提交或整批提升显式声明 `verifiedSingleSource == true` 时，
  /// 具备至少一条有效可核查来源即可直接转正为 `active`。
  final bool verifiedSingleSource;

  /// `sources` 里「同一会话」的合并口径前缀。
  static const String _sessionSourcePrefix = 'session:';

  /// 同一主对话长会话内判定为独立跨时段复现的最少轮次间隔。
  ///
  /// 相邻几轮（如 `session:s1` 与 `session:s1@3`）同属一次表达，仍合并计为 1；
  /// 跨越足够轮次（>= 8）或不同日期的复现记为独立出现。
  static const int minSessionTurnSpan = 8;

  /// 高置信度判断类候选安全晋升阈值（`belief` / `impression_relation`）。
  ///
  /// 当 `confidence >= 0.8` 且具备可解析真实来源时允许安全转正；
  /// 低置信度孤立猜测仍留在 `candidate` 等待多源或跨时段复现。
  static const double highConfidencePromotionThreshold = 0.8;

  static final RegExp _dateTokenPattern = RegExp(r'\b(\d{4}-\d{2}-\d{2})\b');
  static final RegExp _colonSeqPattern = RegExp(r':seq=?(\d+)$');

  /// 把某个 persona 下所有攒够证据的候选转成 active。
  ///
  /// 四条执行口径，顺序即判据：
  /// 1. 枚举来源是 [MemoryStore.listObjects]（只看盘上真实存在且解析得出的对象）；
  /// 2. 非 L3 与非 candidate 整条忽略，**不计入任何计数**（理由见库文档）；
  /// 3. candidate 对象先用 [MemoryStore.readRaw] 读原文再
  ///    [MemoryDocument.tryParse] 解析；读不到或解析不出记 `failed` 并继续——
  ///    一条坏文件不该让同批其余候选原地等着；
  /// 4. 写回一律 [MemoryStatus.active]，`revision` 取 `brief.revision + 1`、
  ///    `updated_at` 取 [clock] 的 ISO 8601 UTC 串，`existingRevision` 取
  ///    `brief.revision`，`actorKind` 是 `promoter`、`note` 是
  ///    `promote_candidate`（审计面靠这两个字段认出「谁把它转正的」）。
  ///
  /// **幂等**：同一批连跑两次，第二次 promoted 必为 0（第一次转正的对象已经
  /// 不是 candidate，按第 2 条被忽略），skipped 与第一次相同（剩下的仍是那批
  /// 没攒够证据的）。
  ///
  /// **绝不整批中断**：单条校验不过、revision 冲突、任何异常都只让 `failed`
  /// 加一并继续下一条，异常不向上抛。原因是一次转正跑在巩固轮里，一条卡住的
  /// 对象没有资格让同批几十条候选一起失效——那正是「记了但没记住」的另一种
  /// 形态。
  Future<CandidatePromotionResult> promote(String personaKey) =>
      promoteWithOptions(personaKey);

  /// 带单源核实选项的批量候选晋升入口。
  Future<CandidatePromotionResult> promoteWithOptions(
    String personaKey, {
    bool? verifiedSingleSource,
    Set<String> verifiedObjectIds = const <String>{},
  }) async {
    int promoted = 0;
    int failed = 0;
    int skipped = 0;

    final List<MemoryObjectBrief> briefs;
    try {
      briefs = await _store.listObjects(personaKey);
    } on Object catch (error) {
      // 枚举失败不是「某一条失败」，三档计数里没有它的位置：记成 failed 会
      // 谎报条数，抛出去会让整轮巩固连带失败。留一行稳定日志（不含正文），
      // 返回零变更——「这轮没转正任何东西」本身是事实。
      AppLogger.instance.w(
        '候选提升：枚举失败 persona=$personaKey type=${error.runtimeType}',
        tag: LogTag.db,
      );
      return const CandidatePromotionResult(
        promoted: 0,
        failed: 0,
        skipped: 0,
      );
    }

    // 同批对象 ID 全集：候选用别的 L3 对象 ID 作来源时（§4.2.2 允许），
    // 写回要靠它把来源判成可解析（见 [_contextForRewrite]）。
    final Set<String> knownObjectIds = <String>{
      for (final MemoryObjectBrief brief in briefs)
        if (brief.objectId.isNotEmpty) brief.objectId,
    };

    final bool batchVerified = verifiedSingleSource ?? this.verifiedSingleSource;

    for (final MemoryObjectBrief brief in briefs) {
      final MemoryType? type = MemoryType.tryParse(brief.type);
      // 口径 1：非 L3 整条忽略（画像草稿转正走 §5.3.1 的画像写链）。
      if (type == null || !type.isL3) continue;
      // 口径 2：非候选整条忽略，且不计入 skipped（幂等的实现前提）。
      if (brief.status != MemoryStatus.candidate.wire) continue;

      try {
        final MemoryDocument? doc = await _readDocument(
          personaKey,
          brief.relativePath,
        );
        if (doc == null) {
          failed += 1;
          AppLogger.instance.w(
            '候选提升失败 persona=$personaKey path=${brief.relativePath} '
            'code=raw_missing_or_parse_failed',
            tag: LogTag.db,
          );
          continue;
        }

        final bool itemVerified =
            batchVerified ||
            verifiedObjectIds.contains(brief.objectId) ||
            doc.frontMatter['verified_single_source'] == true ||
            doc.frontMatter['verifiedSingleSource'] == true;
        if (!_hasEnoughEvidence(
          type,
          doc.sources,
          confidence: doc.confidence,
          verifiedSingleSource: itemVerified,
        )) {
          skipped += 1;
          continue;
        }

        await _promoteOne(
          personaKey,
          brief,
          doc,
          knownObjectIds,
          note: itemVerified
              ? 'promote_verified_single_source'
              : 'promote_candidate',
        );
        promoted += 1;
      } on MemoryWriteException catch (error) {
        failed += 1;
        AppLogger.instance.w(
          '候选提升失败 persona=$personaKey path=${brief.relativePath} '
          'code=${error.code.wire}:${error.detail}',
          tag: LogTag.db,
        );
      } on Object catch (error) {
        // 抛到这里的不是写入链的拒绝（它一律折成 MemoryWriteException），
        // 而是渲染/IO 一类的意外。只记运行时类型，不带异常正文。
        failed += 1;
        AppLogger.instance.w(
          '候选提升失败 persona=$personaKey path=${brief.relativePath} '
          'code=${error.runtimeType}',
          tag: LogTag.db,
        );
      }
    }

    return CandidatePromotionResult(
      promoted: promoted,
      failed: failed,
      skipped: skipped,
    );
  }

  /// 对单条候选对象尝试转正（供提交候选或用户当面核实陈述即时触发）。
  ///
  /// 仅当对象存在、属六类 L3、处于 `candidate` 态且满足证据要求
  /// （常规多源或 `verifiedSingleSource == true` 单源核实）时晋升为 `active` 并返回 `true`。
  Future<bool> promoteObject({
    required String personaKey,
    required String relativePath,
    bool verifiedSingleSource = false,
  }) async {
    try {
      final MemoryDocument? doc = await _readDocument(personaKey, relativePath);
      if (doc == null) return false;
      final MemoryType? type = doc.type;
      if (type == null || !type.isL3) return false;
      if (doc.status != MemoryStatus.candidate) return false;
      final bool itemVerified =
          verifiedSingleSource ||
          this.verifiedSingleSource ||
          doc.frontMatter['verified_single_source'] == true ||
          doc.frontMatter['verifiedSingleSource'] == true;
      if (!_hasEnoughEvidence(
        type,
        doc.sources,
        confidence: doc.confidence,
        verifiedSingleSource: itemVerified,
      )) {
        return false;
      }
      final int currentRev = doc.revision ?? 0;
      if (currentRev < 1) return false;
      final MemoryObjectBrief brief = MemoryObjectBrief(
        objectId: doc.id ?? '',
        relativePath: relativePath,
        summary: doc.summary ?? '',
        type: type.wire,
        status: MemoryStatus.candidate.wire,
        updatedAt: DateTime.tryParse(doc.updatedAt ?? ''),
        revision: currentRev,
      );
      await _promoteOne(
        personaKey,
        brief,
        doc,
        <String>{if (brief.objectId.isNotEmpty) brief.objectId},
        note: itemVerified
            ? 'promote_verified_single_source'
            : 'promote_candidate',
      );
      return true;
    } on Object catch (error) {
      AppLogger.instance.w(
        '单条候选提升失败 persona=$personaKey path=$relativePath '
        'type=${error.runtimeType}',
        tag: LogTag.db,
      );
      return false;
    }
  }

  /// 读一条候选的原文并解析；读不到或解析不出返回 null（由调用方记 failed）。
  Future<MemoryDocument?> _readDocument(
    String personaKey,
    String relativePath,
  ) async {
    final String? raw = await _store.readRaw(personaKey, relativePath);
    if (raw == null) return null;
    return MemoryDocument.tryParse(raw);
  }

  /// 写回一条候选：只改三个字段，正文原样带走。
  Future<void> _promoteOne(
    String personaKey,
    MemoryObjectBrief brief,
    MemoryDocument doc,
    Set<String> knownObjectIds, {
    String note = 'promote_candidate',
  }) {
    // front-matter 用副本：原 doc 的字段表可能被 listObjects 的同一个解析结果
    // 复用，就地改会让「读到的状态」与「要写的状态」在同一个对象里打架。
    final Map<String, Object?> frontMatter = Map<String, Object?>.of(
      doc.frontMatter,
    );
    frontMatter['status'] = MemoryStatus.active.wire;
    frontMatter['revision'] = brief.revision + 1;
    frontMatter['updated_at'] = _clock().toUtc().toIso8601String();
    return _store.write(
      personaKey: personaKey,
      relativePath: brief.relativePath,
      frontMatter: frontMatter,
      body: doc.body,
      existingRevision: brief.revision,
      extra: _contextForRewrite(doc, knownObjectIds),
      actorKind: 'promoter',
      note: note,
    );
  }

  /// 这条候选是否已经攒够转正条件。
  ///
  /// - 经历类（§4.1.2）无条件——它们本来就不该有候选期，盘上出现 candidate
  ///   就是非法态，不存在「证据不够就再等等」这种解释；
  /// - 无有效可解析来源（`sources` 为空或全是无效占位）一律拦截，禁止无源晋升；
  /// - 用户当面陈述或工具实测回执（`verifiedSingleSource == true`）：具备至少
  ///   1 条有效可核查来源即可立即转正；
  /// - 独立来源数 >= [minIndependentEvidence]（跨不同会话、跨业务源或长会话跨时段复现）：转正；
  /// - 客观环境事实 / 工作上下文（`environment_fact` / `work_context`）：具备有效可解析来源即可安全转正；
  /// - 高置信度（`confidence >= 0.8`）且具备有效来源的 `belief` / `impression_relation` 允许安全转正；
  ///   低置信度孤立猜测仍停留在 `candidate`。
  bool _hasEnoughEvidence(
    MemoryType type,
    List<String>? sources, {
    double? confidence,
    bool verifiedSingleSource = false,
  }) {
    if (type == MemoryType.episode || type == MemoryType.actionExperience) {
      return true;
    }
    final int independentCount = _independentSourceCount(
      sources ?? const <String>[],
    );
    if (independentCount < 1) return false;
    if (verifiedSingleSource) return true;
    if (independentCount >= minIndependentEvidence) return true;
    if (type == MemoryType.environmentFact || type == MemoryType.workContext) {
      return true;
    }
    if (confidence != null && confidence >= highConfidencePromotionThreshold) {
      return true;
    }
    return false;
  }

  /// 独立来源数（§4.9.4 的证据独立性在 `sources` 这一层的口径）。
  ///
  /// 四步，顺序即判据：
  /// 1. **剔除空串与不可解析来源**（例如空 `session:` 或含空白的非法串）并去重；
  /// 2. **不同会话 ID 各自计为独立来源**（不再把全部 `session:*` 折叠成全局 1）；
  /// 3. **同一长会话内区分日期或轮次区间**：同一 `baseSessionId` 下，相邻轮次
  ///    （间隔 < [minSessionTurnSpan]）合并为 1 条，跨日期或跨轮次区间复现计为多条；
  /// 4. **非会话来源各自独立**（`event:` / `task:` / `record:` / `file:` / `day:` / 对象 ID）。
  int _independentSourceCount(List<String> sources) {
    final Set<String> nonSession = <String>{};
    final Map<String, _SessionSourceBucket> sessionBuckets =
        <String, _SessionSourceBucket>{};

    for (final String raw in sources) {
      final String source = raw.trim();
      if (!_isValidSource(source)) continue;
      if (source.startsWith(_sessionSourcePrefix)) {
        final String rest = source.substring(_sessionSourcePrefix.length);
        final _ParsedSessionSource parsed = _parseSessionSource(rest);
        final _SessionSourceBucket bucket = sessionBuckets.putIfAbsent(
          parsed.baseSessionId,
          _SessionSourceBucket.new,
        );
        if (parsed.dateKey != null) {
          bucket.dates.add(parsed.dateKey!);
        } else if (parsed.seq != null) {
          bucket.seqs.add(parsed.seq!);
        } else {
          bucket.hasBare = true;
        }
        continue;
      }
      nonSession.add(source);
    }

    int sessionCount = 0;
    for (final _SessionSourceBucket bucket in sessionBuckets.values) {
      sessionCount += bucket.independentCount(minSessionTurnSpan);
    }
    return nonSession.length + sessionCount;
  }

  static bool _isValidSource(String source) {
    if (source.isEmpty) return false;
    if (source.contains(RegExp(r'\s'))) return false;
    final int colon = source.indexOf(':');
    if (colon == 0) return false;
    if (colon > 0) {
      final String rest = source.substring(colon + 1);
      return rest.isNotEmpty;
    }
    return true;
  }

  static _ParsedSessionSource _parseSessionSource(String rest) {
    // 形态 1：`partner-main@42`
    final int at = rest.lastIndexOf('@');
    if (at > 0 && at < rest.length - 1) {
      final String base = rest.substring(0, at);
      final String tail = rest.substring(at + 1);
      final int? seq = int.tryParse(tail);
      if (seq != null) {
        return _ParsedSessionSource(baseSessionId: base, seq: seq);
      }
      final RegExpMatch? dateMatch = _dateTokenPattern.firstMatch(tail);
      if (dateMatch != null) {
        return _ParsedSessionSource(
          baseSessionId: base,
          dateKey: dateMatch.group(1),
        );
      }
    }
    // 形态 2：`partner-main:seq42` 或 `partner-main:seq=42`
    final RegExpMatch? seqMatch = _colonSeqPattern.firstMatch(rest);
    if (seqMatch != null && seqMatch.start > 0) {
      final int? seq = int.tryParse(seqMatch.group(1)!);
      if (seq != null) {
        return _ParsedSessionSource(
          baseSessionId: rest.substring(0, seqMatch.start),
          seq: seq,
        );
      }
    }
    // 形态 3：`partner-main:2026-12-05`
    final RegExpMatch? dateMatch = _dateTokenPattern.firstMatch(rest);
    if (dateMatch != null && dateMatch.start > 1 && rest[dateMatch.start - 1] == ':') {
      return _ParsedSessionSource(
        baseSessionId: rest.substring(0, dateMatch.start - 1),
        dateKey: dateMatch.group(1),
      );
    }
    return _ParsedSessionSource(baseSessionId: rest);
  }

  /// 改写一条已有对象时的校验上下文：**只从它自己的 front-matter 与同批对象
  /// ID 播种**。
  ///
  /// 口径与 store 内部的两条改写路径（批量转正 `_contextForDismiss`、遗忘连带
  /// 标记 `_extraForRewriting`）同源，理由也一样：
  ///
  /// **不能传空 extra**。`store.write` 的第 5 项要求 `sources` 每个元素可解析，
  /// 空上下文会把一条来源只写了 `session:s1` 的合法候选整条判成
  /// `memory-unknown-commit`——转正就变成「因为要转正所以只能丢掉」。而这些
  /// 来源在它上一次落盘时已经被同一个校验器接受过（否则它根本到不了盘上），
  /// 本次只改 status / revision / updated_at，不新增引用、不改引用。
  ///
  /// 播种只影响 resolvability，**不放宽任何字段规则**：revision 连续性、
  /// 类型 × 状态矩阵、体积上限照旧逐条判。
  MemoryValidationContextExtra _contextForRewrite(
    MemoryDocument doc,
    Set<String> knownObjectIds,
  ) {
    final Set<String> objectIds = <String>{...knownObjectIds};
    final Set<String> sessionIds = <String>{};
    final Set<String> causeIds = <String>{};
    final Set<String> taskIds = <String>{};
    final Set<String> recordIds = <String>{};
    final Set<String> filePaths = <String>{};
    final String? id = doc.id;
    if (id != null && id.isNotEmpty) objectIds.add(id);
    for (final String source in doc.sources ?? const <String>[]) {
      if (source.isEmpty) continue;
      final int colon = source.indexOf(':');
      if (colon <= 0) {
        // 无冒号即心智对象 ID（校验器同款口径）。
        objectIds.add(source);
        continue;
      }
      final String kind = source.substring(0, colon);
      final String rest = source.substring(colon + 1);
      if (rest.isEmpty) continue;
      switch (kind) {
        case 'session':
          sessionIds.add(rest);
          final int at = rest.lastIndexOf('@');
          if (at > 0) sessionIds.add(rest.substring(0, at));
        case 'event':
          causeIds.add(rest);
        case 'task':
          taskIds.add(rest);
        case 'record':
          recordIds.add(rest);
        case 'file':
          filePaths.add(rest);
        case 'day':
          break; // 日历日形态由校验器自己按日期判，不登记
        default:
          objectIds.add(source); // 未知前缀按对象 ID 处理（与校验器同口径）
      }
    }
    return MemoryValidationContextExtra(
      knownObjectIds: objectIds,
      knownSessionIds: sessionIds,
      knownCauseIds: causeIds,
      knownTaskIds: taskIds,
      knownRecordIds: recordIds,
      knownFilePaths: filePaths,
    );
  }
}

class _ParsedSessionSource {
  const _ParsedSessionSource({
    required this.baseSessionId,
    this.seq,
    this.dateKey,
  });

  final String baseSessionId;
  final int? seq;
  final String? dateKey;
}

class _SessionSourceBucket {
  final Set<int> seqs = <int>{};
  final Set<String> dates = <String>{};
  bool hasBare = false;

  int independentCount(int minSpan) {
    int count = dates.length;
    if (seqs.isNotEmpty) {
      final List<int> sorted = seqs.toList()..sort();
      int anchor = hasBare ? 0 : sorted.first;
      count += 1;
      for (final int seq in sorted) {
        if (seq - anchor >= minSpan) {
          count += 1;
          anchor = seq;
        }
      }
    } else if (hasBare) {
      count += 1;
    }
    return count == 0 ? 1 : count;
  }
}
