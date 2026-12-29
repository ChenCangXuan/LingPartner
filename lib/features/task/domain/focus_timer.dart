import 'dart:math' as math;

/// 番茄钟（Phase 2）纯规则：时长预设、剩余时间换算、结算秒数上限。
///
/// 计时语义（handoff §四）：
/// - 预设 15/25/30/60 分钟；按**持久化 deadline** 计时，不靠 Timer 次数累加。
/// - 暂停记录剩余毫秒；取消不累计。
/// - 自然结束或用户明确「提前结束并记录」才累计，提前结束按实际整秒。
/// - 单次累计不超过预设时长。
/// - 进程被杀/重启按 deadline 恢复，到点只结算一次（靠 sessionId 幂等）。
/// - 结算不自动勾选/完成任务。
class FocusTimer {
  FocusTimer._();

  /// 可选时长（分钟）。
  static const List<int> presetMinutes = [15, 25, 30, 60];

  /// 默认时长。
  static const int defaultMinutes = 25;

  /// 把分钟换算成毫秒（`Duration` 精度足够，不用 double 秒）。
  static Duration durationOf(int minutes) => Duration(minutes: minutes);

  /// 由开始时刻算出 deadline（持久化基准）。
  static DateTime deadlineFrom(DateTime startedAt, int minutes) =>
      startedAt.add(durationOf(minutes));

  /// 剩余毫秒：deadline 减去 [now]，负数归零。
  ///
  /// 重启恢复时用它判断「是否已到点」：remaining <= 0 即应结算。
  static Duration remaining(DateTime deadline, DateTime now) {
    final diff = deadline.difference(now);
    return diff.isNegative ? Duration.zero : diff;
  }

  /// 是否已到点。
  static bool isElapsed(DateTime deadline, DateTime now) =>
      !now.isBefore(deadline);

  /// 已过去的整秒数（自然结束时按预设时长封顶，提前结束按实际整秒）。
  ///
  /// [elapsed] 为实际走过的时间；`floor` 到整秒，且不超过 [plannedSeconds]。
  /// 负值归零——系统时间回拨不会产生负累计。
  static int settleSeconds(
    Duration elapsed, {
    required int plannedMinutes,
    bool completedNaturally = false,
  }) {
    final planned = plannedMinutes * 60;
    if (completedNaturally) return planned;
    final raw = elapsed.inMilliseconds ~/ 1000;
    if (raw <= 0) return 0;
    return math.min(raw, planned);
  }

  /// 本次会话的幂等 id（结算守卫用）。
  ///
  /// 用「任务 id + 开始时刻毫秒」构造：同一会话的重复完成回调拿到同一 id，
  /// 新会话（哪怕是同一任务）必然不同。
  static String sessionIdFor(int taskId, DateTime startedAt) =>
      'focus-$taskId-${startedAt.millisecondsSinceEpoch}';

  /// 秒数 → 「25 分钟」/「1 小时 5 分」展示文本。
  static String formatSeconds(int seconds) {
    if (seconds <= 0) return '0 分钟';
    final totalMinutes = seconds ~/ 60;
    if (totalMinutes < 60) {
      return totalMinutes == 0 ? '不到 1 分钟' : '$totalMinutes 分钟';
    }
    final hours = totalMinutes ~/ 60;
    final minutes = totalMinutes % 60;
    return minutes == 0 ? '$hours 小时' : '$hours 小时 $minutes 分';
  }

  /// 剩余时间展示文本 MM:SS（向上取整到秒，最后一秒显示 00:01 而非 00:00）。
  static String formatRemaining(Duration remaining) {
    final totalSeconds = (remaining.inMilliseconds + 999) ~/ 1000;
    final m = totalSeconds ~/ 60;
    final s = totalSeconds % 60;
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }
}

/// 一个专注会话的在途状态（进程内；持久化只存 deadline 与累计值）。
///
/// 取消即丢弃本对象，不写库；暂停只改 [remainingMs]，不改任务累计。
class FocusSession {
  /// 任务 id。
  final int taskId;

