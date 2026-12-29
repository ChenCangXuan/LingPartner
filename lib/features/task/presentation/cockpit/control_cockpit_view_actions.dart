part of '../control_cockpit_view.dart';

extension _ControlCockpitViewActions on _ControlCockpitViewState {
  /// 左滑真实移出后的 3 秒撤销条（契约 08 §8.19.1 第二段与第三段）。
  void _showUndoToast(String message, VoidCallback onUndo) {
    if (!mounted) return;
    AppToast.show(
      context,
      message: message,
      type: ToastType.info,
      actionLabel: '撤销',
      onAction: onUndo,
      autoDismissDuration: const Duration(seconds: 3),
    );
  }

  void _openPartner(PartnerContextAnchor anchor) {
    final void Function(PartnerContextAnchor)? override =
        widget.onOpenPartnerWithContext;
    if (override != null) {
      override(anchor);
      return;
    }
    AppRuntimeContainer.instance.openPartnerWithContext(anchor);
  }

  Future<void> _handleAsk(HostAskEntry entry) async {
    if (widget.onHandleAsk != null) {
      widget.onHandleAsk!(entry);
      return;
    }
    await Navigator.of(
      context,
    ).push(MaterialPageRoute<void>(builder: (_) => const HostAskInboxPage()));
    if (mounted) {
      unawaited(_controller.refreshAll());
    }
  }

  Future<void> _openTodayTask(Task task) async {
    if (widget.onOpenTodayTask != null) {
      await widget.onOpenTodayTask!(task);
      return;
    }
    await showTaskSheet(context, ref, task.id);
  }

  Future<void> _toggleTodayTask(Task task) async {
    if (widget.onToggleTodayTask != null) {
      await widget.onToggleTodayTask!(task);
      return;
    }
    await TaskBoardBatchActions.toggleComplete(context, ref, task);
  }
}
