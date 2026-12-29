/// 远控工作台用户操作事件到 `MissionControlSyncCoordinator` 三方水位线的生产桥接。
library;

import 'dart:async';

import '../../features/remote_workbench/models/remote_mission_user_action.dart';
import 'mission_ack_sync.dart';

/// 将远控工作台用户操作类别映射为三方水位线闭集动作。
MissionAckAction mapRemoteMissionActionKind(RemoteMissionActionKind kind) {
  return switch (kind) {
    RemoteMissionActionKind.view => MissionAckAction.read,
    RemoteMissionActionKind.send => MissionAckAction.followup,
    RemoteMissionActionKind.approve => MissionAckAction.approve,
    RemoteMissionActionKind.answer => MissionAckAction.approve,
    RemoteMissionActionKind.cancel => MissionAckAction.stop,
  };
}

/// 将 [RemoteMissionUserAction] 转换为三方统一水位线事实 [MissionAck]。
MissionAck toMissionAckFromRemoteAction(RemoteMissionUserAction event) {
  return MissionAck(
    rootSessionId: event.sessionId.trim(),
    uptoReportSeq: event.uptoReportSeq < 0 ? 0 : event.uptoReportSeq,
    action: mapRemoteMissionActionKind(event.action),
    origin: MissionAckOrigin.remoteWorkbench,
    at: event.at.toUtc(),
    extraMeta: <String, Object?>{
      'remoteAction': event.action.name,
      'sourceOrigin': event.origin,
    },
  );
}

/// 构建远控工作台默认任务水位线同步回调。
///
/// 每次触发时动态解析当前 [MissionControlSyncCoordinator.shared]（或测试注入的
/// [coordinatorProvider]），避免提前捕获未配置前的旧实例；调用 `applyAck` 统一推进
/// 三方水位线、撤销陈旧 `AttentionInbox` 提醒、推进 `PartnerToldStorage` 游标并唯一
/// 写入一条零 Token 伙伴感知回执。
RemoteMissionUserActionCallback buildRemoteWorkbenchMissionAckHandler({
  MissionControlSyncCoordinator Function()? coordinatorProvider,
  MissionReceiptWriter? receiptWriterOverride,
}) {
  return (RemoteMissionUserAction event) {
    if (event.sessionId.trim().isEmpty) return;
    final MissionControlSyncCoordinator coordinator =
        coordinatorProvider?.call() ?? MissionControlSyncCoordinator.shared;
    unawaited(
      coordinator.applyAck(
        toMissionAckFromRemoteAction(event),
        receiptWriterOverride: receiptWriterOverride,
      ),
    );
  };
}
