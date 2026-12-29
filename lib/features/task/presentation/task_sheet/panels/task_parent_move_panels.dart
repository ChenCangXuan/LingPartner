import '../../../../../business/task_repository.dart'
    show ChecklistTransferPreview;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../../compat/symnex_names.dart';
import '../../../../../core/extensions/context_extension.dart';
import '../../../../../core/partner/companion_profile.dart';
import '../../../../../core/providers/repository_providers.dart';
import '../../../../../core/theme/app_spacing.dart';
import '../../../../../data/database/task_database.dart';
import '../../../../../data/db/databases.dart' show RecordsDatabase;
import '../../../../../data/repositories/tasks_repository_adapter.dart'
    show ChecklistTaskPlacement, TasksRepository;
import '../../../../../devtest/legacy_task_keys.dart';
import '../../../../../widgets/common/app_bottom_sheet.dart';
import '../../../../../widgets/common/app_confirm_dialog.dart';
import '../../../../../widgets/common/app_toast.dart';
import '../../../../../widgets/common/app_dialog_actions.dart';
import '../../../../../widgets/common/app_empty_state.dart';
import '../../../../../widgets/common/app_info_pill.dart';
import '../../../../../widgets/common/app_input.dart';
import '../../../../../widgets/common/attachment_refs_section.dart';
import '../../../../../widgets/common/partner_surface.dart';
import '../../../domain/task_organization.dart';
import '../../../task_undo_provider.dart';
import '../../organization/task_organization_sheets.dart';
import '../file_library_picker.dart';
import '../task_sheet_actions.dart';
import '../task_sheet_draft_controller.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

const double _kDraftAttachmentIconSize = 15;

/// 父级/分组选择器的「解除/清空」哨兵（与取消选择的 null 区分开）。
class TaskSheetRemoveSentinel {
  const TaskSheetRemoveSentinel._();
  static const TaskSheetRemoveSentinel sentinel = TaskSheetRemoveSentinel._();
}

/// 面板关闭后再释放输入控制器（关闭动画期间 TextField 仍在引用它）。
void disposeTaskSheetControllerAfterExit(TextEditingController c) {
  Future.delayed(const Duration(milliseconds: 400), c.dispose);
}

bool _sameTaskScope(
  BuildContext context,
  WidgetRef ref,
  String owner,
  TasksRepository repo,
) =>
    context.mounted &&
    owner == CompanionProfileStore.activePersonaKey &&
    identical(repo, ref.read(tasksRepositoryProvider));

/// 「移动到」清单/分组两级选择完整流程。
Future<bool> runTaskMoveTargetFlow({
  required BuildContext context,
  required WidgetRef ref,
  required TaskSheetDraftController draft,
  required Task? task,
}) async {
  if (!draft.isNew) {
    return task == null ? false : runSavedTaskMoveTarget(context, ref, task);
  }
  final owner = CompanionProfileStore.activePersonaKey;
  final repo = ref.read(tasksRepositoryProvider);
  final picked = await TaskOrganizationSheets.showMoveTarget(
    context,
    ref: ref,
    currentListId: draft.listIdOf(task),
    currentGroupId: draft.listGroupIdOf(task),
  );
  if (picked == null ||
      !context.mounted ||
      !_sameTaskScope(context, ref, owner, repo)) {
    return false;
  }
  draft.setDraftMoveTarget(picked.listId, picked.groupId);
  return true;
}

/// Shared by the detail sheet and the row's screen-reader Move action.
Future<bool> runSavedTaskMoveTarget(
  BuildContext context,
  WidgetRef ref,
  Task task,
) async {
  final owner = CompanionProfileStore.activePersonaKey;
  final repo = ref.read(tasksRepositoryProvider);
  final picked = await TaskOrganizationSheets.showMoveTarget(
    context,
    ref: ref,
    currentListId: task.listId,
    currentGroupId: task.listGroupId,
    listsOnly: task.parentTaskId != null,
  );
  if (picked == null ||
      !context.mounted ||
      !_sameTaskScope(context, ref, owner, repo) ||
      (picked.listId == task.listId && picked.groupId == task.listGroupId)) {
    return false;
  }
  return _applySavedPlacement(
    context: context,
    ref: ref,
    task: task,
    owner: owner,
    repo: repo,
    list: picked.listId,
    group: picked.groupId,
    previewConfirmation: task.listId != picked.listId,
  );
}

