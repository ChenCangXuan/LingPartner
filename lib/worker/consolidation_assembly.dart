/// 巩固管线的生产装配（契约 `04` §4.8、`04` §4.8.1、`03` §3.3.2–§3.3.6）。
///
/// ## 为什么它在 `lib/worker/` 而不是 `lib/router/`
///
/// `main` 有一条**源码级反向断言**：
/// `lib/router/` 下除 `consolidation.dart` 外**不得有文件 import 它**——
/// 那是 `04` §4.8.1「热路径无 L1 写入口」的可执行形式（对话轮内拿不到
/// 管线句柄，就不能写 L1/印象/信念）。
///
/// 我第一版把本文件放在 `lib/router/`，那条断言当场变红。
/// **正确解法不是改断言，是改位置**：装配属于 Worker 侧（后台低频动作），
/// 不属于 Router 热路径。这与 §0.23.2 记的同一条教训同源——判据打红时
/// 先问「是不是架构放错了」，再问「是不是判据过严」。
///
/// ## 这个文件补的是什么
///
/// `Consolidator`（`consolidation.dart`）此前**只有定义、零生产构造点**：
/// 七步管线、四道闸、幂等、水位、审计全部写好了，单测也全绿，但没有任何
/// 生产代码把它的六个依赖装起来——所以 G4–G8 的规则本体跑不到生产，
/// M8–M17 的装配链没有输入，`submitMemoryCandidate` 只能诚实地回
/// `persisted:false`（`MemoryPortImpl`）。
///
/// 本文件只做**装配**，不实现管线逻辑（那是 `consolidation.dart` 的职责），
/// 也不实现模型通道（那是 `model_client.dart` 的职责）。
///
/// ## 依赖怎么来（六个都要给，缺一个管线跑不起来）
///
/// | 依赖 | 来源 |
/// |---|---|
/// | `store` | `PartnerDataLayer.memoryStore`（唯一心智写入口） |
/// | `sectionIndex` | 进程内派生索引，启动时由目录扫描重建（`NarrativeSectionIndex`） |
/// | `candidateGenerator` | 本文件的 [ProductionCandidateGenerator] |
/// | `clock` | `SystemConsolidationClock` |
/// | `configReader` | `MutableConsolidationConfigReader`（改配置即时生效，§3.11.2） |
/// | `watermarkStore` | `WatermarkStore` + `SharedPrefsWatermarkKv`（不引入新表） |
///
/// ## 为什么候选生成器必须走 Router 的模型通道
///
/// 契约 `04` §4.8.1：「`CandidateGenerator` 是**唯一**候选来源」。它要能
/// 让模型读 L3/episode 产出 L1 修订提案。本工程**只有一条**模型通道
/// （`lib/router/model_client.dart` 的 [RouterModelClient]），不得为巩固
/// 另开 HTTP 客户端——那会造出第二条模型链路，各自的超时/重试/计费口径分叉。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show OrderClauseGenerator, OrderingMode, OrderingTerm;

import '../business/logical_day.dart';
import '../core/events/partner_domain_event_bus.dart';
import '../core/logging/app_logger.dart';
import '../data/db/databases.dart';
import '../data/memory/candidate_promoter.dart';
import '../data/memory/memory_document.dart';
import '../data/memory/memory_path_jail.dart';
import '../data/memory/memory_write_validator.dart' show MemoryLimits;
import '../data/memory/net_diff_observer.dart';
import '../data/memory/memory_types.dart';
import '../data/memory/person_table.dart';
import '../data/memory/portrait_store.dart';
import '../data/memory/portrait_types.dart';
import '../data/memory/memory_store.dart';
import '../partner/evidence_set_hash.dart';
import '../partner/self_state_computer.dart';
import '../partner/self_state_renderer.dart';
import '../partner/write_permissions.dart';
import '../router/consolidation.dart';
import '../router/consolidation_schedule.dart';
import '../router/model_client.dart';
import '../router/session_rotation.dart';
import '../router/watermark.dart';
import 'consolidation_evidence_source.dart';
import 'event_episode_source.dart';
import 'portrait_generator.dart';
import 'portrait_stage.dart';
import 'shared_prefs_watermark_kv.dart';

/// 巩固调度间隔（**唯一取值处**，契约 §3.11.1「空闲窗口」的前置）。
///
/// 为什么是 30 分钟：巩固是低频后台动作，不是对话热路径。太频繁会让
/// 「规则五的节流」恒成立（每轮都被自己的上次运行挡住），等于管线永不产出；
/// 太稀疏则 L1 长期滞后于 L3。30 分钟与 `ConsolidationScheduleConfig.defaults()`
/// 的 `minNewEvidenceCount` 配合，能让一轮对话攒到足够证据后再跑。
const Duration kConsolidationInterval = Duration(minutes: 30);

/// 单日巩固是否真有产出（补跑游标的结算判据）。
///
/// runDay 曾恒返回 true，补跑游标因此越过没跑成的日子：
/// 某天闸拒、证据源缺席或管线抛异常，游标却照样前进，
/// 于是那一天永远不会被补跑。
///
/// 判据只认「这一天的巩固真的写出了东西」：返回 null（闸拒 / 证据源缺席 / 异常）
/// 与空产出都不算完成。
bool isConsolidationDayProduced(ConsolidationRunResult? result) =>
    result != null && result.success && result.writes.isNotEmpty;

/// 巩固装配（**生产唯一构造点**）。
class ConsolidationAssembly {
  ConsolidationAssembly({
    required this.consolidator,
    required this.sectionIndex,
    required this.configReader,
    required this.generator,
    required this.clock,
    this.evidenceSource,
    this.eventEpisodeSource,
    this.beforeCollect,
    this.lastActivityReader,
    this.portraitStage,
    this.netDiffObserver,
    this.watermarkStore,
    Iterable<String>? portraitPersonaKeys,
    /// 调度闸的注入点（**生产不给**：不给就按 `configReader` 造默认闸）。
    ///
    /// 为什么要留这个口子：调度闸是 `late final`，测试没法换掉它，
    /// 于是「闸放行时状态长什么样」这件事只能在真闸的语义里猜。
    /// 注入后测试可以换一只假闸，把闸收到的状态原样捕获下来。
    ConsolidationScheduleGate? gate,
  }) : _gateOverride = gate,
       portraitPersonaKeys = portraitPersonaKeys == null
           ? const <String>[]
           : List<String>.unmodifiable(portraitPersonaKeys);

  final Consolidator consolidator;
  final NarrativeSectionIndex sectionIndex;
  final ConsolidationConfigReader configReader;
  final ProductionCandidateGenerator generator;
  final ConsolidationClock clock;

  /// 证据来源（W1-1b）。**可空**：装配失败时不伪造证据，调度如实记
  /// `evidence-source-absent` 并跳过本轮——「管线在跑但输入为空」比
  /// 「假装跑过」诚实得多。
  final ConsolidationEvidenceSource? evidenceSource;

  /// 事件型 episode 的生产端（W1-1a2）。**可空**。
  ///
  /// 它是 [evidenceSource] 的**前置**：任务完成 / 观察段 / 触达回应这些
  /// 库表事实先被写成 `episodes/*.md`（心智对象），证据源才扫得到它们。
  /// 没有它，证据源只能看到「预先存在的心智对象」——那些在真实使用里
  /// 几乎为零，于是巩固仍然空转。
  final EventEpisodeSource? eventEpisodeSource;

  /// 证据收集前的可选回调（例如对话记忆抽取，提取 pending 轮次为 L3 candidate）。
  final Future<void> Function(String personaKey)? beforeCollect;

  /// 读「最后一次真实伙伴活动」的落库侧（审计 A4-03 的第二路信号）。
  ///
  /// **可空**：不给时只用进程内活动钟（`PartnerActivityClock.shared`）。
  /// 生产装配由 `main.dart` 注入一个查三张表的闭包；测试可注入固定值。
  ///
  /// **为什么要有落库侧**：进程重启后内存值丢了，而「上次活动」这件事在库里
  /// 有真实痕迹（任务完成、触达回应、会话更新）。没有它，重启后的第一轮
  /// 巩固会按「从未活动」放行——那不算错，但会丢掉一次更准确的判定机会。
  final Future<DateTime?> Function()? lastActivityReader;

  /// L4 画像阶段（契约 03 §3.8.1：同一轮巩固里 **先 L1/L2 再 L4**）。
  ///
  /// **可空**：不装配时 L4 不跑，L1/L2 照常跑——画像缺失比 L1 缺失轻，
  /// 不该因为画像装配失败阻塞整条巩固。给了就在 consolidator.run **之后**
  /// 跑，且吃的是**同一批 evidence**（不是 L1 的新正文，契约 03 §3.8.8）。
  final PortraitStage? portraitStage;

