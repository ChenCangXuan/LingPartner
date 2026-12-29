part of 'automation_flow_executor.dart';

/// 一条流程内一次通知的载荷。
class AutomationFlowNotification {
  const AutomationFlowNotification({
    required this.title,
    required this.body,
    this.tag,
  });

  final String title;
  final String body;
  final String? tag;
}

/// 整理步骤的产出。`summary` 为空表示没有值得打扰人的内容。
class AutomationFlowCollected {
  const AutomationFlowCollected({
    required this.items,
    required this.summary,
    this.interrupted = false,
    this.droppedAds = 0,
  });

  final List<Map<String, Object?>> items;
  final String summary;

  /// 监听中断时为 true，汇总里必须明说「内容可能不全」。
  final bool interrupted;
  final int droppedAds;

  bool get isEmpty => items.isEmpty || summary.trim().isEmpty;
}

typedef AutomationFlowNotifyPort = Future<bool> Function(
  AutomationFlowNotification notice,
);
typedef AutomationFlowCollectPort = Future<AutomationFlowCollected?> Function(
  Map<String, Object?> params,
);
typedef AutomationFlowAppOpenPort = Future<bool> Function(
  String packageName, {
  String? activity,
  bool background,
});
typedef AutomationFlowShellPort = Future<bool> Function(
  String command,
  int timeoutMs,
);
typedef AutomationFlowWorkerPort = Future<bool> Function(
  AutomationFlow flow,
  AutomationFlowStep step,
  Map<String, String> variables,
);

/// 条件求值三态。未知既不能当成立，也不能当不成立。
enum AutomationFlowTruth { yes, no, unknown }