Future<bool> _applySavedPlacement({
  required BuildContext context,
  required WidgetRef ref,
  required Task task,
  required String owner,
  required TasksRepository repo,
  required int? list,
  required int? group,
  int? parent,
  bool previewConfirmation = false,
}) async {
  if (!_sameTaskScope(context, ref, owner, repo)) return false;
  final preview = await repo.previewChecklistTransfer(
    taskId: task.id,
    version: task.version,
    list: list,
    group: group,
    parent: parent,
  );
  if (!context.mounted || !_sameTaskScope(context, ref, owner, repo)) {
    return false;
  }
  if (preview == null) {
    AppToast.show(
      context,
      type: ToastType.warning,
      message: '任务或落点已变化，或会超过层级上限。没有移动。',
    );
    return false;
  }
  final confirmed =
      !previewConfirmation || await _confirmPlacement(context, preview);
  if (!confirmed ||
      !context.mounted ||
      !_sameTaskScope(context, ref, owner, repo)) {
    return false;
  }

  final history = ref.read(taskUndoProvider.notifier);
  final result = await repo.confirmChecklistTransfer(
    preview,
    canApply: () => _sameTaskScope(context, ref, owner, repo),
  );
  if (!context.mounted || !_sameTaskScope(context, ref, owner, repo)) {
    return false;
  }
  final receipt = result.receipt;
  if (receipt == null) {
    AppToast.show(context, type: ToastType.warning, message: '任务或目标已变化，没有移动。');
    return false;
  }
  history.record(
    TaskMoveUndo(
      receipt: receipt,
      repo: repo,
      owner: owner,
      actionId: receipt.id,
    ),
  );
  AppToast.show(
    context,
    message: '已移到「${preview.destinationName}」',
    replaceVisibleFor: history,
    actionLabel: '撤销本次',
    onAction: () async {
      final restored = await history.undo(placementId: receipt.id);
      if (context.mounted) {
        AppToast.show(
          context,
          type: restored ? ToastType.success : ToastType.warning,
          message: restored ? '已撤销本次移动' : '任务已变化，没有撤销。',
        );
      }
    },
  );
  return true;
}

Future<bool> _confirmPlacement(
  BuildContext context,
  ChecklistTransferPreview preview,
) async =>
    await AppConfirmDialog.show(
      context,
      title: '移动任务',
      content: [
        '移到「${preview.destinationName}」',
        if (preview.descendantCount > 0) '同时移动 ${preview.descendantCount} 个子任务',
        if (preview.detaches) '本任务将从原父任务下移出',
      ].join('\n'),
      confirmLabel: '移动任务',
      confirmKey: const ValueKey('confirm_task_transfer'),
    ) ==
    true;

/// 根分组选择/新建/清空完整流程。
Future<void> runTaskGroupPickerFlow({
  required BuildContext context,
  required WidgetRef ref,
  required TaskSheetDraftController draft,
  required Task? task,
  required ValueChanged<String> onToast,
}) async {
  final owner = CompanionProfileStore.activePersonaKey;
  final repo = ref.read(tasksRepositoryProvider);
  final listsRepo = ref.read(taskListsRepositoryProvider);
  final currentList = draft.listIdOf(task);
  final groups = await listsRepo.watchAllGroups().first;
  if (!context.mounted ||
      !_sameTaskScope(context, ref, owner, repo) ||
      !identical(listsRepo, ref.read(taskListsRepositoryProvider))) {
    return;
  }
  final picked = await showTaskGroupPickerSheet(
    context,
    groups: groups.where((row) => row.listId == currentList).toList(),
  );
  if (picked == null ||
      !context.mounted ||
      !_sameTaskScope(context, ref, owner, repo) ||
      !identical(listsRepo, ref.read(taskListsRepositoryProvider))) {
    return;
  }
  int? targetId;
  if (identical(picked, TaskSheetRemoveSentinel.sentinel)) {
    targetId = null;
  } else if (picked is int) {
    targetId = picked;
  } else {
    final listId = draft.listIdOf(task);
    if (listId == null) {
      onToast('先给任务选一个清单，再建分组');
      return;
    }
    final created = await listsRepo.createGroup(listId, picked as String);
    if (!context.mounted ||
        !_sameTaskScope(context, ref, owner, repo) ||
        !identical(listsRepo, ref.read(taskListsRepositoryProvider))) {
      return;
    }
    if (created == null) {
      onToast('分组名为空或清单不存在');
      return;
    }
    targetId = created.id;
  }
  if (draft.isNew) {
    draft.setDraftGroup(targetId);
    return;
  }
  if (task == null || task.parentTaskId != null) {
    onToast('只有顶层任务可以设置根分组');
    return;
  }
  if (!context.mounted || task.listGroupId == targetId) return;
  await _applySavedPlacement(
    context: context,
    ref: ref,
    task: task,
    owner: owner,
    repo: repo,
    list: task.listId,
    group: targetId,
  );
}

