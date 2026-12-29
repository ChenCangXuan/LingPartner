part of 'remote_workbench_controller.dart';

/// 归档只读态与只读原因（与 [RemoteWorkbenchController] 同库共享私有状态）。
extension RemoteWorkbenchArchivedOps on RemoteWorkbenchController {
  /// 当前会话是否已归档：只看抽屉快照此刻的归档标记，不缓存、不猜测。
  bool get activeSessionArchived {
    final String? sid = _activeSessionId;
    return sid != null && _drawer.archivedSessionIds.contains(sid);
  }

  /// 只读原因：归档优先，其次才是既有的离线原因。
  String? get readOnlyReason => activeSessionArchived
      ? '这个会话已归档，取消归档后可以继续输入'
      : _readOnlyReason;
}
