/// 会话轮换与代际治理（契约 `02` §2.15.1、§2.15.2、§2.15.4；RW-15）。
///
/// 三个类各管一条契约线：
/// - [SessionRotationPolicy]：B4 的四条判定（对话框常驻、会话不常驻）。
///   「同一会话」的判据必须落成**一行可查的状态**（[SessionState.toLine]），
///   不能靠模型的记忆判断——那既不可审计也不可回放。
/// - [GenerationState] + [PersonaSnapshot]：§2.15.4 / `03` §3.5.5 的人格段冻结。
///   一次代际内逐字节不变，只有代际边界才重新基线化。
/// - [ContextGovernor]：把「90% 触发 → 写记忆 → 结束代际 → 新代际」串成纯编排，
///   失败路径与 `04` §4.7.1 逐条一致（失败不结束、连续 3 次强制结束）。
///
/// 时间一律显式入参：本文件的判定全部可重放，测试给的 `now` 就是唯一时间源。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show BooleanExpressionOperators, OrderingTerm, Value;

import '../data/db/databases.dart';
import '../data/memory/local_day.dart';
import '../partner/persona_renderer.dart';
import '../partner/self_state_computer.dart';
import 'archive.dart';
export 'partner_activity_clock.dart';

part 'persona_snapshot.dart';

/// 会话状态——**一行可查**（§2.15.1 末段的硬要求）。
///
/// 为什么用 `key=value | key=value` 而不是 JSON：这一行要能被 grep 到、
/// 能在崩溃后由人工读出，且与 `journal/events.md` 的形态保持一致。
/// 序列化必须可逆：[toLine] 与 [parse] 是一对，round-trip 有测试兜着。
class SessionState {
  const SessionState({
    required this.sessionId,
    required this.generation,
    required this.lastActivityAt,
    this.openAskCount = 0,
    this.runningWorkerCount = 0,
    this.unreadReportCount = 0,
    this.activeArchiveId,
  });

  /// 当前会话 ID（换代际即换 ID，不复用）。
  final String sessionId;

  /// 会话代际序号（从 1 起单调递增）。
  final int generation;

  /// 上一次活动时间：静默时长的唯一起算点。
  final DateTime lastActivityAt;

  /// open ask 条数（§2.15.1「未结事项」第 1 项）。
  final int openAskCount;

  /// 在跑的 Worker 数（第 2 项）。
  final int runningWorkerCount;

  /// 未读报告数（第 3 项）。
  final int unreadReportCount;

  /// 本代际结束时产生的归档编号（可空）。有它才能「靠常驻摘要 + 归档检索接上」。
  final String? activeArchiveId;

  /// 「有未结事项」的唯一判据：三项计数任一为正。
  ///
  /// 刻意不用布尔字段：布尔会漂成「上一轮设成 true 忘了关」，
  /// 而计数可以被 Worker/提醒域各自维护并自然归零。
  bool get hasOpenItems =>
      openAskCount > 0 || runningWorkerCount > 0 || unreadReportCount > 0;

  String get generationLabel => 'gen-$generation';

  SessionState touch(DateTime at) => SessionState(
    sessionId: sessionId,
    generation: generation,
    lastActivityAt: at,
    openAskCount: openAskCount,
    runningWorkerCount: runningWorkerCount,
    unreadReportCount: unreadReportCount,
    activeArchiveId: activeArchiveId,
  );

  SessionState withArchive(String archiveId) => SessionState(
    sessionId: sessionId,
    generation: generation,
    lastActivityAt: lastActivityAt,
    openAskCount: openAskCount,
    runningWorkerCount: runningWorkerCount,
    unreadReportCount: unreadReportCount,
    activeArchiveId: archiveId,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'session_id': sessionId,
    'generation': generation,
    'last_activity_at': ArchiveTime.iso8601(lastActivityAt),
    'open_ask': openAskCount,
    'workers': runningWorkerCount,
    'unread': unreadReportCount,
    if (activeArchiveId != null) 'archive': activeArchiveId,
  };

  static DateTime _normalizeParsedTimestamp(DateTime rawAt, String source) {
    final bool hasUtcSuffix = source.endsWith('Z') || source.endsWith('z');
    return hasUtcSuffix ? rawAt.toUtc() : rawAt.toLocal();
  }

  factory SessionState.fromJson(Map<String, Object?> json) {
    final String rawLast = json['last_activity_at']! as String;
    return SessionState(
      sessionId: json['session_id'] as String,
      generation: json['generation'] as int,
      lastActivityAt: _normalizeParsedTimestamp(
        DateTime.parse(rawLast),
        rawLast,
      ),
      openAskCount: (json['open_ask'] as int?) ?? 0,
      runningWorkerCount: (json['workers'] as int?) ?? 0,
      unreadReportCount: (json['unread'] as int?) ?? 0,
      activeArchiveId: json['archive'] as String?,
    );
  }

  /// 那一行状态。字段顺序固定，保证「同一状态两次写出逐字节相同」。
  String toLine() {
    final StringBuffer out = StringBuffer()
      ..write('session=$sessionId')
      ..write(' | gen=$generation')
      ..write(' | last=${ArchiveTime.iso8601(lastActivityAt)}')
      ..write(' | open_ask=$openAskCount')
      ..write(' | workers=$runningWorkerCount')
      ..write(' | unread=$unreadReportCount')
      ..write(' | archive=${activeArchiveId ?? '-'}');
    return out.toString();
  }

