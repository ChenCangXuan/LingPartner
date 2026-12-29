/// 手机与远程执行记录共用的步骤、写入约定和标题格式。
library;

/// 手机 Worker 执行日志的分组标题。
///
/// 契约 `08` §8.5.2 的「分组标题」在远程侧来自 DSH 会话事件流的分组；手机侧
/// 只有一条串行执行线，没有第二组——这里如实写一个组名，不伪造多组。
const String kLocalStepGroup = '执行过程';

/// 一条工作线最多落库的步骤行数（D53）。
///
/// 到顶后新步骤只丢不写：不用「覆盖最后一行」硬塞，否则
/// `ToolExecutionEndEvent` 会用同一 seq 覆掉一条真实行（见 `recordWorkerStep`）。
const int kMaxWorkerSteps = 200;

/// 执行步骤的落库出口（D53）。
///
/// 返回是否真的写了一行；调用方必须自己吞异常，绝不外抛——步骤只是过程量，
/// 写库失败不该让一次派活失败。
///
abstract interface class WorkerStepSink {
  Future<bool> appendStep({
    required String assignmentId,
    required int seq,
    required String group,
    required String title,
    required DateTime at,
    String? detail,
    bool ok = true,
  });
}

/// 执行日志里的一行（契约 `08` §8.5.2 的「步骤行」）。
///
/// **不是报告的拆解**：报告五态只决定完成状态标记（§8.5.4），步骤只来自执行事件。
class WorkerStep {
  const WorkerStep({
    required this.group,
    required this.title,
    required this.at,
    this.detail,
    this.ok = true,
  });

  /// 分组标题（同一组内的步骤排在一起）。
  final String group;

  /// 一步的标题（一句话）。
  final String title;

  /// 一句话补充（失败原因等）。
  final String? detail;

  /// 这一步发生的时刻。
  final DateTime at;

  /// 是否成功（工具回错时为 false）。
  final bool ok;

  WorkerStep copyWith({bool? ok, String? detail}) => WorkerStep(
    group: group,
    title: title,
    detail: detail ?? this.detail,
    at: at,
    ok: ok ?? this.ok,
  );
}

/// 把一次工具调用压成一句可读的步骤标题。
///
/// **只复述参数事实**（工具名 + 目标），不推测意图——推测是 Router 的活，
/// 那一步（白话正文）本轮没有落库通道，详情页如实留空。
String describeToolStep(String toolName, Map<String, Object?> arguments) {
  const List<String> hintKeys = <String>[
    'query',
    'keyword',
    'path',
    'to',
    'title',
    'text',
    'package',
    'url',
    'index',
    'id',
    'name',
  ];
  for (final String key in hintKeys) {
    final Object? value = arguments[key];
    if (value is String && value.trim().isNotEmpty) {
      final String hint = value.trim();
      final String short = hint.length <= 40
          ? hint
          : '${hint.substring(0, 40)}…';
      return '$toolName · $short';
    }
  }
  return toolName;
}
