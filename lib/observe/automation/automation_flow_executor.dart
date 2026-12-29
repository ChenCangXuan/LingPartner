/// 版本化多步流程的执行器：分支、等待、循环上限、实例去重、重启恢复与手动停止。
///
/// 执行位置与结果都记在 [AutomationFlowStore] 的 [AutomationFlowRun] 里，
/// 每步先落「已开始」再执行、完成后落结果，进程被杀也能分清哪一步可能已做。
/// 本文件位于 `lib/observe/`，外部动作全部经回调注入，不直接依赖界面或平台通道。
library;

import 'dart:async';

import 'automation_flow.dart';
import 'automation_flow_store.dart';

part 'automation_flow_actions.dart';

/// 本机端口齐全的执行器。
class AutomationFlowExecutor {
  AutomationFlowExecutor({
    required this.store,
    this.onNotify,
    this.onCollect,
    this.onOpenApp,
    this.onRunShell,
    this.onRunWorker,
    DateTime Function()? clock,
    Future<void> Function(Duration)? waiter,
  }) : _clock = clock ?? DateTime.now,
       _wait = waiter ?? _delay;

  final AutomationFlowStore store;
  void Function()? onChanged;
  bool _closed = false;
  void dispose() => _closed = true;
  final AutomationFlowNotifyPort? onNotify;
  final AutomationFlowCollectPort? onCollect;
  final AutomationFlowAppOpenPort? onOpenApp;
  final AutomationFlowShellPort? onRunShell;
  final AutomationFlowWorkerPort? onRunWorker;
  final DateTime Function() _clock;
  final Future<void> Function(Duration) _wait;

  /// 时钟触发在 [now] 之前最近的一次时刻；不在某个触发点上则返回 null。
  DateTime? previousOccurrence(AutomationFlowTrigger trigger, DateTime now) {
    final int? minute = trigger.minuteOfDay;
    if (!trigger.isClock || minute == null || trigger.weekdays.isEmpty) {
      return null;
    }
    for (int offset = 0; offset <= 7; offset++) {
      final DateTime day = DateTime(
        now.year,
        now.month,
        now.day,
      ).subtract(Duration(days: offset));
      if (!trigger.weekdays.contains(day.weekday)) continue;
      final DateTime at = DateTime(
        day.year,
        day.month,
        day.day,
        minute ~/ 60,
        minute % 60,
      );
      if (!at.isAfter(now)) return at;
    }
    return null;
  }

  /// 执行一条流程。[instanceKey] 决定幂等：同一实例重复调用返回原记录。
  Future<AutomationFlowRun> start(
    AutomationFlow flow, {
    required String instanceKey,
    Map<String, String> initialVariables = const <String, String>{},
    Map<String, Object?> event = const <String, Object?>{},
  }) async {
    final String runKey = '${flow.identity}#$instanceKey';
    final AutomationFlowRun? existing = store.findRun(runKey);
    if (existing != null) return existing;
    final List<String> problems = flow.validate();
    if (problems.isNotEmpty) {
      final DateTime at = _clock();
      final AutomationFlowRun rejected = AutomationFlowRun(
        runKey: runKey,
        flowId: flow.flowId,
        flowRevision: flow.revision,
        instanceKey: instanceKey,
        startedAt: at.toIso8601String(),
        updatedAt: at.toIso8601String(),
        status: AutomationFlowRunStatuses.failed,
        reason: 'invalid:${problems.first}',
        notes: List<String>.unmodifiable(problems.take(8)),
      );
      await store.saveRun(rejected);
      return rejected;
    }
    final DateTime startedAt = _clock();
    AutomationFlowRun run = AutomationFlowRun(
      runKey: runKey,
      flowId: flow.flowId,
      flowRevision: flow.revision,
      instanceKey: instanceKey,
      startedAt: startedAt.toIso8601String(),
      updatedAt: startedAt.toIso8601String(),
      status: AutomationFlowRunStatuses.running,
      currentStepId: flow.startStepId,
    );
    await store.saveRun(run);
    onChanged?.call();
    try {
      return await _drive(flow, run, <String, String>{
        ...initialVariables,
      }, event);
    } on Object {
      final latest = store.findRun(runKey) ?? run;
      if (latest.isTerminal) return latest;
      return await store.saveRun(
        latest.copyWith(
          status: AutomationFlowRunStatuses.unknown,
          updatedAt: _clock().toIso8601String(),
          reason: 'action_unconfirmed',
        ),
      );
    } finally {
      onChanged?.call();
    }
  }