  /// 解析 [toLine] 的形态。字段缺失或形态不符返回 null（**不猜默认值**：
  /// 一行残缺的状态若被补成「无未结事项」，就会把还在跑的 Worker 判没了）。
  static SessionState? parse(String line) {
    final List<String> parts = line
        .split('|')
        .map((String s) => s.trim())
        .where((String s) => s.isNotEmpty)
        .toList(growable: false);
    final Map<String, String> fields = <String, String>{};
    for (final String part in parts) {
      final int eq = part.indexOf('=');
      if (eq <= 0) continue;
      fields[part.substring(0, eq)] = part.substring(eq + 1);
    }
    final String? sessionId = fields['session'];
    final String? generation = fields['gen'];
    final String? last = fields['last'];
    if (sessionId == null || generation == null || last == null) return null;
    final int? gen = int.tryParse(generation);
    final DateTime? rawAt = DateTime.tryParse(last);
    if (gen == null || rawAt == null) return null;
    final DateTime at = _normalizeParsedTimestamp(rawAt, last);
    final int? openAsk = int.tryParse(fields['open_ask'] ?? '0');
    final int? workers = int.tryParse(fields['workers'] ?? '0');
    final int? unread = int.tryParse(fields['unread'] ?? '0');
    if (openAsk == null || workers == null || unread == null) return null;
    final String? archive = fields['archive'];
    return SessionState(
      sessionId: sessionId,
      generation: gen,
      lastActivityAt: at,
      openAskCount: openAsk,
      runningWorkerCount: workers,
      unreadReportCount: unread,
      activeArchiveId: (archive == null || archive == '-') ? null : archive,
    );
  }

  @override
  String toString() => toLine();
}

/// 进程级的「最后一次真实伙伴活动」记录点（契约 `03` §3.11.1 的空闲闸输入）。
///
/// ## 为什么需要它（审计 A4-03）
///
/// `buildConsolidationAssembly` 每个 tick 都把 `lastActivityAt` 写成
/// `clock.now()`，于是 `_idleOk` 算出的空闲恒为 0 分钟 < `idleWindowMinutes`(180)，
/// `decision.allowed` 恒 false——**巩固管线永不运行**，L1 因此永不产出。
///
/// 那行代码的意图是「我不知道上次活动是什么时候，那就当刚刚活动过」。
/// 但它把「不知道」写成了「刚刚」，而闸的语义恰好相反：`lastActivityAt` 为
/// null 时 `_idleOk` 返回 true（视为已空闲）。所以正确做法是**真的记下来**，
/// 而不是每轮编一个 now。
///
/// ## 活动信号从哪来（不新增持久化）
///
/// 三类真实信号，全部是已有事实：
///
/// | 信号 | 来源 | 记录点 |
/// |---|---|---|
/// | 用户说了话 | `PartnerConversationRunner._run` | 本轮入口 |
/// | 用户回了触达 | `outreach_effects.responded_at` | 触达写入侧 |
/// | 任务被完成 | `tasks.completed_at` | 任务域 |
///
/// 本类只承载**进程内**那一路（用户说话），因为它是唯一在 Router 热路径上
/// 能零成本拿到的。另外两路在库里，由调度侧按需查询（见
/// `lib/worker/consolidation_assembly.dart` 的 `lastActivityReader`）。
///
/// **为什么进程内那一路够用**：`_idleOk` 判的是「用户多久没动静」。进程重启
/// 后内存值丢了，此时**不该**当成「刚刚活动过」（那会让闸恒拒），也不该当成
/// 「很久以前」（那会让巩固在用户刚打开 App 时立刻抢跑）。正确处置是
/// **回落到库里的真实时间**（`tasks.completed_at` / `outreach_effects`），
/// 两条路都没有记录时才视为已空闲——这正是 `_idleOk` 对 null 的既有语义。
/// 进程内用户活动时钟真身已迁至 `partner_activity_clock.dart` 并经本文件转出。

/// B4 的判定结论。
enum RotationDecision {
  reuse('reuse'),
  newSession('new_session');

  const RotationDecision(this.wire);

  final String wire;
}

/// 跨代桥来源闭集（与 `generation_bridge_state` 表级 CHECK 对齐，`09` §9.1.2）。
enum GenerationBridgeKind {
  dailyBoundary('daily_boundary'),
  forget('forget'),
  extreme95('extreme_95');

  const GenerationBridgeKind(this.wire);

  final String wire;

  static GenerationBridgeKind? tryParse(Object? raw) {
    if (raw is! String) return null;
    for (final GenerationBridgeKind k in values) {
      if (k.wire == raw) return k;
    }
    return null;
  }
}

/// 跨代不断片桥快照（契约 `02` §2.14 / `09` §9.1.2，文本上限 200 字）。
class GenerationBridge {
  const GenerationBridge({
    required this.generationId,
    required this.bridgeText,
    required this.sourceKind,
    required this.createdAt,
    this.clearedAt,
  });

  /// 跨代桥正文硬上限（Unicode code points，契约 `02` §2.14.2）。
  static const int maxBridgeChars = 200;

