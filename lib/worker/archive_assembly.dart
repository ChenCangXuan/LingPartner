/// 归档链的生产装配（W1-1a）：把 [Archiver] 与 [ContextGovernor] 装进生产。
///
/// ## 为什么在 `lib/worker/` 而不是 `lib/router/`
///
/// `main` 有一条源码级反向断言：`lib/router/`
/// 下除 `consolidation.dart` 外不得有文件 import 它。同一条纪律的意图是
/// 「Router 热路径不得持有记忆写入口的句柄」，而 [Archiver] 正是记忆写入口
/// （走 `MemoryStore.write`）。`lib/worker/consolidation_assembly.dart` 已为
/// 同一条断言搬过一次家，本文件沿用那个位置。
///
/// ## 施工前的事实
///
/// `Archiver`（`archive.dart`）零生产构造点，`ContextGovernor`
/// （`GenerationState`）零生产使用，`buildArchive:` 全库零命中。
/// 触发判定在跑、编号在生成、代际在轮换，**但没有一行代码把 `SessionArchive`
/// 交给 `Archiver` 落盘**——表现是「巩固管线永远没有 episode 可读」。
///
/// 本文件只做装配与「从真实事实造文档」，不实现归档逻辑（`archive.dart` 的），
/// 也不实现治理编排（`ContextGovernor` 的）。
///
/// ## `didWhat` / `openItems` 的真实来源
///
/// `worker_assignments` 表（`WorkerAssignmentStore.listForPersona`）。**取不到就
/// 不归档**：返回 null 并留一条 `archive_skipped reason=no_source`，绝不编一条
/// 「本轮完成了若干工作」凑数——那正是本卡要消灭的失败形态。
library;

import '../core/logging/app_logger.dart';
import '../data/db/databases.dart';
import '../data/db/worker_assignment_store.dart';
import '../data/memory/memory_store.dart';
import '../router/archive.dart';
import '../router/router_service.dart';
import '../router/session_rotation.dart';

/// 一条「派过什么活」的真实事实（从 `worker_assignments` 行投影而来）。
///
/// 刻意只带可引用的字段：正文、报告全文都不进这里——归档是引用节点不是副本。
class ArchiveTurnFact {
  const ArchiveTurnFact({
    required this.assignmentId,
    required this.workerSessionId,
    required this.title,
    this.reportState,
    this.reportSummary = '',
    this.isRunning = false,
  });

  /// `worker_assignments.id`（`task:` 前缀进 `relatedIds`）。
  final String assignmentId;

  /// `worker_assignments.session_id`（Worker 自己的 DSH 会话 id）。
  final String workerSessionId;

  /// `worker_assignments.title`（≤80 字符，天然在 `noteLimit` 内）。
  final String title;

  /// `latest_report_state`（五态闭集，可空）。
  final String? reportState;

  /// `latest_report_summary`（可空）。
  final String reportSummary;

  /// `activity == 'working'` 或 `stop_state == 'running'`。
  final bool isRunning;
}

/// 归档装配体：一份 persona 一套。
///
/// 持有 [Archiver]（写入口）、[GenerationState]（代际编号）与序号计数器。
class ArchiveAssembly {
  ArchiveAssembly({
    required MemoryStore store,
    required this.personaKey,
    required Future<List<ArchiveTurnFact>> Function() loadFacts,
    required this.sessionId,
    this.policy = const ArchivePolicy(),
    void Function(ArchiveAuditRecord record)? auditSink,
    DateTime Function()? clock,
  }) : _loadFacts = loadFacts,
       archiver = Archiver(
         store: store,
         personaKey: personaKey,
         policy: policy,
         auditSink: auditSink,
         clock: clock,
         // **必须给真实已知集合**：默认解析器返回空集 → 任何 sources 都解析不到
         // → 校验器按 memory-unknown-commit 拒写（fail-closed 是刻意的，
         // `Archiver`）。不给就是「装上了但永远写不进」。
         contextResolver: (SessionArchive document) =>
             MemoryValidationContextExtra(
               knownSessionIds: <String>{sessionId},
               knownTaskIds: <String>{
                 for (final String id in document.relatedIds)
                   if (id.startsWith('task:')) id.substring(5),
               },
             ),
       );

  final String personaKey;
  final String sessionId;
  final ArchivePolicy policy;

  final Future<List<ArchiveTurnFact>> Function() _loadFacts;

  /// 生产写入口（测试也直连它做单元断言）。
  final Archiver archiver;

  final GenerationState _generation = GenerationState();