  /// 跑所有到点的本机流程。返回本次实际启动或已存在的执行记录。
  Future<List<AutomationFlowRun>> runDue({
    DateTime? at,
    Duration grace = const Duration(minutes: 2),
  }) async {
    final DateTime now = at ?? _clock();
    final out = <Future<AutomationFlowRun>>[];
    for (final AutomationFlow flow in store.listFlows()) {
      if (!flow.enabled || !flow.trigger.isClock) continue;
      if (store.activeRevisionOf(flow.flowId) != flow.revision) continue;
      final DateTime? due = previousOccurrence(flow.trigger, now);
      if (due == null || now.difference(due) > grace) continue;
      final String instance =
          'clock:${due.year.toString().padLeft(4, '0')}'
          '${due.month.toString().padLeft(2, '0')}'
          '${due.day.toString().padLeft(2, '0')}'
          '${due.hour.toString().padLeft(2, '0')}'
          '${due.minute.toString().padLeft(2, '0')}';
      out.add(start(flow, instanceKey: instance));
    }
    return Future.wait(out);
  }

  /// 重启后处理上次没跑完的执行。
  ///
  /// 当前步骤还没开始记意图的可以续跑；已经记了意图的说明可能已执行，
  /// 一律转「结果未确认」，不做第二次。用户停用过的流程绝不复活。
  Future<List<AutomationFlowRun>> recover() async {
    final List<AutomationFlowRun> touched = <AutomationFlowRun>[];
    for (final AutomationFlowRun run in store.listRuns(limit: 200)) {
      if (run.status != AutomationFlowRunStatuses.running) continue;
      final AutomationFlow? flow = store.findFlow(run.flowId);
      final DateTime now = _clock();
      if (flow == null ||
          !flow.enabled ||
          flow.disabledAt != null ||
          flow.revision != run.flowRevision ||
          store.activeRevisionOf(flow.flowId) != flow.revision) {
        touched.add(
          await store.saveRun(
            run.copyWith(
              status: AutomationFlowRunStatuses.stopped,
              updatedAt: now.toIso8601String(),
              reason: 'flow_inactive_after_restart',
              notes: List<String>.unmodifiable(<String>[
                ...run.notes,
                '重启后发现流程已停用或已经换版，没有继续执行。',
              ]),
            ),
          ),
        );
        continue;
      }
      final String? stepId = run.currentStepId;
      final String state = stepId == null
          ? ''
          : run.stepStates['${run.loopCount}_$stepId'] ?? '';
      if (!flow.resumeOnReboot) {
        touched.add(
          await store.saveRun(
            run.copyWith(
              status: AutomationFlowRunStatuses.unknown,
              updatedAt: now.toIso8601String(),
              reason: 'interrupted_after_restart',
            ),
          ),
        );
        continue;
      }
      if (state == AutomationFlowStepStates.intent) {
        final Map<String, String> states = Map<String, String>.of(
          run.stepStates,
        );
        states['${run.loopCount}_$stepId'] = AutomationFlowStepStates.unknown;
        touched.add(
          await store.saveRun(
            run.copyWith(
              status: AutomationFlowRunStatuses.unknown,
              updatedAt: now.toIso8601String(),
              reason: 'step_may_have_run',
              stepStates: Map<String, String>.unmodifiable(states),
              notes: List<String>.unmodifiable(<String>[
                ...run.notes,
                '重启时这一步已经开始，是否做完无法确认，先不重复。',
              ]),
            ),
          ),
        );
        continue;
      }
      touched.add(await _drive(flow, run, <String, String>{}));
    }
    return touched;
  }

  /// 用户手动停止一次执行。已在终态的保持原样。
  Future<AutomationFlowRun?> stopRun(String runKey, {String? reason}) async {
    final AutomationFlowRun? run = store.findRun(runKey);
    if (run == null) return null;
    if (run.isTerminal) return run;
    final stopped = await store.saveRun(
      run.copyWith(
        status: AutomationFlowRunStatuses.stopped,
        stoppedByUser: true,
        updatedAt: _clock().toIso8601String(),
        reason: reason ?? 'user_stopped',
      ),
    );
    onChanged?.call();
    return stopped;
  }