  final int generationId;
  final String bridgeText;
  final GenerationBridgeKind sourceKind;
  final DateTime createdAt;
  final DateTime? clearedAt;

  bool get isActive => clearedAt == null && bridgeText.trim().isNotEmpty;

  /// 将桥文本规范裁剪至 `<= 200` Unicode code points。
  static String clampBridgeText(String raw) {
    final String normalized = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (normalized.isEmpty) return '';
    final List<int> runes = normalized.runes.toList(growable: false);
    if (runes.length <= maxBridgeChars) return normalized;
    return '${String.fromCharCodes(runes.take(maxBridgeChars - 1))}…';
  }
}

/// 契约 `02` §2.14 对外只读视图：`SessionGeneration`。
class SessionGeneration {
  const SessionGeneration({
    required this.generationId,
    this.lastActivityAt,
    this.hasOpenItems = false,
    this.bridgeText,
  });

  final int generationId;
  final DateTime? lastActivityAt;
  final bool hasOpenItems;
  final String? bridgeText;
}

/// `generation_bridge_state` 表的读写存储（`09` §9.1.2）。
///
/// **按人格隔离（批 W2-1）**：本表的每一行都归属某个 `persona_key`，
/// 所有读写都以人格键为第一条件，跨人格既读不到也改不到。
class GenerationBridgeStore {
  const GenerationBridgeStore(this.db);

  final PartnerDatabase db;

  /// 写入一条跨代桥（按人格隔离，批 W2-1）。
  Future<void> save(String personaKey, GenerationBridge bridge) async {
    final String clamped = GenerationBridge.clampBridgeText(bridge.bridgeText);
    if (clamped.isEmpty) return;
    await db
        .into(db.generationBridgeStates)
        .insertOnConflictUpdate(
          GenerationBridgeStatesCompanion.insert(
            personaKey: personaKey,
            generationId: bridge.generationId,
            bridgeText: clamped,
            sourceKind: bridge.sourceKind.wire,
            createdAt: bridge.createdAt.toUtc().toIso8601String(),
            clearedAt: Value<String?>(bridge.clearedAt?.toUtc().toIso8601String()),
          ),
        );
  }

  /// 读某人格某一代仍未消费的桥（跨人格读不到，批 W2-1）。
  Future<GenerationBridge?> latestActiveForGeneration(
    String personaKey,
    int generationId,
  ) async {
    final GenerationBridgeStateRow? row =
        await (db.select(db.generationBridgeStates)..where(
              (t) => t.personaKey.equals(personaKey) &
                  t.generationId.equals(generationId) &
                  t.clearedAt.isNull(),
            ))
            .getSingleOrNull();
    if (row == null) return null;
    final GenerationBridgeKind? kind = GenerationBridgeKind.tryParse(
      row.sourceKind,
    );
    final DateTime? createdAt = DateTime.tryParse(row.createdAt);
    if (kind == null || createdAt == null) return null;
    return GenerationBridge(
      generationId: row.generationId,
      bridgeText: row.bridgeText,
      sourceKind: kind,
      createdAt: createdAt,
      clearedAt: null,
    );
  }

  /// 读某人格最新一条未消费的桥（排序只在本人格内，批 W2-1）。
  Future<GenerationBridge?> latestUncleared(String personaKey) async {
    final List<GenerationBridgeStateRow> rows =
        await (db.select(db.generationBridgeStates)
              ..where(
                (t) => t.personaKey.equals(personaKey) & t.clearedAt.isNull(),
              )
              ..orderBy(<OrderingTerm Function($GenerationBridgeStatesTable)>[
                (t) => OrderingTerm.desc(t.generationId),
              ])
              ..limit(1))
            .get();
    if (rows.isEmpty) return null;
    final GenerationBridgeStateRow row = rows.single;
    final GenerationBridgeKind? kind = GenerationBridgeKind.tryParse(
      row.sourceKind,
    );
    final DateTime? createdAt = DateTime.tryParse(row.createdAt);
    if (kind == null || createdAt == null) return null;
    return GenerationBridge(
      generationId: row.generationId,
      bridgeText: row.bridgeText,
      sourceKind: kind,
      createdAt: createdAt,
      clearedAt: null,
    );
  }

  /// 把某人格某一代的桥标记为已消费（批 W2-1）。
  Future<void> markCleared(
    String personaKey,
    int generationId,
    DateTime at,
  ) async {
    await (db.update(db.generationBridgeStates)
          ..where(
            (t) => t.personaKey.equals(personaKey) &
                t.generationId.equals(generationId),
          ))
        .write(
          GenerationBridgeStatesCompanion(
            clearedAt: Value<String?>(at.toUtc().toIso8601String()),
          ),
        );
  }

  /// 把某人格全部未消费的桥标记为已消费（不碰别人格，批 W2-1）。
  Future<void> clearAllUncleared(String personaKey, DateTime at) async {
    await (db.update(db.generationBridgeStates)
          ..where(
            (t) => t.personaKey.equals(personaKey) & t.clearedAt.isNull(),
          ))
        .write(
          GenerationBridgeStatesCompanion(
            clearedAt: Value<String?>(at.toUtc().toIso8601String()),
          ),
        );
  }
}