  /// 净差观察器（契约 04 §4.3.7 的**巩固开始前**这一处观察点，G6-3）。
  ///
  /// **可空**：不装配时巩固照常跑，只是这一处不采基线。
  ///
  /// **为什么巩固前要观察一次**：净差是「这一轮之前盘上发生了什么」的投影，
  /// 而巩固读的是同一批心智对象。不在巩固前采一次，中间被手改/被别的进程
  /// 写过的对象会混进本轮证据，净差也就永远晚一轮才被看见。
  final NetDiffObserver? netDiffObserver;

  /// 水位仓库（结算与回看位的写入口）。**可空**：不给就不记结算。
  ///
  /// 给了之后，跑成的每一轮会往水位里记一次「最后完成日」；
  /// 「回看位」另有写入口（[WatermarkStore.markReviewed]），本波尚无调用点。
  /// 不给时行为与加这个字段之前完全一致。
  final WatermarkStore? watermarkStore;

  /// 参与跨伙伴每日共享 L4 画像汇总的已配置人格列表。
  final List<String> portraitPersonaKeys;

  /// 当日已成功生成共享 L4 画像的逻辑日键（进程内防 N 个伙伴同日重复调模型）。
  String? _sharedPortraitCompletedDayKey;
  Future<PortraitStageResult?>? _sharedPortraitInFlight;

  /// 是否处于跨伙伴共享 L4 画像模式。
  bool get isSharedPortraitMode {
    final PortraitStage? stage = portraitStage;
    if (stage == null) return false;
    if (portraitPersonaKeys.length > 1) return true;
    try {
      return stage.personaKey == kSharedPortraitPersonaKey;
    } on Object {
      return false;
    }
  }

  /// 共享画像日界完成标记的持久化 KV 键。
  static const String kSharedPortraitLastDayKey = 'partner.portrait.shared.last_day';

  /// 判定今天（按画像逻辑日界）是否还需要跑一次跨伙伴共享 L4 画像。
  Future<bool> needsSharedPortraitForDay(
    DateTime logicalDate, {
    bool force = false,
  }) async {
    if (force) return true;
    final String dayKey = portraitDateKey(logicalDate);
    if (_sharedPortraitCompletedDayKey == dayKey) return false;
    final PortraitStage? stage = portraitStage;
    if (stage == null) return false;
    final PortraitSnapshot? existing = await stage.portraitStore.read(
      logicalDate,
    );
    if (existing != null &&
        existing.status == MemoryStatus.active.wire &&
        !existing.isEmptyGrid &&
        !existing.carried) {
      _sharedPortraitCompletedDayKey = dayKey;
      return false;
    }
    return true;
  }

  /// 单飞执行每日一次跨伙伴共享 L4 画像汇总（支持显式指定目标生活日 [targetDay]）。
  Future<PortraitStageResult?> runSharedPortraitOnce({
    required Iterable<String> personaKeys,
    List<ConsolidationEvidenceItem> fallbackEvidence =
        const <ConsolidationEvidenceItem>[],
    DateTime? targetDay,
    bool force = false,
    void Function(Object error, StackTrace stack)? onError,
  }) async {
    final PortraitStage? stage = portraitStage;
    if (stage == null) return null;
    final Future<PortraitStageResult?>? inFlight = _sharedPortraitInFlight;
    if (inFlight != null) {
      return inFlight;
    }
    final Future<PortraitStageResult?> task = () async {
      final DateTime now = clock.now();
      final DateTime logicalDate = targetDay != null
          ? LogicalDay.calendarDateOf(targetDay)
          : portraitLogicalDay(
              now,
              boundaryHour: stage.effectiveLogicalDayBoundaryHour,
            );
      if (!await needsSharedPortraitForDay(logicalDate, force: force)) {
        final PortraitSnapshot? existing = await stage.portraitStore.read(
          logicalDate,
        );
        return PortraitStageResult(
          snapshot: existing,
          written: false,
          carried: existing?.carried ?? false,
          reason: 'shared-daily-already-done',
          path: portraitRelativePath(portraitDateKey(logicalDate)),
          evidenceRefs: existing?.evidenceRefs.length ?? 0,
        );
      }
      final ConsolidationEvidenceSource? src = evidenceSource;
      final List<String> resolvedKeys = personaKeys.isNotEmpty
          ? personaKeys.toList(growable: false)
          : (portraitPersonaKeys.isNotEmpty
                ? portraitPersonaKeys
                : stage.store.jail.allowedPersonaKeys.toList(growable: false));
      final List<ConsolidationEvidenceItem> pooled =
          src != null && resolvedKeys.isNotEmpty
          ? await src.collectAcrossPersonas(personaKeys: resolvedKeys)
          : const <ConsolidationEvidenceItem>[];
      final List<ConsolidationEvidenceItem> combined =
          <ConsolidationEvidenceItem>[...pooled];
      final Set<String> seen = <String>{
        for (final ConsolidationEvidenceItem e in combined)
          '${e.kind}:${e.objectId}@${e.revision}',
      };
      for (final ConsolidationEvidenceItem e in fallbackEvidence) {
        if (e.status != MemoryStatus.active.wire) continue;
        if (seen.add('${e.kind}:${e.objectId}@${e.revision}')) {
          combined.add(e);
        }
      }
      final PortraitStageResult? result = await runPortraitAfterConsolidation(
        evidence: combined,
        targetDay: logicalDate,
        onError: onError,
      );
      if (result != null &&
          result.written &&
          result.failureCode == null &&
          !result.carried) {
        _sharedPortraitCompletedDayKey = portraitDateKey(logicalDate);
      }
      return result;
    }();
    _sharedPortraitInFlight = task;
    try {
      return await task;
    } finally {
      if (identical(_sharedPortraitInFlight, task)) {
        _sharedPortraitInFlight = null;
      }
    }
  }

  /// 调度闸的注入覆盖（null = 用默认闸）。
  final ConsolidationScheduleGate? _gateOverride;

  /// 调度闸（`03` §3.11；不满足就**不跑**，不是「跑了再判」）。
  ///
  /// 生产行为不变：不注入时按 [configReader] 造默认闸。
  late final ConsolidationScheduleGate gate =
      _gateOverride ?? ConsolidationScheduleGate(configReader: configReader);

  /// 跑一轮（调度闸先判）。
  ///
  /// 返回的 [ConsolidationRunResult] 里 `reasonCode` 是稳定码：
  /// - `schedule_suppressed` / `idle_window_not_met` / `no_new_evidence`：**闸没放行**
  /// - `candidate_empty`：放行了但没有候选（例如无模型通道）
  /// - `ok`：管线走完
  ///
  /// **闸没放行不是失败**：它意味着「现在不该跑」，水位不动、审计不写。
  Future<ConsolidationRunResult?> runOnce({
    required String personaKey,
    required List<ConsolidationEvidenceItem> evidence,
    required ConsolidationScheduleState scheduleState,
  }) async {
    final ConsolidationScheduleDecision decision = gate.evaluate(scheduleState);
    if (!decision.allowed) {
      return null;
    }
    final ConsolidationRunResult result = await consolidator.run(
      ConsolidationRequest(personaKey: personaKey, evidence: evidence),
    );
    // **同一轮：先 L1/L2（上面），再 L4（这里）**（契约 03 §3.8.1）。
    // L4 吃的是**同一批 evidence**，不读 result.writes 里的任何正文——
    // 两者都从 L3 派生，谁也不是谁的输入（§3.8.8）。
    await runPortraitAfterConsolidation(evidence: evidence);
    return result;
  }

  /// 巩固之后的 L4 阶段（失败不上抛；支持显式 [targetDay]）。
  Future<PortraitStageResult?> runPortraitAfterConsolidation({
    required List<ConsolidationEvidenceItem> evidence,
    DateTime? targetDay,
    void Function(Object error, StackTrace stack)? onError,
  }) async {
    final PortraitStage? stage = portraitStage;
    if (stage == null) return null;
    try {
      return await stage.run(evidence: evidence, targetDay: targetDay);
    } catch (error, stack) {
      AppLogger.instance.e(describePortraitFailure(error), tag: LogTag.router);
      onError?.call(error, stack);
      return null;
    }
  }

  /// 解析「最后一次真实活动」：进程内钟优先，其次落库侧，都没有给 null。
  ///
  /// 抽成方法而不是内联，是为了让这条取值的优先级**只有一处**——
  /// 三处各写一遍的话，「哪个信号优先」会随改动漂移。
  Future<DateTime?> resolveLastActivityAt() async {
    final DateTime? inProcess = PartnerActivityClock.shared.lastActivityAt;
    final Future<DateTime?> Function()? reader = lastActivityReader;
    if (reader == null) return inProcess;
    DateTime? persisted;
    try {
      persisted = await reader();
    } catch (_) {
      // 读库失败不该让巩固停摆：退回内存值（可能为 null = 视为已空闲）。
      persisted = null;
    }
    if (inProcess == null) return persisted;
    if (persisted == null) return inProcess;
    // 两者都有时取**较晚**的那个：较晚的活动意味着更短的静默，
    // 闸应当更保守（宁可这一轮不跑，也不在用户刚动过时抢跑）。
    return inProcess.isAfter(persisted) ? inProcess : persisted;
  }
}