  int _sequence = 0;

  int get sequence => _sequence;

  /// Router 热路径的入口：把一个真实 [ArchiveDecision] 变成一次治理。
  ///
  /// **守卫不变量**：`ContextGovernor.govern` 内部会**重新**跑一次
  /// `ArchiveTrigger.evaluate`，入参（usedTokens/contextWindow/policy）必须与
  /// 调用方的 decision 同源，否则「判定说该归档、治理说不该」会在生产里
  /// 静默地什么都不做。这里直接把 decision 的原值喂回去，policy 同源（构造参数）。
  Future<ArchiveGovernResult> archiveForDecision(
    ArchiveDecision decision,
    DateTime now,
  ) async {
    final List<ArchiveTurnFact>? facts = await _factsOrNull();
    if (facts == null) {
      return const ArchiveGovernResult.skipped('no_source');
    }
    final ContextGovernor governor = ContextGovernor(
      archiver: archiver,
      generation: _generation,
      rotationPolicy: const SessionRotationPolicy(),
      archivePolicy: policy,
    );
    final GovernorOutcome outcome = await governor.govern(
      usedTokens: decision.usedTokens,
      contextWindow: decision.contextWindow,
      state: SessionState(
        sessionId: sessionId,
        generation: _generation.generationNumber,
        lastActivityAt: now,
      ),
      now: now,
      buildArchive: (ArchiveDecision d) =>
          buildArchive(decision: d, facts: facts, now: now),
    );
    AppLogger.instance.i(
      '${outcome.logLine()} id=${outcome.archiveId ?? 'none'}',
      tag: LogTag.router,
    );
    return ArchiveGovernResult(
      ended: outcome.generationEnded,
      archiveId: outcome.archiveId,
      reason: outcome.reasonCode,
    );
  }

  Future<List<ArchiveTurnFact>?> _factsOrNull() async {
    try {
      return await _loadFacts();
    } catch (error) {
      // 读不到真实事实就不归档：编事实比不归档更坏。
      AppLogger.instance.w(
        'archive_skipped reason=no_source type=${error.runtimeType}',
        tag: LogTag.router,
      );
      return null;
    }
  }

  /// 从真实事实造一份合法 [SessionArchive]。
  ///
  /// 每条字段都对得上 `SessionArchive.contentDefects()` 的判据：
  /// - `summary` 带时间锚点（`yyyy-MM-dd`）与对象引用（编号字面量）；
  /// - `sourceMemoryIds` 非空且可被 [Archiver.contextResolver] 解析；
  /// - `didWhat[].assigned` 非空、≤[ArchiveWorkEntry.noteLimit]；
  /// - `openItems[].detail` 非空、≤[ArchiveOpenItem.noteLimit]。
  SessionArchive buildArchive({
    required ArchiveDecision decision,
    required List<ArchiveTurnFact> facts,
    required DateTime now,
  }) {
    _sequence++;
    // **编号形态单点**：`arch-YYYYMMDDHHmmss-0001`。
    // `episodePath => 'episodes/$episodeId.md'`，所以 episodeId 取同一串，
    // 落盘才是 `episodes/arch-*.md`。**不用** `StampedId.episode` 的 26 位
    // Crockford（`StampedId`）——混用会让 `episodes/` 下出现两种 ID 形态。
    final String id = SessionArchive.makeId(now: now, sequence: _sequence);
    final List<ArchiveTurnFact> worked = facts
        .where((ArchiveTurnFact f) => f.workerSessionId.isNotEmpty)
        .toList();

    final List<ArchiveWorkEntry> didWhat = <ArchiveWorkEntry>[
      for (final ArchiveTurnFact f in worked)
        ArchiveWorkEntry(
          workerSessionId: f.workerSessionId,
          assigned: _clip(f.title, ArchiveWorkEntry.noteLimit),
          outcome: _outcomeOf(f),
          detail: _clip(f.reportSummary, ArchiveWorkEntry.noteLimit),
          artifactIds: <String>[
            if (f.assignmentId.isNotEmpty) 'task:${f.assignmentId}',
          ],
        ),
    ];

    final List<ArchiveOpenItem> openItems = <ArchiveOpenItem>[
      for (final ArchiveTurnFact f in worked)
        if (f.isRunning)
          ArchiveOpenItem(
            kind: ArchiveOpenKind.runningWorker,
            detail: _clip(f.title, ArchiveOpenItem.noteLimit),
            relatedId: 'task:${f.assignmentId}',
          ),
    ];

    return SessionArchive(
      id: id,
      // 引用节点 ID 与编号同串，保证 `episodes/` 下只出现一种 ID 形态。
      episodeId: id,
      personaKey: personaKey,
      generation: _generation.generationNumber,
      startedAt: now.subtract(const Duration(minutes: 1)),
      endedAt: now,
      summary: _clip(
        '${_stamp(now)} 上下文占用 '
        '${(decision.effectiveRatio * 100).toStringAsFixed(0)}% 触发归档，'
        '涉及 ${didWhat.length} 条派活（$id）',
        SessionArchive.summaryLimit,
      ),
      conclusion: didWhat.isEmpty
          ? '结论：本代际无 Worker 派发，仅上下文轮换。'
          : '结论：本代际 ${didWhat.length} 条派活已归档为引用节点。',
      salience: 0.5,
      sourceMemoryIds: <String>['session:$sessionId'],
      didWhat: didWhat,
      openItems: openItems,
      relatedIds: <String>[
        'session:$sessionId',
        for (final ArchiveTurnFact f in worked)
          if (f.assignmentId.isNotEmpty) 'task:${f.assignmentId}',
      ],
      trigger: decision,
    );
  }

