/// 版本化多步自动化流程的纯数据契约。
///
/// 规则定义分为身份与修订、目标设备、触发器、条件、命名变量、起始步骤和带稳定
/// 标识的步骤表。执行位置记在 [AutomationFlowRun] 里，改草稿不改变在途实例。
/// 本文件不读写磁盘、不调平台通道，便于单测。
library;

import 'automation_rule_store.dart' show AutomationTriggerKinds;

/// 流程存储的格式版本。读旧格式时按版本升级，不靠猜。
const int kAutomationFlowSchemaVersion = 1;

const int kAutomationFlowMaxSteps = 40;
const int kAutomationFlowMaxLoops = 50;
const int kAutomationFlowMaxTotalSeconds = 6 * 60 * 60;

/// 触发器类型：本机时钟，或既有事件源闭集。
abstract final class AutomationFlowTriggerKinds {
  static const String clock = 'clock';

  static bool isKnown(String value) =>
      value == clock || AutomationTriggerKinds.isKnown(value);

  static bool isEvent(String value) =>
      value != clock && AutomationTriggerKinds.isKnown(value);
}

/// 步骤类型闭集。未知类型保留原资料，执行时停在待处理。
abstract final class AutomationFlowStepKinds {
  static const String notify = 'notify';
  static const String collect = 'collect';
  static const String wait = 'wait';
  static const String branch = 'branch';
  static const String loop = 'loop';
  static const String end = 'end';
  static const String openApp = 'open_app';
  static const String shell = 'shell';
  static const String worker = 'worker';

  static const List<String> all = <String>[
    notify,
    collect,
    wait,
    branch,
    loop,
    end,
    openApp,
    shell,
    worker,
  ];

  static bool isKnown(String value) => all.contains(value);

  static String labelFor(String value) => switch (value) {
    notify => '显示通知',
    collect => '整理通知',
    wait => '等待',
    branch => '条件判断',
    loop => '重复',
    end => '结束',
    openApp => '打开应用',
    shell => '手机命令',
    worker => '手机办事模型',
    _ => '待处理动作',
  };
}

abstract final class AutomationFlowRunStatuses {
  static const String running = 'running';
  static const String succeeded = 'succeeded';
  static const String failed = 'failed';
  static const String stopped = 'stopped';
  static const String unknown = 'unknown';

  static const List<String> terminal = <String>[
    succeeded,
    failed,
    stopped,
    unknown,
  ];

  static bool isTerminal(String value) => terminal.contains(value);

  static String labelFor(String value) => switch (value) {
    running => '正在执行',
    succeeded => '已完成',
    failed => '没有完成',
    stopped => '已停止',
    unknown => '结果未确认',
    _ => value,
  };
}

abstract final class AutomationFlowStepStates {
  static const String pending = 'pending';

  /// 执行前已记下的意图。重启后看到它只说明「可能已经开始」，不能当成未执行。
  static const String intent = 'intent';
  static const String succeeded = 'succeeded';
  static const String failed = 'failed';
  static const String unknown = 'unknown';
  static const String skipped = 'skipped';
  static const String timedOut = 'timedOut';
}

/// 一条流程的触发器。时钟触发用本地分钟与星期；事件触发沿用既有事件过滤器。
class AutomationFlowTrigger {
  const AutomationFlowTrigger({
    required this.kind,
    this.minuteOfDay,
    this.weekdays = const <int>[],
    this.filter = const <String, Object?>{},
  });

  final String kind;
  final int? minuteOfDay;
  final List<int> weekdays;
  final Map<String, Object?> filter;

  bool get isClock => kind == AutomationFlowTriggerKinds.clock;

  /// 从 [after] 之后最近的一次本机时刻；不满足时钟触发时返回 null。
  DateTime? nextOccurrence(DateTime after) {
    final int? minute = minuteOfDay;
    if (!isClock || minute == null || weekdays.isEmpty) return null;
    if (minute < 0 || minute >= 24 * 60) return null;
    for (int offset = 0; offset <= 7; offset++) {
      final DateTime day = DateTime(
        after.year,
        after.month,
        after.day,
      ).add(Duration(days: offset));
      if (!weekdays.contains(day.weekday)) continue;
      final DateTime at = DateTime(
        day.year,
        day.month,
        day.day,
        minute ~/ 60,
        minute % 60,
      );
      if (at.isAfter(after)) return at;
    }
    return null;
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'kind': kind,
    if (minuteOfDay != null) 'minuteOfDay': minuteOfDay,
    if (weekdays.isNotEmpty) 'weekdays': weekdays,
    if (filter.isNotEmpty) 'filter': filter,
  };