  /// 预设时长（分钟），同时是单次累计上限。
  final int plannedMinutes;

  /// 会话开始时刻（幂等 id 的来源）。
  final DateTime startedAt;

  /// 结算幂等 id。
  final String sessionId;

  /// 是否暂停；暂停时 [remainingMs] 是冻结的剩余量。
  final bool paused;

  /// 暂停时的剩余毫秒；未暂停为 null。
  final int? remainingMs;

  /// 运行中的 deadline；暂停为 null。
  final DateTime? deadline;

  /// UI 节拍戳：仅用于让 Riverpod 在每次 tick 判定为「值已变化」。
  /// 不参与任何业务逻辑，不持久化。
  final int tick;

  const FocusSession({
    required this.taskId,
    required this.plannedMinutes,
    required this.startedAt,
    required this.sessionId,
    this.paused = false,
    this.remainingMs,
    this.deadline,
    this.tick = 0,
  });

  /// 开启一个会话。
  factory FocusSession.start({
    required int taskId,
    required int plannedMinutes,
    required DateTime now,
  }) {
    return FocusSession(
      taskId: taskId,
      plannedMinutes: plannedMinutes,
      startedAt: now,
      sessionId: FocusTimer.sessionIdFor(taskId, now),
      deadline: FocusTimer.deadlineFrom(now, plannedMinutes),
    );
  }

  /// 当前剩余（暂停取冻结值，运行取 deadline 差）。
  Duration remainingAt(DateTime now) {
    if (paused) {
      return Duration(milliseconds: remainingMs ?? 0);
    }
    final d = deadline;
    if (d == null) return Duration.zero;
    return FocusTimer.remaining(d, now);
  }

  /// 已过时长（用于提前结束按实际整秒结算）。
  Duration elapsedAt(DateTime now) {
    final total = Duration(minutes: plannedMinutes);
    final left = remainingAt(now);
    final used = total - left;
    return used.isNegative ? Duration.zero : used;
  }

  /// 暂停：把当前剩余冻结下来。
  FocusSession pause(DateTime now) {
    if (paused) return this;
    return FocusSession(
      taskId: taskId,
      plannedMinutes: plannedMinutes,
      startedAt: startedAt,
      sessionId: sessionId,
      paused: true,
      remainingMs: remainingAt(now).inMilliseconds,
      tick: tick,
    );
  }

  /// 继续：按冻结的剩余量重算新 deadline（不按墙钟累计暂停时间）。
  FocusSession resume(DateTime now) {
    if (!paused) return this;
    final rem = remainingMs ?? 0;
    return FocusSession(
      taskId: taskId,
      plannedMinutes: plannedMinutes,
      startedAt: startedAt,
      sessionId: sessionId,
      deadline: now.add(Duration(milliseconds: rem)),
      tick: tick,
    );
  }

  /// 产出仅 [tick] 不同的新实例：ticker 每 tick 调一次，让 Riverpod 的
  /// `previous != next` 判定为 true，从而触发倒计时 UI 重建。
  /// 不用 copyWith 复制整对象，显式逐字段搬运，避免丢字段风险。
  FocusSession withTick(int nextTick) => FocusSession(
        taskId: taskId,
        plannedMinutes: plannedMinutes,
        startedAt: startedAt,
        sessionId: sessionId,
        paused: paused,
        remainingMs: remainingMs,
        deadline: deadline,
        tick: nextTick,
      );

  @override
  bool operator ==(Object other) =>
      other is FocusSession &&
      taskId == other.taskId &&
      plannedMinutes == other.plannedMinutes &&
      startedAt == other.startedAt &&
      sessionId == other.sessionId &&
      paused == other.paused &&
      remainingMs == other.remainingMs &&
      deadline == other.deadline &&
      tick == other.tick;

  @override
  int get hashCode => Object.hash(
        taskId,
        plannedMinutes,
        startedAt,
        sessionId,
        paused,
        remainingMs,
        deadline,
        tick,
      );
}