/// 一次轮换判定：结论 + 可查原因 + 判定后的那一行状态。
class RotationOutcome {
  const RotationOutcome({
    required this.decision,
    required this.reasonCode,
    required this.state,
    required this.silence,
    required this.hasOpenItems,
    required this.explicitNewChat,
    required this.threshold,
    this.generatesBridge = false,
  });

  final RotationDecision decision;

  /// 稳定原因码（闭集，见 [SessionRotationPolicy]）。
  final String reasonCode;

  /// 判定后的状态：续用则刷新活动时间，新开则是新会话。
  final SessionState state;

  /// 本次判定的静默时长。
  final Duration silence;
  final bool hasOpenItems;
  final bool explicitNewChat;
  final Duration threshold;

  /// 换代后是否应为新一代挂载跨代桥（边界 1、边界 4 为 true；边界 2、边界 3 为 false）。
  final bool generatesBridge;

  bool get isNewSession => decision == RotationDecision.newSession;
  bool get isReuse => decision == RotationDecision.reuse;

  /// 会话 ID 是否发生变化（RW-15 的「两次会话 id」判据）。
  bool get sessionChanged => isNewSession;

  Map<String, Object?> toJson() => <String, Object?>{
    'decision': decision.wire,
    'reason': reasonCode,
    'silenceMs': silence.inMilliseconds,
    'thresholdMs': threshold.inMilliseconds,
    'hasOpenItems': hasOpenItems,
    'explicitNewChat': explicitNewChat,
    'generatesBridge': generatesBridge,
    'state': state.toLine(),
  };

  String logLine() =>
      'rotation ${decision.wire} reason=$reasonCode '
      'silence=${silence.inSeconds}s threshold=${threshold.inSeconds}s '
      'open=$hasOpenItems explicit=$explicitNewChat bridge=$generatesBridge '
      '${state.toLine()}';
}

/// 方案 A 会话代际轮换策略（契约 `02` §2.14：日内不断，五个边界穷举）。
class SessionRotationPolicy {
  const SessionRotationPolicy({
    this.overnightRestThreshold = defaultOvernightRestThreshold,
  });

  /// 边界 1 的跨自然日长休息阈值（4 小时，契约 `02` §2.14.2）。
  static const Duration defaultOvernightRestThreshold = Duration(hours: 4);

  // 原因码闭集（契约 02 §2.14.1–§2.14.2）。
  static const String reasonFirstSession = 'new_first_session';
  static const String reasonExplicitChat = 'new_explicit_chat';
  static const String reasonForgetInvalidation = 'new_forget_invalidation';
  static const String reasonExtreme95 = 'new_extreme_95';
  static const String reasonDailyBoundary = 'new_daily_boundary';
  static const String reasonOpenItems = 'reuse_open_items';
  static const String reasonSameDayContinue = 'reuse_same_day';
  static const String reasonShortOvernight = 'reuse_short_overnight';
  static const String reasonForcedBoundary = 'new_generation_boundary';
  static const String reasonPersonaReload = 'new_persona_reload';

  static const List<String> reasonCodes = <String>[
    reasonFirstSession,
    reasonExplicitChat,
    reasonForgetInvalidation,
    reasonExtreme95,
    reasonDailyBoundary,
    reasonOpenItems,
    reasonSameDayContinue,
    reasonShortOvernight,
    reasonForcedBoundary,
    reasonPersonaReload,
  ];

  final Duration overnightRestThreshold;

  /// 未结事项判据（三项计数任一为正）。
  bool hasOpenItems(SessionState? state) => state?.hasOpenItems ?? false;

