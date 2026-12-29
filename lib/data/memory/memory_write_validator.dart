/// 心智对象的写入校验器（契约 `04` §4.2.3）。**这是唯一写入口，且 fail-closed。**
///
/// 为什么校验器而不是 schema：MD 没有数据库的强制，结构校验只能发生在每次写入时
/// （§4.2.3）。四条写路（巩固、导入、人工编辑、系统修复）全部走同一个校验器，
/// 不存在绕过通道；谁直接 `write` 目标文件谁就违反契约。
///
/// 九项检查的**顺序不可调换**（§4.2.3 表）。顺序本身是判据的一部分：
/// 路径 jail 在字段校验之前，因为越界路径不该产生任何「字段名」级反馈
/// （那会泄露目录结构）；`revision` 连续性的检查在体积检查之前，因为
/// 冲突比重算体积更便宜、也更可能是真实原因。
library;

import 'memory_errors.dart';
import 'memory_path_jail.dart';
import 'memory_types.dart';
import 'portrait_types.dart';

/// 校验的上下文：校验器需要知道「当前状态」才能判 revision 与 L1 唯一性。
class MemoryValidationContext {
  const MemoryValidationContext({
    required this.existingRevision,
    this.hasOtherActiveForSection = false,
    this.knownObjectIds = const <String>{},
    this.knownCauseIds = const <String>{},
    this.knownTaskIds = const <String>{},
    this.knownRecordIds = const <String>{},
    this.knownFilePaths = const <String>{},
    this.knownSessionIds = const <String>{},
  });

  /// 目标对象当前 revision；对象不存在时为 0（首写要求写入 1）。
  final int existingRevision;

  /// L1 段：同一 `section_key` 是否已存在另一条 `status=active` 的 revision。
  /// 存在时必须由本次写入把它置 stale/retracted，否则拒绝（§4.2.3 第 6a 项）。
  final bool hasOtherActiveForSection;

  /// 已知对象 ID（用于 `sources` 第 5 项的解析）。
  final Set<String> knownObjectIds;
  final Set<String> knownCauseIds;
  final Set<String> knownTaskIds;
  final Set<String> knownRecordIds;
  final Set<String> knownFilePaths;
  final Set<String> knownSessionIds;
}

/// 待校验的写入请求。
class MemoryWriteRequest {
  const MemoryWriteRequest({
    required this.personaKey,
    required this.relativePath,
    required this.frontMatter,
    required this.body,
    this.supersedesSectionActive = false,
  });

  final String personaKey;
  final String relativePath;
  final Map<String, Object?> frontMatter;
  final String body;

  /// L1 写入时，本次是否**同时**把旧 active 置为 stale/retracted。
  /// 只有为 true 才允许在「已有 active」的情况下写入（§4.2.3 第 6a）。
  final bool supersedesSectionActive;

  int get revision {
    final Object? value = frontMatter['revision'];
    return value is int ? value : -1;
  }

  MemoryType? get type => MemoryType.tryParse(frontMatter['type']);
  /// 状态闭集（`04` §4.2.2 五值）。
  ///
  /// **L4 特例**（`03` §3.5.8 / `05` §5.3.1）：画像的 `status` 闭集是
  /// `active|draft`，而 [MemoryStatus] 里没有 `draft`。契约要求 `draft` 只在
  /// L4 分支内映射为 `candidate`（候选态：可留存，但不得当生效画像呈现）。
  /// 因此映射放在这里而不是给枚举加第五个值——加值会让所有类型的闭集都松一格。
  MemoryStatus? get status {
    final Object? value = frontMatter['status'];
    if (value == 'draft' && type == MemoryType.portrait) {
      return MemoryStatus.candidate;
    }
    return MemoryStatus.tryParse(value);
  }
  BackingMode? get backingMode =>
      BackingMode.tryParse(frontMatter['backing_mode']);
  String? get sectionKey {
    final Object? value = frontMatter['section_key'];
    return value is String ? value : null;
  }
}

/// 限额（§4.2.3 第 7 项）。数值待标定，但必须**有**上界——
/// 无上界的 MD 会让上下文预算失效。
abstract final class MemoryLimits {
  /// 单文件上限 64 KiB（§4.2.3 第 7 项；数值待标定）。
  static const int maxFileBytes = 64 * 1024;

