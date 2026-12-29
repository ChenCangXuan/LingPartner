/// 静止窗口：把「本轮已收尾」的会话排进待静默集合，按
/// `max(最后一次人工活动, 收尾时刻) + 静止时长` 设**一个**单次定时器。
///
/// ## 为什么是单次定时器而不是周期轮询
///
/// 每 30 秒扫一遍全部在册会话，是为了「等一个可能永远不来的时刻」而付电费：
/// 实测在册会话可达上千条。这里反过来——只有真收尾过的会话才进集合，集合里
/// 每个会话只挂一个到点就撤的单次定时器；**集合为空时一个定时器都没有**，
/// 零唤醒、零轮询。
///
/// ## 时钟与定时器都注入
///
/// 判边界用注入的时钟（[clock]），排期用注入的 [scheduler]。单测因此可以把
/// 时间推着走、把定时器捏在手里逐个触发，不需要真等 5 分钟，也不会因为 CI
/// 机器慢而偶发红。
library;

import 'dart:async';

/// 默认静止等待时长（方案 2134 §三：默认 5 分钟、可配置）。
const Duration kStewardDefaultSilenceWindow = Duration(minutes: 5);

/// 一个到点回调的句柄：只要求能撤，不暴露 Timer 的任何细节。
abstract interface class StewardTimerHandle {
  /// 撤掉这次排期。重复撤是安全的空操作。
  void cancel();
}

/// 排期函数：给一个延迟与回调，返回可撤句柄。
typedef StewardTimerScheduler =
    StewardTimerHandle Function(Duration delay, void Function() onElapsed);

StewardTimerHandle _defaultScheduler(
  Duration delay,
  void Function() onElapsed,
) => _AsyncTimerHandle(Timer(delay, onElapsed));

class _AsyncTimerHandle implements StewardTimerHandle {
  _AsyncTimerHandle(this._timer);

  final Timer _timer;

  @override
  void cancel() => _timer.cancel();
}

/// 一个会话的待静默条目。
class _StewardWindowEntry {
  _StewardWindowEntry({required this.deadline, required this.window});

  final DateTime deadline;

  /// 开窗时用的静止时长：顺延时沿用同一个值，不因为顺延把窗口悄悄改回默认。
  final Duration window;
  StewardTimerHandle? timer;
  bool elapsed = false;
}

/// 待静默集合：只管「什么时候算静止满窗」，不管静止满窗之后说什么。
class StewardWindow {
  StewardWindow({
    DateTime Function()? clock,
    StewardTimerScheduler? scheduler,
    void Function(String sessionId)? onSilenceElapsed,
  }) : _clock = clock ?? DateTime.now,
       _scheduler = scheduler ?? _defaultScheduler,
       _onElapsed = onSilenceElapsed;

  final DateTime Function() _clock;
  final StewardTimerScheduler _scheduler;
  final void Function(String sessionId)? _onElapsed;

  final Map<String, _StewardWindowEntry> _entries =
      <String, _StewardWindowEntry>{};

  /// 当前挂着的定时器个数（单测用来证明「集合空时 0 轮询」）。
  int get pendingCount => _entries.values
      .where((_StewardWindowEntry entry) => !entry.elapsed)
      .length;

  /// 集合里还有几条会话（含已到点但没被取走的）。
  int get size => _entries.length;

  /// 这条会话还在待静默集合里等吗。
  bool isArmed(String sessionId) => _entries.containsKey(sessionId);

  /// 这条会话是否已经静止满窗。
  ///
  /// 纯比较，不触发回调：定时器晚到（进程被挂起、主线程忙）时，调用方按
  /// 时钟自行判真即可，不必等定时器排到自己。
  bool isElapsed(String sessionId) {
    final _StewardWindowEntry? entry = _entries[sessionId];
    if (entry == null) return false;
    if (entry.elapsed) return true;
    return !_clock().isBefore(entry.deadline);
  }

  /// 到点时刻（没有这条会话时为 null，单测用来验顺延）。
  DateTime? deadlineOf(String sessionId) => _entries[sessionId]?.deadline;

  /// 把一条会话排进集合。
  ///
  /// 窗口起点取 `max(lastHumanActivityAt, settledAt)`：用户两小时前说过一句话、
  /// 任务刚刚才收尾，那也要**从收尾起**再等满一个静止窗——否则「刚干完的活」
  /// 会因为两小时前的一句话被判成早就静止，立刻开口打断正在看结果的人。
  void arm(
    String sessionId, {
    required DateTime lastHumanActivityAt,
    DateTime? settledAt,
    Duration? window,
  }) {
    final String id = sessionId.trim();
    if (id.isEmpty) return;
    final DateTime now = _clock();
    final DateTime settled = settledAt ?? now;
    final DateTime base = lastHumanActivityAt.isAfter(settled)
        ? lastHumanActivityAt
        : settled;
    final Duration span = window ?? kStewardDefaultSilenceWindow;
    final DateTime deadline = base.add(span);
    _cancelEntry(id);
    final _StewardWindowEntry entry = _StewardWindowEntry(
      deadline: deadline,
      window: span,
    );
    _entries[id] = entry;
    final Duration delay = deadline.isAfter(now)
        ? deadline.difference(now)
        : Duration.zero;
    entry.timer = _scheduler(delay, () => _fire(id, entry));
  }

  /// 收到新的人工活动信号：把这条会话的到点时刻顺延到 `at + 静止窗`。
  ///
  /// 不在集合里的会话直接忽略——没开窗就没有可顺延的东西，不为它凭空开一个。
  void postpone(String sessionId, {DateTime? at, Duration? window}) {
    final String id = sessionId.trim();
    final _StewardWindowEntry? entry = _entries[id];
    if (entry == null) return;
    final DateTime base = at ?? _clock();
    arm(
      id,
      lastHumanActivityAt: base,
      settledAt: base,
      window: window ?? entry.window,
    );
  }

  /// 把一条会话移出集合（用户发话、叫停，或已经取走结论）。
  void cancel(String sessionId) {
    final String id = sessionId.trim();
    _cancelEntry(id);
    _entries.remove(id);
  }

  /// 清空集合（停机与测试隔离用）。
  void clear() {
    for (final String id in _entries.keys.toList()) {
      _cancelEntry(id);
    }
    _entries.clear();
  }

  void _cancelEntry(String id) {
    _entries[id]?.timer?.cancel();
    _entries[id]?.timer = null;
  }

  void _fire(String id, _StewardWindowEntry entry) {
    if (!identical(_entries[id], entry)) return;
    entry.timer = null;
    if (entry.elapsed) return;
    entry.elapsed = true;
    _onElapsed?.call(id);
  }
}