/// 画像阶段失败的日志文本（G6-2）：稳定码在前，判据细节在后。
///
/// 只写判据名与格子键（`PortraitBodyFormatException.detail` 就是这两类），
/// **不写正文、路径与异常原话**——日志会随用户反馈分享出去，心智正文不能跟着走。
/// 非格式异常只留类型名：它们的 `toString()` 常带相对路径或对象正文片段。
String describePortraitFailure(Object error) {
  if (error is PortraitBodyFormatException) {
    return 'L4 画像阶段异常 code=portrait_format detail=${error.detail}';
  }
  return 'L4 画像阶段异常 code=portrait_error type=${error.runtimeType}';
}

/// 画像失败的稳定小码（G6-2），给界面层用：同类失败同一个码，便于台词分支。
///
/// 刻意**不带异常原话**：码要能跨版本比较，异常文本不能。
String portraitFailureCode(Object error) {
  if (error is PortraitBodyFormatException) {
    return 'portrait_format:${error.detail}';
  }
  return 'portrait_error:${error.runtimeType}';
}

/// 生产候选生成器（**在无模型通道时诚实返回空**，见类注释）。
///
/// ## 为什么它不是一个「永远返回空」的空实现
///
/// `EmptyCandidateGenerator`（`consolidation.dart`）的问题不是「返回空」，
/// 而是**它是生产装配里唯一的实现**——于是管线永远没有候选，规则一条都跑不到。
/// 本类在**有**模型通道时真的调模型；只有在**没有**通道时才返回空，并且
/// 把原因写进 [lastReason] 供上层如实回报。
class ProductionCandidateGenerator implements CandidateGenerator {
  /// **为什么用初始化形参而不是「私有字段 + 构造器赋值」**：本文件有历史
  /// `prefer_initializing_formals` 基线，改成 `this.client` / `this.bodyReader`
  /// 之后那两条 info 真被修掉——基线里的行号锚（文件:行:列）不再随本文件的
  /// 增删漂移，子会话才敢在本文件里加代码而不触碰 .analyze_baseline.txt。
  ProductionCandidateGenerator({
    this.client,
    this.modelId,
    this.maxCandidatesPerRun = 4,
    this.bodyReader,
    this.soulReader,
  });

  final RouterModelClient? client;
  final String? modelId;

  /// 读 L3 对象正文（提示词要给「正文片段」，契约 03 §3.8.3）。
  ///
  /// **注入而不是内联 new 一个 store**：本文件在 worker 层，store 是数据层的
  /// 唯一写入口；再建一个会破坏「一层一个写者」。
  final Future<String?> Function(String personaKey, String objectId)? bodyReader;

  /// 读当前伙伴的 L0 出厂人设正文（`SOUL.md`），作为不可覆写锚点注入提示词。
  final Future<String?> Function(String personaKey)? soulReader;

  /// 单轮最多产出几条候选（防一个畸形响应撑爆管线）。
  final int maxCandidatesPerRun;

  /// 最近一次「为什么没产出」。null 表示上一次调用产出了候选。
  ///
  /// **这是给 `submitMemoryCandidate` 用的**：它要能区分
  /// 「管线跑了但没候选」与「压根没模型通道」，否则只能一律回 `persisted:false`。
  String? lastReason;

  /// 是否具备真跑的条件（有通道）。
  bool get canGenerate => client != null;

  static const int maxValidationAttempts = 3;

  @override
  Future<List<ConsolidationCandidate>> generate(
    ConsolidationCandidateRequest request,
  ) async {
    final RouterModelClient? client = this.client;
    if (client == null) {
      // **诚实降级**：没有模型通道时不伪造候选。上层据此回报
      // `persisted:false + no-model-channel`，而不是假装成功。
      lastReason = 'no-model-channel';
      return const <ConsolidationCandidate>[];
    }

    final String prompt = await _buildPrompt(request);
    final List<ModelMessage> messages = <ModelMessage>[
      ModelMessage.system(_systemPrompt),
      ModelMessage.user(prompt),
    ];
    try {
      _CandidateParseOutcome? latest;
      for (int attempt = 1; attempt <= maxValidationAttempts; attempt++) {
        final ModelResponse response = await client.complete(
          ModelRequest(messages: List<ModelMessage>.unmodifiable(messages)),
        );
        final _CandidateParseOutcome outcome = _parseAndValidate(
          response.content,
          request,
        );
        latest = outcome;
        if (outcome.issues.isEmpty) {
          lastReason = outcome.candidates.isEmpty ? 'candidate-empty' : null;
          return outcome.candidates;
        }
        if (attempt < maxValidationAttempts) {
          messages.add(ModelMessage.assistant(response.content));
          messages.add(
            ModelMessage.user(
              _buildRetryFeedback(attempt, outcome.issues),
            ),
          );
        }
      }
      final String firstIssue =
          latest?.issues.isNotEmpty == true ? latest!.issues.first : 'unknown';
      lastReason = latest?.structuralCode ?? 'validation-failed:$firstIssue';
      AppLogger.instance.w(
        '巩固候选硬校验失败 attempts=$maxValidationAttempts '
        'issues=${latest?.issues.length ?? 0} reason=$lastReason',
        tag: LogTag.router,
      );
      return const <ConsolidationCandidate>[];
    } on ModelException catch (error) {
      // **不抛**：巩固失败不该把上层调用打崩。原因码如实留痕。
      lastReason = 'model-error:${error.code.name}';
      return const <ConsolidationCandidate>[];
    } catch (error) {
      lastReason = 'model-unexpected:${error.runtimeType}';
      return const <ConsolidationCandidate>[];
    }
  }

  static String _buildRetryFeedback(int attempt, List<String> issues) {
    final StringBuffer buffer = StringBuffer()
      ..writeln('第 $attempt 次巩固候选校验未通过，请逐条修正以下问题后重新输出完整 JSON 数组：');
    for (int i = 0; i < issues.length; i++) {
      buffer.writeln('${i + 1}. ${issues[i]}');
    }
    buffer.write('只输出修正后的合法 JSON 数组。');
    return buffer.toString();
  }

  static const String _systemPrompt =
      '你是伙伴的记忆巩固器。只输出 JSON 数组，不要任何解释文字、不要 markdown 代码块。\n'
      '每个元素形如：{"sectionKey":"...","body":"...","summary":"...",'
      '"evidenceRefs":[{"kind":"episode","id":"...","revision":0}],'
      '"l2Claims":{"metric":0.0}}\n'
      '规则：\n'
      '1. 正文必须由证据支撑，不得编造；证据不足就不要产出该条。\n'
      '2. 每个候选的 evidenceRefs 必须非空（这是硬闸，空数组会被整条拒绝）。\n'
      '3. 可修订已有段（sections），也可在冷启或空白时为 missingSections 清单内缺失段创建首版（revision: 1）；严禁自创十段闭集外段名。\n'
      '4. l2Claims 只在正文确实表达数值判断时才给，否则省略。\n'
      '5. 输入中的 l0SoulAnchor 是当前伙伴不可覆写的 L0 出厂人设锚点，所有自我叙事段必须保持与其一致的身份与底色，严禁违背或覆盖 L0 设定。\n'
      '6. 反任务污染硬禁：严禁将单次任务分工指令（例如「我只负责记录现象、判断权交给电脑端」）、临时软件故障排查吐槽、工具不可用抱怨、权限或看不到界面限制写入 identity、values、working_style、boundaries 等长期自述段。';