  static AutomationFlowTrigger? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final String kind = raw['kind']?.toString().trim() ?? '';
    if (!AutomationFlowTriggerKinds.isKnown(kind)) return null;
    final int? minute = _intOrNull(raw['minuteOfDay']);
    final List<int> days = <int>[];
    final Object? rawDays = raw['weekdays'];
    if (rawDays is List) {
      for (final Object? item in rawDays) {
        final int? day = _intOrNull(item);
        if (day != null && day >= 1 && day <= 7 && !days.contains(day)) {
          days.add(day);
        }
      }
      days.sort();
    }
    if (kind == AutomationFlowTriggerKinds.clock &&
        (minute == null || minute < 0 || minute >= 24 * 60 || days.isEmpty)) {
      return null;
    }
    return AutomationFlowTrigger(
      kind: kind,
      minuteOfDay: minute,
      weekdays: List<int>.unmodifiable(days),
      filter: _stringKeyedMap(raw['filter']),
    );
  }
}

/// 结构化条件。不写字符串表达式，避免手改时把语法错当成业务不成立。
class AutomationFlowCondition {
  const AutomationFlowCondition({
    required this.source,
    required this.key,
    this.op = 'isTrue',
    this.value,
  });

  /// `signal`（本机信号）、`variable`（流程变量）、`event`（触发事件字段）、
  /// `collected`（整理结果）。
  final String source;
  final String key;
  final String op;
  final String? value;

  Map<String, Object?> toJson() => <String, Object?>{
    'source': source,
    'key': key,
    'op': op,
    if (value != null) 'value': value,
  };

  static AutomationFlowCondition? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final String source = raw['source']?.toString().trim() ?? '';
    final String key = raw['key']?.toString().trim() ?? '';
    if (source.isEmpty || key.isEmpty) return null;
    return AutomationFlowCondition(
      source: source,
      key: key,
      op: raw['op']?.toString().trim() ?? 'isTrue',
      value: raw['value']?.toString(),
    );
  }
}

/// 一个带稳定标识的步骤。分支只指向已存在的步骤或结束。
class AutomationFlowStep {
  const AutomationFlowStep({
    required this.stepId,
    required this.kind,
    required this.label,
    this.params = const <String, Object?>{},
    this.onSuccess,
    this.onFailure,
    this.onUnknown,
    this.timeoutSeconds = 20,
  });

  final String stepId;
  final String kind;
  final String label;
  final Map<String, Object?> params;
  final String? onSuccess;
  final String? onFailure;
  final String? onUnknown;
  final int timeoutSeconds;

  bool get isLoop => kind == AutomationFlowStepKinds.loop;
  bool get isEnd => kind == AutomationFlowStepKinds.end;

  AutomationFlowStep copyWith({
    String? kind,
    String? label,
    Map<String, Object?>? params,
    Object? onSuccess = _keep,
    Object? onFailure = _keep,
    Object? onUnknown = _keep,
    int? timeoutSeconds,
  }) => AutomationFlowStep(
    stepId: stepId,
    kind: kind ?? this.kind,
    label: label ?? this.label,
    params: params ?? this.params,
    onSuccess: identical(onSuccess, _keep)
        ? this.onSuccess
        : onSuccess as String?,
    onFailure: identical(onFailure, _keep)
        ? this.onFailure
        : onFailure as String?,
    onUnknown: identical(onUnknown, _keep)
        ? this.onUnknown
        : onUnknown as String?,
    timeoutSeconds: timeoutSeconds ?? this.timeoutSeconds,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'stepId': stepId,
    'kind': kind,
    'label': label,
    'params': params,
    if (onSuccess != null) 'onSuccess': onSuccess,
    if (onFailure != null) 'onFailure': onFailure,
    if (onUnknown != null) 'onUnknown': onUnknown,
    'timeoutSeconds': timeoutSeconds,
  };

