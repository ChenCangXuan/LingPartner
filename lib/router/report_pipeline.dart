/// 报告管线（契约 `02` §2.6.4；RW-6 的落点）。
///
/// ## 为什么这个文件存在
///
/// 契约 `02` §2.6 的「落点」一栏点名了两个文件：
/// > 实现：`lib/worker/report_tool.dart`、`lib/router/report_pipeline.dart`
///
/// 第二个文件在 W0 之前**不存在**——报告工具写好了、报告落库也写好了，
/// 但契约点名的那一层「报告回调 → 事件的管线」没有落点。本文件就是那个落点。
///
/// ## 主体在哪（**不得在这里造第二套**）
///
/// - 报告的形状与校验：`lib/worker/report_tool.dart`（`WorkerReport` / `WorkerReportCodec`）；
/// - **三写同事务的主体**：`lib/data/db/worker_assignment_store.dart` 的
///   `recordReport`（更新 Worker 行 + 记录投递 + ask 处置，一个 `db.transaction`）；
/// - 编排与异步投递：`lib/worker/assignment_service.dart`。
///
/// 本文件只做一件事：**把「Worker 的一次报告」规范化成一条管线事件**，
/// 让调用方（会话页、通知、状态投影）拿到统一形状，而不是各自去读库。
///
/// ## 本文件不做（三条，越界即第二套）
///
/// 1. **不落库**：落库只有 `recordReport` 一处（三写同事务是契约 `02` §2.6.4 的判据，
///    在本文件再写一遍就等于绕开那个事务）；
/// 2. **不判终态唯一性**：那是 `TerminalReportGuard` 的事，且在事务内判；
/// 3. **不决定是否唤醒 Router**：那是 `WorkerReport.wakesRouter` 的纯逻辑。
library;

import '../worker/report_tool.dart';

/// 一条报告管线事件（**归一化后的形状**）。
///
/// 为什么单独一个类型而不是直接传 `WorkerReport`：管线事件要带**归属**
/// （哪一条派活、哪个会话），而 `WorkerReport` 是纯报告内容——
/// 归属由落库那张表回答，不能塞进报告类型里（那会让报告工具知道库）。
class ReportPipelineEvent {
  const ReportPipelineEvent({
    required this.assignmentId,
    required this.report,
    required this.ownerSessionId,
    this.deliveryId,
    this.requestId,
    this.occurredAt,
  });

  /// 哪一条派活产生了这条报告（`worker_assignments.id`）。
  final String assignmentId;

  /// 报告本体（形状与语义由 `report_tool.dart` 定义）。
  final WorkerReport report;

  /// **报告归属的会话**（RW-24：报告跟着派活方走）。
  ///
  /// 取自 `worker_assignments.session_id`——那一次派活绑定的会话。
  /// **不从「当前打开的页面」推断**：推断出来的归属会在用户切页时漂。
  final String ownerSessionId;

  /// 该报告对应的投递行（若这一轮有投递）。
  final String? deliveryId;

  /// 该轮投递的 requestId（DSH 判重键）。
  final String? requestId;

  final DateTime? occurredAt;

  /// 是否唤醒 Router（**只转发** `WorkerReport` 的纯逻辑，不重判）。
  bool get wakesRouter => report.wakesRouter;

  /// 是否产生 open ask（同上）。
  bool get createsOpenAsk => report.createsOpenAsk;

  Map<String, Object?> toJson() => <String, Object?>{
    'assignmentId': assignmentId,
    'ownerSessionId': ownerSessionId,
    'report': report.toJson(),
    if (deliveryId != null) 'deliveryId': deliveryId,
    if (requestId != null) 'requestId': requestId,
    if (occurredAt != null) 'occurredAt': occurredAt!.toIso8601String(),
  };
}

/// 报告管线的**唯一**归一化入口。
///
/// 调用方（会话页 / 状态投影 / 通知）都用它把「一次报告」变成一条事件，
/// 而不是各自拼字段——拼三遍就会漂出三种归属口径。
abstract final class ReportPipeline {
  /// 归一化一次报告。
  ///
  /// [ownerSessionId] 必须由调用方从 `worker_assignments.session_id` 取，
  /// **不得**用「当前界面所在会话」替代（见 [ReportPipelineEvent.ownerSessionId]）。
  static ReportPipelineEvent normalize({
    required String assignmentId,
    required String ownerSessionId,
    required WorkerReport report,
    String? deliveryId,
    String? requestId,
    DateTime? occurredAt,
  }) => ReportPipelineEvent(
    assignmentId: assignmentId,
    ownerSessionId: ownerSessionId,
    report: report,
    deliveryId: deliveryId,
    requestId: requestId,
    occurredAt: occurredAt,
  );
}