  /// 方案 A 判定（穷举四大边界；此外不得换代）：
  /// 1. 首会话 → 新会话；
  /// 2. 边界 2：用户显式「新对话」→ 立即换代，不挂桥；
  /// 3. 边界 3：遗忘/纠偏触发失效 → 静默换代，不挂桥；
  /// 4. 边界 4：95% 极端安全阀且具真实用量样本 → 换代并挂桥；
  /// 5. 存未结事项（`hasOpenItems == true`）→ 跨夜亦绝不切断；
  /// 6. 边界 1：跨本地自然日且静默 >= 4 小时（且无未结事项）→ 换代并挂桥；
  /// 7. 其余（同日连续/间隔数小时、或跨夜不足 4 小时）→ 续用同一代际。
  RotationOutcome decide({
    required SessionState? current,
    required DateTime now,
    bool explicitNewChat = false,
    bool forgetInvalidated = false,
    bool extreme95Triggered = false,
    bool hasRealUsageSample = false,
  }) {
    final Duration silence = current == null
        ? Duration.zero
        : now.difference(current.lastActivityAt);

    if (current == null) {
      return RotationOutcome(
        decision: RotationDecision.newSession,
        reasonCode: reasonFirstSession,
        state: beginNew(current: null, now: now, reasonCode: reasonFirstSession),
        silence: silence,
        hasOpenItems: false,
        explicitNewChat: explicitNewChat,
        threshold: overnightRestThreshold,
      );
    }

    if (explicitNewChat) {
      return RotationOutcome(
        decision: RotationDecision.newSession,
        reasonCode: reasonExplicitChat,
        state: beginNew(
          current: current,
          now: now,
          reasonCode: reasonExplicitChat,
        ),
        silence: silence,
        hasOpenItems: hasOpenItems(current),
        explicitNewChat: true,
        threshold: overnightRestThreshold,
        generatesBridge: false,
      );
    }

    if (forgetInvalidated) {
      return RotationOutcome(
        decision: RotationDecision.newSession,
        reasonCode: reasonForgetInvalidation,
        state: beginNew(
          current: current,
          now: now,
          reasonCode: reasonForgetInvalidation,
        ),
        silence: silence,
        hasOpenItems: hasOpenItems(current),
        explicitNewChat: false,
        threshold: overnightRestThreshold,
        generatesBridge: false,
      );
    }

    if (extreme95Triggered && hasRealUsageSample) {
      return RotationOutcome(
        decision: RotationDecision.newSession,
        reasonCode: reasonExtreme95,
        state: beginNew(
          current: current,
          now: now,
          reasonCode: reasonExtreme95,
        ),
        silence: silence,
        hasOpenItems: hasOpenItems(current),
        explicitNewChat: false,
        threshold: overnightRestThreshold,
        generatesBridge: true,
      );
    }

    if (hasOpenItems(current)) {
      return RotationOutcome(
        decision: RotationDecision.reuse,
        reasonCode: reasonOpenItems,
        state: current.touch(now),
        silence: silence,
        hasOpenItems: true,
        explicitNewChat: explicitNewChat,
        threshold: overnightRestThreshold,
      );
    }

    final DateTime nowDay = LocalDay.boundary(now).dayStart;
    final DateTime lastDay = LocalDay.boundary(current.lastActivityAt).dayStart;
    final bool crossedDay = nowDay != lastDay;

    if (crossedDay && silence >= overnightRestThreshold) {
      return RotationOutcome(
        decision: RotationDecision.newSession,
        reasonCode: reasonDailyBoundary,
        state: beginNew(
          current: current,
          now: now,
          reasonCode: reasonDailyBoundary,
        ),
        silence: silence,
        hasOpenItems: false,
        explicitNewChat: explicitNewChat,
        threshold: overnightRestThreshold,
        generatesBridge: true,
      );
    }

    return RotationOutcome(
      decision: RotationDecision.reuse,
      reasonCode: crossedDay ? reasonShortOvernight : reasonSameDayContinue,
      state: current.touch(now),
      silence: silence,
      hasOpenItems: false,
      explicitNewChat: explicitNewChat,
      threshold: overnightRestThreshold,
    );
  }

  /// 开一个新会话的状态（代际 +1，ID 由时刻 + 代际号确定生成，不复用）。
  ///
  /// [reasonCode] 只用于日志与测试断言，不参与 ID 计算——同一时刻同一代际
  /// 无论因为什么换版，ID 都必须一样。
  SessionState beginNew({
    required SessionState? current,
    required DateTime now,
    required String reasonCode,
  }) {
    final int nextGeneration = (current?.generation ?? 0) + 1;
    return SessionState(
      sessionId: StampedId.session(now, nextGeneration),
      generation: nextGeneration,
      lastActivityAt: now,
    );
  }

  /// 首个会话（`generation = 1`）。
  SessionState firstSession(DateTime now) => beginNew(
    current: null,
    now: now,
    reasonCode: reasonFirstSession,
  );
}


/// 一次代际轮换的记录（「为什么换代」必须留痕，§3.5.5 的边界是闭集）。
class GenerationRotation {
  const GenerationRotation({
    required this.generation,
    required this.reason,
    required this.at,
    this.previousDigest,
    this.nextDigest,
  });

  final int generation;
  final String reason;
  final DateTime at;
  final String? previousDigest;
  final String? nextDigest;

  Map<String, Object?> toJson() => <String, Object?>{
    'generation': generation,
    'reason': reason,
    'at': ArchiveTime.iso8601(at),
    if (previousDigest != null) 'previousDigest': previousDigest,
    if (nextDigest != null) 'nextDigest': nextDigest,
  };
}