  /// 报告的稳定编号（供日志；不含正文）。
  String get currentGenerationLabel => _generation.generationLabel;

  /// 报告态 → [ArchiveWorkOutcome] 闭集。映射不到按 `done`（不编第五种状态）。
  static ArchiveWorkOutcome _outcomeOf(ArchiveTurnFact f) {
    if (f.isRunning) return ArchiveWorkOutcome.running;
    return switch (f.reportState) {
      'failed' => ArchiveWorkOutcome.failed,
      'canceled' || 'cancelled' => ArchiveWorkOutcome.canceled,
      _ => ArchiveWorkOutcome.done,
    };
  }

  static String _clip(String text, int limit) {
    final String trimmed = text.trim();
    if (trimmed.length <= limit) return trimmed;
    return trimmed.substring(0, limit - 1);
  }

  static String _stamp(DateTime at) {
    String two(int v) => v.toString().padLeft(2, '0');
    return '${at.year}-${two(at.month)}-${two(at.day)} '
        '${two(at.hour)}:${two(at.minute)}';
  }
}

/// `archiveForDecision` 的结果（不含正文）。
class ArchiveGovernResult {
  const ArchiveGovernResult({
    required this.ended,
    required this.archiveId,
    required this.reason,
  });

  const ArchiveGovernResult.skipped(String reason)
    : ended = false,
      archiveId = null,
      reason = 'skipped:$reason';

  /// 本代际是否该结束（真 → Router 侧才 rotate）。
  final bool ended;

  /// 写成功时的归档编号。
  final String? archiveId;

  /// 稳定原因码（`archived_and_rotated` / `accumulating_after_failure` / …）。
  final String reason;
}

/// 生产安装入口（`main.dart` 启动装配块调它）。
///
/// **容错不抛**：数据层没起来（`store`/`partnerDatabase` 为 null）时只记一行
/// 日志并返回 null——归档装配失败不得阻断启动，与数据层自检的处置一致。
/// 装上后 `RouterService.archiveSink` 非空，「会话达到轮换阈值」时会真的落盘。
ArchiveAssembly? installArchiveAssembly({
  required MemoryStore? store,
  required PartnerDatabase? partnerDatabase,
  required Set<String> personaKeys,
  required String sessionId,
  String Function(String personaKey)? sessionIdForPersona,
  ArchivePolicy policy = const ArchivePolicy(),
  Future<void> Function(String personaKey, DateTime now)? beforeArchive,
}) {
  if (store == null || partnerDatabase == null || personaKeys.isEmpty) {
    AppLogger.instance.w(
      '归档装配跳过 reason=no-data-layer',
      tag: LogTag.router,
    );
    return null;
  }
  // **每个 persona 一套装配体**，sink 按「当前轮次的 persona」分派。
  //
  // 修前是 `personaKeys.first` + 单个 sink：多 persona 部署下，
  // 第二个 persona 的会话归档会被写进**第一个** persona 的目录树。
  // 那是静默的数据错位——校验器不会拦（路径合法），用户也看不出，
  // 只有翻 `personas/<key>/episodes/` 时才会发现「我的经历怎么在他的目录里」。
  final Map<String, ArchiveAssembly> assemblies = <String, ArchiveAssembly>{
    for (final String key in personaKeys)
      key: buildArchiveAssembly(
        store: store,
        partnerDatabase: partnerDatabase,
        personaKey: key,
        sessionId: sessionIdForPersona?.call(key) ?? sessionId,
        policy: policy,
      ),
  };
  final ArchiveAssembly primary = assemblies[personaKeys.first]!;

  RouterService.archiveSink = (
    ArchiveDecision decision,
    DateTime now,
    String personaKey,
  ) async {
    // **按轮次 persona 分派**；未知 persona 退到 primary 并留痕。
    //
    // 为什么不直接跳过：`archiveSink` 的返回值会影响代际轮换
    // （`ended` 决定是否 rotate）。未知 persona 时静默不归档会让那一轮
    // 既不落盘也不轮换，比「落到 primary 并记一行警告」更难排查。
    final ArchiveAssembly? target = assemblies[personaKey];
    if (target == null) {
      AppLogger.instance.w(
        '归档 persona 未装配，退到 primary persona=$personaKey',
        tag: LogTag.router,
      );
    }
    if (beforeArchive != null) {
      try {
        await beforeArchive(personaKey, now);
      } catch (error) {
        AppLogger.instance.w(
          '归档前对话抽取失败 type=${error.runtimeType}',
          tag: LogTag.router,
        );
      }
    }
    final ArchiveGovernResult result =
        await (target ?? primary).archiveForDecision(decision, now);
    return (ended: result.ended, archiveId: result.archiveId);
  };
  AppLogger.instance.i(
    '归档装配就绪 personas=${personaKeys.length} session=$sessionId',
    tag: LogTag.router,
  );
  return primary;
}

