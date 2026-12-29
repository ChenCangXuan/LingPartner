/// 巡检的节奏：日界跑一次，周一跑全七项。
///
/// 三条不变式（判据 10 的骨架）：
/// 1. 启动时只补跑**今天**这一轮，记录已在就不再跑（同日冷启多次也只跑一次）；
/// 2. 日界只由 [DayBoundaryTimer] 触发一轮，**不用**周期定时器；
/// 3. 同一时刻至多一轮，失败只报给 onError，不许阻断启动或下一轮。
library;

import 'dart:async';

import 'package:dshpartner/data/memory/day_boundary_timer.dart';
import 'package:dshpartner/present/inspector_record.dart';
import 'package:dshpartner/present/memory_inspector.dart';

/// 巡检调度器：周一全量，其余日档。
///
/// 周一**不另跑**日档：weekly 已覆盖 daily 的三项，再跑一遍只会多一份记录。
class MemoryInspectorScheduler {
  MemoryInspectorScheduler({
    required this.inspector,
    required this.records,
    required this.personaKey,
    DateTime Function()? clock,
    Timer Function(Duration, void Function())? timerFactory,
    this.onError,
    this.startBoundaryTimer = true,
  }) : _clock = clock ?? DateTime.now {
    _boundary = DayBoundaryTimer(
      onBoundary: _handleBoundary,
      now: _clock,
      timerFactory: timerFactory,
      onError: _report,
    );
  }

  /// 是否自持独立日界定时器（统一由 `DayClosePipelineCoordinator` 驱动时传 `false`）。
  final bool startBoundaryTimer;

  final MemoryInspector inspector;
  final InspectorRecordStore records;
  final String personaKey;

  final DateTime Function() _clock;

  /// 巡检失败只交给它：没有接收方也绝不冒泡（不许阻断启动与日界）。
  final void Function(Object, StackTrace)? onError;
  late final DayBoundaryTimer _boundary;

  bool _busy = false;
  bool _disposed = false;
  bool _started = false;
  InspectorRecord? _lastRecord;

  /// 当日该跑哪个范围：周一 weekly（全七项），其余 daily（第 1/5/6 项）。
  static InspectorScope scopeFor(DateTime at) =>
      at.toLocal().weekday == DateTime.monday
      ? InspectorScope.weekly
      : InspectorScope.daily;

  bool get isRunning => _busy;
  bool get isStarted => _started;
  bool get isDisposed => _disposed;

  /// 最近一次真的跑完并落了盘的记录（探针读数与测试断言用）。
  InspectorRecord? get lastRecord => _lastRecord;

  /// 启动：先补跑今日这一轮，再按需挂日界。
  Future<void> start() async {
    if (_disposed || _started) return;
    _started = true;
    final DateTime now = _clock();
    await _runDay(now, scopeFor(now));
    if (_disposed) return;
    if (startBoundaryTimer) {
      _boundary.start();
    }
  }

  /// 供 `DayClosePipelineCoordinator` 在统一日结 `finally` 阶段调用的单次巡检入口。
  Future<bool> runForBoundary(DateTime at) => _runDay(at, scopeFor(at));

  /// 立刻跑一轮（取证用；scope 省略就按今天该跑的档）。
  ///
  /// 返回**这一轮是否真的跑了并落盘**：记录已在（同日同范围已跑过）、上一轮
  /// 还没结束、已 dispose 都返回 false。取证探针靠它区分「跑了」与「被让路」。
  Future<bool> runNow({InspectorScope? scope}) async {
    final DateTime now = _clock();
    return _runDay(now, scope ?? scopeFor(now));
  }

  /// 日界到点：只跑「新的一天」这一轮。
  Future<void> _handleBoundary(DateTime boundary) async {
    if (_disposed) return;
    await _runDay(boundary, scopeFor(boundary));
  }

  Future<bool> _runDay(DateTime at, InspectorScope scope) async {
    if (_disposed || _busy) return false;
    final String dateKey = inspectorDateKey(at);
    _busy = true;
    try {
      // 同日同范围至多一轮：记录已在就说明这一轮跑过了（覆盖式写入也靠它兜住）。
      if (await records.exists(personaKey, dateKey, scope)) return false;
      final InspectorRecord record = await inspector.run(
        scope: scope,
        dateKey: dateKey,
      );
      await records.write(record);
      _lastRecord = record;
      return true;
    } on Object catch (error, stack) {
      _report(error, stack);
      return false;
    } finally {
      _busy = false;
    }
  }

  void _report(Object error, StackTrace stack) {
    // 巡检失败不许冒泡：启动路径要照常起，日界要照常排下一跳。
    onError?.call(error, stack);
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _boundary.dispose();
  }
}