/// 关联主任务选择/解除完整流程；返回 true 表示需要外层刷新。
Future<bool> runTaskParentPickerFlow({
  required BuildContext context,
  required WidgetRef ref,
  required TaskSheetDraftController draft,
  required Task? task,
  required List<Task> activeTasks,
  required ValueChanged<String> onToast,
}) async {
  final owner = CompanionProfileStore.activePersonaKey;
  final repo = ref.read(tasksRepositoryProvider);
  final isNew = draft.isNew;
  final excluded = isNew
      ? <int>{}
      : (TaskOrganization.descendantIds(activeTasks, task!.id)..add(task.id));
  final candidates =
      activeTasks.where((row) => !excluded.contains(row.id)).toList()
        ..sort((a, b) => a.title.compareTo(b.title));
  final listNames =
      ref.read(taskListNamesProvider).value ?? const <int, String>{};
  final picked = await showTaskParentPickerSheet(
    context,
    candidates: candidates,
    listNames: listNames,
  );
  if (picked == null ||
      !context.mounted ||
      !_sameTaskScope(context, ref, owner, repo)) {
    return false;
  }
  final newParentId = identical(picked, TaskSheetRemoveSentinel.sentinel)
      ? null
      : picked as int;
  if (isNew) {
    draft.setDraftParent(newParentId);
    return true;
  }
  if (task == null || task.parentTaskId == newParentId) return false;
  final destination = candidates
      .where((row) => row.id == newParentId)
      .firstOrNull;
  if (newParentId != null && destination == null) {
    onToast('目标任务已变化，没有移动。');
    return false;
  }
  // An inbox parent legitimately has a null list; null is not a fallback
  // for the source list in this explicit selection.
  final targetList = destination == null ? task.listId : destination.listId;
  return _applySavedPlacement(
    context: context,
    ref: ref,
    task: task,
    owner: owner,
    repo: repo,
    list: targetList,
    group: null,
    parent: newParentId,
    previewConfirmation: task.listId != targetList,
  );
}

/// 根分组选择器弹层：返回 [TaskSheetRemoveSentinel.sentinel] 表示清空、
/// `int` 表示已有分组 id、`String` 表示新建分组名、`null` 表示取消。
Future<Object?> showTaskGroupPickerSheet(
  BuildContext context, {
  required List<TaskListGroupRow> groups,
}) {
  final ctrl = TextEditingController();
  return AppBottomSheet.show<Object?>(
    context,
    title: '根分组',
    subtitle: '只影响根任务在清单视图里的归类',
    actions: Builder(
      builder: (ctx) => AppDialogActions(
        confirmLabel: '新建分组',
        onConfirm: () => Navigator.pop(ctx, ctrl.text.trim()),
        onCancel: () => Navigator.pop(ctx),
      ),
    ),
    child: Builder(
      builder: (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (groups.isNotEmpty) ...[
            Wrap(
              spacing: AppSpacing.xs,
              runSpacing: AppSpacing.xs,
              children: [
                AppInfoPill(
                  key: const ValueKey(
                    '${LegacyTaskKeys.taskSheetOrgOptionPrefix}group_ungrouped',
                  ),
                  icon: AppIcons.minus,
                  label: '未分组',
                  tone: AppInfoPillTone.tertiary,
                  onTap: () =>
                      Navigator.pop(ctx, TaskSheetRemoveSentinel.sentinel),
                ),
                for (final group in groups)
                  AppInfoPill(
                    key: ValueKey(
                      '${LegacyTaskKeys.taskSheetOrgOptionPrefix}group_${group.id}',
                    ),
                    icon: AppIcons.layers,
                    label: group.name,
                    tone: AppInfoPillTone.primary,
                    onTap: () => Navigator.pop(ctx, group.id),
                  ),
              ],
            ),
            const SizedBox(height: AppSpacing.md),
          ],
          AppInput(
            controller: ctrl,
            autofocus: true,
            hint: '输入分组名，如「本周重点」',
            onSubmitted: (v) => Navigator.pop(ctx, v.trim()),
          ),
        ],
      ),
    ),
  ).whenComplete(() => disposeTaskSheetControllerAfterExit(ctrl));
}

