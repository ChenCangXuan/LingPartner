/// 输入栏协作者的可找回草稿部分：升级前的旧记录与被容量挤出去的草稿。
///
/// 与 [RemoteWorkbenchComposerCoordinator] 同库共享私有状态，故作为它的 part。
part of 'remote_workbench_composer_coordinator.dart';

extension RemoteComposerDraftRecovery on RemoteWorkbenchComposerCoordinator {
  /// 可找回的草稿：升级前留下的旧记录，加上被容量挤出去的。
  ///
  /// 它们只在这个列表里等着，绝不自动回到输入框，更不会自动发送。
  List<RemoteRecoverableDraft> get recoverableDrafts =>
      _draftStore.recoverable;

  /// 这条可找回的草稿是不是属于当前身份（同一账号、同一服务器、同一设备）。
  ///
  /// 归属不同的记录只做展示，不能在这里放回：别人的正文不能借一次点击混进
  /// 当前身份的输入框。
  bool canRestoreRecoverable(RemoteRecoverableDraft item) =>
      item.hostId == _hostId;

  /// 把一条可找回的草稿放回它原来的会话。
  ///
  /// 目标会话已经有草稿时不动它并返回 false——用户此刻正在写的东西优先。
  /// 放回只写本地草稿，不发送、不重挂附件。
  bool restoreRecoverableDraft(RemoteRecoverableDraft item) {
    if (!canRestoreRecoverable(item)) return false;
    final bool ok = _draftStore.restoreRecoverable(item);
    if (ok) _notify();
    return ok;
  }

  /// 本人明确不要这条记录了。
  void discardRecoverableDraft(RemoteRecoverableDraft item) {
    _draftStore.discardRecoverable(item);
    _notify();
  }
}