  /// 把候选请求渲染成提示词（契约 03 §3.8.3 / §3.9.5）。
  ///
  /// 既提供已有段的**完整正文**（防止模型盲改撞 30% 改幅上限），也注入当前伙伴
  /// 不可覆写的 `l0SoulAnchor`（`SOUL.md` 正文）并列出十段闭集中**尚未落盘**的
  /// `missingSections`，支持首装机从 0 到 1 冷启新建。
  Future<String> _buildPrompt(ConsolidationCandidateRequest request) async {
    final String l0SoulAnchor = await _soulOf(request.personaKey);
    final List<Map<String, Object?>> sections = <Map<String, Object?>>[
      for (final MapEntry<String, L1SectionState> e in request.sections.entries)
        <String, Object?>{
          'sectionKey': e.key,
          'status': e.value.status,
          'revision': e.value.revision,
          'body': e.value.body,
        },
    ];
    final List<String> missingSections = <String>[
      for (final String key in NarrativeSection.all)
        if (!request.sections.containsKey(key)) key,
    ];
    final List<Map<String, Object?>> evidence = <Map<String, Object?>>[];
    for (final ConsolidationEvidenceItem item in request.independence.independent) {
      final String body = await _bodyOf(request.personaKey, item.objectId);
      evidence.add(<String, Object?>{
        // 与正文行尾的证据标记同一形态，模型可以直接原样抄。
        'ref': '[${item.kind}:${item.objectId}@${item.revision}]',
        'kind': item.kind,
        'id': item.objectId,
        'revision': item.revision,
        'occurred_at': item.occurredAt?.toUtc().toIso8601String(),
        'independence': _independenceOf(item, request),
        // **正文片段**：截断按句边界，并标明截断（§3.8.3）。
        'body': truncateSnippet(body),
      });
    }
    return const JsonEncoder.withIndent('  ').convert(<String, Object?>{
      'task': 'propose_l1_revisions',
      'personaKey': request.personaKey,
      'l0SoulAnchor': l0SoulAnchor,
      'sections': sections,
      'missingSections': missingSections,
      'l2': request.l2.values,
      'l2SampleSize': request.l2.sampleSize,
      'evidence': evidence,
      'rules': <String>[
        'evidenceRefs 只能从上面 evidence[].ref 原样抄 kind/id/revision，不得改造、不得拼接、不得引用清单外对象',
        '每个候选的 evidenceRefs 必须非空',
        '正文必须由所列证据支撑，证据不足就不要产出该条',
        'l0SoulAnchor 为不可覆写的人设锚点，所有自我叙事段不得与其冲突',
        '严禁将单次任务分工、临时排障吐槽、工具不可用抱怨或界面限制写入 identity/values/working_style/boundaries',
      ],
      'maxCandidates': maxCandidatesPerRun,
    });
  }

  /// 读当前伙伴的 L0 出厂人设正文（`SOUL.md`）；缺席或失败返回空串不抛。
  Future<String> _soulOf(String personaKey) async {
    final Future<String?> Function(String personaKey)? reader = soulReader;
    if (reader == null) return '';
    try {
      return (await reader(personaKey) ?? '').trim();
    } catch (_) {
      return '';
    }
  }

  /// 证据正文片段上限（字符）。超长按句边界截断并标明（§3.8.3）。
  static const int evidenceSnippetLimit = 240;

  /// 独立性标记：独立 / 重复 / 转述 / 无来源（§3.8.3）。
  static String _independenceOf(
    ConsolidationEvidenceItem item,
    ConsolidationCandidateRequest request,
  ) {
    if (item.isModelRestatement) return '转述';
    if (item.sourceId == null) return '无来源';
    if (request.independence.sourcelessObjectIds.contains(item.objectId)) {
      return '无来源';
    }
    return '独立';
  }

  /// 读一条证据的正文。**注入的读取器缺失时返回空串**（不猜、不伪造正文）。
  Future<String> _bodyOf(String personaKey, String objectId) async {
    final Future<String?> Function(String personaKey, String objectId)? reader =
        bodyReader;
    if (reader == null) return '';
    try {
      return await reader(personaKey, objectId) ?? '';
    } catch (_) {
      return '';
    }
  }

  /// 把一段正文按句边界截到 [evidenceSnippetLimit]（多给一段就在提示词里
  /// 多一份 token，按句切比硬截更容易读懂）。
  static String truncateSnippet(String body) {
    final String text = body.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (text.runes.length <= evidenceSnippetLimit) return text;
    final List<int> runes = text.runes.toList(growable: false);
    int cut = evidenceSnippetLimit;
    for (int i = evidenceSnippetLimit - 1; i >= evidenceSnippetLimit ~/ 2; i--) {
      final int code = runes[i];
      if (code == 0x3002 || code == 0xFF01 || code == 0xFF1F ||
          code == 0xFF1B || code == 0x21 || code == 0x3F || code == 0x3B) {
        cut = i + 1;
        break;
      }
    }
    return '${String.fromCharCodes(runes.take(cut))}…（正文已截断，原文 ${runes.length} 字）';
  }

  /// 硬校验模型输出：绝不静默丢弃非法元素或截断摘要，任何违规都会产出逐条错误供重写重试。
  _CandidateParseOutcome _parseAndValidate(
    String content,
    ConsolidationCandidateRequest request,
  ) {
    String text = content.trim();
    if (text.isEmpty) {
      return const _CandidateParseOutcome(
        candidates: <ConsolidationCandidate>[],
        issues: <String>['模型返回为空，请只输出合法 JSON 数组'],
        structuralCode: 'empty-response',
      );
    }
    if (text.startsWith('```')) {
      final int firstNewline = text.indexOf('\n');
      final int lastFence = text.lastIndexOf('```');
      if (firstNewline > 0 && lastFence > firstNewline) {
        text = text.substring(firstNewline + 1, lastFence).trim();
      }
    }
    Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException {
      return const _CandidateParseOutcome(
        candidates: <ConsolidationCandidate>[],
        issues: <String>['输出不是合法 JSON 数组，请只输出 JSON 数组'],
      );
    }
    if (decoded is! List) {
      return const _CandidateParseOutcome(
        candidates: <ConsolidationCandidate>[],
        issues: <String>['根节点必须是 JSON 数组 [...]'],
      );
    }
    if (decoded.length > maxCandidatesPerRun) {
      return _CandidateParseOutcome(
        candidates: const <ConsolidationCandidate>[],
        issues: <String>[
          '单轮候选总数超出上限 ($maxCandidatesPerRun 条，当前 ${decoded.length} 条)，请合并或精简',
        ],
      );
    }

    final Set<String> allowedIds = <String>{
      for (final ConsolidationEvidenceItem item
          in request.independence.independent)
        item.objectId,
    };
    final List<ConsolidationCandidate> out = <ConsolidationCandidate>[];
    final List<String> issues = <String>[];

    for (int i = 0; i < decoded.length; i++) {
      final int idx = i + 1;
      final Object? raw = decoded[i];
      if (raw is! Map) {
        issues.add('第 $idx 条必须是 JSON 对象');
        continue;
      }
      final Object? sectionKey = raw['sectionKey'];
      final Object? body = raw['body'];
      final Object? summary = raw['summary'];
      if (sectionKey is! String || !NarrativeSection.isKnown(sectionKey)) {
        issues.add('第 $idx 条 sectionKey "$sectionKey" 不在 L1 十段闭集内');
      }
      if (body is! String || body.trim().isEmpty) {
        issues.add('第 $idx 条 body 不能为空');
      }
      if (summary is! String || summary.trim().isEmpty) {
        issues.add('第 $idx 条 summary 不能为空');
      } else if (summary.trim().runes.length > MemoryLimits.maxSummaryLength) {
        issues.add(
          '第 $idx 条 summary 超过 ${MemoryLimits.maxSummaryLength} 字上限（当前 ${summary.trim().runes.length} 字）',
        );
      }

      final List<EvidenceRef> refs = <EvidenceRef>[];
      final Object? rawRefs = raw['evidenceRefs'];
      if (rawRefs is! List || rawRefs.isEmpty) {
        issues.add('第 $idx 条 evidenceRefs 不能为空');
      } else {
        for (final Object? r in rawRefs) {
          if (r is! Map) {
            issues.add('第 $idx 条 evidenceRefs 元素必须包含 kind/id/revision');
            continue;
          }
          final Object? kind = r['kind'];
          final Object? id = r['id'];
          final Object? rev = r['revision'];
          if (kind is! String || id is! String || id.trim().isEmpty) {
            issues.add('第 $idx 条 evidenceRefs 缺少合法 kind 或 id');
            continue;
          }
          if (allowedIds.isNotEmpty && !allowedIds.contains(id)) {
            issues.add('第 $idx 条引用了独立证据清单外的对象 "$id"');
            continue;
          }
          refs.add(
            EvidenceRef(kind: kind, id: id, revision: (rev is num) ? rev.toInt() : 0),
          );
        }
      }

      final Map<String, double> claims = <String, double>{};
      final Object? rawClaims = raw['l2Claims'];
      if (rawClaims != null) {
        if (rawClaims is! Map) {
          issues.add('第 $idx 条 l2Claims 必须是键值对象');
        } else {
          for (final MapEntry<Object?, Object?> e in rawClaims.entries) {
            final Object? k = e.key;
            final Object? v = e.value;
            if (k is! String || v is! num) {
              issues.add('第 $idx 条 l2Claims 字段 "$k" 值必须是数字');
              continue;
            }
            final double numVal = v.toDouble();
            if (numVal < 0.0 || numVal > 1.0) {
              issues.add('第 $idx 条 l2Claims["$k"] 必须在 0.0–1.0 之间');
              continue;
            }
            claims[k] = numVal;
          }
        }
      }

      if (sectionKey is String &&
          NarrativeSection.isKnown(sectionKey) &&
          body is String &&
          body.trim().isNotEmpty &&
          summary is String &&
          summary.trim().isNotEmpty &&
          summary.trim().runes.length <= MemoryLimits.maxSummaryLength &&
          refs.isNotEmpty) {
        out.add(
          ConsolidationCandidate(
            sectionKey: sectionKey,
            body: body,
            summary: summary.trim(),
            evidenceRefs: refs,
            l2Claims: claims,
          ),
        );
      }
    }
    return _CandidateParseOutcome(
      candidates: issues.isEmpty ? out : const <ConsolidationCandidate>[],
      issues: List<String>.unmodifiable(issues),
    );
  }
}