  static AutomationFlowStep? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final String stepId = raw['stepId']?.toString().trim() ?? '';
    final String kind = raw['kind']?.toString().trim() ?? '';
    if (stepId.isEmpty || kind.isEmpty) return null;
    final int timeout = _intOrNull(raw['timeoutSeconds']) ?? 20;
    return AutomationFlowStep(
      stepId: stepId,
      kind: kind,
      label:
          raw['label']?.toString().trim() ??
          AutomationFlowStepKinds.labelFor(kind),
      params: _stringKeyedMap(raw['params']),
      onSuccess: _optString(raw['onSuccess']),
      onFailure: _optString(raw['onFailure']),
      onUnknown: _optString(raw['onUnknown']),
      timeoutSeconds: timeout.clamp(1, 3600),
    );
  }

  static const Object _keep = Object();
}

/// 一条可版本化的多步规则。
class AutomationFlow {
  const AutomationFlow({
    required this.flowId,
    required this.revision,
    required this.name,
    required this.enabled,
    required this.targetDevice,
    required this.timeZone,
    required this.trigger,
    this.conditions = const <AutomationFlowCondition>[],
    this.variables = const <String, String>{},
    required this.startStepId,
    required this.steps,
    this.maxLoops = 3,
    this.totalTimeoutSeconds = 600,
    this.resumeOnReboot = false,
    required this.createdAt,
    required this.updatedAt,
    this.origin = 'manual',
    this.legacySourceId,
    this.disabledAt,
  });

  static const Object _keep = Object();

  final String flowId;
  final int revision;
  final String name;
  final bool enabled;
  final String targetDevice;
  final String timeZone;
  final AutomationFlowTrigger trigger;
  final List<AutomationFlowCondition> conditions;
  final Map<String, String> variables;
  final String startStepId;
  final List<AutomationFlowStep> steps;
  final int maxLoops;
  final int totalTimeoutSeconds;

  /// 进程重启后是否继续未完成的一次执行。默认不复活。
  final bool resumeOnReboot;
  final String createdAt;
  final String updatedAt;
  final String origin;
  final String? legacySourceId;

  /// 本机主动停用的时刻。晚于远端修订时，远端恢复不得生效。
  final String? disabledAt;

  Map<String, AutomationFlowStep> get stepIndex => <String, AutomationFlowStep>{
    for (final AutomationFlowStep step in steps) step.stepId: step,
  };

  String get identity => '$flowId@$revision';

  AutomationFlow copyWith({
    int? revision,
    String? name,
    bool? enabled,
    String? targetDevice,
    String? timeZone,
    AutomationFlowTrigger? trigger,
    List<AutomationFlowCondition>? conditions,
    Map<String, String>? variables,
    String? startStepId,
    List<AutomationFlowStep>? steps,
    int? maxLoops,
    int? totalTimeoutSeconds,
    bool? resumeOnReboot,
    String? updatedAt,
    Object? disabledAt = _keep,
  }) => AutomationFlow(
    flowId: flowId,
    revision: revision ?? this.revision,
    name: name ?? this.name,
    enabled: enabled ?? this.enabled,
    targetDevice: targetDevice ?? this.targetDevice,
    timeZone: timeZone ?? this.timeZone,
    trigger: trigger ?? this.trigger,
    conditions: conditions ?? this.conditions,
    variables: variables ?? this.variables,
    startStepId: startStepId ?? this.startStepId,
    steps: steps ?? this.steps,
    maxLoops: maxLoops ?? this.maxLoops,
    totalTimeoutSeconds: totalTimeoutSeconds ?? this.totalTimeoutSeconds,
    resumeOnReboot: resumeOnReboot ?? this.resumeOnReboot,
    createdAt: createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
    origin: origin,
    legacySourceId: legacySourceId,
    disabledAt: identical(disabledAt, _keep)
        ? this.disabledAt
        : disabledAt as String?,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'flowId': flowId,
    'revision': revision,
    'name': name,
    'enabled': enabled,
    'targetDevice': targetDevice,
    'timeZone': timeZone,
    'trigger': trigger.toJson(),
    if (conditions.isNotEmpty)
      'conditions': <Object?>[
        for (final AutomationFlowCondition c in conditions) c.toJson(),
      ],
    if (variables.isNotEmpty) 'variables': variables,
    'startStepId': startStepId,
    'steps': <Object?>[
      for (final AutomationFlowStep step in steps) step.toJson(),
    ],
    'maxLoops': maxLoops,
    'totalTimeoutSeconds': totalTimeoutSeconds,
    'resumeOnReboot': resumeOnReboot,
    'createdAt': createdAt,
    'updatedAt': updatedAt,
    'origin': origin,
    if (legacySourceId != null) 'legacySourceId': legacySourceId,
    if (disabledAt != null) 'disabledAt': disabledAt,
  };