/// 从生产库装一份 [ArchiveAssembly]。
///
/// `loadFacts` 读 `worker_assignments`：只取非归档行，按 `updatedAt` 倒序
/// （库侧已排序），**不猜也不补**。表中没有派活时不返回 null——空列表是合法
/// 事实（「本代际没有派活」），此时归档正文写「无 Worker 派发」，不编记录。
ArchiveAssembly buildArchiveAssembly({
  required MemoryStore store,
  required PartnerDatabase partnerDatabase,
  required String personaKey,
  required String sessionId,
  ArchivePolicy policy = const ArchivePolicy(),
  void Function(ArchiveAuditRecord record)? auditSink,
  DateTime Function()? clock,
}) {
  final WorkerAssignmentStore assignments = WorkerAssignmentStore(
    db: partnerDatabase,
  );
  return ArchiveAssembly(
    store: store,
    personaKey: personaKey,
    sessionId: sessionId,
    policy: policy,
    auditSink: auditSink,
    clock: clock,
    loadFacts: () async {
      final List<WorkerAssignmentRow> rows = await assignments.listForPersona(
        personaKey,
      );
      return <ArchiveTurnFact>[
        // **不带 sessionId 的行跳过**：没有可引用会话 id 的派活进不了归档
        // （`contentDefects` 会按 `work_missing_session_id` 整份拒写）。
        for (final WorkerAssignmentRow row in rows)
          if (row.sessionId.isNotEmpty)
            ArchiveTurnFact(
              assignmentId: row.id,
              workerSessionId: row.sessionId,
              title: row.title,
              reportState: row.latestReportState,
              reportSummary: row.latestReportSummary ?? '',
              isRunning:
                  row.activity == 'working' || row.stopState == 'running',
            ),
      ];
    },
  );
}

/// 简易工厂：只要 `Archiver`（测试与只需写入口的调用方用）。
///
/// 返回 null 表示装配不可用（store/persona 缺失）——**不抛**：装配失败不得
/// 阻断启动，与 `bootstrapPartnerDataLayer` 的处置一致（失败留日志、界面明示）。
Archiver? buildArchiver({
  required MemoryStore? store,
  required String? personaKey,
  ArchivePolicy policy = const ArchivePolicy(),
  void Function(ArchiveAuditRecord record)? auditSink,
  DateTime Function()? clock,
  MemoryValidationContextExtra Function(SessionArchive archive)? contextResolver,
}) {
  if (store == null || personaKey == null || personaKey.isEmpty) return null;
  return Archiver(
    store: store,
    personaKey: personaKey,
    policy: policy,
    auditSink: auditSink,
    clock: clock,
    // 未给解析器时保持 fail-closed：空集 = 任何 sources 都解析不到 = 拒写。
    // 不在这里悄悄放宽——那会让「引用链成立」失去判据。
    contextResolver:
        contextResolver ?? (SessionArchive _) => const MemoryValidationContextExtra(),
  );
}