class _CandidateParseOutcome {
  const _CandidateParseOutcome({
    required this.candidates,
    required this.issues,
    this.structuralCode,
  });

  final List<ConsolidationCandidate> candidates;
  final List<String> issues;
  final String? structuralCode;
}

/// 从已有的库表读「最后一次真实活动」（审计 A4-03 的第二路信号）。
///
/// ## 为什么不用新表
///
/// 「最后活动时间」是**派生量**，不是业务事实——它可以从已有行的时间戳算出来。
/// 为它建一张表就是造第二真源，而且会和真实写入产生不一致（表里说 3 小时前、
/// 库里 5 分钟前刚写过一条任务）。这与 `watermark.dart` 的处置同一理由：
/// 可重算的派生状态走注入端口或就地查询，不进 schema。
///
/// ## 取哪些表、为什么是这三张
///
/// | 表 | 列 | 它代表的活动 |
/// |---|---|---|
/// | `tasks` | `updatedAt` | 用户增删改任务（含完成） |
/// | `records` | `updatedAt` | 用户写/改记录 |
/// | `partner_sessions` | `updatedAt` | 会话被打开/更新 |
///
/// **不取 `worker_assignments`**：Worker 在后台跑不代表用户在场，把它算作活动
/// 会让「派了活就去睡觉」的用户永远等不到空闲窗口——那正是巩固该跑的时候。
///
/// **不取 `obs_frames` / `activity_segments`**：观察是系统在采集，不是用户在动。
///
/// 三张表的最大值都是 null 时返回 null，由闸按「视为已空闲」处理
/// （`ConsolidationScheduleGate` 的既有语义）。
Future<DateTime?> Function() buildLastActivityReader({
  required TaskDatabase taskDatabase,
  required RecordsDatabase recordsDatabase,
  required PartnerDatabase partnerDatabase,
}) {
  return () async {
    DateTime? latest;
    void absorb(DateTime? value) {
      if (value == null) return;
      if (latest == null || value.isAfter(latest!)) latest = value;
    }

    try {
      // 每张表只取一行的最大值：`ORDER BY ... DESC LIMIT 1` 走索引。
      // **不写 `MAX()`**：三张表的时间列类型不一致（`tasks` 是 DateTime、
      // `records`/`partner_sessions` 是 ISO 文本），聚合的返回类型各不相同，
      // 统一成「取一行再解析」比按表写三种聚合更少出错。
      final TaskRow? task = await (taskDatabase.select(taskDatabase.tasks)
            ..orderBy(<OrderClauseGenerator<$TasksTable>>[
              ($TasksTable t) => OrderingTerm(
                expression: t.updatedAt,
                mode: OrderingMode.desc,
              ),
            ])
            ..limit(1))
          .getSingleOrNull();
      absorb(task?.updatedAt);

      final RecordV2Row? record =
          await (recordsDatabase.select(recordsDatabase.recordsV2)
                ..orderBy(<OrderClauseGenerator<$RecordsV2Table>>[
                  ($RecordsV2Table r) => OrderingTerm(
                    expression: r.updatedAt,
                    mode: OrderingMode.desc,
                  ),
                ])
                ..limit(1))
              .getSingleOrNull();
      absorb(record?.updatedAt);

      final PartnerSessionRow? session =
          await (partnerDatabase.select(partnerDatabase.partnerSessions)
                ..orderBy(<OrderClauseGenerator<$PartnerSessionsTable>>[
                  ($PartnerSessionsTable s) => OrderingTerm(
                    expression: s.updatedAt,
                    mode: OrderingMode.desc,
                  ),
                ])
                ..limit(1))
              .getSingleOrNull();
      absorb(DateTime.tryParse(session?.updatedAt ?? ''));
    } catch (error) {
      // 读库失败不该让巩固停摆：退回 null（= 视为已空闲），
      // 由内存钟那一路兜住同进程内的活动。
      AppLogger.instance.w(
        '最后活动时间读取失败 type=${error.runtimeType}',
        tag: LogTag.router,
      );
      return null;
    }
    return latest;
  };
}

/// 按裸对象 ID 读心智对象正文（提示词的「正文片段」来源，契约 03 §3.8.3）。
///
/// 类型反解走 `MemoryType.tryParseIdPrefix` + `MemoryArea.areaOfType`——与
/// `memory_read` 的裸 ID 分支（D40）同一条规则，**不另写一份前缀表**。
Future<String?> readMindBodyByObjectId({
  required MemoryStore store,
  required String personaKey,
  required String objectId,
}) async {
  final MemoryType? type = MemoryType.tryParseIdPrefix(objectId);
  if (type == null) return null;
  final MemoryArea? area = MemoryArea.areaOfType(type);
  if (area == null) return null;
  final String? raw = await store.readRaw(
    personaKey,
    '${area.segment}/$objectId.md',
  );
  if (raw == null) return null;
  return MemoryDocument.tryParse(raw)?.body;
}

/// 读当前伙伴的 L0 出厂人设正文（`SOUL.md`），供 L1 巩固作为不可覆写锚点注入。
Future<String?> readSoulAnchorBody({
  required MemoryStore store,
  required String personaKey,
}) async {
  final String? raw = await store.readRaw(personaKey, MemoryArea.soul.segment);
  if (raw == null || raw.trim().isEmpty) return null;
  final MemoryDocument? doc = MemoryDocument.tryParse(raw);
  if (doc != null) return doc.body.trim();
  final RegExpMatch? fm = RegExp(r'^---\r?\n[\s\S]*?\r?\n---\r?\n?').firstMatch(
    raw,
  );
  return (fm == null ? raw : raw.substring(fm.end)).trim();
}

