/// 生活日界的一次性调度器（契约 `04` §4.1.3；裁定 `2026-12-07-统一生活日与时间理解口径裁定`）。
///
/// 使用一次性 `Timer` 精准对齐下一个生活日界（由 [LogicalDay.nextBoundaryAt] 唯一计算，
/// 默认凌晨 `04:00`），触发后自动重排下一跳；不使用周期定时器，避免长跑漂移。
library;

import 'dart:async';

import '../../business/logical_day.dart';

/// 每次跨过本地生活日界时触发一次回调的一次性调度器。
class DayBoundaryTimer {
  DayBoundaryTimer({
    required this.onBoundary,
    DateTime Function()? now,
    Timer Function(Duration delay, void Function() callback)? timerFactory,
    this.onError,
    this.dayStartHourProvider,
  }) : _now = now ?? DateTime.now,
       _timerFactory = timerFactory ?? Timer.new;

  /// 日界到达时执行的动作；参数为刚跨过的那一个本地生活日界时刻。
  final Future<void> Function(DateTime boundary) onBoundary;

  /// 可选错误接收者；未传时吞掉异常以免阻断下一跳重排。
  final void Function(Object error, StackTrace stackTrace)? onError;

  /// 可选生活日界小时读取器；缺省读 [LogicalDay.currentStartHour]。
  final int Function()? dayStartHourProvider;

  final DateTime Function() _now;
  final Timer Function(Duration delay, void Function() callback) _timerFactory;

  Timer? _timer;
  DateTime? _scheduledFor;
  bool _running = false;
  bool _inFlight = false;

  /// 当前是否处于运行态（已 start 且未 stop）。
  bool get isRunning => _running;

  /// 下一跳预计触发的本地生活日界时刻；未启动时为 null。
  DateTime? get scheduledFor => _scheduledFor;

  /// 严格晚于 [from] 的下一个本地生活日界（委托 [LogicalDay.nextBoundaryAt]）。
  static DateTime nextBoundary(DateTime from, {int? dayStartHour}) =>
      LogicalDay.nextBoundaryAt(from, dayStartHour: dayStartHour);

  /// 启动调度；已启动时幂等返回，不叠加多个定时器。
  void start() {
    if (_running) return;
    _running = true;
    _armNext();
  }

  /// 停止并取消挂起的一次性定时器（可重复调用）。
  void stop() {
    _running = false;
    _timer?.cancel();
    _timer = null;
    _scheduledFor = null;
  }

  /// 日界小时设置变更时重新对齐下一跳定时器。
  void reschedule() {
    if (!_running) return;
    _timer?.cancel();
    _timer = null;
    _armNext();
  }

  /// 等价于 [stop]，满足常规调度器清理习惯。
  void dispose() => stop();

  /// 手动触发一次指定生活日界的回调（供测试直连验证，不依赖真等 24h）。
  Future<void> handleBoundary(DateTime boundary) async {
    if (_inFlight) return;
    _inFlight = true;
    try {
      await onBoundary(boundary);
    } catch (error, stackTrace) {
      onError?.call(error, stackTrace);
    } finally {
      _inFlight = false;
    }
  }

  void _armNext() {
    if (!_running) return;
    final DateTime current = _now();
    final DateTime target = nextBoundary(
      current,
      dayStartHour: dayStartHourProvider?.call(),
    );
    _scheduledFor = target;
    Duration delay = target.difference(current);
    if (delay <= Duration.zero) {
      delay = const Duration(milliseconds: 1);
    }
    _timer = _timerFactory(delay, () {
      _timer = null;
      _onTimerFired(target);
    });
  }

  void _onTimerFired(DateTime boundary) {
    if (!_running) return;
    unawaited(
      handleBoundary(boundary).whenComplete(() {
        if (_running) {
          _armNext();
        }
      }),
    );
  }
}
