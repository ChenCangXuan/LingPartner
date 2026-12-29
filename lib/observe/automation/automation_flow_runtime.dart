/// 多步流程的生产运行时：把持久化、执行器与本机到点扫描串在一起。
///
/// 页面只调这里的方法，不自己拼端口；启动装配只登记一次。
/// 循环按“首轮之外的额外轮次”解释，界面显示的总次数是 maxLoops + 1。
library;

import 'dart:async';

import 'automation_flow.dart';
import 'automation_flow_executor.dart';
import 'automation_flow_samples.dart';
import 'automation_flow_store.dart';

/// 本机多步自动化运行时。
class AutomationFlowRuntime {
  AutomationFlowRuntime({
    required this.store,
    required this.executor,
    this.setAlarm,
    this.onReady,
    DateTime Function()? clock,
    this._tickInterval = const Duration(seconds: 30),
  }) : _clock = clock ?? DateTime.now {
    executor.onChanged = () => _updates.add(null);
  }

  final AutomationFlowStore store;
  final AutomationFlowExecutor executor;
  final DateTime Function() _clock;
  final Duration _tickInterval;

  final Future<bool> Function(DateTime? next)? setAlarm;
  final Future<void> Function()? onReady;
  Future<void> _pendingAlarm = Future<void>.value();
  bool? alarmConfirmed;
  DateTime? _armed;

  Future<void> reschedule({bool force = false}) {
    final register = setAlarm;
    if (register == null || _disposed) return Future.value();
    return _pendingAlarm = _pendingAlarm.then((_) async {
      if (_disposed) return;
      final now = _clock();
      DateTime? first;
      for (final flow in store.listFlows().where(isActive)) {
        final next = flow.trigger.nextOccurrence(now);
        if (next != null && (first == null || next.isBefore(first))) {
          first = next;
        }
      }
      if (!force && alarmConfirmed == true && _armed == first) return;
      bool ok;
      try {
        ok = await register(first).timeout(const Duration(seconds: 5));
      } on Object {
        ok = false;
      }
      if (_disposed) return;
      final changed = alarmConfirmed != ok;
      alarmConfirmed = ok;
      if (ok) _armed = first;
      if (changed) _updates.add(null);
    });
  }

  Timer? _ticker;
  final _updates = StreamController<void>.broadcast();
  Stream<void> get updates => _updates.stream;
  bool _disposed = false;

  static AutomationFlowRuntime? _current;

  /// 启动装配登记的唯一实例；页面与绑定层都从这里取。
  static AutomationFlowRuntime? get current => _current;

  static void install(AutomationFlowRuntime? runtime) => _current = runtime;

  /// 首次进入时放入两条样例定义，默认不开启、也未生效。
  ///
  /// 已经存在的流程不覆盖，用户改过的名称、时间和开关都保留。
  Future<void> ensureSamples() async {
    final String now = _clock().toIso8601String();
    for (final AutomationFlow sample in sampleAutomationFlows(nowIso: now)) {
      if (store.findFlow(sample.flowId) != null) continue;
      await store.saveFlow(sample.copyWith(enabled: false, updatedAt: now));
    }
  }

  /// 启动恢复：中断的执行转未确认，已停用的不复活，然后开始到点扫描。
  Future<void> start() async {
    await executor.recover();
    if (_disposed) return;
    try {
      await onReady?.call().timeout(const Duration(seconds: 5));
    } on Object {
      alarmConfirmed = false;
    }
    if (_disposed) return;
    _ticker ??= Timer.periodic(_tickInterval, (_) {
      unawaited(tick().catchError((Object _) {}));
    });
    await tick();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    executor.onChanged = null;
    executor.dispose();
    unawaited(_updates.close());
    _ticker?.cancel();
    _ticker = null;
    if (identical(_current, this)) _current = null;
  }

  Future<void> tick() async {
    if (_disposed) return;
    final due = executor.runDue();
    await reschedule();
    await due;
  }

  Future<void> finishToday(String runKey, {bool leftHome = false}) async {
    await executor.stopRun(
      runKey,
      reason: leftHome ? 'left_home' : 'confirmed',
    );
  }

  bool isActive(AutomationFlow flow) =>
      flow.enabled &&
      flow.disabledAt == null &&
      store.activeRevisionOf(flow.flowId) == flow.revision;

  /// 下一次实际触发时刻。本分钟内仍显示今天这一次，不提前跳到下周。
  DateTime? nextAt(AutomationFlow flow, {DateTime? now}) {
    if (!isActive(flow)) return null;
    final DateTime base = (now ?? _clock()).subtract(
      const Duration(minutes: 1),
    );
    return flow.trigger.nextOccurrence(base);
  }