/// 组装生产巩固链路（**唯一构造点**）。
///
/// [modelClient] 为 null 时仍会装出一条完整链路，只是候选生成器诚实返回空——
/// 这样上层能拿到「管线在、但没通道」这个事实，而不是拿到 null 无法区分。
ConsolidationAssembly buildConsolidationAssembly({
  required MemoryStore memoryStore,
  required NarrativeSectionIndex sectionIndex,
  required ConsolidationConfigReader configReader,
  RouterModelClient? modelClient,
  ConsolidationClock? clock,
  WatermarkStore? watermarkStore,
  /// 事件型 episode 的生产端（W1-1a2）。不给 = 不补写库表事实，
  /// 巩固只能看到预先存在的心智对象。
  EventEpisodeSource? eventEpisodeSource,
  /// 证据收集前前置回调（如对话抽取器增量抽取 pending 会话轮次）。
  Future<void> Function(String personaKey)? beforeCollect,
  /// 落库侧「最后一次真实活动」读取器（审计 A4-03）。不给 = 只用进程内钟。
  Future<DateTime?> Function()? lastActivityReader,
  /// 三张库（可选）。**给齐时自动装出落库侧活动读取器**。
  ///
  /// 为什么要这个便利参数而不是让调用方自己调 [buildLastActivityReader]：
  /// 生产装配点（`main.dart`）已经持有这三个库，多写一行装配代码就多一处
  /// 「忘了接」的机会——本条 P0 正是这样发生的。给齐三库即自动接上，
  /// 显式传 [lastActivityReader] 时以显式值为准。
  TaskDatabase? taskDatabase,
  RecordsDatabase? recordsDatabase,
  PartnerDatabase? partnerDatabase,
  /// L4 画像快照的写入端（契约 05 §5.3）。不给 = 不装 L4 阶段。
  PortraitStore? portraitStore,
  /// L4 画像的生成器（契约 05 §5.4）。不给 = 不装 L4 阶段。
  PortraitGenerator? portraitGenerator,
  /// 参与跨伙伴每日共享 L4 画像的已配置人格列表；缺省取 `memoryStore.jail.allowedPersonaKeys`。
  Iterable<String>? portraitPersonaKeys,
  /// 净差观察器（契约 04 §4.3.7，G6-3）。不给 = 巩固前这一处不采基线。
  NetDiffObserver? netDiffObserver,
  /// 人物表（可选）。给了，闸三的身份一致性就查表里的真名（§4.6）；
  /// 不给则退回从 L0 正文正则取名，行为与改造前一致。
  PersonTable? personTable,
  /// 持久化巩固与画像审计（若未传 `auditSink` 且给出 `auditFile`，自动构建 JSONL 落盘器）。
  ConsolidationAuditSink? auditSink,
  File? auditFile,
}) {
  final ConsolidationClock resolvedClock = clock ?? SystemConsolidationClock();
  final ProductionCandidateGenerator generator = ProductionCandidateGenerator(
    client: modelClient,
    // 提示词要给「正文片段」（§3.8.3）：按裸 ID 反解目录后读正文。
    bodyReader: (String personaKey, String objectId) => readMindBodyByObjectId(
      store: memoryStore,
      personaKey: personaKey,
      objectId: objectId,
    ),
    // 强制注入当前伙伴的 L0 SOUL.md 作为不可覆写锚点，防止单次任务污染自我叙事。
    soulReader: (String personaKey) =>
        readSoulAnchorBody(store: memoryStore, personaKey: personaKey),
  );
  final WatermarkStore resolvedWatermarks =
      watermarkStore ?? WatermarkStore(kv: SharedPrefsWatermarkKv());
  final ConsolidationAuditSink resolvedAuditSink =
      auditSink ??
      (auditFile != null
          ? FileConsolidationAuditSink(file: auditFile)
          : InMemoryConsolidationAuditSink());
  final Consolidator consolidator = Consolidator(
    store: memoryStore,
    sectionIndex: sectionIndex,
    candidateGenerator: generator,
    clock: resolvedClock,
    configReader: configReader,
    watermarkStore: resolvedWatermarks,
    auditSink: resolvedAuditSink,
    // **候选转正步必须有 promoter**：不给的话这一步的稳定码恒是
    // `promote_skipped`，「攒够证据的候选到底转没转正」这件事在生产链路上
    // 永远没有答案。给上之后这步才有真实结论。
    promoter: CandidatePromoter(store: memoryStore),
    // 身份这条线的名字以人物表真名为准（条目 9）：L0 正文里那句「名字：xx」
    // 是渲染产物，改昵称或漏写都会让一致性校验看错人。
    personTable: personTable,
  );
  // 证据源（W1-1b）：扫心智目录产出证据项 + 水位缺口计数。
  final ConsolidationEvidenceSource evidenceSource =
      ConsolidationEvidenceSource(
        store: memoryStore,
        watermarks: resolvedWatermarks,
        clock: () => resolvedClock.now(),
      );
  final List<String> resolvedPortraitPersonaKeys =
      (portraitPersonaKeys ?? memoryStore.jail.allowedPersonaKeys)
          .where((String k) => k.trim().isNotEmpty)
          .toSet()
          .toList()
        ..sort();
  final PortraitStage? portraitStage =
      (portraitStore == null || portraitGenerator == null)
      ? null
      : PortraitStage(
          personaKey: portraitGenerator.personaKey,
          store: memoryStore,
          portraitStore: portraitStore,
          generator: portraitGenerator,
          auditSink: resolvedAuditSink,
          personaKeys: resolvedPortraitPersonaKeys,
          clock: () => resolvedClock.now(),
        );
  return ConsolidationAssembly(
    consolidator: consolidator,
    sectionIndex: sectionIndex,
    configReader: configReader,
    generator: generator,
    clock: resolvedClock,
    evidenceSource: evidenceSource,
    eventEpisodeSource: eventEpisodeSource,
    beforeCollect: beforeCollect,
    portraitStage: portraitStage,
    portraitPersonaKeys: resolvedPortraitPersonaKeys,
    netDiffObserver: netDiffObserver,
    // 水位仓库透传给装配：结算时刻与回看位要写进同一份水位里。
    watermarkStore: resolvedWatermarks,
    // **三库给齐就自动接上落库侧**（显式值优先）：见参数注释。
    lastActivityReader: lastActivityReader ??
        (taskDatabase != null &&
                recordsDatabase != null &&
                partnerDatabase != null
            ? buildLastActivityReader(
                taskDatabase: taskDatabase,
                recordsDatabase: recordsDatabase,
                partnerDatabase: partnerDatabase,
              )
            : null),
  );
}

/// 造一个生产侧净差观察器（契约 04 §4.3.7；G6-3）。
///
/// **为什么在这里造**：main.dart 本波只许在 buildConsolidationAssembly
/// 调用里加一个实参（白名单只放开那一处），不为观察器新增 import；本文件已经
/// import 了 [MemoryStore] 与 [PartnerDatabase]，由它把两个现成句柄包成观察器。
///
/// [partnerDatabase] 为 null（数据层没起来）时如实返回 null：没有库就没有基线
/// 表，硬造一个只会每轮在日志里刷一行「净差观察失败」。
NetDiffObserver? buildNetDiffObserver({
  required MemoryStore memoryStore,
  PartnerDatabase? partnerDatabase,
}) {
  final PartnerDatabase? db = partnerDatabase;
  if (db == null) return null;
  return NetDiffObserver(store: memoryStore, db: db);
}

/// 从心智目录重建单个人格的段索引（启动时或单测调用）。
///
/// **为什么必须重建**：`NarrativeSectionIndex` 是进程内派生表，重启后为空。
/// 空索引会让「每个 section 至多一条 active」的判定退化成「永远允许写」——
/// 那正是 §3.2.3 的结构约束想防的事。索引本身是可重建派生件（不是第二真源）。
Future<NarrativeSectionIndex> rebuildSectionIndex({
  required MemoryStore store,
  required String personaKey,
}) => rebuildSectionIndexForPersonas(
  store: store,
  personaKeys: <String>[personaKey],
);

/// 为全部已配置伙伴重建共享进程内段索引（多伙伴后台巩固必需）。
Future<NarrativeSectionIndex> rebuildSectionIndexForPersonas({
  required MemoryStore store,
  required Iterable<String> personaKeys,
}) async {
  final NarrativeSectionIndex index = NarrativeSectionIndex();
  for (final String pk in personaKeys.toSet()) {
    if (pk.trim().isEmpty) continue;
    final List<String> paths = await store.listArea(
      pk,
      MemoryArea.selfNarrative,
    );
    final List<NarrativeSegmentState> segments = <NarrativeSegmentState>[];
    for (final String path in paths) {
      final String fallbackId = path.split('/').last.replaceAll('.md', '');
      final String? raw = await store.readRaw(pk, path);
      final MemoryDocument? doc =
          raw == null ? null : MemoryDocument.tryParse(raw);
      if (doc == null) continue;
      final String? parsedSection = doc.sectionKey;
      final String sectionKey =
          (parsedSection != null && parsedSection.isNotEmpty)
          ? parsedSection
          : fallbackId;
      final String objectId =
          (doc.id != null && doc.id!.isNotEmpty) ? doc.id! : fallbackId;
      final String status = doc.status?.wire ?? MemoryStatus.candidate.wire;
      segments.add(
        NarrativeSegmentState(
          objectId: objectId,
          sectionKey: sectionKey,
          status: status,
        ),
      );
    }
    index.rebuild(pk, segments);
  }
  return index;
}

/// JSONL 巩固审计落盘器（串行队列，不阻塞同步 `record` 调用）。
class FileConsolidationAuditSink implements ConsolidationAuditSink {
  FileConsolidationAuditSink({required this.file});

  final File file;
  Future<void> _tail = Future<void>.value();

  @override
  void record(ConsolidationAuditRecord record) {
    final String line = '${jsonEncode(record.toJson())}\n';
    _tail = _tail.then((_) async {
      try {
        await file.parent.create(recursive: true);
        await file.writeAsString(line, mode: FileMode.append, flush: true);
      } on Object catch (error) {
        AppLogger.instance.w(
          '巩固审计落盘失败 type=${error.runtimeType}',
          tag: LogTag.db,
        );
      }
    });
  }

  /// 等待在飞审计行写盘完成。
  Future<void> flush() => _tail;
}

/// 统一生活日界调度与最多 90 天逐日补跑协调器（契约 `03` §3.9.1–§3.9.8）。
class DailyConsolidationCatchup {
  DailyConsolidationCatchup({
    required this.kv,
    required this.configReader,
    this.keyPrefix = 'partner.consolidation.last_day',
  });

  final WatermarkKv kv;
  final ConsolidationConfigReader configReader;
  final String keyPrefix;

  String keyFor(String personaKey) => '$keyPrefix.$personaKey';