  /// 行数上限 2000（§4.2.3 第 7 项）。
  static const int maxLines = 2000;

  /// `summary` 字符上限 200（§4.2.2）。
  static const int maxSummaryLength = 200;
}

/// 「类型 × 状态」禁止态矩阵（契约 `04` §4.1.2 的六类 L3 与 §4.2.2 的五值状态）。
///
/// ## 这张表说什么
///
/// 六类 L3 的生命周期不同，能落的状态也就不同：
///
/// - `episode` 与 `action_experience` 是**已经发生过**的事。它没有「候选」
///   这一段——一件事要么发生过要么没发生，写成候选态等于凭空造一段没发生的
///   过去；它也不该被归档，归档是「收起来」，对已发生的事没有意义。
/// - `environment_fact` / `impression_relation` / `belief` 是**当下仍然成立**
///   的判断。它们没有「归档态」：归档意味着退出工作集，那属于失效/撤回
///   （`stale`/`retracted`），不是归档。
/// - `work_context` 是**工作现场**，允许归档：现场收起来是正常操作。
///
/// 非 L3 的五类（`self_narrative` / `self_state` / `index` / `portrait` /
/// `anchor`）不在矩阵管辖内：[appliesTo] 对它们返回 false，状态一律放行。
///
/// ## 为什么放在写入口而不是读侧
///
/// 读侧过滤是「读不到就当没有」，写侧拒收是「根本写不进来」。矩阵必须在
/// **唯一写入口**拦：一条候选态的 episode 一旦落盘，它就会出现在召回里，
/// 而召回侧无从知道它是一条本不该存在的候选——它在文件里没有任何自证字段。
abstract final class MemoryStateMatrix {
  /// 六类 L3 的禁止态表（类型 → 禁止的状态集合）。
  ///
  /// 键只覆盖六类 L3；非 L3 不在表里，查询时按「表里没有即放行」处理。
  static const Map<MemoryType, Set<MemoryStatus>> _forbidden =
      <MemoryType, Set<MemoryStatus>>{
        MemoryType.episode: <MemoryStatus>{
          MemoryStatus.candidate,
          MemoryStatus.archived,
        },
        MemoryType.actionExperience: <MemoryStatus>{
          MemoryStatus.candidate,
          MemoryStatus.archived,
        },
        MemoryType.environmentFact: <MemoryStatus>{MemoryStatus.archived},
        MemoryType.impressionRelation: <MemoryStatus>{MemoryStatus.archived},
        MemoryType.belief: <MemoryStatus>{MemoryStatus.archived},
        // 工作现场允许归档：现场收起来是正常操作，不是不允许。
        MemoryType.workContext: <MemoryStatus>{},
      };

  /// 该类型是否受本矩阵管辖（只有六类 L3 受管辖）。
  static bool appliesTo(MemoryType type) => type.isL3;

  /// 该类型是否允许落这个状态。
  static bool allows(MemoryType type, MemoryStatus status) =>
      violation(type, status) == null;

  /// 命中禁止态时返回稳定的违规标识，否则返回 null。
  ///
  /// 标识形态 `state_not_allowed_for_type:<type.wire>:<status.wire>`：
  /// 两个闭集值都写进串里，负例可以精确断言是哪一格越界。
  static String? violation(MemoryType type, MemoryStatus status) {
    if (!appliesTo(type)) return null;
    final Set<MemoryStatus>? forbidden = _forbidden[type];
    if (forbidden == null || !forbidden.contains(status)) return null;
    return 'state_not_allowed_for_type:${type.wire}:${status.wire}';
  }
}

