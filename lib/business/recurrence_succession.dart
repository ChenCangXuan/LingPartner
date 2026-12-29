/// 完成续环（契约 `12` §12.4.1 第 4 条；验收 T9）。
///
/// ## 契约原文（§12.4.1 第 4 条，2026-11-03 修订后）
///
/// > 完成续环：循环任务完成时**在同一事务内**生成下一实例，新实例携带
/// > 同一 recurrence 与按 12.2.2 规则计算的锚点；**事务失败时两侧都不落**。
///
/// ## 锚点算法（本工程与 SymNex 有意不同）
///
/// 新实例的锚点 = **从「完成时刻」起算、严格晚于完成时刻的第一个触发点**。
///
/// | 算法 | 「每天 9:00」的实例在 11-03 22:00 完成时 |
/// |---|---|
/// | 上一实例 + 1 天（SymNex 原样） | 11-03 09:00 —— **已经过去 13 小时，一出生就逾期** |
/// | **从完成时刻起算（本工程）** | 11-04 09:00 —— 明天早上 |
///
/// **为什么改**：晚完成是常态。用旧算法时，连续晚完成三天的每日任务会生成
/// **三条立刻逾期的实例**——用户刚点完「完成」就又看到一条红字，
/// 那会被理解成「软件在指责我」，而不是「下一次该做了」。
///
/// ## 三条纪律
///
/// 1. **时分秒沿用实例的原始时刻**（`nextOccurrence` 已保证）：不能因为
///    22:00 才完成就变成 22:00 提醒。
/// 2. **终止判定用候选锚点本身**：`isAfterEnd` / `exceedsMaxOccurrences`
///    在推导循环里判，不在生成后补判（补判会先建行再删行）。
/// 3. **`plannedEnd` 随锚点平移同样的时长**：保持「时间段」形态。
///
/// ## 为什么这个文件是纯逻辑
///
/// 事务与落库归 `TaskRepository`（`lib/business/task_repository.dart`）。
/// 本文件只算「该生成什么」，因此「锚点算法」可以穷举测试，
/// 而不必依赖真实数据库事务——那正是 T9 的判据要能逐例验证的前提。
library;

import '../../core/domain/task/recurrence.dart';

/// 续环推导的结果（**纯数据，不含写库动作**）。
class RecurrenceSuccession {
  const RecurrenceSuccession({
    required this.shouldCreate,
    required this.anchor,
    required this.plannedEnd,
    this.reason,
  });

  /// 是否应生成下一实例。
  final bool shouldCreate;

  /// 新实例的 `plannedStart`（**锚点**）。[shouldCreate] 为 false 时为 null。
  final DateTime? anchor;

  /// 新实例的 `plannedEnd`（随锚点平移；原实例无结束时为 null）。
  final DateTime? plannedEnd;

  /// 不生成时的稳定原因码（`not-found` 之外的闭集，见 [SuccessionSkip]）。
  final SuccessionSkip? reason;

  static const RecurrenceSuccession none = RecurrenceSuccession(
    shouldCreate: false,
    anchor: null,
    plannedEnd: null,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'shouldCreate': shouldCreate,
    if (anchor != null) 'anchor': anchor!.toIso8601String(),
    if (plannedEnd != null) 'plannedEnd': plannedEnd!.toIso8601String(),
    if (reason != null) 'reason': reason!.wire,
  };
}

/// 不续环的原因闭集（**稳定码**，供日志与回执）。
///
/// **它是闭集而不是自由文本**：一个「为什么不生成下一条」的答案是用户
/// 与 Agent 都可能要读的，自由文本会让「查同一件事」变成字符串匹配。
enum SuccessionSkip {
  /// 该任务不是循环任务。
  notRecurring('not-recurring'),

  /// recurrence 解析失败（降级为 daily 不算失败，见 `Recurrence.tryParse`）。
  recurrenceUnparseable('recurrence-unparseable'),

  /// 已过 `endDate`。
  afterEndDate('after-end-date'),

  /// 已达 `maxOccurrences`。
  maxOccurrencesReached('max-occurrences-reached'),

  /// 实例没有 `plannedStart`（模型刚提案、锚点还没算）——
  /// 无从推导下一期，**不猜**。
  noAnchor('no-anchor');