/// 关联主任务选择器弹层：返回 [TaskSheetRemoveSentinel.sentinel] 表示解除、
/// `int` 表示选中的父任务 id、`null` 表示取消。
Future<Object?> showTaskParentPickerSheet(
  BuildContext context, {
  required List<Task> candidates,
  required Map<int, String> listNames,
}) {
  final input = TextEditingController();
  return AppBottomSheet.show<Object?>(
    context,
    title: '关联主任务',
    subtitle: '子任务仍有独立的日期与状态',
    child: StatefulBuilder(
      builder: (ctx, setSheet) {
        final query = input.text.trim();
        final filtered = query.isEmpty
            ? candidates
            : candidates
                  .where((row) => row.title.contains(query))
                  .toList(growable: false);
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AppInput(
              controller: input,
              hint: '搜索任务标题',
              prefixIcon: AppIcons.search,
              onChanged: (_) => setSheet(() {}),
            ),
            const SizedBox(height: AppSpacing.sm),
            PartnerActionRow(
              key: const ValueKey(
                '${LegacyTaskKeys.taskSheetOrgOptionPrefix}parent_none',
              ),
              icon: AppIcons.minus,
              title: '无（解除主任务，成为顶层任务）',
              trailing: const SizedBox.shrink(),
              onTap: () => Navigator.pop(ctx, TaskSheetRemoveSentinel.sentinel),
            ),
            for (final row in filtered)
              LayoutBuilder(
                builder: (context, bounds) {
                  final listName = TaskSheetActions.listNameOf(
                    row.listId,
                    listNames,
                  );
                  return PartnerActionRow(
                    key: ValueKey(
                      '${LegacyTaskKeys.taskSheetOrgOptionPrefix}parent_${row.id}',
                    ),
                    icon: AppIcons.gitBranch,
                    title: row.title.isEmpty ? '未命名任务' : row.title,
                    trailing: ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth: bounds.maxWidth / 3,
                      ),
                      child: Text(
                        listName.isEmpty ? '未分清单' : listName,
                        key: ValueKey(
                          '${LegacyTaskKeys.taskSheetOrgOptionPrefix}'
                          'parent_list_${row.id}',
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: context.textTheme.bodySmall?.copyWith(
                          color: context.tokenColors.textTertiary,
                        ),
                      ),
                    ),
                    onTap: () => Navigator.pop(ctx, row.id),
                  );
                },
              ),
          ],
        );
      },
    ),
  ).whenComplete(() => disposeTaskSheetControllerAfterExit(input));
}

/// 既有任务的附件与引用面板。
Future<void> showTaskAttachmentsSheet(
  BuildContext context, {
  required int taskId,
}) {
  return AppBottomSheet.show<void>(
    context,
    title: '附件与引用',
    subtitle: '来自文件库或外部链接',
    child: AttachmentRefsSection(module: 'task', recordId: taskId.toString()),
  );
}

/// 新建草稿的附件暂存面板：从资料库选文件加入待绑定列表，可逐个移除。
Future<void> showTaskDraftAttachmentsSheet(
  BuildContext context, {
  required List<String> fileIds,
  required RecordsDatabase Function() readRecordsDb,
  required ValueChanged<String> onAddFileId,
  required ValueChanged<int> onRemoveAt,
}) {
  final theme = Theme.of(context);
  return AppBottomSheet.show<void>(
    context,
    title: '附件与引用',
    subtitle: '创建任务后自动绑定到该任务',
    child: StatefulBuilder(
      builder: (ctx, setSheet) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < fileIds.length; i++)
            Row(
              children: [
                Icon(
                  AppIcons.paperclip,
                  size: _kDraftAttachmentIconSize,
                  color: SymNexColors.textTertiaryOf(ctx),
                ),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: Text(
                    '资料 #${fileIds[i]}',
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontSize: SymNexTypography.uiBase,
                    ),
                  ),
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: '移除附件',
                  onPressed: () {
                    setSheet(() => onRemoveAt(i));
                  },
                  icon: Icon(
                    AppIcons.close,
                    size: _kDraftAttachmentIconSize,
                    color: SymNexColors.textTertiaryOf(ctx),
                  ),
                ),
              ],
            ),
          if (fileIds.isEmpty)
            const AppEmptyState(
              size: EmptyStateSize.inline,
              showIcon: false,
              title: '还没有选择资料',
            ),
          const SizedBox(height: AppSpacing.sm),
          AppDialogActions(
            confirmLabel: '从资料库选择',
            cancelLabel: '关闭',
            onConfirm: () async {
              final fileId = await showFileLibraryPicker(
                context,
                readRecordsDb(),
              );
              if (fileId == null || !ctx.mounted) return;
              setSheet(() => onAddFileId(fileId));
            },
            onCancel: () => Navigator.pop(ctx),
          ),
        ],
      ),
    ),
  );
}