/// 会话代际 + 人格段冻结（§2.15.4、`03` §3.5.5）。
///
/// 冻结语义：**一次代际内逐字节不变**。第一次 [snapshot] 渲染并定格，
/// 之后无论叙事段与 L3 索引在盘上怎么变，取回的都是同一份文本与同一个 digest；
/// 只有 [rotate]（代际边界）之后才重新基线化。
///
/// 为什么必须这样：Router 每轮重发 system prompt。人格一变，前缀整体失效，
/// 而且模型会遇到「我记得的自我描述上一版不是这样」（`03` §3.5.5 的理由）。
class GenerationState {
  GenerationState({
    this.personaKey = defaultPersonaKey,
    this.l0Body = '',
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  /// **占位值，不是生产取值**。
  ///
  /// 修前这里就是生产的实际取值：集成层（`router_service.dart`）以
  /// `GenerationState()` 无参构造，全 `lib/` 无一处给 [personaKey] 赋值，
  /// 于是 Soul 段的来源行恒为 `partner.yaml`，而真实 persona 是 `dafeiyu`
  /// （审计 A4-01）。现在生产路径由 [bindPersona] 在每轮入口写入真值，
  /// 本常量只在「直接构造、不经过 Router」的测试与旁路装配里兜底。
  static const String defaultPersonaKey = 'partner';

  String personaKey;

  /// L0 锚点正文。代际内改它**不会**动已冻结的前缀（§3.5.5 的盘外变更）。
  String l0Body;

  final DateTime Function() _clock;

  int _generationNumber = 1;
  PersonaSnapshot? _frozen;
  bool? _frozenSharedPortraitAllowed;
  final List<GenerationRotation> _rotations = <GenerationRotation>[];
  bool _invalidatedByForget = false;
  String? _invalidationReason;
  String? _activeBridgeText;
  String? _morningHotRefreshedDayKey;

  bool get isInvalidated => _invalidatedByForget;
  String? get activeBridgeText => _activeBridgeText;

  /// 清晨补跑落地后的单次静默热刷新：同一生活日最多执行一次，
  /// 仅清除冻结快照让下一轮重读最新 L1/L2/L4 与索引，不递增代际号、不清空对话。
  bool silentHotRefreshForMorningCatchup(String logicalDayKey) {
    if (logicalDayKey.isEmpty || _morningHotRefreshedDayKey == logicalDayKey) {
      return false;
    }
    _morningHotRefreshedDayKey = logicalDayKey;
    if (_frozen == null) return false;
    _frozen = null;
    _frozenSharedPortraitAllowed = null;
    _frozenL0Body = null;
    return true;
  }

  /// 标记当前代际因遗忘或关键纠偏而失效（边界 3：下一轮静默切换并清空工作态）。
  void markInvalidated({String reason = SessionRotationPolicy.reasonForgetInvalidation}) {
    _invalidatedByForget = true;
    _invalidationReason = reason;
  }

  /// 消费失效标记并静默切换到新代际；无失效标记返回 false。
  bool consumeInvalidationAndRotate() {
    if (!_invalidatedByForget) return false;
    final String reason =
        _invalidationReason ?? SessionRotationPolicy.reasonForgetInvalidation;
    _invalidatedByForget = false;
    _invalidationReason = null;
    _activeBridgeText = null;
    rotate(reason: reason);
    return true;
  }

  void setActiveBridgeText(String? bridgeText) {
    final String clamped = bridgeText == null
        ? ''
        : GenerationBridge.clampBridgeText(bridgeText);
    _activeBridgeText = clamped.isEmpty ? null : clamped;
  }

  String? consumeActiveBridgeText() {
    final String? out = _activeBridgeText;
    _activeBridgeText = null;
    return out;
  }

  SessionGeneration toView({
    DateTime? lastActivityAt,
    bool hasOpenItems = false,
  }) => SessionGeneration(
    generationId: _generationNumber,
    lastActivityAt: lastActivityAt,
    hasOpenItems: hasOpenItems,
    bridgeText: _activeBridgeText,
  );

  /// 本代际冻结时**实际用上**的 L0 正文（未定格时为 null）。
  ///
  /// 需要它是因为 [PersonaSnapshot] 只存渲染结果、不存输入：而「冻结时 L0
  /// 还是空的」这件事必须能被查出来——否则启动竞态（`SOUL.md` 尚未写完就
  /// 来了第一轮对话）会让一个空锚点在整个代际内生效，且无从判断它是
  /// 「本来就没有」还是「读晚了」。判定方是 `RouterService.respond`。
  String? get frozenL0Body => _frozen == null ? null : _frozenL0Body;
  String? _frozenL0Body;

  int get generationNumber => _generationNumber;

  String get generationLabel => 'gen-$_generationNumber';

  /// 本代际是否已定格。未定格时 [pending] 为空，第一次 [snapshot] 才渲染。
  bool get isBased => _frozen != null;

  /// 绑定本轮真正要用的 persona 与 L0 正文，不动已冻结快照。
  void bindPersona({required String personaKey, required String l0Body}) {
    this.personaKey = personaKey;
    this.l0Body = l0Body;
  }

  PersonaSnapshot? get frozenSnapshot => _frozen;

  List<GenerationRotation> get rotations =>
      List<GenerationRotation>.unmodifiable(_rotations);

  /// 取本代际的人格段：已定格就直接给，**不重渲染**。
  /// [portrait] 是当日画像（`03` §3.7.4）。**四个入口
  /// （[snapshot] / [pendingRefresh] / [refresh] / 私有 `_baseline`）口径必须
  /// 一致**：漏一处就会出现「判 pending 用的是带画像的渲染、真正基线化用的是
  /// 不带画像的渲染」，于是 pending 永远为真、每轮都说「人格该刷新了」。
  PersonaSnapshot snapshot({
    required PersonaRenderer renderer,
    required List<NarrativeSegment> narrative,
    required String coreMemoryIndex,
    required DateTime now,
    SelfState? selfState,
    PortraitPrompt? portrait,
    bool? sharedPortraitAllowed,
  }) {
    final PersonaSnapshot? existing = _frozen;
    if (existing != null) {
      if (sharedPortraitAllowed == null ||
          _frozenSharedPortraitAllowed == sharedPortraitAllowed) {
        return existing;
      }
      _frozenSharedPortraitAllowed = sharedPortraitAllowed;
      return _frozen = sharedPortraitAllowed
          ? existing.withSharedPortrait(
              renderer.renderPortraitSection(portrait, personaKey: existing.personaKey),
            )
          : existing.withoutSharedPortrait();
    }
    _frozenSharedPortraitAllowed = sharedPortraitAllowed;
    return _baseline(
      renderer: renderer,
      narrative: narrative,
      coreMemoryIndex: coreMemoryIndex,
      now: now,
      selfState: selfState,
      portrait: sharedPortraitAllowed == false ? null : portrait,
      reason: 'first_assembly:gen$_generationNumber',
    );
  }

  /// 结束当前代际：下一次 [snapshot] 用新输入重新基线化。
  ///
  /// 代际边界是闭集（`03` §3.5.5 四类）。[reason] 必填，因为它就是审计里
  /// 「这一代为什么结束」的唯一答案。
  void rotate({required String reason}) {
    final String? previousDigest = _frozen?.renderDigest;
    final int closed = _generationNumber;
    _generationNumber += 1;
    _frozen = null;
    _frozenSharedPortraitAllowed = null;
    _frozenL0Body = null;
    _rotations.add(
      GenerationRotation(
        generation: closed,
        reason: reason,
        at: _clock(),
        previousDigest: previousDigest,
      ),
    );
  }

  /// 盘上输入与本代际冻结副本是否已不同（`03` §3.5.6「pending 可见」）。
  ///
  /// 这是一次**显式重渲染**，只在面板/审计需要时调用，不在每轮热路径上：
  /// 每轮渲染会让「代际内字节不变」的实现与「每轮重算」难以区分。
  bool pendingRefresh({
    required PersonaRenderer renderer,
    required List<NarrativeSegment> narrative,
    required String coreMemoryIndex,
    SelfState? selfState,
    PortraitPrompt? portrait,
  }) {
    final PersonaSnapshot? frozen = _frozen;
    if (frozen == null) return false;
    final PersonaRender fresh = renderer.render(
      personaKey: personaKey,
      l0Body: l0Body,
      narrative: narrative,
      l3Index: coreMemoryIndex,
      selfState: selfState,
      portrait: portrait,
    );
    return fresh.text != frozen.text;
  }

  /// 刷新本代际的基线（只在 rotate 之后调用；代际内不做覆写）。
  ///
  /// 语义上等价于「下一次 snapshot 自然会渲染」，但轮换记录需要把新 digest
  /// 也记进审计，所以 [rotate] 走这条路而不是等下一轮。
  PersonaSnapshot refresh({
    required PersonaRenderer renderer,
    required List<NarrativeSegment> narrative,
    required String coreMemoryIndex,
    required DateTime now,
    SelfState? selfState,
    PortraitPrompt? portrait,
    String reason = 'refresh',
  }) => _baseline(
    renderer: renderer,
    narrative: narrative,
    coreMemoryIndex: coreMemoryIndex,
    now: now,
    selfState: selfState,
    portrait: portrait,
    reason: reason,
  );

  PersonaSnapshot _baseline({
    required PersonaRenderer renderer,
    required List<NarrativeSegment> narrative,
    required String coreMemoryIndex,
    required DateTime now,
    SelfState? selfState,
    PortraitPrompt? portrait,
    required String reason,
  }) {
    final PersonaRender render = renderer.render(
      personaKey: personaKey,
      l0Body: l0Body,
      narrative: narrative,
      l3Index: coreMemoryIndex,
      selfState: selfState,
      portrait: portrait,
    );
    final PersonaSnapshot snapshot = PersonaSnapshot.fromRender(
      generation: generationLabel,
      render: render,
      baselinedAt: now,
      personaKey: personaKey,
    );
    _frozen = snapshot;
    _frozenL0Body = l0Body;
    if (_rotations.isNotEmpty) {
      final GenerationRotation last = _rotations.last;
      if (last.nextDigest == null) {
        _rotations[_rotations.length - 1] = GenerationRotation(
          generation: last.generation,
          reason: last.reason,
          at: last.at,
          previousDigest: last.previousDigest,
          nextDigest: snapshot.renderDigest,
        );
      }
    }
    return snapshot;
  }
}

/// 编排一次治理的结论。
class GovernorOutcome {
  const GovernorOutcome({
    required this.reasonCode,
    required this.archived,
    required this.generationEnded,
    required this.consecutiveFailures,
    required this.state,
    this.decision,
    this.write,
    this.archiveId,
  });

  /// 稳定原因码：`below_threshold` / `invalid_window` / `no_effective_window` /
  /// `archived_and_rotated` / `accumulating_after_failure` /
  /// `forced_end_after_failures` / `content_rejected`。
  final String reasonCode;
  final bool archived;

  /// 本代际是否结束（真 → 下一个事件走新会话）。
  final bool generationEnded;
  final int consecutiveFailures;

  /// 治理后的那一行状态（未换代际时即原状态，绝不返回 null 让调用方猜）。
  final SessionState state;

  final ArchiveDecision? decision;
  final ArchiveWriteOutcome? write;
  final String? archiveId;

  bool get keepAccumulating => !generationEnded;

  Map<String, Object?> toJson() => <String, Object?>{
    'reason': reasonCode,
    'archived': archived,
    'generationEnded': generationEnded,
    'failures': consecutiveFailures,
    'state': state.toLine(),
    if (archiveId != null) 'archiveId': archiveId,
    if (decision != null) 'decision': decision!.toJson(),
    if (write != null) 'write': write!.toJson(),
  };

  String logLine() =>
      'governor $reasonCode archived=$archived ended=$generationEnded '
      'failures=$consecutiveFailures ${state.toLine()}';
}

/// 上下文治理器：把 §2.15.2 的四步串成一条纯编排。
///
/// 90% 触发 → 生成归档文档 → 写入记忆体系 → 结束当前 Router 会话 →
/// 下一个事件新开会话。失败路径按 §4.7.1：**不结束会话**、继续累积、下一轮重试；
/// 连续失败到上限才强制结束并记审计。
///
/// 本类不做任何 IO、不读时钟、不看全局状态：归档文档由调用方给（它才知道
/// 「本轮做了什么」），时间由入参给。所以这条编排是可以逐分支测试的。
class ContextGovernor {
  ContextGovernor({
    required this.archiver,
    required this.generation,
    this.rotationPolicy = const SessionRotationPolicy(),
    this.archivePolicy = const ArchivePolicy(),
    this.renderer = const PersonaRenderer(),
  });

  final Archiver archiver;
  final GenerationState generation;
  final SessionRotationPolicy rotationPolicy;
  final ArchivePolicy archivePolicy;

  /// 只用于换代际后立刻重新基线化人格（可空输入时保持冻结不变）。
  final PersonaRenderer renderer;

  /// 一轮治理。
  ///
  /// [buildArchive] **只在触发时才被调用**：装配每轮都跑，若每轮都造归档文档，
  /// 「归档」就退化成了每轮一次的复制品。
  Future<GovernorOutcome> govern({
    required int usedTokens,
    required int contextWindow,
    required SessionState state,
    required DateTime now,
    required SessionArchive Function(ArchiveDecision decision) buildArchive,
    int? outputReserve,
    int? headroom,
  }) async {
    final ArchiveDecision decision = ArchiveTrigger.evaluate(
      policy: archivePolicy,
      usedTokens: usedTokens,
      contextWindow: contextWindow,
      outputReserve: outputReserve,
      headroom: headroom,
    );

    if (!decision.shouldArchive) {
      return GovernorOutcome(
        reasonCode: decision.reasonCode == 'invalid_window'
            ? 'invalid_window'
            : 'below_threshold',
        archived: false,
        generationEnded: false,
        consecutiveFailures: archiver.consecutiveFailures,
        state: state,
        decision: decision,
      );
    }

    final SessionArchive document = buildArchive(decision);
    final ArchiveWriteOutcome write = await archiver.archive(document);

    if (write.archived) {
      final String archiveId = document.id;
      return _endGeneration(
        state: state,
        now: now,
        reasonCode: 'archived_and_rotated',
        decision: decision,
        write: write,
        archiveId: archiveId,
        rotateReason: 'archived:$archiveId',
      );
    }

    if (write.endSession) {
      // 连续失败到上限：强制结束并记审计（审计由 Archiver 记，这里只留编排结论）。
      return _endGeneration(
        state: state,
        now: now,
        reasonCode: 'forced_end_after_failures',
        decision: decision,
        write: write,
        archiveId: null,
        rotateReason: 'forced_end:${write.reasonCode}',
      );
    }

    // 失败但未到上限：会话继续，状态原样返回（下一轮还会走到这里重试）。
    return GovernorOutcome(
      reasonCode: write.reasonCode.startsWith('content_rejected')
          ? 'content_rejected'
          : 'accumulating_after_failure',
      archived: false,
      generationEnded: false,
      consecutiveFailures: write.consecutiveFailures,
      state: state,
      decision: decision,
      write: write,
    );
  }

  GovernorOutcome _endGeneration({
    required SessionState state,
    required DateTime now,
    required String reasonCode,
    required ArchiveDecision decision,
    required ArchiveWriteOutcome write,
    required String? rotateReason,
    required String? archiveId,
  }) {
    final int closedGeneration = generation.generationNumber;
    generation.rotate(reason: rotateReason ?? reasonCode);
    final SessionState next = rotationPolicy.beginNew(
      current: state.generation == closedGeneration
          ? state
          : SessionState(
              sessionId: state.sessionId,
              generation: closedGeneration,
              lastActivityAt: now,
            ),
      now: now,
      reasonCode: SessionRotationPolicy.reasonForcedBoundary,
    );
    final SessionState stamped = archiveId == null
        ? next
        : SessionState(
            sessionId: next.sessionId,
            generation: next.generation,
            lastActivityAt: next.lastActivityAt,
            activeArchiveId: archiveId,
          );
    return GovernorOutcome(
      reasonCode: reasonCode,
      archived: write.archived,
      generationEnded: true,
      consecutiveFailures: write.consecutiveFailures,
      state: stamped,
      decision: decision,
      write: write,
      archiveId: archiveId,
    );
  }

  /// 换代际之后取新代际的人格段（新代际第一次装配时定格）。
  PersonaSnapshot snapshotForCurrentGeneration({
    required List<NarrativeSegment> narrative,
    required String coreMemoryIndex,
    required DateTime now,
    SelfState? selfState,
    PortraitPrompt? portrait,
  }) => generation.snapshot(
    renderer: renderer,
    narrative: narrative,
    coreMemoryIndex: coreMemoryIndex,
    now: now,
    selfState: selfState,
    portrait: portrait,
  );
}