  static AutomationFlow? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final String flowId = raw['flowId']?.toString().trim() ?? '';
    final String name = raw['name']?.toString().trim() ?? '';
    final AutomationFlowTrigger? trigger = AutomationFlowTrigger.fromJson(
      raw['trigger'],
    );
    final Object? rawSteps = raw['steps'];
    if (flowId.isEmpty ||
        name.isEmpty ||
        trigger == null ||
        rawSteps is! List) {
      return null;
    }
    final List<AutomationFlowStep> steps = <AutomationFlowStep>[];
    for (final Object? item in rawSteps) {
      final AutomationFlowStep? step = AutomationFlowStep.fromJson(item);
      if (step != null) steps.add(step);
    }
    if (steps.isEmpty) return null;
    final List<AutomationFlowCondition> conditions =
        <AutomationFlowCondition>[];
    final Object? rawConditions = raw['conditions'];
    if (rawConditions is List) {
      for (final Object? item in rawConditions) {
        final AutomationFlowCondition? condition =
            AutomationFlowCondition.fromJson(item);
        if (condition != null) conditions.add(condition);
      }
    }
    final Map<String, String> variables = <String, String>{};
    final Object? rawVariables = raw['variables'];
    if (rawVariables is Map) {
      for (final MapEntry<dynamic, dynamic> entry in rawVariables.entries) {
        final String key = '${entry.key}'.trim();
        final String value = '${entry.value}'.trim();
        if (key.isNotEmpty && value.isNotEmpty) variables[key] = value;
      }
    }
    final String startStepId = raw['startStepId']?.toString().trim() ?? '';
    return AutomationFlow(
      flowId: flowId,
      revision: (_intOrNull(raw['revision']) ?? 1).clamp(1, 1 << 30),
      name: name,
      enabled: raw['enabled'] == true,
      targetDevice: raw['targetDevice']?.toString().trim() ?? 'local',
      timeZone: raw['timeZone']?.toString().trim() ?? 'local',
      trigger: trigger,
      conditions: List<AutomationFlowCondition>.unmodifiable(conditions),
      variables: Map<String, String>.unmodifiable(variables),
      startStepId: startStepId.isEmpty ? steps.first.stepId : startStepId,
      steps: List<AutomationFlowStep>.unmodifiable(steps),
      maxLoops: (_intOrNull(raw['maxLoops']) ?? 3).clamp(
        1,
        kAutomationFlowMaxLoops,
      ),
      totalTimeoutSeconds: (_intOrNull(raw['totalTimeoutSeconds']) ?? 600)
          .clamp(30, kAutomationFlowMaxTotalSeconds),
      resumeOnReboot: raw['resumeOnReboot'] == true,
      createdAt: raw['createdAt']?.toString() ?? '',
      updatedAt: raw['updatedAt']?.toString() ?? '',
      origin: raw['origin']?.toString() ?? 'manual',
      legacySourceId: _optString(raw['legacySourceId']),
      disabledAt: _optString(raw['disabledAt']),
    );
  }

  /// 结构自检。返回人类可读的问题列表，空表示可下发。
  List<String> validate() {
    final List<String> problems = <String>[];
    if (flowId.trim().isEmpty) problems.add('缺少稳定标识');
    if (name.trim().isEmpty) problems.add('缺少名称');
    if (steps.isEmpty) problems.add('没有步骤');
    if (steps.length > kAutomationFlowMaxSteps) problems.add('步骤超过上限');
    if (maxLoops < 1 || maxLoops > kAutomationFlowMaxLoops) {
      problems.add('重复次数不在范围内');
    }
    if (totalTimeoutSeconds < 30 ||
        totalTimeoutSeconds > kAutomationFlowMaxTotalSeconds) {
      problems.add('总时限不在范围内');
    }
    if (trigger.isClock) {
      final int? minute = trigger.minuteOfDay;
      if (minute == null || minute < 0 || minute >= 24 * 60) {
        problems.add('时钟触发缺少有效时间');
      }
      if (trigger.weekdays.isEmpty ||
          trigger.weekdays.any((int day) => day < 1 || day > 7)) {
        problems.add('时钟触发缺少有效星期');
      }
    }
    final Map<String, AutomationFlowStep> index = stepIndex;
    if (index.length != steps.length) problems.add('步骤标识重复');
    if (!index.containsKey(startStepId)) problems.add('起始步骤不存在');
    for (final AutomationFlowStep step in steps) {
      if (!AutomationFlowStepKinds.isKnown(step.kind)) {
        problems.add('未知动作：${step.label}');
      }
      for (final String? target in <String?>[
        step.onSuccess,
        step.onFailure,
        step.onUnknown,
      ]) {
        if (target != null && !index.containsKey(target)) {
          problems.add('步骤 ${step.label} 指向了不存在的步骤');
        }
      }
      if (step.kind == AutomationFlowStepKinds.branch &&
          !index.containsKey(step.params['onTrue']?.toString() ?? '')) {
        problems.add('步骤 ${step.label} 的真分支不存在');
      }
    }
    return problems;
  }
}