  AutomationFlowRun? latestRun(String flowId) {
    final List<AutomationFlowRun> runs = store.listRuns(
      flowId: flowId,
      limit: 1,
    );
    return runs.isEmpty ? null : runs.first;
  }

  /// 开启：登记当前修订为生效版本，下一次到点由本机执行。
  Future<void> _mutations = Future<void>.value();
  Future<AutomationFlow> _change(Future<AutomationFlow> Function() action) {
    final result = _mutations.then((_) async {
      if (_disposed) throw StateError('手机安排已关闭');
      final saved = await action();
      if (!_disposed) _updates.add(null);
      return saved;
    });
    _mutations = result.then<void>(
      (_) {},
      onError: (Object error, StackTrace trace) {},
    );
    return result;
  }

  Future<AutomationFlow> enable(String flowId, {int? expectedRevision}) =>
      _change(() async {
        final AutomationFlow? found = store.findFlow(flowId);
        if (found == null) {
          throw ArgumentError.value(flowId, 'flowId', '流程不存在');
        }
        if (expectedRevision != null && found.revision != expectedRevision) {
          throw StateError('手机上已有更新');
        }
        final String now = _clock().toIso8601String();
        final AutomationFlow next = found.copyWith(
          enabled: true,
          revision: found.revision + 1,
          updatedAt: now,
          disabledAt: null,
        );
        final List<String> problems = next.validate();
        if (problems.isNotEmpty) {
          throw StateError('还不能开启：${problems.first}');
        }
        final AutomationFlow saved = await store.saveFlow(next);
        await store.markActive(saved.flowId, saved.revision);
        await reschedule();
        return saved;
      });

  /// 暂停：先停掉在途执行，再关掉本机开关。离线也按停用处理。
  Future<AutomationFlow> pause(String flowId, {int? expectedRevision}) =>
      _change(() async {
        if (expectedRevision != null &&
            store.findFlow(flowId)?.revision != expectedRevision) {
          throw StateError('手机上已有更新');
        }
        final AutomationFlow? stopped = await executor.stopFlow(flowId);
        if (stopped == null) {
          throw ArgumentError.value(flowId, 'flowId', '流程不存在');
        }
        final AutomationFlow bumped = stopped.copyWith(
          revision: stopped.revision + 1,
          updatedAt: _clock().toIso8601String(),
        );
        final saved = await store.saveFlow(bumped);
        await reschedule();
        return saved;
      });

  Future<AutomationFlow> create(AutomationFlow draft) => _change(() async {
    if (draft.revision != 0 || store.findFlow(draft.flowId) != null) {
      throw StateError('已存在同名安排');
    }
    final value = draft.copyWith(
      enabled: false,
      revision: 1,
      updatedAt: _clock().toIso8601String(),
    );
    if (value.validate().isNotEmpty) throw StateError('请核对执行步骤');
    return store.saveFlow(value);
  });

  /// 保存编辑：每次修订加一；原来已开启的继续生效，暂停中的保持暂停。
  Future<AutomationFlow> saveEdit(AutomationFlow edited) => _change(() async {
    final bool hadActive = store.activeRevisionOf(edited.flowId) > 0;
    if (store.findFlow(edited.flowId)?.revision != edited.revision) {
      throw StateError('安排已更新，请重新打开');
    }
    final String now = _clock().toIso8601String();
    final AutomationFlow next = edited.copyWith(
      revision: edited.revision + 1,
      updatedAt: now,
    );
    final List<String> problems = next.validate();
    if (problems.isNotEmpty) {
      throw StateError('还不能保存：${problems.first}');
    }
    for (final run in store.listRuns(flowId: edited.flowId, limit: 200)) {
      if (!run.isTerminal) await executor.stopRun(run.runKey, reason: 'edited');
    }
    final AutomationFlow saved = await store.saveFlow(next);
    if (hadActive && saved.enabled && saved.disabledAt == null) {
      await store.markActive(saved.flowId, saved.revision);
    }
    await reschedule();
    return saved;
  });

  /// 卡片上的总次数。循环节点只允许额外轮次，这里换成人真正关心的总数。
  static int totalAttemptsOf(AutomationFlow flow) {
    final bool loops = flow.steps.any(
      (AutomationFlowStep step) => step.kind == AutomationFlowStepKinds.loop,
    );
    return loops ? flow.maxLoops + 1 : 1;
  }
}