  /// 手动停用一条流程，顺带停掉它在途的执行。
  Future<AutomationFlow?> stopFlow(String flowId) async {
    for (final AutomationFlowRun run in store.listRuns(
      flowId: flowId,
      limit: 200,
    )) {
      if (!run.isTerminal) await stopRun(run.runKey, reason: 'flow_stopped');
    }
    return store.stopFlowLocally(flowId, _clock().toIso8601String());
  }

  Future<AutomationFlowRun> _drive(
    AutomationFlow flow,
    AutomationFlowRun initial,
    Map<String, String> extraVariables, [
    Map<String, Object?> event = const <String, Object?>{},
  ]) async {
    AutomationFlowRun run = initial;
    final Map<String, String> variables = <String, String>{
      ...flow.variables,
      ...extraVariables,
    };
    final Map<String, AutomationFlowStep> index = flow.stepIndex;
    final DateTime started = DateTime.tryParse(run.startedAt) ?? _clock();
    final DateTime deadline = started.add(
      Duration(seconds: flow.totalTimeoutSeconds),
    );
    AutomationFlowCollected? collected;
    String? next = run.currentStepId ?? flow.startStepId;
    int guard = 0;
    final int guardLimit = (kAutomationFlowMaxSteps * (flow.maxLoops + 2))
        .clamp(8, 4000);

    if (!run.isTerminal &&
        index.containsKey(flow.startStepId) &&
        run.stepStates.isEmpty) {
      final AutomationFlowTruth gate = _evaluateAll(
        flow.conditions,
        variables,
        null,
        event,
      );
      if (gate == AutomationFlowTruth.no) {
        return store.saveRun(
          run.copyWith(
            status: AutomationFlowRunStatuses.stopped,
            updatedAt: _clock().toIso8601String(),
            reason: 'condition_not_met',
          ),
        );
      }
      if (gate == AutomationFlowTruth.unknown) {
        run = run.withStepStates(run.stepStates, note: '条件无法确认，先按需要处理继续。');
      }
    }

    while (true) {
      final AutomationFlowRun? latest = store.findRun(run.runKey);
      if (latest != null &&
          latest.status == AutomationFlowRunStatuses.stopped) {
        return latest;
      }
      final DateTime now = _clock();
      if (now.isAfter(deadline)) {
        return store.saveRun(
          run.copyWith(
            status: AutomationFlowRunStatuses.failed,
            updatedAt: now.toIso8601String(),
            reason: 'total_timeout',
            notes: List<String>.unmodifiable(<String>[
              ...run.notes,
              '超过总时限，已停止。',
            ]),
          ),
        );
      }
      if (next == null) {
        return store.saveRun(
          run.copyWith(
            status: AutomationFlowRunStatuses.succeeded,
            updatedAt: now.toIso8601String(),
            currentStepId: null,
            reason: 'completed',
          ),
        );
      }
      final AutomationFlowStep? step = index[next];
      if (step == null) {
        return store.saveRun(
          run.copyWith(
            status: AutomationFlowRunStatuses.unknown,
            updatedAt: now.toIso8601String(),
            reason: 'missing_step',
          ),
        );
      }
      if (++guard > guardLimit) {
        return store.saveRun(
          run.copyWith(
            status: AutomationFlowRunStatuses.failed,
            updatedAt: now.toIso8601String(),
            reason: 'step_budget_exceeded',
          ),
        );
      }
      if (!AutomationFlowStepKinds.isKnown(step.kind)) {
        return store.saveRun(
          run.copyWith(
            status: AutomationFlowRunStatuses.unknown,
            updatedAt: now.toIso8601String(),
            reason: 'unknown_action',
            notes: List<String>.unmodifiable(<String>[
              ...run.notes,
              '「${step.label}」是暂不支持的动作，资料保留，先停在这里。',
            ]),
          ),
        );
      }
      final String stateKey = '${run.loopCount}_${step.stepId}';
      if (run.stepStates[stateKey] == AutomationFlowStepStates.succeeded) {
        next = _following(flow, step);
        continue;
      }
      run = await store.saveRun(
        run.copyWith(
          currentStepId: step.stepId,
          updatedAt: now.toIso8601String(),
          stepStates: Map<String, String>.unmodifiable(<String, String>{
            ...run.stepStates,
            stateKey: AutomationFlowStepStates.intent,
          }),
        ),
      );

      final before = store.findRun(run.runKey);
      if (before != null && before.isTerminal) return before;
      if (_closed) return run;
      _StepResult result;
      switch (step.kind) {
        case AutomationFlowStepKinds.end:
          result = _StepResult.terminal(
            AutomationFlowRunStatuses.succeeded,
            step.params['reason']?.toString() ?? 'completed',
          );
        case AutomationFlowStepKinds.notify:
          final String title = _render(
            step.params['title']?.toString() ?? flow.name,
            variables,
            collected,
            run,
          );
          final String body = _render(
            step.params['body']?.toString() ?? '',
            variables,
            collected,
            run,
          );
          final bool ok = onNotify == null
              ? false
              : await onNotify!(
                  AutomationFlowNotification(
                    title: title,
                    body: body,
                    tag: step.params['tag']?.toString(),
                  ),
                );
          result = ok
              ? const _StepResult.ok()
              : const _StepResult.failed('notify_failed');
        case AutomationFlowStepKinds.collect:
          final AutomationFlowCollected? value = onCollect == null
              ? null
              : await onCollect!(step.params);
          if (value == null) {
            result = const _StepResult.failed('collect_unavailable');
          } else {
            collected = value;
            variables['collected.summary'] = value.summary;
            variables['collected.count'] = '${value.items.length}';
            result = const _StepResult.ok();
          }
        case AutomationFlowStepKinds.wait:
          final int seconds =
              (int.tryParse('${step.params['seconds'] ?? 300}') ?? 300).clamp(
                1,
                1800,
              );
          final Duration remaining = deadline.difference(_clock());
          final Duration waitFor = remaining < Duration(seconds: seconds)
              ? remaining
              : Duration(seconds: seconds);
          if (waitFor.isNegative || waitFor == Duration.zero) {
            result = const _StepResult.failed('total_timeout');
          } else {
            await _wait(waitFor);
            final AutomationFlowRun? latest = store.findRun(run.runKey);
            result =
                latest != null &&
                    latest.status == AutomationFlowRunStatuses.stopped
                ? const _StepResult.halt(
                    AutomationFlowRunStatuses.stopped,
                    'user_stopped',
                  )
                : const _StepResult.ok();
          }
        case AutomationFlowStepKinds.branch:
          final AutomationFlowCondition? condition = _conditionOf(step);
          final AutomationFlowTruth truth = condition == null
              ? AutomationFlowTruth.unknown
              : _evaluate(condition, variables, collected, event);
          final String? target = truth == AutomationFlowTruth.yes
              ? _str(step.params['onTrue'])
              : truth == AutomationFlowTruth.no
              ? _str(step.params['onFalse'])
              : _str(step.params['onUnknown']);
          if (target == null) {
            result = _StepResult.terminal(
              AutomationFlowRunStatuses.unknown,
              truth == AutomationFlowTruth.unknown
                  ? 'condition_unknown'
                  : 'branch_target_missing',
            );
          } else {
            result = _StepResult.jump(target);
          }
        case AutomationFlowStepKinds.loop:
          final int nextLoop = run.loopCount + 1;
          if (nextLoop > flow.maxLoops) {
            result = _StepResult.terminal(
              AutomationFlowRunStatuses.succeeded,
              'loop_limit',
            );
          } else {
            run = run.copyWith(loopCount: nextLoop);
            result = _StepResult.jump(
              _str(step.params['target']) ?? flow.startStepId,
            );
          }
        case AutomationFlowStepKinds.openApp:
          final String? package = _str(step.params['packageName']);
          final bool ok = package == null || onOpenApp == null
              ? false
              : await onOpenApp!(
                  package,
                  activity: _str(step.params['activity']),
                  background: step.params['background'] == true,
                );
          result = ok
              ? const _StepResult.ok()
              : const _StepResult.failed('open_app_failed');
        case AutomationFlowStepKinds.shell:
          final String? command = _str(step.params['command']);
          final bool ok = command == null || onRunShell == null
              ? false
              : await onRunShell!(
                  command,
                  (int.tryParse('${step.params['timeoutMs'] ?? 10000}') ??
                          10000)
                      .clamp(1000, 30000),
                );
          result = ok
              ? const _StepResult.ok()
              : const _StepResult.failed('shell_failed');
        default:
          final bool ok = onRunWorker == null
              ? false
              : await onRunWorker!(
                  flow,
                  step,
                  Map<String, String>.unmodifiable(variables),
                );
          result = ok
              ? const _StepResult.ok()
              : const _StepResult.failed('worker_failed');
      }

      final after = store.findRun(run.runKey);
      if (after != null && after.isTerminal) return after;
      if (_closed) return run;
      if (result.haltStatus != null) {
        return store.saveRun(
          run.copyWith(
            status: result.haltStatus,
            updatedAt: _clock().toIso8601String(),
            reason: result.reason,
            stepStates: Map<String, String>.unmodifiable(<String, String>{
              ...run.stepStates,
              stateKey: result.haltStatus == AutomationFlowRunStatuses.stopped
                  ? AutomationFlowStepStates.skipped
                  : AutomationFlowStepStates.unknown,
            }),
          ),
        );
      }
      if (result.terminalStatus != null) {
        return store.saveRun(
          run.copyWith(
            status: result.terminalStatus,
            updatedAt: _clock().toIso8601String(),
            currentStepId: null,
            reason: result.reason,
            stepStates: Map<String, String>.unmodifiable(<String, String>{
              ...run.stepStates,
              stateKey: AutomationFlowStepStates.succeeded,
            }),
          ),
        );
      }
      final Map<String, String> states = Map<String, String>.of(run.stepStates);
      states[stateKey] = result.ok
          ? AutomationFlowStepStates.succeeded
          : result.reason == 'total_timeout'
          ? AutomationFlowStepStates.timedOut
          : AutomationFlowStepStates.failed;
      run = await store.saveRun(
        run.copyWith(
          updatedAt: _clock().toIso8601String(),
          stepStates: Map<String, String>.unmodifiable(states),
        ),
      );
      if (!result.ok) {
        final String fallback = result.reason == 'total_timeout'
            ? AutomationFlowRunStatuses.failed
            : AutomationFlowRunStatuses.failed;
        final String? failureTarget = step.onFailure ?? step.onUnknown;
        if (failureTarget == null) {
          return store.saveRun(
            run.copyWith(
              status: fallback,
              updatedAt: _clock().toIso8601String(),
              reason: result.reason,
            ),
          );
        }
        next = failureTarget;
        continue;
      }
      next = result.jumpTo ?? _following(flow, step);
    }
  }