  /// 计算并逐日执行补跑：从最近自动完成生活日 `(D, yesterday]` 从旧到新补跑，最多 90 天。
  Future<List<DateTime>> runCatchup({
    required String personaKey,
    required DateTime now,
    required Future<bool> Function(DateTime dayBoundary, {required int catchUpIndex})
        runDay,
    LogicalDaySettings? settings,
  }) async {
    final ConsolidationScheduleConfig cfg = configReader.read();
    final LogicalDaySettings effective = settings ?? LogicalDay.currentSettings;
    final DateTime todayLogical = LogicalDay.logicalTodayAt(now, effective);
    final DateTime yesterday = todayLogical.subtract(const Duration(days: 1));

    final String? savedRaw = await kv.read(keyFor(personaKey));
    final DateTime? lastCompleted =
        savedRaw == null ? null : tryParsePortraitDateKey(savedRaw);

    if (lastCompleted != null && yesterday.isBefore(lastCompleted)) {
      AppLogger.instance.w(
        '巩固补跑跳过 reason=clock_skew last=$savedRaw today=${portraitDateKey(todayLogical)}',
        tag: LogTag.router,
      );
      return const <DateTime>[];
    }

    if (!cfg.catchUp && lastCompleted != null) {
      return const <DateTime>[];
    }

    final List<DateTime> missing = <DateTime>[];
    if (lastCompleted == null) {
      missing.add(yesterday);
    } else {
      DateTime cursor = lastCompleted.add(const Duration(days: 1));
      while (!cursor.isAfter(yesterday)) {
        missing.add(cursor);
        cursor = cursor.add(const Duration(days: 1));
      }
    }

    if (missing.isEmpty) return const <DateTime>[];

    final int maxDays = cfg.catchUpMaxDays;
    List<DateTime> toRun = missing;
    if (missing.length > maxDays) {
      AppLogger.instance.w(
        '巩固补跑截断 reason=catchup_truncated missed=${missing.length} cap=$maxDays',
        tag: LogTag.router,
      );
      toRun = missing.sublist(missing.length - maxDays);
    }

    final List<DateTime> completed = <DateTime>[];
    for (int i = 0; i < toRun.length; i++) {
      final DateTime day = toRun[i];
      // 传入该生活日右边界（如次日 04:00），与 `runDailyRollupOnce(triggeredAt: boundary)` 区间语义一致。
      final DateTime boundary = LogicalDay.boundaryForLogicalDate(
        day,
        dayStartHour: effective.effectiveStartHour,
      ).dayEnd;
      final bool ok = await runDay(boundary, catchUpIndex: i + 1);
      if (!ok) break;
      await kv.write(keyFor(personaKey), portraitDateKey(day));
      completed.add(day);
    }
    return completed;
  }

  /// 正常日界回调成功后登记该日（仅自动触发调用，手动触发不调，§3.9.8）。
  Future<void> markDayCompleted(
    String personaKey,
    DateTime dayBoundary, {
    LogicalDaySettings? settings,
  }) async {
    final DateTime targetDay = LogicalDay.logicalTodayAt(
      dayBoundary.subtract(const Duration(seconds: 1)),
      settings,
    );
    await kv.write(keyFor(personaKey), portraitDateKey(targetDay));
  }
}

/// 巩固调度的句柄（可停）。
class ConsolidationScheduleHandle {
  ConsolidationScheduleHandle(this._timer);

  final Object _timer;

  void stop() {
    // 反射式取消会让本文件依赖实现细节；这里用 dynamic 调用，
    // 失败即忽略——定时器属于进程生命周期，进程退出自然结束。
    try {
      // ignore: avoid_dynamic_calls
      final dynamic t = _timer;
      final Object? cancel = t.cancel;
      if (cancel is Function) cancel();
    } catch (_) {
      /* 忽略：进程退出会带走定时器 */
    }
  }
}

/// 启动低频巩固调度（**间隔只在 [kConsolidationInterval] 一处取值**）。
///
/// ## 为什么是「定时 + 闸」而不是「事件驱动」
///
/// 契约 `03` §3.11.1 的调度条件包含「空闲窗口」与「抑制时段」——它们是
/// 时间条件，不是事件条件。事件驱动会让管线在用户刚说了一句话之后就跑，
/// 而那时空闲窗口还没成立。定时轮询 + 闸判定是这两个条件的直接实现。
///
/// ## 闸不放行时做什么
///
/// **什么都不做**：不推进水位、不写审计、不记 ERROR。这不是失败，
/// 是「现在不该跑」。日志只记一行 DEBUG 级别的原因码。
/// [personaKey] 是**值不是闭包**（W2-1 分键）：闭包写法会让同一个调度器在
/// 用户切换伙伴后把「另一个人的会话」当成本人的继续巩固，落到库里就是串数据。
/// 要跑几个人格，就各自 [startConsolidationSchedule] 一份，句柄各自持有、各自停。
Future<ConsolidationScheduleHandle> startConsolidationSchedule({
  required ConsolidationAssembly? Function() assembly,
  required String personaKey,
  Duration interval = kConsolidationInterval,
}) async {
  final Timer timer = Timer.periodic(interval, (Timer _) {
    final ConsolidationAssembly? a = assembly();
    if (a == null) return;
    // 一轮的实现只有一份（[runConsolidationOnce]）；这里只管「到点叫醒」。
    unawaited(runConsolidationOnce(assembly: a, personaKey: personaKey));
  });
  return ConsolidationScheduleHandle(timer);
}

