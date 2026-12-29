import 'dart:async';

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import 'app_logger.dart';

/// Dart UI isolate 响应卡顿与帧耗时观察哨。
///
/// 解决两类线上盲区：
/// 1. **主 isolate 事件循环阻塞**：当同步加解密、大图解码或密集 DB 操作卡住事件循环
///    超过阈值时，记录 `lagMs`、最近生命周期节点与业务面包屑，区分锁屏挂起（resume 重置基线）；
/// 2. **渲染掉帧统计**：收集 `FrameTiming` 统计总帧数、掉帧数（>32ms）与最大帧耗时，
///    单帧 >=250ms 立刻写一条可检索的 `SLOW_FRAME` 警告。
class StallWatchdog with WidgetsBindingObserver {
  StallWatchdog._();

  static final StallWatchdog instance = StallWatchdog._();

  /// 事件循环心跳周期与延迟阈值（测试可覆写，生产默认 1s / 400ms / 1500ms）。
  static const Duration defaultTickInterval = Duration(seconds: 1);
  static const int defaultWarnLagMs = 400;
  static const int defaultSevereLagMs = 1500;
  static const int defaultSlowFrameWarnMs = 250;

  Timer? _timer;
  bool _running = false;
  bool _timingsRegistered = false;
  DateTime _lastTickAt = DateTime.now();
  bool _appResumed = true;

  int _warnLagMs = defaultWarnLagMs;
  int _severeLagMs = defaultSevereLagMs;

  int _totalFrames = 0;
  int _jankFrames = 0;
  int _severeJankFrames = 0;
  int _maxFrameMs = 0;

  int _lagWarnings = 0;
  int _severeStalls = 0;
  int _maxLagMs = 0;
  DateTime? _lastStallAt;

  /// 启动观察哨（幂等）。应在 `WidgetsFlutterBinding` 就绪后调用。
  void start({
    Duration tickInterval = defaultTickInterval,
    int warnLagMs = defaultWarnLagMs,
    int severeLagMs = defaultSevereLagMs,
  }) {
    _warnLagMs = warnLagMs;
    _severeLagMs = severeLagMs;
    if (_running) return;
    _running = true;
    _lastTickAt = DateTime.now();
    try {
      WidgetsBinding.instance.addObserver(this);
    } catch (_) {
      // 无完整 binding 时仅退化到心跳计时器。
    }
    if (!_timingsRegistered) {
      try {
        SchedulerBinding.instance.addTimingsCallback(_onFrameTimings);
        _timingsRegistered = true;
      } catch (_) {}
    }
    _timer = Timer.periodic(tickInterval, (_) => checkPulse(tickInterval));
  }

  /// 停掉定时器与生命周期观测（测试清理用）。
  void stop() {
    _running = false;
    _timer?.cancel();
    _timer = null;
    try {
      WidgetsBinding.instance.removeObserver(this);
    } catch (_) {}
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final bool nowResumed = state == AppLifecycleState.resumed;
    if (nowResumed && !_appResumed) {
      // 从后台/熄屏切回前台的瞬间重置心跳基线，避免 Doze 休眠被误判为主线程卡死。
      _lastTickAt = DateTime.now();
    }
    _appResumed = nowResumed;
    AppLogger.instance.recordBreadcrumb('lifecycle', state.name);
  }

  /// 推进并检查一拍事件循环漂移；公开给单测验证卡顿捕获逻辑。
  @visibleForTesting
  void checkPulse(Duration expectedInterval, {DateTime? now}) {
    final DateTime current = now ?? DateTime.now();
    final int elapsedMs = current.difference(_lastTickAt).inMilliseconds;
    _lastTickAt = current;
    if (!_appResumed) return;

    final int lagMs = elapsedMs - expectedInterval.inMilliseconds;
    if (lagMs < _warnLagMs) return;

    if (lagMs > _maxLagMs) _maxLagMs = lagMs;
    _lastStallAt = current;

    if (lagMs >= _severeLagMs) {
      _severeStalls++;
      AppLogger.instance.e(
        'ISOLATE_STALL lagMs=$lagMs crumbs=[${_crumbs()}]',
        tag: LogTag.perf,
      );
    } else {
      _lagWarnings++;
      AppLogger.instance.w(
        'ISOLATE_LAG lagMs=$lagMs crumbs=[${_crumbs()}]',
        tag: LogTag.perf,
      );
    }
  }

  /// 拼最近几条线索，并给整段设一个硬上限。
  ///
  /// 这段文字会被写进错误消息，而错误消息又会回存成面包屑。连续卡顿时若不加
  /// 上限，每条线索都吞下前几条的全文，单条消息会逐拍翻倍直到堆耗尽。
  /// 上限按「够定位前置步骤」取值：条数少、单条短，宁可少说也不涨。
  String _crumbs() {
    final String joined = AppLogger.instance
        .recentBreadcrumbs(limit: _crumbCount)
        .join(' ; ');
    if (joined.length <= _maxCrumbsChars) return joined;
    return '${joined.substring(0, _maxCrumbsChars - 1)}…';
  }

  static const int _crumbCount = 5;
  static const int _maxCrumbsChars = 400;

  void _onFrameTimings(List<FrameTiming> timings) {
    for (final FrameTiming timing in timings) {
      _totalFrames++;
      final int totalMs = timing.totalSpan.inMilliseconds;
      if (totalMs > _maxFrameMs) _maxFrameMs = totalMs;
      if (totalMs > 32) _jankFrames++;
      if (totalMs >= defaultSlowFrameWarnMs) {
        _severeJankFrames++;
        final int buildMs = timing.buildDuration.inMilliseconds;
        final int rasterMs = timing.rasterDuration.inMilliseconds;
        AppLogger.instance.w(
          'SLOW_FRAME totalMs=$totalMs buildMs=$buildMs rasterMs=$rasterMs',
          tag: LogTag.perf,
        );
      }
    }
  }

  /// 生成非隐私诊断快照，供上传归档与诊断页读取。
  Map<String, Object?> snapshot() => <String, Object?>{
    'running': _running,
    'resumed': _appResumed,
    'totalFrames': _totalFrames,
    'jankFrames': _jankFrames,
    'severeJankFrames': _severeJankFrames,
    'maxFrameMs': _maxFrameMs,
    'lagWarnings': _lagWarnings,
    'severeStalls': _severeStalls,
    'maxLagMs': _maxLagMs,
    'lastStallAt': _lastStallAt?.toIso8601String(),
  };

  @visibleForTesting
  void resetForTesting() {
    stop();
    _appResumed = true;
    _totalFrames = 0;
    _jankFrames = 0;
    _severeJankFrames = 0;
    _maxFrameMs = 0;
    _lagWarnings = 0;
    _severeStalls = 0;
    _maxLagMs = 0;
    _lastStallAt = null;
  }
}