  const SuccessionSkip(this.wire);

  final String wire;

  static const List<String> allWires = <String>[
    'not-recurring',
    'recurrence-unparseable',
    'after-end-date',
    'max-occurrences-reached',
    'no-anchor',
  ];
}

/// 续环推导器（§12.4.1 第 4 条）。
abstract final class RecurrenceSuccessionPlanner {
  /// 推导「完成 [completed] 这条实例后，下一实例的锚点是什么」。
  ///
  /// [completed] 是**已完成实例的原始事实**（`plannedStart` / `plannedEnd` /
  /// `recurrence` 字符串）。
  /// [completedAt] 是**完成时刻**（锚点从它起算）。
  /// [generatedCount] 是**已生成次数**（含本次完成，用于 `maxOccurrences`）。
  ///
  /// 返回 [RecurrenceSuccession.none] 表示不生成，原因在 `reason` 里。
  static RecurrenceSuccession plan({
    required String? recurrenceRaw,
    required DateTime? completedPlannedStart,
    required DateTime? completedPlannedEnd,
    required DateTime completedAt,
    int generatedCount = 1,
  }) {
    if (recurrenceRaw == null || recurrenceRaw.trim().isEmpty) {
      return const RecurrenceSuccession(
        shouldCreate: false,
        anchor: null,
        plannedEnd: null,
        reason: SuccessionSkip.notRecurring,
      );
    }

    // **`'none'` 也是「不循环」**（2026-11-09 修，契约 `12` §12.2.3）。
    //
    // ## 修前是一个会产生重复任务的缺陷
    //
    // 修前这里只判 `null` / 空串，于是 `recurrenceRaw == 'none'` 会继续往下走：
    // `Recurrence.tryParse('none')` → `_parseFrequency` 的 `default` 分支 →
    // **daily**。结果：**每一条不循环的任务被勾完成时，都会插入一条新的
    // 「明天」实例**，而 `'none'` 是 `tasks.recurrence` 的**建表默认值**。
    //
    // 设备实测（`emulator-5630`）：把「整理会议纪要」勾完成 3 次，库里出现
    // 3 条同名同日期同优先级的已完成记录（id 7/10/11）+ 1 条待办（id 12），
    // 而种子里只有 1 条。用户看到的是「点一次完成，多出好几条一样的任务」。
    //
    // 契约 §12.2.3 已明写：「不循环」是**明确的合法值**，不是解析失败。
    if (Recurrence.isNone(recurrenceRaw)) {
      return const RecurrenceSuccession(
        shouldCreate: false,
        anchor: null,
        plannedEnd: null,
        reason: SuccessionSkip.notRecurring,
      );
    }

    final Recurrence? parsed = Recurrence.tryParse(recurrenceRaw);
    // `tryParse` 对「不循环」返回 null（`'none'` / 空串 / 空白），
    // 但那条路径已被上面的 [Recurrence.isNone] 拦下，所以这里走到 null
    // 只可能是同一语义。**返回与上面完全相同的 notRecurring**，不另造原因码。
    if (parsed == null) {
      return const RecurrenceSuccession(
        shouldCreate: false,
        anchor: null,
        plannedEnd: null,
        reason: SuccessionSkip.notRecurring,
      );
    }
    final Recurrence recurrence = parsed;

    // **「解析失败降级 daily」是契约明写的容错**（§12.2.3）：
    // 所以这里不判 `recurrenceUnparseable`——坏 JSON 由 `tryParse` 降级成
    // [Recurrence.fallback]，不是 null，降级本身是合法结果。保留那个枚举值
    // 是为了「将来若改为严格解析」时有个现成的稳定码，而不是现在假装它会发生。
    final DateTime? start = completedPlannedStart;
    if (start == null) {
      return const RecurrenceSuccession(
        shouldCreate: false,
        anchor: null,
        plannedEnd: null,
        reason: SuccessionSkip.noAnchor,
      );
    }

    final DateTime? anchor = firstAnchorAfter(
      recurrence: recurrence,
      from: completedAt,
      originalStart: start,
      generatedCount: generatedCount,
    );
    if (anchor == null) {
      // 区分两个终止原因（它们对用户的意义不同：「到期结束」vs「次数用完」）。
      final SuccessionSkip reason = _terminationReason(
        recurrence: recurrence,
        anchorCandidate: _nextAnchorCandidate(
          recurrence: recurrence,
          from: completedAt,
          originalStart: start,
        ),
        generatedCount: generatedCount,
      );
      return RecurrenceSuccession(
        shouldCreate: false,
        anchor: null,
        plannedEnd: null,
        reason: reason,
      );
    }

    // `plannedEnd` 随锚点平移同样的时长（保持时间段形态）。
    final DateTime? oldEnd = completedPlannedEnd;
    final Duration? span = oldEnd?.difference(start);
    final DateTime? nextEnd = span == null ? null : anchor.add(span);

    return RecurrenceSuccession(
      shouldCreate: true,
      anchor: anchor,
      plannedEnd: nextEnd,
    );
  }