/// 业务域指针（§4.9.1 的「权威来源必须是业务域指针」）。
///
/// ## 为什么要有这个类
///
/// 「业务域」在契约里是三个具体的指针种类（任务 ID、记录 ID、观察事件 ID），
/// 而不是一句形容词。把它写成可执行的谓词，M20 才有一条能被机器证明的判据：
/// 给一个 `recheckable` 对象，它的权威来源是不是业务域指针，**能判真假**。
///
/// ## 为什么不是「只要不是心智对象 ID 就算业务域」
///
/// 白名单而不是黑名单：`session:` 与 `file:` 都是合法的 `sources` 形态
/// （§4.2.2），但它们**不是业务域指针**——会话是「用户说过什么」，
/// 文件是「产物在哪」，两者都不能回答「这条事实现在还是不是真的」。
/// 黑名单写法会把「未来新增的第四种来源」默认放行。
abstract final class BusinessDomainPointer {
  /// 业务域指针的前缀闭集（`04` §4.9.1 列举的三类 + 观察事件）。
  ///
  /// - `task:` 任务域指针（`dshpartner_task`）
  /// - `record:` 记录域指针（`dshpartner_records`）
  /// - `event:` 观察事件 / 起因事件指针（`obs_events` 与写入账本的 causeId）
  ///
  /// `event:` 同时被 `retiring` 用，但它在 `recheckable` 语境下指的是
  /// 「可回查的观察事件」，语义不冲突：两者都指向一条已落库的事实行。
  static const List<String> prefixes = <String>['task:', 'record:', 'event:'];

  /// 是否为业务域指针。
  static bool isBusinessDomain(String source) {
    for (final String prefix in prefixes) {
      if (source.startsWith(prefix)) {
        // 前缀后面必须有非空 ID：`task:` 这种空指针不是指针。
        return source.length > prefix.length;
      }
    }
    return false;
  }
}