/// 一次执行。同一流程同一实例只允许执行一次，重复触发返回原记录。
class AutomationFlowRun {
  const AutomationFlowRun({
    required this.runKey,
    required this.flowId,
    required this.flowRevision,
    required this.instanceKey,
    required this.startedAt,
    required this.updatedAt,
    required this.status,
    this.currentStepId,
    this.loopCount = 0,
    this.stepStates = const <String, String>{},
    this.notes = const <String>[],
    this.stoppedByUser = false,
    this.reason,
  });

  final String runKey;
  final String flowId;
  final int flowRevision;
  final String instanceKey;
  final String startedAt;
  final String updatedAt;
  final String status;
  final String? currentStepId;
  final int loopCount;

  /// 键为「轮次_步骤标识」，值为 [AutomationFlowStepStates] 之一。
  final Map<String, String> stepStates;
  final List<String> notes;
  final bool stoppedByUser;
  final String? reason;

  bool get isTerminal => AutomationFlowRunStatuses.isTerminal(status);

  AutomationFlowRun copyWith({
    String? updatedAt,
    String? status,
    Object? currentStepId = _keep,
    int? loopCount,
    Map<String, String>? stepStates,
    List<String>? notes,
    bool? stoppedByUser,
    Object? reason = _keep,
  }) => AutomationFlowRun(
    runKey: runKey,
    flowId: flowId,
    flowRevision: flowRevision,
    instanceKey: instanceKey,
    startedAt: startedAt,
    updatedAt: updatedAt ?? this.updatedAt,
    status: status ?? this.status,
    currentStepId: identical(currentStepId, _keep)
        ? this.currentStepId
        : currentStepId as String?,
    loopCount: loopCount ?? this.loopCount,
    stepStates: stepStates ?? this.stepStates,
    notes: notes ?? this.notes,
    stoppedByUser: stoppedByUser ?? this.stoppedByUser,
    reason: identical(reason, _keep) ? this.reason : reason as String?,
  );

  AutomationFlowRun withStepStates(Map<String, String> next, {String? note}) =>
      copyWith(
        stepStates: Map<String, String>.unmodifiable(next),
        notes: note == null
            ? notes
            : List<String>.unmodifiable(<String>[...notes, note].take(40)),
      );

