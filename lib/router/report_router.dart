/// 报告按派活方路由（契约 `02` §2.15；RW-24 的落点）。
///
/// ## 为什么这个文件存在
///
/// 契约 `02` §2.15 的「落点」一栏点名：
/// > 实现：`lib/router/session_registry.dart`（会话类型与归属，待建）、
/// > `lib/router/report_router.dart`（报告按派活方归属，待建）、
/// > `lib/ui/chat/session_list.dart`（列表与新建，待建）
///
/// 以及 §2.15 的「不做什么」：
/// > 不得让自建会话派出的 Worker 报告回到主对话（这是「任务投递口」形态的特征）。
/// > 不得为「让用户方便」把多个自建会话的报告合并到一处汇总——
/// > **每条报告的归属是确定性的**。
///
/// 本文件是那条纪律的可执行形式：**归属由数据决定，不由界面决定**。
///
/// ## 主体在哪（**不得在这里造第二套**）
///
/// - 归属的事实来源：`worker_assignments.session_id`（`lib/data/db/tables.dart`）；
/// - 报告落库：`lib/data/db/worker_assignment_store.dart` 的 `recordReport`
///   （与 `worker_deliveries` 同事务）；
/// - 事件的归一化：`lib/router/report_pipeline.dart`。
///
/// 本文件只做**路由判定**：给定一条报告事件，回答「它该出现在哪个会话里」。
/// 它不读库、不写库、不缓存——所以它可以被单测直接调。
library;

import 'report_pipeline.dart';

/// 一条报告的去向。
class ReportRoute {
  const ReportRoute({
    required this.sessionId,
    required this.assignmentId,
    required this.matchesOwner,
    this.reason,
  });

  /// 报告应出现的会话 id（取自 `worker_assignments.session_id`）。
  final String sessionId;

  final String assignmentId;

  /// 该事件的归属与派活方一致（**false 时不允许展示**）。
  final bool matchesOwner;

  /// 不一致时的稳定码（`report/owner-mismatch`）。
  final String? reason;

  /// 是否允许在主对话里显示。
  ///
  /// **恒为 false**（§2.15「不做什么」第 1 条）：主对话只能通过
  /// `inspect_assignment` 查到该 Worker 的事实，**不能收到它的报告**。
  /// 写成常量而不是参数，是为了让「主对话不该收到报告」这件事
  /// 在调用方没有分支可写——有分支就会有人写 `if (mainSession) show()`。
  static const bool visibleInMainSession = false;
}

/// 报告路由的稳定码闭集。
abstract final class ReportRouteCodes {
  /// 事件的归属会话与派活方会话不一致（数据错乱，**不展示**）。
  static const String ownerMismatch = 'report/owner-mismatch';
}

/// 报告路由器。
abstract final class ReportRouter {
  /// 判定一条报告事件该出现在哪里。
  ///
  /// [dispatcherSessionId] 是**派活方会话**——即 `worker_assignments.session_id`。
  /// 调用方必须从库里读它，不得用界面状态推断（见文件头）。
  ///
  /// 判定规则只有一条：**事件的归属必须与派活方一致**。
  /// 不一致时不展示并给稳定码——静默改投到别处会让「报告跟谁走」变成
  /// 一个没人能回答的问题。
  static ReportRoute route(
    ReportPipelineEvent event, {
    required String dispatcherSessionId,
  }) {
    if (event.ownerSessionId != dispatcherSessionId) {
      return ReportRoute(
        sessionId: dispatcherSessionId,
        assignmentId: event.assignmentId,
        matchesOwner: false,
        reason: ReportRouteCodes.ownerMismatch,
      );
    }
    return ReportRoute(
      sessionId: dispatcherSessionId,
      assignmentId: event.assignmentId,
      matchesOwner: true,
    );
  }
}