/// 跑一轮巩固：定时与手动触发共用同一份实现。
Future<ConsolidationRunResult?> runConsolidationOnce({
  required ConsolidationAssembly assembly,
  required String personaKey,
  bool ignoreScheduleGates = false,
  bool runPortrait = true,
  DateTime? portraitTargetDay,
  void Function(String reasonCode)? onSkipped,
  void Function(String failureCode)? onPortraitFailed,
}) async {
  try {
    // **先把库表事实补成 episode，再收集证据**（W1-1a2 → W1-1b）。
    //
    // 顺序不能反：证据源只扫心智目录，而任务完成/观察段/触达回应
    // 都在库表里。先收集后补写，本轮必然看不到它们——表现就是
    // 「巩固一直在跑，但永远只有历史对象」。
    final EventEpisodeSource? writer = assembly.eventEpisodeSource;
    if (writer != null) {
      try {
        await writer.writeFromSources(
          personaKey: personaKey,
          // 回看窗口与调度间隔同量级：漏一轮不会永久丢事实
          // （episode 的幂等键是 sources，不是时间窗）。
          since: assembly.clock.now().subtract(kConsolidationInterval * 3),
        );
      } catch (_) {
        // 补写失败不阻断本轮：证据源仍会扫到已存在的对象。
      }
    }

    final Future<void> Function(String personaKey)? beforeCollect =
        assembly.beforeCollect;
    if (beforeCollect != null) {
      try {
        await beforeCollect(personaKey);
      } catch (error) {
        AppLogger.instance.w(
          '巩固前置抽取失败，继续收集已有证据 type=${error.runtimeType}',
          tag: LogTag.router,
        );
      }
    }

    // **先取证据，再判闸**：`newEvidenceCount` 是闸的输入之一，
    // 恒写 0 等于「永远没有新证据」，event_trigger 这条闸从不放行——
    // 那是「闸在、判据绿、管线永不跑」的又一形态。
    final ConsolidationEvidenceSource? source = assembly.evidenceSource;
    final List<ConsolidationEvidenceItem> evidence = source == null
        ? const <ConsolidationEvidenceItem>[]
        : await source.collect(personaKey: personaKey);
    final int newCount = source == null
        ? 0
        : await source.countNewSince(personaKey);

    // ---- 空闲闸的输入：**最后一次真实活动**，不是「现在」----
    //
    // ## 修前的事实（审计 A4-03，P0）
    //
    // 这里原本是 `lastActivityAt: assembly.clock.now()`，即每个 tick 都宣布
    // 「刚刚有活动」。`_idleOk` 于是算出空闲恒为 0 分钟 < `idleWindowMinutes`
    // （默认 180），`decision.allowed` 恒 false——**巩固管线在真机上从未
    // 运行过一轮**，L1 因此永不产出，`docs/ACCEPTANCE.md` G1 的「已装配」
    // 被当成了「已运行」。
    //
    // ## 现在的取值顺序
    //
    // 1. **进程内活动钟**（`PartnerActivityClock.shared`）：本轮对话入口
    //    写入，精确到「用户刚刚说过话」；
    // 2. **库里的真实时间**（`lastActivityReader`）：进程重启后内存值丢了，
    //    回落查 `tasks.completed_at` / `outreach_effects.responded_at` /
    //    `partner_sessions.updated_at` 的最大值；
    // 3. **两者都没有 → null**：`_idleOk` 对 null 的语义是「视为已空闲」
    //    （`ConsolidationScheduleGate`），这正是首装用户的正确处置——
    //    没有任何活动记录时不该假装刚刚活动过。
    //
    // **为什么不在没有信号时退回 `now()`**：那正是本条 P0 的成因。
    // 「不知道」必须诚实表达为 null，让闸按「已空闲」放行。
    final DateTime? lastActivity = await assembly.resolveLastActivityAt();
    // ---- 结算时刻：上一轮**真的跑成**的那一次 ----
    //
    // 调度闸的最小间隔闸读它。传 null 等于「从来没跑成过」，
    // 闸会把这一轮当成首次运行放行——「上次成功是什么时候」没人告诉它。
    //
    // 读水位失败不该让本轮停摆：水位是派生状态，读坏时按「没有历史」处理，
    // 闸照常判，只是间隔闸会放行本轮。
    PersonaWatermark watermark = PersonaWatermark(personaKey: personaKey);
    try {
      watermark = await assembly.watermarkStore?.load(personaKey) ?? watermark;
    } catch (error) {
      // 读失败只留一行 WARN：闸拿不到历史，不等于这一轮不能跑。
      AppLogger.instance.w(
        '水位读取失败 type=${error.runtimeType}',
        tag: LogTag.router,
      );
    }
    final ConsolidationScheduleState state = ConsolidationScheduleState(
      now: assembly.clock.now(),
      lastConsolidationAt: watermark.lastCompletedAt,
      lastActivityAt: lastActivity,
      newEvidenceCount: newCount,
      l2SignificanceDelta: 0,
    );
    final ConsolidationScheduleDecision decision = ignoreScheduleGates
        ? assembly.gate.evaluateManual(state)
        : assembly.gate.evaluate(state);
    if (!decision.allowed) {
      // **不是失败**：只是现在不该跑。留一行稳定码便于排查「为什么从不巩固」。
      //
      // 修前这里是**裸 return**，一句日志都没有——设备上表现为
      // 「装配就绪之后就永远安静」，无法区分「没到点」与「闸门判死了」。
      AppLogger.instance.i(
        '巩固本轮跳过 reason=${decision.reasonCode} '
        'newEvidence=$newCount',
        tag: LogTag.router,
      );
      onSkipped?.call(decision.reasonCode);
      return null;
    }
    if (source == null) {
      // 证据源没装配：如实留痕并跳过。**不喂空列表硬跑**——
      // 那会让管线走完一轮、水位推进、审计写一条「跑过了」，
      // 而实际上一个证据都没看过。
      AppLogger.instance.w(
        '巩固跳过 reason=evidence-source-absent',
        tag: LogTag.router,
      );
      onSkipped?.call('evidence-source-absent');
      return null;
    }
    // ---- 净差观察点②：**巩固开始前**（契约 04 §4.3.7；G6-3）----
    //
    // 摆在闸门放行之后、consolidator.run 之前，不是「越早越好」：
    // 闸门判死（免打扰时段 / 证据不够）与证据源缺席这两条路径上，本轮根本不跑，
    // 此时观察会把本该属于**下一轮**的净差提前推进基线吞掉——用户手改过的对象
    // 于是在任何一轮里都不会作为「新增/变化」出现。只有真要跑一轮才采这一次。
    //
    // 失败口径：净差只是下一轮 user message 的附加行，不是本轮的输入。
    // 观察失败记一行 WARN 后继续跑巩固，绝不许因为「附加行没算出来」把这一轮
    // 判成没跑成（那会让用户看到「跑完一轮」变成「这一轮没跑成」，因果错位）。
    final DateTime roundStartedAt = assembly.clock.now();
    try {
      await assembly.netDiffObserver?.observe(
        personaKey: personaKey,
        now: roundStartedAt,
      );
    } catch (error) {
      AppLogger.instance.w(
        '净差观察失败，巩固前这一处不注入 error=${error.runtimeType}',
        tag: LogTag.router,
      );
    }
    // 真跑一轮：证据来自心智目录（W1-1b）。
    final ConsolidationRunResult result = await assembly.consolidator.run(
      ConsolidationRequest(personaKey: personaKey, evidence: evidence),
    );
    for (final ConsolidationWriteRecord write in result.writes) {
      PartnerDomainEventBus.shared.emit(
        SelfNarrativeUpdatedEvent(
          personaKey: personaKey,
          sectionKey: write.sectionKey,
          revision: write.revision,
          occurredAt: assembly.clock.now(),
        ),
      );
    }
    // 巩固后确定性重算并落盘 L2（契约 03 §3.4.5 / V1.3-W5b）。
    await recomputeAndPersistSelfState(
      store: source.store,
      personaKey: personaKey,
      clock: assembly.clock.now,
      preCollectedEvidence: evidence,
    );
    // 同一轮先 L1/L2 再 L4（契约 03 §3.8.1）：同一批证据，不读 L1 新正文。
    // 跨伙伴共享画像模式下，每自然/逻辑日仅执行一次统一跨伙伴提炼（手动触发允许强制刷新）。
    bool portraitThrew = false;
    PortraitStageResult? portrait;
    if (runPortrait && assembly.portraitStage != null) {
      portrait = assembly.isSharedPortraitMode
          ? await assembly.runSharedPortraitOnce(
              personaKeys: assembly.portraitPersonaKeys,
              fallbackEvidence: evidence,
              targetDay: portraitTargetDay,
              force: ignoreScheduleGates,
              onError: (Object error, StackTrace _) {
                portraitThrew = true;
                onPortraitFailed?.call(portraitFailureCode(error));
              },
            )
          : await assembly.runPortraitAfterConsolidation(
              evidence: evidence,
              targetDay: portraitTargetDay,
              onError: (Object error, StackTrace _) {
                portraitThrew = true;
                onPortraitFailed?.call(portraitFailureCode(error));
              },
            );
    }
    // 「落盘了但没法看」（模型没接上、八格全空）走的是正常返回而不是异常，
    // 只看 onError 会把这类失败当成功（D116）。两条通道都要，互不替代。
    final String? stageFailure = portrait?.failureCode;
    if (stageFailure != null) onPortraitFailed?.call(stageFailure);
    // ---- 结算：仅当本轮真正完成且模型/画像无空返回、解析失败或异常时推进冷却时间戳 ----
    //
    // 模型空返回、JSON 解析/校验失败或通道异常时，严禁推进 `lastCompletedAt`
    // 冷却时间戳，避免把一次失败的空跑锁入 24 小时冷却期。
    final bool l1ModelFailed = _isModelOrParseFailure(
      assembly.generator.lastReason,
    );
    final bool portraitModelFailed =
        runPortrait &&
        assembly.portraitStage != null &&
        (portraitThrew ||
            portrait == null ||
            _isPortraitCooldownBlockingFailure(stageFailure));
    if (result.success && !l1ModelFailed && !portraitModelFailed) {
      try {
        await assembly.watermarkStore?.markCompleted(
          personaKey,
          assembly.clock.now(),
        );
      } catch (error) {
        AppLogger.instance.w(
          '水位结算写失败 type=${error.runtimeType}',
          tag: LogTag.router,
        );
      }
    }
    return result;
  } catch (_) {
    /* 巩固失败不影响主流程；错误已在管线内部记审计 */
    onSkipped?.call('exception');
    return null;
  }
}

/// 判断 L1 候选生成是否因模型空返回 / 解析失败 / 通道异常失败（严禁推进冷却）。
bool _isModelOrParseFailure(String? reason) {
  if (reason == null || reason.isEmpty) return false;
  return reason == 'empty-response' ||
      reason == 'bad-json' ||
      reason.startsWith('model-error:') ||
      reason.startsWith('model-unexpected:') ||
      reason.startsWith('validation-failed:');
}

/// 判断 L4 画像阶段是否因空返回 / 解析失败 / 校验失败 / 异常失败（严禁推进冷却）。
bool _isPortraitCooldownBlockingFailure(String? failureCode) {
  if (failureCode == null || failureCode.isEmpty) return false;
  return failureCode == 'empty-response' ||
      failureCode == 'bad-json' ||
      failureCode == 'not-an-object' ||
      failureCode == 'no-cells' ||
      failureCode == 'no-model-channel' ||
      failureCode == 'evidence_ref_missing' ||
      failureCode.startsWith('model-error:') ||
      failureCode.startsWith('model-unexpected:') ||
      failureCode.startsWith('validation-failed:') ||
      failureCode.startsWith('write-rejected:');
}

/// 确定性重算并落盘 L2 `self_state.md`（契约 `03` §3.4 / `V1.3-W5b`）。
///
/// 由巩固轮尾与启动/日界重建入口共用，输入未变时由 [SelfStateRenderer.persist] 跳过写入。
Future<bool> recomputeAndPersistSelfState({
  required MemoryStore store,
  required String personaKey,
  DateTime Function()? clock,
  List<ConsolidationEvidenceItem>? preCollectedEvidence,
}) async {
  try {
    final DateTime Function() nowFn = clock ?? DateTime.now;
    final List<ConsolidationEvidenceItem> evidence =
        preCollectedEvidence ??
        await ConsolidationEvidenceSource(
          store: store,
          watermarks: WatermarkStore(kv: InMemoryWatermarkKv()),
          clock: nowFn,
        ).collect(personaKey: personaKey);

    final List<L2Evidence> inputs = <L2Evidence>[];
    for (final ConsolidationEvidenceItem item in evidence) {
      final String? type = item.type;
      if (type != 'episode' &&
          type != 'impression_relation' &&
          type != 'belief') {
        continue;
      }
      inputs.add(
        L2Evidence(
          objectId: item.objectId,
          revision: item.revision,
          type: type!,
          occurredAt: item.occurredAt ?? nowFn(),
          salience: item.salience,
          confidence: item.confidence,
          status: item.status,
        ),
      );
    }
    final SelfState state = SelfStateComputer(clock: nowFn).compute(
      personaKey: personaKey,
      evidence: inputs,
    );
    return await SelfStateRenderer.persist(
      store: store,
      personaKey: personaKey,
      state: state,
      clock: nowFn,
    );
  } catch (error) {
    AppLogger.instance.w(
      'self_state 重算失败 persona=$personaKey type=${error.runtimeType}',
      tag: LogTag.router,
    );
    return false;
  }
}