  Map<String, Object?> toJson() => <String, Object?>{
    'runKey': runKey,
    'flowId': flowId,
    'flowRevision': flowRevision,
    'instanceKey': instanceKey,
    'startedAt': startedAt,
    'updatedAt': updatedAt,
    'status': status,
    if (currentStepId != null) 'currentStepId': currentStepId,
    'loopCount': loopCount,
    if (stepStates.isNotEmpty) 'stepStates': stepStates,
    if (notes.isNotEmpty) 'notes': notes,
    'stoppedByUser': stoppedByUser,
    if (reason != null) 'reason': reason,
  };

  static AutomationFlowRun? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final String runKey = raw['runKey']?.toString().trim() ?? '';
    final String flowId = raw['flowId']?.toString().trim() ?? '';
    final String status = raw['status']?.toString().trim() ?? '';
    if (runKey.isEmpty || flowId.isEmpty || status.isEmpty) return null;
    final Map<String, String> states = <String, String>{};
    final Object? rawStates = raw['stepStates'];
    if (rawStates is Map) {
      for (final MapEntry<dynamic, dynamic> entry in rawStates.entries) {
        states['${entry.key}'] = '${entry.value}';
      }
    }
    final List<String> notes = <String>[];
    final Object? rawNotes = raw['notes'];
    if (rawNotes is List) {
      for (final Object? item in rawNotes) {
        final String text = item?.toString().trim() ?? '';
        if (text.isNotEmpty) notes.add(text);
      }
    }
    return AutomationFlowRun(
      runKey: runKey,
      flowId: flowId,
      flowRevision: _intOrNull(raw['flowRevision']) ?? 1,
      instanceKey: raw['instanceKey']?.toString() ?? '',
      startedAt: raw['startedAt']?.toString() ?? '',
      updatedAt: raw['updatedAt']?.toString() ?? '',
      status: status,
      currentStepId: _optString(raw['currentStepId']),
      loopCount: _intOrNull(raw['loopCount']) ?? 0,
      stepStates: Map<String, String>.unmodifiable(states),
      notes: List<String>.unmodifiable(notes),
      stoppedByUser: raw['stoppedByUser'] == true,
      reason: _optString(raw['reason']),
    );
  }

  static const Object _keep = Object();
}

String formatFlowClock(int minuteOfDay) {
  if (minuteOfDay < 0 || minuteOfDay >= 24 * 60) return '--:--';
  final String hour = (minuteOfDay ~/ 60).toString().padLeft(2, '0');
  final String minute = (minuteOfDay % 60).toString().padLeft(2, '0');
  return '$hour:$minute';
}

String formatFlowWeekdays(List<int> weekdays) {
  final List<int> days = weekdays.toSet().toList()..sort();
  if (days.isEmpty) return '星期未设置';
  if (days.length == 7) return '每天';
  if (days.length == 5 && days.every((int day) => day <= 5)) return '工作日';
  if (days.length == 2 && days[0] == 6 && days[1] == 7) return '周末';
  const List<String> names = <String>['一', '二', '三', '四', '五', '六', '日'];
  return '每${days.map((int day) => '周${names[day - 1]}').join('、')}';
}

String formatFlowTrigger(AutomationFlowTrigger trigger) {
  if (trigger.isClock) {
    final int? minute = trigger.minuteOfDay;
    return '${formatFlowWeekdays(trigger.weekdays)} ${minute == null ? '--:--' : formatFlowClock(minute)}';
  }
  return '手机事件：${trigger.kind}';
}

int? _intOrNull(Object? raw) {
  if (raw is int) return raw;
  if (raw is num) return raw.toInt();
  if (raw is String) return int.tryParse(raw.trim());
  return null;
}

String? _optString(Object? raw) {
  if (raw == null) return null;
  final String text = raw.toString().trim();
  return text.isEmpty ? null : text;
}

Map<String, Object?> _stringKeyedMap(Object? raw) {
  if (raw is! Map) return const <String, Object?>{};
  return Map<String, Object?>.unmodifiable(<String, Object?>{
    for (final MapEntry<dynamic, dynamic> entry in raw.entries)
      '${entry.key}': entry.value,
  });
}
