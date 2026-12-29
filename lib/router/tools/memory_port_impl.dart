/// T5 记忆读写端口的生产实现（契约 `02` §2.2.2B T5；验收 M 组、RW-23）。
///
/// ## 最硬的一条纪律：**写入只能提交候选**
///
/// [MemoryPort] 上没有 `writeEpisode(...)` 这类直达对象文件的口子，理由在
/// 契约 `04` §4.8.1：心智对象的写入必须经巩固管线（证据独立性检查、
/// 冲突处置、L1 改写阈值）。Router 能做的是**提交候选**，拿到的是
/// **受理凭据**而不是已落库对象。
///
/// 这一点必须在类型上表达出来：[submitMemoryCandidate] 的返回里
/// `accepted` 只表示「已受理」，`objectId` 字段在受理阶段是 null——
/// 把「受理」当成「已写入」会让 Router 向用户报出一个还不存在的事实
/// （「我记住了」→ 用户下次问却查不到）。
///
/// ## 读取走的是 memory_store + 召回排序
///
/// 心智对象是磁盘上的 MD 文件（§4.1），没有数据库索引。所以「搜索记忆」
/// 的实现是：列 area 下的文件 → 解析 front-matter → 用 [RecallEngine]
/// 做相关度 × 时间衰减的排序。**不新写一套打分**：那会让「召回」与
/// 「搜索」两处分数不一致，而用户看到的是同一个「记忆」概念。
library;

import '../../core/partner/persona_keys.dart';
import '../../data/db/databases.dart';
import '../../data/memory/candidate_promoter.dart';
import '../../data/memory/local_day.dart';
import '../../data/memory/memory_document.dart';
import '../../data/memory/memory_errors.dart';
import '../../data/memory/memory_path_jail.dart';
import '../../data/memory/memory_store.dart';
import '../../data/memory/memory_types.dart';
import '../../data/memory/memory_write_validator.dart';
import '../../data/memory/stamped_ids.dart';
import '../../router/recall.dart';
import 'domain_ports.dart';