  String? _following(AutomationFlow flow, AutomationFlowStep step) {
    final String? explicit = step.onSuccess;
    if (explicit != null) return explicit;
    final int at = flow.steps.indexWhere(
      (AutomationFlowStep item) => item.stepId == step.stepId,
    );
    if (at < 0 || at + 1 >= flow.steps.length) return null;
    return flow.steps[at + 1].stepId;
  }

  AutomationFlowCondition? _conditionOf(AutomationFlowStep step) {
    final Object? raw = step.params['condition'];
    if (raw is Map) return AutomationFlowCondition.fromJson(raw);
    final String source = _str(step.params['source']) ?? '';
    final String key = _str(step.params['key']) ?? '';
    if (source.isEmpty || key.isEmpty) return null;
    return AutomationFlowCondition(
      source: source,
      key: key,
      op: _str(step.params['op']) ?? 'isTrue',
      value: _str(step.params['value']),
    );
  }

  AutomationFlowTruth _evaluateAll(
    List<AutomationFlowCondition> conditions,
    Map<String, String> variables,
    AutomationFlowCollected? collected,
    Map<String, Object?> event,
  ) {
    AutomationFlowTruth result = AutomationFlowTruth.yes;
    for (final AutomationFlowCondition condition in conditions) {
      final AutomationFlowTruth truth = _evaluate(
        condition,
        variables,
        collected,
        event,
      );
      if (truth == AutomationFlowTruth.no) return AutomationFlowTruth.no;
      if (truth == AutomationFlowTruth.unknown) {
        result = AutomationFlowTruth.unknown;
      }
    }
    return result;
  }

