/// 观察器对外暴露的只读快照（`list_all_sessions` 的 running/waitingChildren 取这里）。
///
/// 镜像表没有 running 列（`HostSessionMirrorRow` 只有 activity/observedAt 等），
/// 所以运行态只能是内存快照；读不到就是 null，不许现算或猜。
library;

class HostSessionView {
  const HostSessionView({
    required this.running,
    required this.openChildren,
  });

  /// 空快照：观察器还没跑过一轮。
  static const HostSessionView empty = HostSessionView(
    running: <String, bool>{},
    openChildren: <String, int>{},
  );

  /// 会话 id → 最近一次 listSessions 观测到的运行态。
  final Map<String, bool> running;

  /// 父会话 id → 未闭合子会话数。
  final Map<String, int> openChildren;

  /// 未观测到该会话时返回 null（不是 false）。
  bool? runningOf(String sessionId) => running[sessionId];

  /// 父会话自己已停、但还有未闭合子会话时为 true（契约 02 §2.8.6 ②）。
  bool waitingChildrenOf(String sessionId) {
    final bool? self = running[sessionId];
    if (self == null || self) return false;
    return (openChildren[sessionId] ?? 0) > 0;
  }
}