/// T5 记忆端口的生产实现。
class MemoryPortImpl implements MemoryPort {
  MemoryPortImpl({
    required this.store,
    required this.jail,
    this.personaKey = PartnerPersonaKeys.dafeiyu,
    this.budgetTokens = 1200,
    this.consolidationGeneratorAvailable,
    this.taskDatabase,
    this.recordsDatabase,
    this.obsDatabase,
    Iterable<String>? sharedPersonaKeys,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now,
       _sharedPersonaKeys = sharedPersonaKeys == null
           ? null
           : List<String>.unmodifiable(sharedPersonaKeys);

  /// 巩固候选生成器是否已具备产出能力（W2 装配点注入）。
  ///
  /// **为什么是一个回调而不是直接依赖装配类**：`tools/` 层不该知道
  /// `ConsolidationAssembly` 的存在（两者不是同一层，直接依赖会让
  /// 「工具面」与「巩固管线」耦合，而那正是 §4.8.1「热路径无 L1 写入口」
  /// 要防的一件事）。回调只回答一个是非题，不给出句柄。
  final bool Function()? consolidationGeneratorAvailable;

  /// 任务库：`task:<id>` 来源的真源。**不注入就不查**（退回直塞）。
  ///
  /// 三库都省略时，本类的来源校验与加库之前逐字一致——
  /// 老构造点不用改一行，也不会因为「查不到」被新规则拦下。
  final TaskDatabase? taskDatabase;

  /// 记录域库：`record:<id>` 来源的真源。不注入就不查。
  final RecordsDatabase? recordsDatabase;

  /// 观察库：`event:<segId>` 来源的真源。不注入就不查。
  final ObsDatabase? obsDatabase;

  /// 心智对象写入器（**串行锁在这里**，§4.3.4）。
  final MemoryStore store;

  /// 路径监狱（**对象路径的唯一校验点**，§4.4.1）。
  final MemoryPathJail jail;

  final String personaKey;

  /// 召回预算（一次搜索最多占多少 token）。
  final int budgetTokens;

  final DateTime Function() _clock;
  final List<String>? _sharedPersonaKeys;
  int _candidateSequence = 0;

  /// 允许跨伙伴只读共享检索的客观记忆类型闭集（主观经历/印象/信念严格按伙伴隔离）。
  static const Set<MemoryType> _sharedObjectiveTypes = <MemoryType>{
    MemoryType.workContext,
    MemoryType.environmentFact,
  };

  static const Set<String> _sharedObjectiveSegments = <String>{
    'work_context',
    'environment_facts',
  };

  List<String> _otherSharedPersonas() {
    final Iterable<String> pool =
        _sharedPersonaKeys ?? jail.allowedPersonaKeys;
    return pool
        .where((String k) => k.isNotEmpty && k != personaKey)
        .toSet()
        .toList()
      ..sort();
  }

  // ---------------------------------------------------------------------------
  // 读
  // ---------------------------------------------------------------------------

  @override
  Future<List<DomainRecord>> searchMemory({
    required String query,
    List<String>? types,
    int limit = 8,
    DateTime? now,
  }) async {
    // 类型过滤：**闭集外的类型直接拒绝**，不静默忽略。
    // 静默忽略的后果很具体：模型传 `['memory']`（一个不存在的类型），
    // 过滤被吞掉后它拿到全部对象，于是向用户汇报「我记得 12 件事」——
    // 而那 12 条里有一半是 `anchor` 渲染产物。
    final Set<MemoryType> wanted = <MemoryType>{};
    for (final String raw in types ?? const <String>[]) {
      final MemoryType? type = MemoryType.tryParse(raw);
      if (type == null) throw DomainFailure('bad_argument:types', raw);
      if (!type.isL3) {
        // 只有六类 L3 是心智对象；`self_narrative` / `self_state` /
        // `index` / `anchor` 是层与载体（§4.1.2），不是可搜索对象。
        throw DomainFailure('bad_argument:types:not-l3', raw);
      }
      wanted.add(type);
    }

    final List<MemoryType> scan = wanted.isEmpty
        ? MemoryType.values.where((MemoryType t) => t.isL3).toList()
        : wanted.toList();

    final DateTime at = now ?? _clock();
    final List<RecallCandidate> candidates = <RecallCandidate>[];
    final Set<String> seenObjectNames = <String>{};
    final Map<String, String> sharedOwnerByCandidateId = <String, String>{};
    for (final MemoryType type in scan) {
      for (final String rel in await _pathsOf(personaKey, type)) {
        final RecallCandidate? candidate = await _candidateOf(
          ownerPersonaKey: personaKey,
          type: type,
          relativePath: rel,
          candidateId: rel,
          query: query,
        );
        if (candidate != null) {
          seenObjectNames.add(rel);
          candidates.add(candidate);
        }
      }
    }

    // 跨伙伴只读联合检索其他伙伴已转正（active）的客观环境事实与工作上下文。
    final List<String> otherPersonas = _otherSharedPersonas();
    for (final String otherKey in otherPersonas) {
      for (final MemoryType type in scan) {
        if (!_sharedObjectiveTypes.contains(type)) continue;
        for (final String rel in await _pathsOf(otherKey, type)) {
          if (seenObjectNames.contains(rel)) continue;
          final String sharedId = 'shared:$otherKey/$rel';
          final RecallCandidate? candidate = await _candidateOf(
            ownerPersonaKey: otherKey,
            type: type,
            relativePath: rel,
            candidateId: sharedId,
            query: query,
          );
          if (candidate != null) {
            seenObjectNames.add(rel);
            sharedOwnerByCandidateId[sharedId] = otherKey;
            candidates.add(candidate);
          }
        }
      }
    }

    // **用召回引擎排序**（相关度 × 时间衰减），不另写打分：
    // 「召回」与「搜索」给出的顺序不一致会让用户觉得这套记忆不可信。
    final RecallResult ranked = RecallEngine.rank(
      candidates: candidates,
      now: at,
      budgetTokens: budgetTokens,
      summaryLimit: 240,
    );
    final Iterable<RecallHit> page = ranked.hits.take(limit <= 0 ? 8 : limit);
    return <DomainRecord>[
      for (final RecallHit hit in page)
        <String, Object?>{
          ...hit.toJson(),
          if (sharedOwnerByCandidateId.containsKey(hit.id)) ...<String, Object?>{
            'sourcePersona': sharedOwnerByCandidateId[hit.id],
            'readOnly': true,
          },
        },
    ];
  }

  static const Set<String> _internalFrontMatterKeys = <String>{
    'backing_mode',
    'sources',
    'persona_key',
    'revision',
    'evidence_set_hash',
    'content_sha256',
  };

  static Map<String, Object?> _sanitizeFrontMatterForModel(
    Map<String, Object?> raw,
  ) => <String, Object?>{
    for (final MapEntry<String, Object?> entry in raw.entries)
      if (!_internalFrontMatterKeys.contains(entry.key)) entry.key: entry.value,
  };

  static String _stripRawFrontMatter(String raw) {
    final RegExpMatch? match = RegExp(
      r'^---\r?\n[\s\S]*?\r?\n---\r?\n?',
    ).firstMatch(raw);
    if (match == null) return raw;
    return raw.substring(match.end).trimLeft();
  }

  @override
  Future<DomainRecord?> readMemoryObject(String objectId) async {
    final _MemoryRef? ref = _parseRef(objectId);
    if (ref == null) return null;

    if (ref.explicitOwnerPersona != null) {
      final String ownerKey = ref.explicitOwnerPersona!;
      if (ownerKey != personaKey) {
        if (!_otherSharedPersonas().contains(ownerKey)) return null;
        if (!_isSharedObjectivePath(ref.relativePath)) return null;
      }
      final String? raw = await store.readRaw(ownerKey, ref.relativePath);
      if (raw == null) return null;
      final MemoryDocument? doc = MemoryDocument.tryParse(raw);
      if (doc == null) {
        return <String, Object?>{
          'id': objectId,
          'parseError': 'front-matter-unreadable',
        };
      }
      if (ownerKey != personaKey && doc.status != MemoryStatus.active) {
        return null;
      }
      return <String, Object?>{
        'id': objectId,
        'type': '${doc.frontMatter['type']}',
        'body': doc.body,
        'frontMatter': _sanitizeFrontMatterForModel(doc.frontMatter),
        if (ownerKey != personaKey) ...<String, Object?>{
          'sourcePersona': ownerKey,
          'readOnly': true,
        },
      };
    }

    final String? raw = await store.readRaw(personaKey, ref.relativePath);
    if (raw != null) {
      final MemoryDocument? doc = MemoryDocument.tryParse(raw);
      if (doc == null) {
        // 解析失败**不抛**：一份损坏的 MD 不该让整次读失败，
        // 但也不能假装它不存在——返回带稳定原因的投影。
        return <String, Object?>{
          'id': objectId,
          'parseError': 'front-matter-unreadable',
        };
      }
      return <String, Object?>{
        'id': objectId,
        'type': '${doc.frontMatter['type']}',
        'body': doc.body,
        'frontMatter': _sanitizeFrontMatterForModel(doc.frontMatter),
      };
    }

    // 仅客观共享目录（environment_facts / work_context）允许只读回查其他伙伴的 active 对象。
    if (!_isSharedObjectivePath(ref.relativePath)) return null;
    for (final String otherKey in _otherSharedPersonas()) {
      final String? sharedRaw = await store.readRaw(otherKey, ref.relativePath);
      if (sharedRaw == null) continue;
      final MemoryDocument? doc = MemoryDocument.tryParse(sharedRaw);
      if (doc == null || doc.status != MemoryStatus.active) continue;
      return <String, Object?>{
        'id': objectId,
        'type': '${doc.frontMatter['type']}',
        'body': doc.body,
        'frontMatter': _sanitizeFrontMatterForModel(doc.frontMatter),
        'sourcePersona': otherKey,
        'readOnly': true,
      };
    }
    return null;
  }

  static bool _isSharedObjectivePath(String relativePath) {
    final int slash = relativePath.indexOf('/');
    if (slash <= 0) return false;
    final String segment = relativePath.substring(0, slash);
    return _sharedObjectiveSegments.contains(segment);
  }

  @override
  Future<List<DomainRecord>> readResidentIndex({String? personaKey}) async {
    final String key = personaKey ?? this.personaKey;
    final String? raw = await store.readRaw(key, MemoryArea.memoryIndex.segment);
    if (raw == null) {
      // **没有索引不是错误**：新 persona 的第一天就是没有 MEMORY.md。
      // 返回空列表而不是 `no_port`——那不是「未接」，是「真的还没有」。
      return const <DomainRecord>[];
    }
    final MemoryDocument? doc = MemoryDocument.tryParse(raw);
    return <DomainRecord>[
      <String, Object?>{
        'path': MemoryArea.memoryIndex.segment,
        'body': doc?.body ?? _stripRawFrontMatter(raw),
        if (doc != null)
          'frontMatter': _sanitizeFrontMatterForModel(doc.frontMatter),
      },
    ];
  }

  // ---------------------------------------------------------------------------
  // 写（**只能提交候选**）
  // ---------------------------------------------------------------------------

  @override
  Future<DomainRecord> submitMemoryCandidate({
    required String type,
    required DomainRecord payload,
    required List<String> sources,
    required WriteContext context,
  }) async {
    // W4：候选提交是「新增」，不校验读取。
    context.enforceReadFirst();

    final MemoryType? memoryType = MemoryType.tryParse(type);
    if (memoryType == null) {
      throw DomainFailure('bad_argument:type', type);
    }
    if (!memoryType.isL3) {
      // L1 段与索引**只有巩固管线能写**（`03` §3.3.1）。
      // Router 提交一个 `self_narrative` 候选就是绕过 L1 改写阈值。
      throw DomainFailure('not_submittable:type', type);
    }
    if (sources.isEmpty) {
      // **无来源的断言只能落成 candidate，且不能没有来源**
      // （`consolidation.dart` 的 `ConsolidationEvidenceItem` 要求可核查依据）。
      throw const DomainFailure('missing_argument', 'sources');
    }

    // **落地形态**：经 `MemoryStore.write` 真实落盘为 Markdown 对象文件；
    // 状态由类型 × 状态矩阵决定（candidate 或 active），等待巩固管线核验（`04` §4.7.10）；
    // 当调用方声明 `verifiedSingleSource == true`（用户当面陈述或工具实测回执）时，
    // 落盘后经 `CandidatePromoter.promoteObject` 即时转正为 `active`。
    final DateTime now = _clock();
    final String nowIso = IsoTime.local(now);
    // episode 的幂等键是 (personaKey, period.start)：编号由人格 + 当天起点决定，
    // 序列固定 0，不吃 _candidateSequence；其余五类保持原来的自增序列口径。
    final DateTime localNow = now.toLocal();
    final DateTime periodStart =
        DateTime(localNow.year, localNow.month, localNow.day);
    final String candidateId;
    if (memoryType == MemoryType.episode) {
      candidateId = StampedIds.episodeForPersona(personaKey, periodStart);
    } else {
      _candidateSequence = (_candidateSequence + 1) & 0xFFFF;
      candidateId =
          '${memoryType.prefix}-${StampedIds.timeSorted(now, _candidateSequence)}';
    }
    // 落盘状态由类型 × 状态矩阵决定：episode / action_experience 不接受
    // candidate，直接落 active；其余四类维持 candidate。front-matter 与返回
    // map 共用同一个局部变量，避免两处硬编码漂移。
    final MemoryStatus persistedStatus =
        MemoryStateMatrix.allows(memoryType, MemoryStatus.candidate)
            ? MemoryStatus.candidate
            : MemoryStatus.active;
    final bool verifiedSingleSource =
        payload['verifiedSingleSource'] == true ||
        payload['verified_single_source'] == true;
    final MemoryArea? area = MemoryArea.areaOfType(memoryType);
    if (area == null) {
      throw DomainFailure('not_submittable:type', type);
    }
    final String relativePath = '${area.segment}/$candidateId.md';

    final String bodyText = _candidateBody(payload, fallback: type);
    final String summaryText = _candidateSummary(payload, fallback: bodyText);
    final BackingMode backingMode = _candidateBackingMode(payload, sources);
    final double? confidence = memoryType.requiresConfidence
        ? _parseConfidence(payload['confidence'])
        : null;
    final double salience = _parseSalience(payload['salience']);

    final Map<String, Object?> frontMatter = <String, Object?>{
      'id': candidateId,
      'persona_key': personaKey,
      'type': memoryType.wire,
      'revision': 1,
      'summary': summaryText,
      'created_at': nowIso,
      'updated_at': nowIso,
      'sources': sources,
      'confidence': confidence,
      'status': persistedStatus.wire,
      'backing_mode': backingMode.wire,
      if (memoryType == MemoryType.episode ||
          memoryType == MemoryType.workContext ||
          memoryType == MemoryType.environmentFact ||
          memoryType == MemoryType.actionExperience)
        'occurred_at': nowIso,
      if (memoryType == MemoryType.episode ||
          memoryType == MemoryType.workContext ||
          memoryType == MemoryType.environmentFact ||
          memoryType == MemoryType.actionExperience)
        'salience': salience,
      if (memoryType == MemoryType.episode)
        'period': <String, Object?>{
          'start': IsoTime.local(periodStart),
          'end': _dayIsoEnd(now),
        },
      if (memoryType == MemoryType.impressionRelation)
        'counterparty': _parseCounterparty(payload['counterparty']),
    };

    final MemoryValidationContextExtra extra = await _buildSourceContext(sources);
    try {
      await store.write(
        personaKey: personaKey,
        relativePath: relativePath,
        frontMatter: frontMatter,
        body: bodyText,
        existingRevision: 0,
        extra: extra,
        actorKind: 'partner_candidate',
        note: 'submit_memory_candidate',
      );
    } on MemoryWriteException catch (error) {
      throw DomainFailure(error.code.wire, error.detail);
    }

    MemoryStatus finalStatus = persistedStatus;
    int finalRevision = 1;
    bool promotedImmediately = false;
    if (verifiedSingleSource && persistedStatus == MemoryStatus.candidate) {
      promotedImmediately = await CandidatePromoter(
        store: store,
        clock: _clock,
      ).promoteObject(
        personaKey: personaKey,
        relativePath: relativePath,
        verifiedSingleSource: true,
      );
      if (promotedImmediately) {
        finalStatus = MemoryStatus.active;
        finalRevision = 2;
      }
    }

    final bool pipelineReady = consolidationGeneratorAvailable?.call() ?? false;
    return <String, Object?>{
      'candidateId': candidateId,
      'type': memoryType.wire,
      'path': relativePath,
      'status': finalStatus.wire,
      'revision': finalRevision,
      'accepted': true,
      'persisted': true,
      'consolidationReady': pipelineReady,
      'persistedReason': promotedImmediately
          ? 'verified_single_source_promoted'
          : (pipelineReady
              ? 'candidate_persisted'
              : 'candidate_persisted_consolidation_unavailable'),
      'sourceCount': sources.length,
      'payload': payload,
    };
  }

  static String _candidateBody(DomainRecord payload, {required String fallback}) {
    for (final String key in const <String>['body', 'claim', 'summary', 'title']) {
      final Object? v = payload[key];
      if (v is String && v.trim().isNotEmpty) return v.trim();
    }
    return fallback;
  }

  static String _candidateSummary(
    DomainRecord payload, {
    required String fallback,
  }) {
    String raw = '';
    for (final String key in const <String>['summary', 'claim', 'title']) {
      final Object? v = payload[key];
      if (v is String && v.trim().isNotEmpty) {
        raw = v.trim();
        break;
      }
    }
    if (raw.isEmpty) raw = fallback.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (raw.runes.length > MemoryLimits.maxSummaryLength) {
      throw DomainFailure(
        'bad_argument:summary',
        'summary 超过 ${MemoryLimits.maxSummaryLength} 字上限（当前 ${raw.runes.length} 字），请精简后重新提交',
      );
    }
    return raw;
  }

  static BackingMode _candidateBackingMode(
    DomainRecord payload,
    List<String> sources,
  ) {
    final BackingMode? requested = BackingMode.tryParse(payload['backing_mode']);
    if (requested == BackingMode.recheckable &&
        sources.isNotEmpty &&
        BusinessDomainPointer.isBusinessDomain(sources.first)) {
      return BackingMode.recheckable;
    }
    return BackingMode.retiring;
  }

  static double _parseConfidence(Object? raw) {
    if (raw == null) return 0.7;
    if (raw is! num) {
      throw const DomainFailure(
        'bad_argument:confidence',
        'confidence 必须是 0.0 到 1.0 之间的数字',
      );
    }
    final double value = raw.toDouble();
    if (value.isNaN || value < 0.0 || value > 1.0) {
      throw DomainFailure(
        'bad_argument:confidence',
        'confidence 必须落在 0.0 到 1.0 之间（当前 $value）',
      );
    }
    return value;
  }

  static double _parseSalience(Object? raw) {
    if (raw == null) return 0.5;
    if (raw is! num) {
      throw const DomainFailure(
        'bad_argument:salience',
        'salience 必须是 0.0 到 1.0 之间的数字',
      );
    }
    final double value = raw.toDouble();
    if (value.isNaN || value < 0.0 || value > 1.0) {
      throw DomainFailure(
        'bad_argument:salience',
        'salience 必须落在 0.0 到 1.0 之间（当前 $value）',
      );
    }
    return value;
  }

  static String _parseCounterparty(Object? raw) {
    if (raw is String && raw.trim().isNotEmpty) return raw.trim();
    return 'user';
  }

  static String _dayIsoEnd(DateTime now) {
    final DateTime d = now.toLocal();
    return IsoTime.local(
      DateTime(d.year, d.month, d.day).add(const Duration(days: 1)),
    );
  }

  /// 把候选声明的 `sources` 翻成校验器要的「已登记集合」。
  ///
  /// **`event:` / `task:` / `record:` 三类查真库**：库里真有这条才登记。
  /// 查不到就不登记——校验器随后把该来源判成 `source_unresolved`、整条候选被拒，
  /// 那正是期望行为：拿库里不存在的活动段、任务或记录当依据，等于替用户编证据。
  /// **未注入库时无法查，退回直塞**（见各 `_xxxExists`）：这一支是给老构造点留的，
  /// 也保证了纯文件场景（无库可查）不会因新规则变红。
  Future<MemoryValidationContextExtra> _buildSourceContext(
    List<String> sources,
  ) async {
    final Set<String> knownObjectIds = <String>{};
    final Set<String> knownSessionIds = <String>{};
    final Set<String> knownCauseIds = <String>{};
    final Set<String> knownTaskIds = <String>{};
    final Set<String> knownRecordIds = <String>{};
    final Set<String> knownFilePaths = <String>{};

    for (final String src in sources) {
      final int colon = src.indexOf(':');
      if (colon > 0) {
        final String kind = src.substring(0, colon);
        final String rest = src.substring(colon + 1);
        if (rest.isEmpty) continue;
        switch (kind) {
          case 'session':
            knownSessionIds.add(rest);
            final int at = rest.lastIndexOf('@');
            if (at > 0) knownSessionIds.add(rest.substring(0, at));
          case 'event':
            if (await _activitySegmentExists(rest)) knownCauseIds.add(rest);
          case 'task':
            if (await _taskExists(rest)) knownTaskIds.add(rest);
          case 'record':
            if (await _recordExists(rest)) knownRecordIds.add(rest);
          case 'file':
            knownFilePaths.add(rest);
          case 'day':
            break;
          default:
            if (await _objectExistsOnDisk(src)) knownObjectIds.add(src);
        }
      } else if (await _objectExistsOnDisk(src)) {
        knownObjectIds.add(src);
      }
    }
    return MemoryValidationContextExtra(
      knownObjectIds: knownObjectIds,
      knownSessionIds: knownSessionIds,
      knownCauseIds: knownCauseIds,
      knownTaskIds: knownTaskIds,
      knownRecordIds: knownRecordIds,
      knownFilePaths: knownFilePaths,
    );
  }

  /// `event:<segId>` 真在观察库的活动段表里吗。
  ///
  /// **未注入观察库时无法查，退回直塞**（返回 true，交给调用方自证）。
  Future<bool> _activitySegmentExists(String segmentId) async {
    final ObsDatabase? db = obsDatabase;
    if (db == null) return true;
    final ActivitySegment? row = await (db.select(db.activitySegments)
          ..where((t) => t.id.equals(segmentId)))
        .getSingleOrNull();
    return row != null;
  }

  /// `task:<id>` 真在任务库里吗。
  ///
  /// 任务主键是**自增整型**：非数字的引用不可能是真行，直接判不可解析。
  /// **不滤 `deletedAt`**：删掉的任务历史仍可被引用，这与记忆巡检的取集口径一致
  /// （宁可放过一条陈旧引用，也不误标一条好引用）。未注入任务库时无法查，退回直塞。
  Future<bool> _taskExists(String rawId) async {
    final TaskDatabase? db = taskDatabase;
    if (db == null) return true;
    final int? id = int.tryParse(rawId);
    if (id == null) return false;
    final TaskRow? row = await (db.select(db.tasks)
          ..where((t) => t.id.equals(id)))
        .getSingleOrNull();
    return row != null;
  }

  /// `record:<id>` 真在记录域库吗。
  ///
  /// 同样**不滤 `deletedAt`**（口径同上）。未注入记录库时无法查，退回直塞。
  Future<bool> _recordExists(String recordId) async {
    final RecordsDatabase? db = recordsDatabase;
    if (db == null) return true;
    final RecordV2Row? row = await (db.select(db.recordsV2)
          ..where((t) => t.id.equals(recordId)))
        .getSingleOrNull();
    return row != null;
  }

  Future<bool> _objectExistsOnDisk(String objectId) async {
    final MemoryType? type = MemoryType.tryParseIdPrefix(objectId);
    final MemoryArea? area = type == null ? null : MemoryArea.areaOfType(type);
    if (area == null || !area.isDirectory) return false;
    final String? raw = await store.readRaw(
      personaKey,
      '${area.segment}/$objectId.md',
    );
    return raw != null;
  }

  // ---------------------------------------------------------------------------
  // 内部
  // ---------------------------------------------------------------------------

  /// 某类型的对象相对路径（走 area 的目录枚举，**不猜文件名**）。
  Future<List<String>> _pathsOf(String ownerPersonaKey, MemoryType type) async {
    final MemoryArea? area = _areaOf(type);
    if (area == null) return const <String>[];
    return store.listArea(ownerPersonaKey, area);
  }

  /// 一个对象文件 → 召回候选（按中文双字词元 + 英文数字词元切分匹配，零命中返回 null）。
  Future<RecallCandidate?> _candidateOf({
    required String ownerPersonaKey,
    required MemoryType type,
    required String relativePath,
    required String candidateId,
    required String query,
  }) async {
    final String? raw = await store.readRaw(ownerPersonaKey, relativePath);
    if (raw == null) return null;
    final MemoryDocument? doc = MemoryDocument.tryParse(raw);
    if (doc == null) return null;

    final String body = doc.body;
    // **关键词匹配只看正文与 summary**（不匹配 front-matter 的 id/source）：
    // 命中 id 会让「搜 ep」搜出全部 episode——那是噪声不是结果。
    final String summary = '${doc.frontMatter['summary'] ?? ''}';
    final MemorySearchMatch? match = MemorySearchMatcher.match(
      query: query,
      summary: summary,
      body: body,
    );
    if (match == null) return null;

    // **只召回 active**（`04` §4.4.2）：candidate 未经验证，
    // stale 已过期，retracted 已撤回。把后三者当记忆说出来是编造。
    final MemoryStatus? status = MemoryStatus.tryParse(doc.frontMatter['status']);
    if (status != MemoryStatus.active) return null;

    final DateTime updatedAt = _parseTime(doc.frontMatter['updated_at']) ??
        _parseTime(doc.frontMatter['created_at']) ??
        _clock();

    return RecallCandidate(
      id: candidateId,
      summary: summary.isEmpty ? _firstLine(body) : summary,
      // 相关度：按词元命中密度与命中位置加权；无关键词时给恒等分 0.5
      // （此时排序完全由时间衰减决定，那正是「最近发生的事」的语义）。
      relevance: match.score,
      updatedAt: updatedAt,
      kind: type.wire,
      occurredAt: _parseTime(doc.frontMatter['occurred_at']),
      sources: _stringList(doc.frontMatter['sources']),
    );
  }

  static String _firstLine(String body) {
    for (final String line in body.split('\n')) {
      final String t = line.trim();
      if (t.isNotEmpty && !t.startsWith('#')) return t;
    }
    return '';
  }

  static List<String> _stringList(Object? value) {
    if (value is List) {
      return <String>[for (final Object? v in value) '$v'];
    }
    if (value is String && value.trim().isNotEmpty) return <String>[value];
    return const <String>[];
  }

  static DateTime? _parseTime(Object? value) {
    if (value is DateTime) return value;
    if (value is String) return DateTime.tryParse(value.trim());
    return null;
  }

  /// 类型 → area。**没有默认分支**：新增类型必须在这里显式登记，
  /// 否则它永远搜不到（而「搜不到」在用户看来是「伙伴忘了」）。
  static MemoryArea? _areaOf(MemoryType type) => switch (type) {
    MemoryType.workContext => MemoryArea.workContext,
    MemoryType.environmentFact => MemoryArea.environmentFacts,
    MemoryType.episode => MemoryArea.episodes,
    MemoryType.impressionRelation => MemoryArea.impressions,
    MemoryType.belief => MemoryArea.beliefs,
    MemoryType.actionExperience => MemoryArea.actionExperience,
    // L1 / L2 / 索引 / 锚点 / L4 画像不是**可搜索的 L3 对象**。
    // portrait 显式登记为 null：裸 ID 分支要能反解出类型，但反解出来了
    // 也不等于它是可召回的记忆——L4 只在画像时间轴上读（`05` §5.7）。
    MemoryType.selfNarrative => null,
    MemoryType.selfState => null,
    MemoryType.memoryIndex => null,
    MemoryType.portrait => null,
    MemoryType.anchor => null,
  };

  /// 解析 `objectId`。两种合法形态：
  ///
  /// 1. **相对路径** `episodes/ep-2026-11-04.md`——MD 对象的身份是它的路径
  ///    （§4.1.3 的 id 已经在文件名里），再套一层数据库 id 就是「同一事实两处存储」。
  /// 2. **裸对象 ID** `ep-01J...`（D40）——调用方手里往往只有 ID（证据引用、
  ///    审计行、界面上的“查看来源”），没有目录段。ID 的前缀是契约规定的类型
  ///    标识（§4.1.3），按前缀反解类型即可拼回路径。
  ///
  /// 两条分支都先拒绝 `..`：裸 ID 分支虽然拼的是白名单目录，但拒绝穿越是
  /// 路径解析的**前置**不变量，不因为分支不同而放宽。
  ///
  /// 伪造的裸 ID（前缀不认识，或前缀对应的类型不是可搜索对象）一律 `null`
  /// ——对外就是 `notFound`，不区分「类型不存在」与「对象不存在」：
  /// 那点差别只会帮攻击者探测存储结构。
  static _MemoryRef? _parseRef(String objectId) {
    final String trimmed = objectId.trim();
    if (trimmed.isEmpty) return null;
    if (trimmed.contains('..')) return null;

    // 分支零：跨伙伴只读共享引用 `shared:<personaKey>/<area>/<file>.md`。
    if (trimmed.startsWith('shared:')) {
      final String rest = trimmed.substring('shared:'.length);
      final int firstSlash = rest.indexOf('/');
      if (firstSlash <= 0 || firstSlash >= rest.length - 1) return null;
      final String owner = rest.substring(0, firstSlash).trim();
      final String rel = rest.substring(firstSlash + 1);
      if (owner.isEmpty || !rel.endsWith('.md') || !rel.contains('/')) {
        return null;
      }
      return _MemoryRef(relativePath: rel, explicitOwnerPersona: owner);
    }

    // 分支一：裸对象 ID（不含目录段、不带 .md）。
    if (!trimmed.contains('/') && !trimmed.endsWith('.md')) {
      final MemoryType? type = MemoryType.tryParseIdPrefix(trimmed);
      if (type == null) return null;
      final MemoryArea? area = _areaOf(type);
      if (area == null) return null;
      return _MemoryRef(relativePath: '${area.segment}/$trimmed.md');
    }

    // 分支二：相对路径 `area/name.md`。
    if (!trimmed.endsWith('.md') || !trimmed.contains('/')) return null;
    return _MemoryRef(relativePath: trimmed);
  }
}

class _MemoryRef {
  const _MemoryRef({required this.relativePath, this.explicitOwnerPersona});

  final String relativePath;
  final String? explicitOwnerPersona;
}