  /// 从 [originalStart] 起按 recurrence 步进，第一个**严格晚于** [from] 的触发点。
  ///
  /// 返回 null 表示终止（到期日、次数上限、或撞上护栏）。
  ///
  /// ## 为什么游标从 [originalStart] 开始，而不是投影到 [from] 那一天
  ///
  /// 首版把游标投影到「[from] 那一天的原始时刻」，再往后推。那会**打断循环节律**：
  /// 「每周一 9:00」的实例在周三完成时，投影得到「周三 9:00」，再 +7 天 =
  /// **下周三**，而正确答案是**下周一**。单测当场抓到。
  ///
  /// 循环的节律锚在**实例自己的日期**上：从 [originalStart] 一格格步进，
  /// `nextOccurrence` 天然保持时分秒，所以「每天 9:00」在 11-03 22:00 完成时
  /// 走两步（11-03 09:00 → 11-04 09:00）就落在明天早上，节律与时刻都对。
  ///
  /// **护栏**：[maxSteps] 默认 400。正常数据下实例日期就在完成日附近（每条实例
  /// 是独立行、有自己的日期），步数通常 1–2。撞护栏说明数据异常，
  /// 此时**返回 null（fail-closed）**，不编一个锚点出来。
  static DateTime? firstAnchorAfter({
    required Recurrence recurrence,
    required DateTime from,
    required DateTime originalStart,
    int generatedCount = 1,
    int maxSteps = 400,
  }) {
    DateTime cursor = originalStart;
    int attempts = 0;
    // 还没到 [from] 就往前推（**严格**：等于 from 也要推，避免「刚完成又立刻提醒」）。
    while (!cursor.isAfter(from)) {
      if (attempts >= maxSteps) return null;
      attempts++;
      if (recurrence.isAfterEnd(cursor)) return null;
      cursor = recurrence.nextOccurrence(cursor);
    }

    if (recurrence.isAfterEnd(cursor)) return null;
    if (recurrence.exceedsMaxOccurrences(generatedCount)) return null;
    return cursor;
  }

  /// 第一个候选锚点（不含次数判定），供 [_terminationReason] 区分终止原因。
  static DateTime? _nextAnchorCandidate({
    required Recurrence recurrence,
    required DateTime from,
    required DateTime originalStart,
  }) {
    DateTime cursor = originalStart;
    int attempts = 0;
    while (!cursor.isAfter(from) && attempts < 400) {
      attempts++;
      cursor = recurrence.nextOccurrence(cursor);
    }
    return cursor;
  }

  /// 终止原因（§12.4.1 第 2 条的两个分支）。
  static SuccessionSkip _terminationReason({
    required Recurrence recurrence,
    required DateTime? anchorCandidate,
    required int generatedCount,
  }) {
    if (recurrence.exceedsMaxOccurrences(generatedCount)) {
      return SuccessionSkip.maxOccurrencesReached;
    }
    final DateTime? candidate = anchorCandidate;
    if (candidate != null && recurrence.isAfterEnd(candidate)) {
      return SuccessionSkip.afterEndDate;
    }
    // 两个都不是，说明是护栏截断（400 步还没走出去）——按「到期」处理
    // 而不是编一个原因：编原因会让审计里出现不存在的事实。
    return SuccessionSkip.afterEndDate;
  }
}