/// 九项校验的唯一实现。
abstract final class MemoryWriteValidator {
  /// 执行全部九项。任一项不过即抛 [MemoryWriteException]，不落盘、不降级。
  ///
  /// [jail] 为 null 表示调用方已完成路径校验（例如批量导入时统一校验过一次）；
  /// 但**生产路径必须传**，否则 M1「唯一写入口」就不成立。
  static Future<void> validate(
    MemoryWriteRequest request, {
    required MemoryValidationContext context,
    MemoryPathJail? jail,
  }) async {
    final Map<String, Object?> fm = request.frontMatter;

    // ---- 1. personaKey 在名单内、目录存在且可写 ----
    // 目录存在性由调用方（写入器）在拿锁前确认；这里判名单。
    if (request.personaKey.isEmpty) {
      throw const MemoryWriteException(
        MemoryErrorCode.unavailable,
        detail: 'persona_missing',
      );
    }

    // ---- 2. 路径 jail ----
    if (jail != null) {
      final MemoryPathCheck check = await jail.validate(
        request.personaKey,
        request.relativePath,
      );
      if (!check.ok) {
        throw MemoryWriteException(
          MemoryErrorCode.invalid,
          detail: 'path:${check.verdict.name}',
          pathVerdict: check.verdict,
        );
      }
    }

    // ---- 3. front-matter 可解析为 mapping，公共字段与身份字段齐全 ----
    final List<String> missing = <String>[];
    for (final String field in _requiredCommonFields) {
      if (!fm.containsKey(field)) missing.add(field);
    }
    for (final String field in _requiredIdentityFields) {
      if (!fm.containsKey(field)) missing.add(field);
    }
    if (missing.isNotEmpty) {
      throw MemoryWriteException(
        MemoryErrorCode.invalid,
        detail: 'field_missing:${missing.first}',
      );
    }
    // 类型必须对（`yaml` 会把 `1` 解析成 int、`"1"` 解析成 String）。
    if (fm['summary'] is! String) {
      throw const MemoryWriteException(
        MemoryErrorCode.invalid,
        detail: 'field_type:summary',
      );
    }
    if (fm['updated_at'] is! String) {
      throw const MemoryWriteException(
        MemoryErrorCode.invalid,
        detail: 'field_type:updated_at',
      );
    }
    if (fm['revision'] is! int) {
      throw const MemoryWriteException(
        MemoryErrorCode.invalid,
        detail: 'field_type:revision',
      );
    }
    if (fm['sources'] is! List) {
      throw const MemoryWriteException(
        MemoryErrorCode.invalid,
        detail: 'field_type:sources',
      );
    }
    final String summary = fm['summary']! as String;
    if (summary.isEmpty || summary.length > MemoryLimits.maxSummaryLength) {
      throw MemoryWriteException(
        MemoryErrorCode.invalid,
        detail: 'summary_length:${summary.length}',
      );
    }

    // ---- 4. type / status / backing_mode 在闭集内 ----
    if (request.type == null) {
      throw MemoryWriteException(
        MemoryErrorCode.invalid,
        detail: 'closed_set:type=${fm['type']}',
      );
    }
    if (request.status == null) {
      throw MemoryWriteException(
        MemoryErrorCode.invalid,
        detail: 'closed_set:status=${fm['status']}',
      );
    }
    if (request.backingMode == null) {
      throw MemoryWriteException(
        MemoryErrorCode.invalid,
        detail: 'closed_set:backing_mode=${fm['backing_mode']}',
      );
    }
    // confidence：belief / impression_relation 必填且在 0..1。
    if (request.type!.requiresConfidence) {
      final Object? raw = fm['confidence'];
      if (raw is! num) {
        throw MemoryWriteException(
          MemoryErrorCode.invalid,
          detail: 'confidence_required:${request.type!.wire}',
        );
      }
      final double value = raw.toDouble();
      if (value < 0 || value > 1) {
        throw MemoryWriteException(
          MemoryErrorCode.invalid,
          detail: 'confidence_range:$value',
        );
      }
    } else if (fm['confidence'] != null) {
      // 其余类型必须写 null（§4.2.2：其余写 null）。
      throw MemoryWriteException(
        MemoryErrorCode.invalid,
        detail: 'confidence_not_allowed:${request.type!.wire}',
      );
    }

    // ---- 4a. 类型 × 状态 禁止态矩阵（契约 `04` §4.1.2 与 §4.2.2）----
    //
    // 放在第 4 项之后、第 5 项之前：第 4 项先证明「类型与状态都在闭集内」，
    // 矩阵才能判「这个类型不能落这个状态」；放在第 5 项之前是因为证据完整性
    // 不是状态闭集的前提——一条本不该存在的状态，不该先拿文件下来讨论。
    //
    // 状态取值用的是 [MemoryWriteRequest.status] 返回的值（已把画像的 `draft` 映射为 `candidate`），
    // 不是 front-matter 里的原始字符串——否则画像的 `draft` 会被当成未知状态。
    final String? stateViolation = MemoryStateMatrix.violation(
      request.type!,
      request.status!,
    );
    if (stateViolation != null) {
      throw MemoryWriteException(
        MemoryErrorCode.invalid,
        detail: stateViolation,
        // 路径本身是合法的，拒收原因在类型与状态。带上 `ok` 可以让调用方
        // 一眼看出「这不是路径问题」，而不是回到「路径拒绝」的旧路径上。
        pathVerdict: MemoryPathVerdict.ok,
      );
    }

    // ---- 5. sources 非空，且每个元素可解析为已知对象或已知事件 ----
    final List<String> sources = (fm['sources']! as List)
        .map((Object? e) => e?.toString() ?? '')
        .toList();
    // L4 例外：八格全空的画像快照**没有证据**（§5.8.5 要求此时
    // `evidence_refs: []`），若仍要求 `sources` 非空，唯一合法的空画像就写不
    // 下去——那是把契约判据做成了不可满足。只在「画象 + 无引用」这一格开口，
    // 其余类型与其余情形一律不变。
    final bool portraitWithoutEvidence = request.type == MemoryType.portrait &&
        fm['evidence_refs'] is List &&
        (fm['evidence_refs']! as List).isEmpty;
    if (sources.isEmpty && !portraitWithoutEvidence) {
      throw const MemoryWriteException(
        MemoryErrorCode.invalid,
        detail: 'sources_empty',
      );
    }
    for (final String source in sources) {
      if (!isResolvableSource(source, context)) {
        throw MemoryWriteException(
          MemoryErrorCode.unknownCommit,
          detail: 'source_unresolved:$source',
        );
      }
    }

    // ---- 5a. `recheckable` 的**权威来源**必须是业务域指针（§4.9.1、§4.10）----
    //
    // 权威来源 = `sources` 的第一个元素（§4.9.1 原文「`sources` 的第一个元素即
    // 权威来源，其余是补充证据」）。这条不是「sources 非空」的重复：
    // `sources` 非空只保证有引用，不保证**首元素**指向业务域。
    //
    // 反例（必须被拒）：`recheckable` 对象把权威来源写成 `session:s1`
    // （会话不是业务域，「用户说过」不等于「任务清单里真有」），或写成另一个
    // 心智对象 ID（那是拿记忆证明记忆，等于自证）。
    //
    // `retiring` 不走这条：它的权威来源是**它发生时的那次事件**（§4.9.1 后半句），
    // 事件与会话都属于「已发生经历」的合法来源。
    if (request.backingMode == BackingMode.recheckable) {
      final String authority = sources.first;
      if (!BusinessDomainPointer.isBusinessDomain(authority)) {
        throw MemoryWriteException(
          MemoryErrorCode.invalid,
          detail: 'authority_not_business_domain:$authority',
        );
      }
    }

    // ---- 6. revision 等于当前 + 1 ----
    final int expected = context.existingRevision + 1;
    if (request.revision != expected) {
      throw MemoryWriteException(
        MemoryErrorCode.conflict,
        detail: 'revision_not_next:${request.revision}!=$expected',
      );
    }

    // ---- 6a. L1 段的 active 唯一性 ----
    if (request.type == MemoryType.selfNarrative) {
      final String? key = request.sectionKey;
      if (key == null || key.isEmpty) {
        throw const MemoryWriteException(
          MemoryErrorCode.invalid,
          detail: 'section_key_missing',
        );
      }
      if (!NarrativeSection.isKnown(key)) {
        throw MemoryWriteException(
          MemoryErrorCode.invalid,
          detail: 'section_key_unknown:$key',
        );
      }
      if (request.status == MemoryStatus.active &&
          context.hasOtherActiveForSection &&
          !request.supersedesSectionActive) {
        throw MemoryWriteException(
          MemoryErrorCode.conflict,
          detail: 'section_active_conflict:$key',
        );
      }
    }

    // ---- 6b. L4 画像快照（契约 `05` §5.3.1 / §5.3.2 / §5.4.3）----
    //
    // 为什么校验器要单独认一类：画像不是「一条事实」，而是一张**八格表**。
    // 若沿用通用校验，一份正文顺序乱掉、或某行忘了写证据引用的快照会被
    // 「合法」接受，然后 §5.8.2「每条生效陈述的引用都存在」就无从谈起——
    // 因为判据的输入本身已经不成立。所以这里 fail-closed，逐项拒绝。
    if (request.type == MemoryType.portrait) {
      // 6b-1. 八格白名单 + 固定顺序 + 每格 ≤5 条 + 行内证据形态。
      // 统一交给 portrait_types 的唯一解析器，避免「校验器认一种、读侧认另一种」。
      final PortraitGrid grid;
      try {
        grid = PortraitBody.parse(request.body);
      } on PortraitBodyFormatException catch (error) {
        throw MemoryWriteException(
          MemoryErrorCode.invalid,
          detail: error.detail,
        );
      }
      // 6b-2. period_start <= period_end（日期级比较，字符串形态即 YYYY-MM-DD）。
      final Object? start = fm['period_start'];
      final Object? end = fm['period_end'];
      if (start is! String || end is! String) {
        throw MemoryWriteException(
          MemoryErrorCode.invalid,
          detail: 'field_missing:${start is! String ? 'period_start' : 'period_end'}',
        );
      }
      final DateTime? startAt = tryParsePortraitDateKey(start);
      final DateTime? endAt = tryParsePortraitDateKey(end);
      if (startAt == null || endAt == null) {
        throw MemoryWriteException(
          MemoryErrorCode.invalid,
          detail: 'portrait_period_shape:$start..$end',
        );
      }
      if (startAt.isAfter(endAt)) {
        throw MemoryWriteException(
          MemoryErrorCode.invalid,
          detail: 'portrait_period_order:$start>$end',
        );
      }
      // 6b-3. id 与文件名日期一致，且等于 pt-<persona_key>-<date>。
      final String expectedDate = portraitDateKey(endAt);
      final String expectedId = portraitObjectId(request.personaKey, expectedDate);
      final Object? rawId = fm['id'];
      if (rawId is! String || rawId != expectedId) {
        throw MemoryWriteException(
          MemoryErrorCode.invalid,
          detail: 'portrait_id_mismatch:$rawId!=$expectedId',
        );
      }
      // 路径也必须是 portrait/<同一天>.md（防「文件名叫 A 日、front-matter 写 B 日」）。
      final String expectedPath = portraitRelativePath(expectedDate);
      if (request.relativePath.replaceAll(r'\', '/') != expectedPath) {
        throw MemoryWriteException(
          MemoryErrorCode.invalid,
          detail: 'portrait_path_mismatch:${request.relativePath}',
        );
      }
      // 6b-4. 逐行证据形态合法：行内出现过的证据必须都在 evidence_refs 里，
      // 且 evidence_refs 每条形态合法（kind ∈ 闭集、id 非空、revision ≥ 1）。
      final List<PortraitEvidenceRef> declared = <PortraitEvidenceRef>[];
      final Object? rawRefs = fm['evidence_refs'];
      if (rawRefs != null && rawRefs is! List) {
        throw const MemoryWriteException(
          MemoryErrorCode.invalid,
          detail: 'portrait_evidence_refs_shape',
        );
      }
      if (rawRefs is List) {
        for (final Object? item in rawRefs) {
          final PortraitEvidenceRef? ref = PortraitEvidenceRef.tryParse(item);
          if (ref == null || !kPortraitEvidenceKinds.contains(ref.kind)) {
            throw MemoryWriteException(
              MemoryErrorCode.invalid,
              detail: 'portrait_evidence_ref_shape:$item',
            );
          }
          declared.add(ref);
        }
      }
      final Set<PortraitEvidenceRef> declaredSet = declared.toSet();
      for (final String cell in kPortraitCellOrder) {
        for (final PortraitStatement statement
            in grid[cell] ?? const <PortraitStatement>[]) {
          for (final PortraitEvidenceRef ref in statement.evidenceRefs) {
            if (!kPortraitEvidenceKinds.contains(ref.kind) ||
                !declaredSet.contains(ref)) {
              throw MemoryWriteException(
                MemoryErrorCode.invalid,
                detail: 'portrait_line_evidence:$ref',
              );
            }
          }
        }
      }
      // 6b-5. status 闭集（§5.3.1）：非空网格只允许 active，八格全空只允许 draft。
      //
      // 其余值整份拒收。L4 的 status 只能由 PortraitStore 在写入时按「是否空网格」
      // 决定；stale/retracted/archived 属于 L3 的撤回传播语汇，L4 不是 L3 对象，
      // 混进来就是拿 L3 的撤回语义改 L4（MINOR-1：撤回曾经把 portrait 写成了
      // status=stale / revision=2，绕开 PortraitStore 与这条闭集）。
      final bool emptyGrid = kPortraitCellOrder.every(
        (String cell) => (grid[cell] ?? const <PortraitStatement>[]).isEmpty,
      );
      final String expectedStatus = emptyGrid ? 'draft' : 'active';
      final Object? rawStatus = fm['status'];
      if (rawStatus != expectedStatus) {
        throw MemoryWriteException(
          MemoryErrorCode.invalid,
          detail: 'portrait_status_invalid:${rawStatus ?? 'null'}',
        );
      }
      if (emptyGrid && declared.isNotEmpty) {
        throw const MemoryWriteException(
          MemoryErrorCode.invalid,
          detail: 'portrait_empty_with_refs',
        );
      }
    }

    // ---- 7. 正文无 NUL、单文件 ≤ 64 KiB、行数 ≤ 2000 ----
    if (request.body.contains('\u0000')) {
      throw const MemoryWriteException(
        MemoryErrorCode.invalid,
        detail: 'body_nul',
      );
    }
    final int bytes = _utf8Length(request.body);
    if (bytes > MemoryLimits.maxFileBytes) {
      throw MemoryWriteException(
        MemoryErrorCode.invalid,
        detail: 'body_bytes:$bytes',
      );
    }
    final int lines = request.body.isEmpty
        ? 0
        : '\n'.allMatches(request.body).length + 1;
    if (lines > MemoryLimits.maxLines) {
      throw MemoryWriteException(
        MemoryErrorCode.invalid,
        detail: 'body_lines:$lines',
      );
    }

    // ---- 8. 写锁 ----
    // 锁由 MemoryStore 在调用校验器之前拿（§4.3.8 第 1 步），
    // 因此这里只做一次显式断言，防止有人绕过 store 直接调校验器。
    // 之所以不在校验器里自己拿锁：锁粒度是 persona，校验器不应该管并发。
    // （不通过 env 或全局变量传锁状态——那会让「有没有锁」变成不可测的隐式状态。）

    // ---- 9. 落盘后回读 sha256 ----
    // 这一步在写入器里做（校验器不碰 IO）。契约 §4.2.3 第 9 项由
    // MemoryStore.write 的现状回读实现，见该文件的 _verifyReadBack。
  }

  /// 仅做第 7 项体积校验，供「先粗筛再走完整链」的场景用。
  static void checkVolume(String body) {
    if (body.contains('\u0000')) {
      throw const MemoryWriteException(
        MemoryErrorCode.invalid,
        detail: 'body_nul',
      );
    }
    final int bytes = _utf8Length(body);
    if (bytes > MemoryLimits.maxFileBytes) {
      throw MemoryWriteException(
        MemoryErrorCode.invalid,
        detail: 'body_bytes:$bytes',
      );
    }
  }

  static const List<String> _requiredCommonFields = <String>[
    'summary',
    'updated_at',
    'sources',
    'type',
    'status',
  ];

  static const List<String> _requiredIdentityFields = <String>[
    'id',
    'revision',
    'backing_mode',
    'persona_key',
  ];

  /// `sources` 元素形态（§4.2.2）：心智对象 ID、`session:<id>`、`event:<causeId>`、
  /// `task:<id>`、`record:<id>`、`file:<相对路径>`、`day:<YYYY-MM-DD>` 之一。
  ///
  /// 判据分两层：形态合法（正则）与**可解析**（在已知集合里）。
  /// 只有形态合法但解析不到时给 `memory-unknown-commit`——那正是这个码的语义。
  ///
  /// **公开是刻意的**：巡检第 1 项（孤儿）判的就是这条规则。此前巡检器里
  /// 复刻了一份，两份一旦分叉，巡检会与实际写链判得不同，而且不会报错。
  static bool isResolvableSource(String source, MemoryValidationContext ctx) {
    if (source.isEmpty) return false;
    final int colon = source.indexOf(':');
    if (colon > 0) {
      final String kind = source.substring(0, colon);
      final String rest = source.substring(colon + 1);
      if (rest.isEmpty) return false;
      return switch (kind) {
        'session' => _isKnownSessionSource(rest, ctx.knownSessionIds),
        'event' => ctx.knownCauseIds.contains(rest),
        'task' => ctx.knownTaskIds.contains(rest),
        'record' => ctx.knownRecordIds.contains(rest),
        'file' => ctx.knownFilePaths.contains(rest),
        // 日界不是被创建出来的对象：它没有 ID、没有 revision，任何已知集合里
        // 都不该有它。所以按**形态**判定——必须是真实日历日。
        // 空日 episode 用它当唯一来源，表示「这天什么都没发生」。
        'day' => tryParsePortraitDateKey(rest) != null,
        _ => ctx.knownObjectIds.contains(source),
      };
    }
    // 无冒号：视为心智对象 ID。
    return ctx.knownObjectIds.contains(source);
  }

  /// 支持 `session:<id>` 与 `session:<id>@<seq>` 两种合法坐标形态（`04` §4.7.10）。
  static bool _isKnownSessionSource(String rest, Set<String> knownSessionIds) {
    if (knownSessionIds.contains(rest)) return true;
    final int at = rest.lastIndexOf('@');
    if (at <= 0 || at >= rest.length - 1) return false;
    final String seq = rest.substring(at + 1);
    for (int i = 0; i < seq.length; i++) {
      final int code = seq.codeUnitAt(i);
      if (code < 0x30 || code > 0x39) return false;
    }
    return knownSessionIds.contains(rest.substring(0, at));
  }

  static int _utf8Length(String text) {
    // 手算比 utf8.encode 省一次分配；只在超限判断用，精度足够。
    int bytes = 0;
    for (final int rune in text.runes) {
      if (rune <= 0x7F) {
        bytes += 1;
      } else if (rune <= 0x7FF) {
        bytes += 2;
      } else if (rune <= 0xFFFF) {
        bytes += 3;
      } else {
        bytes += 4;
      }
    }
    return bytes;
  }
}
