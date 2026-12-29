/// 远控工作台用户操作回调事件模型（供 W3 `MissionControlSyncCoordinator` 同步水位线）。
library;

import 'package:flutter/foundation.dart' show immutable;

/// 用户在远控工作台执行的处理动作类别。
enum RemoteMissionActionKind {
  /// 进入并浏览该会话最新消息。
  view,

  /// 发送新指令或追问。
  send,

  /// 审批放行或拒绝待决工具请求。
  approve,

  /// 回答或拒绝电脑端的补充提问。
  answer,

  /// 主动停止当前运行中的会话。
  cancel,
}

/// 远控工作台发出的用户处理事实，供上层任务水位线同步协调器直接消费。
@immutable
class RemoteMissionUserAction {
  const RemoteMissionUserAction({
    required this.sessionId,
    required this.uptoReportSeq,
    required this.action,
    required this.at,
    this.origin = kOriginRemoteWorkbench,
  });

  /// 固定来源标识：远控工作台。
  static const String kOriginRemoteWorkbench = 'remote_workbench';

  final String sessionId;

  /// 用户当前已触达/处理到的最新会话事件序号（无事件时为 0）。
  final int uptoReportSeq;

  final RemoteMissionActionKind action;

  /// 来源通道标识，固定默认 `'remote_workbench'`。
  final String origin;

  final DateTime at;
}

/// 远控工作台用户操作钩子回调签名。
typedef RemoteMissionUserActionCallback =
    void Function(RemoteMissionUserAction event);

/// 全局可插拔默认任务水位线同步回调（兜底所有未显式传参的远控工作台入口）。
abstract final class RemoteMissionUserActionBridge {
  static RemoteMissionUserActionCallback? defaultHandler;
}
