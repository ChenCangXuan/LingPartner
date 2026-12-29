/// 观察器镜像行的「等待子代理」收敛判据（纯函数，零 IO）。
///
/// 为什么单独拆出来：`HostSessionMirrorRow.lastStopReason == 'waiting_subagents'`
/// 是父会话停下那一刻的快照，写进镜像后不会自己消失。宿主归档会话之后不再下发
/// 该行，观察器原来的全量清退又只清 `activity == 'working'` 的僵尸行，于是
/// 「父已停、标记停在等待」的历史行会被永久当成在跑——面板「电脑」页签虚高的
/// 直接来源。
///
/// 收敛依据只认**宿主归档集合**，不认「本轮列表里没出现」：列表会分页
/// （最多 5 页 × 500 行）、host_kit 还有 2048 行预算的静默截断，「没出现」
/// 不等于「已消失」，按它清退会把还在跑的长任务误判结束。
library;

import '../core/logging/app_logger.dart';

/// 取宿主归档会话集合；没装配查询口或这一轮失败都返回 null（按未知处理）。
///
/// 失败一律降级成「这一轮不做归档收敛」，绝不退化成「按列表缺席收敛」。
Future<Set<String>?> fetchArchivedSessionIdsForSweep(
  Future<Set<String>?> Function()? probe,
) async {
  if (probe == null) return null;
  try {
    return await probe();
  } on Object catch (error) {
    AppLogger.instance.w(
      '会话观察器: 归档集合探测失败，本轮不做归档收敛 '
      '${AppLogger.summarizeError(error)}',
      tag: LogTag.worker,
    );
    return null;
  }
}

/// 是否属于「父已停、只在等子代理」这一族停止原因。
bool isWaitingStopReason(String? reason) =>
    reason == 'waiting_subagents' || reason == 'waiting_children';

/// 一条镜像行是否该按归档集合收敛为 idle。
///
/// 四个条件必须同时成立，缺一条都不动：
/// - 本轮没出现在宿主列表里（出现了说明还活着）；
/// - 宿主归档集合明确包含它（这是唯一够格的「已消失」证据）；
/// - 同一 hostId（换过宿主就与本次判据无关）；
/// - 它不是 working，且停止原因属于等待族（working 的僵尸行另有清退分支）。
bool shouldConvergeArchivedWaitingRow({
  required String sessionId,
  required String? rowHostId,
  required String hostId,
  required String activity,
  required String? lastStopReason,
  required Set<String> present,
  required Set<String>? archivedIds,
}) {
  if (archivedIds == null) return false;
  if (present.contains(sessionId)) return false;
  if (!archivedIds.contains(sessionId)) return false;
  if (rowHostId != hostId) return false;
  if (activity == 'working') return false;
  return isWaitingStopReason(lastStopReason);
}