  AutomationFlowTruth _evaluate(
    AutomationFlowCondition condition,
    Map<String, String> variables,
    AutomationFlowCollected? collected,
    Map<String, Object?> event,
  ) {
    String? actual;
    switch (condition.source) {
      case 'signal':
        actual = variables['signal.${condition.key}'];
      case 'variable':
        actual = variables[condition.key];
      case 'event':
        final Object? raw = event[condition.key];
        actual = raw?.toString();
      case 'collected':
        actual = switch (condition.key) {
          'count' => '${collected?.items.length ?? 0}',
          'interrupted' => '${collected?.interrupted ?? false}',
          'summary' => collected?.summary,
          _ => null,
        };
      default:
        return AutomationFlowTruth.unknown;
    }
    if (actual == null || actual.trim().isEmpty) {
      return AutomationFlowTruth.unknown;
    }
    final String op = condition.op;
    final String expected = (condition.value ?? '').trim();
    return switch (op) {
      'isTrue' =>
        _boolOf(actual) == null
            ? AutomationFlowTruth.unknown
            : _boolOf(actual)!
            ? AutomationFlowTruth.yes
            : AutomationFlowTruth.no,
      'isFalse' =>
        _boolOf(actual) == null
            ? AutomationFlowTruth.unknown
            : _boolOf(actual)!
            ? AutomationFlowTruth.no
            : AutomationFlowTruth.yes,
      'equals' =>
        actual == expected ? AutomationFlowTruth.yes : AutomationFlowTruth.no,
      'notEquals' =>
        actual != expected ? AutomationFlowTruth.yes : AutomationFlowTruth.no,
      'contains' =>
        actual.contains(expected)
            ? AutomationFlowTruth.yes
            : AutomationFlowTruth.no,
      'isEmpty' =>
        actual.trim().isEmpty
            ? AutomationFlowTruth.yes
            : AutomationFlowTruth.no,
      'isNotEmpty' =>
        actual.trim().isEmpty
            ? AutomationFlowTruth.no
            : AutomationFlowTruth.yes,
      'atLeast' || 'below' => _compareNumber(actual, expected, op == 'atLeast'),
      _ => AutomationFlowTruth.unknown,
    };
  }

