import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/partner/companion_profile.dart';
import '../../../../core/providers/repository_providers.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../data/database/task_database.dart';
import '../../../../data/repositories/tasks_repository_adapter.dart';
import '../../../../widgets/common/app_button.dart';
import '../../../../widgets/common/app_dialog_actions.dart';
import '../../../../widgets/common/app_center_dialog.dart';
import '../../../../widgets/common/app_confirm_dialog.dart';
import '../../../../widgets/common/app_toast.dart';
import '../../domain/task_organization.dart';
import '../../task_undo_provider.dart';

/// One confirmation and one exact undo for swipe, detail and “give up”.
abstract final class ChecklistRemove {
  static final _busy = <TasksRepository>{};
  static Future<bool> confirm(
    BuildContext context,
    WidgetRef ref,
    Task task, {
    bool abandon = false,
    bool Function()? mayWrite,
  }) async {
    final repo = ref.read(tasksRepositoryProvider);
    if (!_busy.add(repo)) return false;
    final owner = CompanionProfileStore.activePersonaKey;
    bool active() =>
        context.mounted &&
        owner == CompanionProfileStore.activePersonaKey &&
        identical(repo, ref.read(tasksRepositoryProvider)) &&
        (mayWrite?.call() ?? true);
    try {
      final rows = await repo.getAll();
      if (!active() || !context.mounted) return false;
      final at = {for (final row in rows) row.id: row};
      if (at[task.id]?.version != task.version) {
        AppToast.show(context, type: ToastType.warning, message: '任务已变化，没有删除');
        return false;
      }
      final children = TaskOrganization.descendantIds(rows, task.id);
      final label = task.title.isEmpty ? '未命名任务' : task.title;
      final verb = abandon ? '放弃并删除' : '删除';
      bool promote = false;
      if (children.isEmpty) {
        final confirmed = await AppConfirmDialog.show(
          context,
          title: verb,
          content: '确定要$verb「$label」吗？',
          confirmLabel: verb,
          cancelLabel: '取消',
          destructive: true,
          irreversible: false,
        );
        if (confirmed != true) return false;
      } else {
        final mode = await AppCenterDialog.showWithTitle<String>(
          context,
          title: '$verb「$label」',
          subtitle: '还有 ${children.length} 个下级任务，如何处理？',
          child: Builder(
            builder: (dialog) => Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                AppButton(
                  label: '下级提升到上一层',
                  variant: AppButtonVariant.neutral,
                  width: AppButtonWidth.fill,
                  corner: AppButtonCorner.dialog,
                  onPressed: () => Navigator.pop(dialog, 'promote'),
                ),
                const SizedBox(height: AppSpacing.sm),
                AppDialogActions(
                  confirmLabel: '跟随这一层一起删除',
                  destructive: true,
                  onConfirm: () => Navigator.pop(dialog, 'cascade'),
                ),
                const SizedBox(height: AppSpacing.sm),
                AppButton(
                  label: '取消',
                  variant: AppButtonVariant.neutralText,
                  width: AppButtonWidth.fill,
                  corner: AppButtonCorner.dialog,
                  onPressed: () => Navigator.pop(dialog),
                ),
              ],
            ),
          ),
        );
        if (mode == null) return false;
        promote = mode == 'promote';
      }
      if (!active() || !context.mounted) return false;
      return await _apply(
        context,
        ref,
        repo,
        owner,
        at,
        {task.id, if (!promote) ...children},
        promote,
        active,
      );
    } on Object {
      if (context.mounted) {
        AppToast.show(
          context,
          message: '未能确认删除结果，请刷新查看',
          type: ToastType.warning,
        );
      }
      return false;
    } finally {
      _busy.remove(repo);
    }
  }

  static Future<bool> selected(
    BuildContext context,
    WidgetRef ref,
    Map<int, Task> expected,
    TasksRepository repo,
    bool Function() allowed,
  ) async {
    if (!_busy.add(repo)) return false;
    final owner = CompanionProfileStore.activePersonaKey;
    bool active() =>
        context.mounted &&
        owner == CompanionProfileStore.activePersonaKey &&
        identical(repo, ref.read(tasksRepositoryProvider)) &&
        allowed();
    try {
      final all = await repo.getAll();
      if (!active() || !context.mounted) return false;
      return await _apply(
        context,
        ref,
        repo,
        owner,
        {for (final row in all) row.id: row, ...expected},
        expected.keys.toSet(),
        false,
        active,
      );
    } finally {
      _busy.remove(repo);
    }
  }

  static Future<bool> _apply(
    BuildContext context,
    WidgetRef ref,
    TasksRepository repo,
    String owner,
    Map<int, Task> confirmed,
    Set<int> ids,
    bool promote,
    bool Function() active,
  ) async {
    final container = ProviderScope.containerOf(context, listen: false);
    final history = ref.read(taskUndoProvider.notifier);
    final receipt = await repo.removeChecklistTasks(
      confirmed: confirmed,
      ids: ids,
      promote: promote,
      active: active,
    );
    if (receipt == null) {
      if (context.mounted) {
        AppToast.show(
          context,
          message: '任务已变化或保存失败，没有删除',
          type: ToastType.warning,
        );
      }
      return false;
    }
    if (owner != CompanionProfileStore.activePersonaKey ||
        !identical(repo, container.read(tasksRepositoryProvider))) {
      return true;
    }
    history.record(TaskRemovalUndo(repo, owner, receipt, receipt.id));
    final reconciled = await history.reconcileRemoval(receipt, repo, owner);
    AppToast.show(
      context.mounted ? context : null,
      message: '已删除 ${ids.length} 项${reconciled ? "" : "，部分提醒或附件待同步"}',
      type: reconciled ? ToastType.success : ToastType.warning,
      replaceVisibleFor: history,
      actionLabel: '撤销本次',
      onAction: () async {
        final ok = await history.undo(placementId: receipt.id);
        final pending = ok && history.removalSyncPending;
        AppToast.show(
          context.mounted ? context : null,
          message: !ok
              ? '任务或操作顺序已变化，没有撤销'
              : pending
              ? '已恢复任务，部分提醒或附件待同步'
              : '已撤销本次删除',
          type: ok && !pending ? ToastType.success : ToastType.warning,
        );
      },
    );
    return true;
  }
}