  AutomationFlowTruth _compareNumber(
    String actual,
    String expected,
    bool atLeast,
  ) {
    final int? a = int.tryParse(actual.trim());
    final int? b = int.tryParse(expected.trim());
    if (a == null || b == null) return AutomationFlowTruth.unknown;
    return atLeast
        ? (a >= b ? AutomationFlowTruth.yes : AutomationFlowTruth.no)
        : (a < b ? AutomationFlowTruth.yes : AutomationFlowTruth.no);
  }

  bool? _boolOf(String value) {
    final String token = value.trim().toLowerCase();
    if (token == 'true' || token == 'yes' || token == '1') return true;
    if (token == 'false' || token == 'no' || token == '0') return false;
    return null;
  }

  String _render(
    String template,
    Map<String, String> variables,
    AutomationFlowCollected? collected,
    AutomationFlowRun run,
  ) {
    String out = template
        .replaceAll('{{loop}}', '${run.loopCount + 1}')
        .replaceAll('{{collected.summary}}', collected?.summary ?? '')
        .replaceAll('{{collected.count}}', '${collected?.items.length ?? 0}');
    for (final MapEntry<String, String> entry in variables.entries) {
      out = out.replaceAll('{{${entry.key}}}', entry.value);
    }
    return out;
  }

  static String? _str(Object? raw) {
    final String text = raw?.toString().trim() ?? '';
    return text.isEmpty ? null : text;
  }

  static Future<void> _delay(Duration duration) =>
      Future<void>.delayed(duration);
}

class _StepResult {
  const _StepResult.ok()
    : ok = true,
      reason = null,
      jumpTo = null,
      terminalStatus = null,
      haltStatus = null;

  const _StepResult.failed(this.reason)
    : ok = false,
      jumpTo = null,
      terminalStatus = null,
      haltStatus = null;

  const _StepResult.jump(String this.jumpTo)
    : ok = true,
      reason = null,
      terminalStatus = null,
      haltStatus = null;

  const _StepResult.terminal(String this.terminalStatus, this.reason)
    : ok = true,
      jumpTo = null,
      haltStatus = null;

  const _StepResult.halt(String this.haltStatus, this.reason)
    : ok = false,
      jumpTo = null,
      terminalStatus = null;

  final bool ok;
  final String? reason;
  final String? jumpTo;
  final String? terminalStatus;
  final String? haltStatus;
}
