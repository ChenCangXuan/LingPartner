/// 任务板与日历的顶栏溢出菜单、显示设置抽屉、新建分组抽屉与批量/单条任务操作。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:share_plus/share_plus.dart';

import '../../../compat/symnex_names.dart' show SymnexErrorReporter;
import '../../../core/providers/card_density_provider.dart';
import '../../../core/providers/repository_providers.dart';
import '../../../core/partner/companion_profile.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../data/database/task_database.dart';
import '../../../widgets/common/app_bottom_sheet.dart';
import '../../../widgets/common/app_confirm_dialog.dart';
import '../../../widgets/common/app_overflow_menu.dart';
import '../../../widgets/common/app_sheet_content.dart';
import '../../../widgets/common/app_toast.dart';
import '../../../widgets/common/app_toggle.dart';
import '../../../widgets/common/batch_action_bar.dart';
import '../../../widgets/common/selection_mode_controller_legacy.dart';
import '../../../widgets/common/toast_inbox_drawer.dart';
import '../services/completion_guard.dart';
import './calendar/providers/calendar_providers.dart';
import './calendar/providers/calendar_settings_provider.dart';
import './calendar/utils/calendar_actions.dart';
import './checklist/checklist_remove.dart';
import './calendar/widgets/unscheduled_task_sheet.dart';
import './organization/checklist_drawer.dart' show ChecklistSelection;
import './organization/checklist_providers.dart';
import './organization/task_organization_sheets.dart';
import './task_board_view_model.dart';
import '../../../app/settings/pages/paired_computer.dart';
import './checklist/checklist_projection.dart';
import '../domain/task_organization.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 构造任务板 / 掌控板 / 日历顶栏「更多」菜单项。
List<AppOverflowMenuItem> buildTaskBoardTopBarMenuItems({
  required BuildContext context,
  required WidgetRef ref,
  required SelectionModeState selState,
  required SelectionModeNotifier notifier,
  Iterable<int> selectableIds = const [],
  required bool isCalendar,
  required TaskListViewType listViewType,
  required VoidCallback onCreateNewTask,
}) {
  if (selState.isSelectionMode) {
    final allIds = selectableIds.toList(growable: false);
    final bool allSelected = selState.isAllSelected(allIds);
    return <AppOverflowMenuItem>[
      if (allIds.isNotEmpty)
        AppOverflowMenuItem(
          icon: allSelected ? AppIcons.close : AppIcons.checkDouble,
          label: allSelected ? '取消全选' : '全选当前结果',
          onTap: () {
            final current = ref.read(checklistProjectionProvider);
            if (current.isLoading ||
                current.hasError ||
                current.value == null) {
              return;
            }
            final active = current.value!.visible.keys;
            notifier.setAll(active, selected: !allSelected);
          },
        ),
    ];
  }

  final List<AppOverflowMenuItem> items = <AppOverflowMenuItem>[
    if (!isCalendar)
      AppOverflowMenuItem(
        icon: AppIcons.checkSquare,
        label: '多选模式',
        semanticsLabel: '多选模式，批量处理待办',
        onTap: notifier.enterSelectionModeWithoutSelection,
      ),
    AppOverflowMenuItem(
      icon: AppIcons.partnerComputer,
      label: isCalendar ? '电脑上的日程' : '电脑上的待办',
      onTap: () => openDesktopTasks(context, calendar: isCalendar),
    ),
    AppOverflowMenuItem(
      icon: AppIcons.bell,
      label: '最近消息',
      onTap: () => ToastInboxDrawer.open(context),
    ),
  ];

  if (!isCalendar) {
    items.add(
      AppOverflowMenuItem(
        icon: AppIcons.layoutGrid,
        label: '视图',
        children: <AppOverflowMenuItem>[
          for (final TaskListViewType v in TaskListViewType.values)
            AppOverflowMenuItem(
              icon: _iconOfListView(v),
              selected: v == listViewType,
              label: _listViewLabel(v),
              onTap: () =>
                  ref.read(taskListViewTypeProvider.notifier).switchView(v),
            ),
        ],
      ).withDividerBefore(),
    );
  }

  items.add(
    AppOverflowMenuItem(
      icon: AppIcons.settingsAlt,
      label: '显示设置',
      onTap: () =>
          showTaskBoardDisplaySettings(context, ref, isCalendar: isCalendar),
    ),
  );

  if (isCalendar) {
    items.add(
      AppOverflowMenuItem(
        icon: AppIcons.calendarCheck,
        label: '跳转到今天',
        onTap: () => ref.read(calendarFocusDateProvider.notifier).goToToday(),
      ),
    );

    final int unscheduledCount =
        ref.watch(unscheduledTasksProvider).value?.length ?? 0;
    if (unscheduledCount > 0) {
      items.add(
        AppOverflowMenuItem(
          icon: AppIcons.calendarClock,
          label: '未排期的任务（$unscheduledCount）',
          onTap: () => showTaskBoardUnscheduledSheet(context, ref),
        ),
      );
    }

    items.add(
      AppOverflowMenuItem(
        icon: AppIcons.calendarPlus,
        label: '在这一天新建',
        onTap: onCreateNewTask,
      ),
    );
  }

  if (!isCalendar &&
      listViewType == TaskListViewType.organized &&
      ChecklistSelection.listIdOf(ref.read(activeChecklistProvider)) != null) {
    items.add(
      AppOverflowMenuItem(
        icon: AppIcons.layers,
        label: '分组管理',
        onTap: () {
          final int? listId = ChecklistSelection.listIdOf(
            ref.read(activeChecklistProvider),
          );
          if (listId == null) return;
          final List<TaskList> lists =
              ref.read(taskListsProvider).value ?? const <TaskList>[];
          String listName = '分组';
          for (final TaskList l in lists) {
            if (l.id == listId) {
              listName = l.name;
              break;
            }
          }
          TaskOrganizationSheets.showManageGroups(
            context,
            ref: ref,
            listId: listId,
            listName: listName,
          );
        },
      ),
    );
  }

  if (!isCalendar) {
    items.add(
      AppOverflowMenuItem(
        icon: AppIcons.add,
        label: '新建任务',
        onTap: onCreateNewTask,
      ),
    );
  }

  return items;
}

/// 显示设置面板：紧凑模式 / 全天任务 / 起止小时 / 一周起始日。
void showTaskBoardDisplaySettings(
  BuildContext context,
  WidgetRef ref, {
  required bool isCalendar,
}) {
  CalendarSettings current = ref.read(calendarSettingsProvider);
  CardDensity density =
      ref.read(cardDensityProvider)['task'] ?? CardDensity.normal;
  final CalendarViewType viewType = ref.read(calendarViewTypeProvider);
  AppBottomSheet.show<void>(
    context,
    title: '显示设置',
    child: StatefulBuilder(
      builder: (BuildContext ctx, StateSetter setSheet) {
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            AppToggle(
              label: '紧凑模式',
              subtitle: '卡片更紧凑，一屏显示更多',
              value: density == CardDensity.compact,
              onChanged: (bool value) {
                final CardDensity next = value
                    ? CardDensity.compact
                    : CardDensity.normal;
                setSheet(() => density = next);
                ref.read(cardDensityProvider.notifier).set('task', next);
              },
              showAsListTile: true,
            ),
            if (isCalendar && viewType.isTimelineView) ...<Widget>[
              const SizedBox(height: AppSpacing.lg),
              AppToggle(
                label: '在时间轴显示全天任务',
                value: current.showAllDayTasks,
                onChanged: (bool value) {
                  final CalendarSettings next = current.copyWith(
                    showAllDayTasks: value,
                  );
                  setSheet(() => current = next);
                  ref.read(calendarSettingsProvider.notifier).update(next);
                },
                showAsListTile: true,
              ),
              const SizedBox(height: AppSpacing.lg),
              AppSheetChoices<int>(
                label: '起始小时',
                choices: const {0: '0', 6: '6', 7: '7', 8: '8', 9: '9'},
                selected: current.startHour,
                onPick: (int value) {
                  final CalendarSettings next = current.copyWith(
                    startHour: value,
                  );
                  setSheet(() => current = next);
                  ref.read(calendarSettingsProvider.notifier).update(next);
                },
              ),
              const SizedBox(height: AppSpacing.lg),
              AppSheetChoices<int>(
                label: '结束小时',
                choices: const {18: '18', 20: '20', 22: '22', 24: '24'},
                selected: current.endHour,
                onPick: (int value) {
                  final CalendarSettings next = current.copyWith(
                    endHour: value,
                  );
                  setSheet(() => current = next);
                  ref.read(calendarSettingsProvider.notifier).update(next);
                },
              ),
            ],
            if (isCalendar) ...<Widget>[
              const SizedBox(height: AppSpacing.lg),
              AppSheetChoices<int>(
                label: '一周起始日',
                choices: const {1: '周一', 7: '周日'},
                selected: current.firstDayOfWeek,
                onPick: (int value) {
                  final CalendarSettings next = current.copyWith(
                    firstDayOfWeek: value,
                  );
                  setSheet(() => current = next);
                  ref.read(calendarSettingsProvider.notifier).update(next);
                },
              ),
            ],
          ],
        );
      },
    ),
  );
}

/// 日历未排期任务面板。
void showTaskBoardUnscheduledSheet(BuildContext context, WidgetRef ref) {
  final List<Task> tasks =
      ref.read(unscheduledTasksProvider).value ?? const <Task>[];
  if (tasks.isEmpty) return;
  // 时间轴由当前视图接管：它持有滚动位置和拖放坐标，直接开面板会丢失拖动回调。
  if (ref.read(calendarViewTypeProvider).isTimelineView) {
    ref.read(unscheduledSheetRequestProvider.notifier).increment();
    return;
  }
  UnscheduledTaskSheet.show(context, ref, tasks: tasks, isTimelineView: false);
}

/// 新建分组底部面板。
Future<void> showCreateTaskGroupSheet(
  BuildContext context,
  WidgetRef ref, {
  required int activeListId,
}) => TaskOrganizationSheets.createGroup(context, ref, activeListId);

/// 构造多选态底部批量操作栏。
Widget buildTaskBoardBatchActionBar(
  BuildContext context,
  WidgetRef ref, {
  required int selectedCount,
}) {
  return BatchActionBar(
    selectedCount: selectedCount,
    wrapActions: true,
    stackLabels: true,
    actions: <BatchActionItem>[
      BatchActionItem(
        icon: AppIcons.checkCircle,
        label: '完成',
        isEnabled: selectedCount > 0,
        onTap: () => TaskBoardBatchActions.batchComplete(context, ref),
      ),
      BatchActionItem(
        icon: AppIcons.calendar,
        label: '移到…',
        isEnabled: selectedCount > 0,
        onTap: () => TaskBoardBatchActions.batchMoveTasks(context, ref),
      ),
      BatchActionItem(
        icon: AppIcons.share,
        label: '分享',
        isEnabled: selectedCount > 0,
        onTap: () => TaskBoardBatchActions.batchShare(context, ref),
      ),
      BatchActionItem(
        icon: AppIcons.delete,
        label: '删除',
        isEnabled: selectedCount > 0,
        onTap: () => TaskBoardBatchActions.batchDelete(context, ref),
        isDestructive: true,
      ),
    ],
  );
}

/// 单条与批量任务交互动作（带守卫与二次确认）。
abstract final class TaskBoardBatchActions {
  static final Set<WidgetRef> _busy = {};

  static Future<void> _withSelection(
    BuildContext context,
    WidgetRef ref,
    Future<void> Function(_ChecklistBatchSnapshot) operation,
  ) async {
    if (!_busy.add(ref)) return;
    try {
      final current = ref.read(checklistProjectionProvider);
      if (current.isLoading || current.hasError || current.value == null) {
        return;
      }
      final projection = current.value!;
      final selected = ref.read(selectionModeProvider('task_board'));
      final tasks = <int, Task>{
        for (final id in selected.selectedIds)
          if (projection.visible.containsKey(id)) id: projection.visible[id]!,
      };
      if (tasks.isNotEmpty) {
        await operation(
          _ChecklistBatchSnapshot(
            projection.scope,
            tasks,
            selected,
            ref.read(tasksRepositoryProvider),
            CompanionProfileStore.activePersonaKey,
          ),
        );
      }
    } finally {
      _busy.remove(ref);
    }
  }

  static bool _stillValid(
    BuildContext context,
    WidgetRef ref,
    _ChecklistBatchSnapshot snapshot,
  ) {
    if (!context.mounted) return false;
    final current = ref.read(checklistProjectionProvider);
    final projection = current.value;
    final selected = ref.read(selectionModeProvider('task_board'));
    final same =
        snapshot.inScope(ref) &&
        !current.isLoading &&
        !current.hasError &&
        projection?.scope == snapshot.scope &&
        selected.isSelectionMode &&
        identical(snapshot.selection, selected) &&
        snapshot.tasks.values.every(
          (task) =>
              selected.selectedIds.contains(task.id) &&
              projection?.visible[task.id]?.version == task.version,
        );
    if (!same) AppToast.show(context, message: '清单已变化，请重新选择任务');
    return same;
  }

  static void _report(
    BuildContext context,
    WidgetRef ref,
    _ChecklistBatchSnapshot snapshot,
    ChecklistBatchResult result,
    String verb,
  ) {
    if (!context.mounted) return;
    final projection = ref.read(checklistProjectionProvider).value;
    if (snapshot.inScope(ref) &&
        projection?.scope == snapshot.scope &&
        identical(
          ref.read(selectionModeProvider('task_board')),
          snapshot.selection,
        )) {
      final retry = result.failed
          .where(projection!.visible.containsKey)
          .toList();
      final selection = ref.read(selectionModeProvider('task_board').notifier);
      if (retry.isEmpty) {
        selection.exitSelectionMode();
      } else {
        selection.enterSelectionMode(retry);
      }
    }
    final parts = <String>[
      if (result.changed > 0) '已$verb ${result.changed} 项',
      if (result.unchanged > 0) '${result.unchanged} 项无需更改',
      if (result.stale > 0) '${result.stale} 项已变化，未处理',
      if (result.failed.isNotEmpty) '${result.failed.length} 项未能$verb',
      if (result.reminderErrors > 0) '部分提醒未更新',
    ];
    if (parts.isNotEmpty) AppToast.show(context, message: parts.join('，'));
  }

  static Future<void> batchComplete(BuildContext context, WidgetRef ref) =>
      _withSelection(context, ref, (snapshot) async {
        final confirmed = await AppConfirmDialog.show(
          context,
          title: '批量完成',
          content: '将选中的 ${snapshot.tasks.length} 项标记为完成？已完成的任务不会重新打开。',
          confirmLabel: '完成',
          cancelLabel: '取消',
        );
        if (confirmed != true ||
            !context.mounted ||
            !_stillValid(context, ref, snapshot)) {
          return;
        }
        for (final task in snapshot.tasks.values) {
          if (task.status == 'completed' || task.status == 'dropped') continue;
          // 先完成所有确认，再提交，取消任何一项均不写入。
          if (!context.mounted ||
              !await confirmCompleteWithGuard(context, ref, task)) {
            return;
          }
        }
        if (!context.mounted || !_stillValid(context, ref, snapshot)) return;
        final result = await ref
            .read(taskBoardViewModelProvider.notifier)
            .batchComplete(snapshot.tasks);
        if (!context.mounted) return;
        _report(context, ref, snapshot, result, '完成');
      });

  static Future<void> batchDelete(BuildContext context, WidgetRef ref) =>
      _withSelection(context, ref, (snapshot) async {
        // 批量入口不代替详情里选择如何处理子任务的明确确认。
        final repo = ref.read(tasksRepositoryProvider);
        Future<bool> hasUnselectedChildren() async {
          // 已完成的子项仍属于这棵树。getAll 仅排除已软删任务。
          final rows = await repo.getAll();
          return snapshot.tasks.keys.any(
            (id) => TaskOrganization.descendantIds(
              rows,
              id,
            ).any((child) => !snapshot.tasks.containsKey(child)),
          );
        }

        final blocked = await hasUnselectedChildren();
        if (!context.mounted || !_stillValid(context, ref, snapshot)) return;
        if (blocked) {
          AppToast.show(context, message: '选中任务还有未选子项，请先展开并选中，或打开详情选择如何处理子任务。');
          return;
        }
        final confirmed = await AppConfirmDialog.show(
          context,
          title: '批量删除',
          content: '确定要删除 ${snapshot.tasks.length} 个任务吗？',
          confirmLabel: '删除',
          cancelLabel: '取消',
          destructive: true,
          irreversible: false,
        );
        if (confirmed != true ||
            !context.mounted ||
            !_stillValid(context, ref, snapshot)) {
          return;
        }
        final childrenChanged = await hasUnselectedChildren();
        if (!context.mounted || !_stillValid(context, ref, snapshot)) return;
        if (childrenChanged) {
          AppToast.show(context, message: '任务的新子项需要单独确认，本次没有删除。');
          return;
        }
        final saved = await ChecklistRemove.selected(
          context,
          ref,
          snapshot.tasks,
          repo,
          () => _stillValid(context, ref, snapshot),
        );
        if (saved &&
            context.mounted &&
            identical(
              ref.read(selectionModeProvider('task_board')),
              snapshot.selection,
            )) {
          ref
              .read(selectionModeProvider('task_board').notifier)
              .exitSelectionMode();
        }
      });

  static Future<void> batchShare(BuildContext context, WidgetRef ref) =>
      _withSelection(context, ref, (snapshot) async {
        try {
          final repo = ref.read(tasksRepositoryProvider);
          final buffer = StringBuffer();
          for (final task in snapshot.tasks.values) {
            if (!context.mounted || !snapshot.inScope(ref)) return;
            final current = await repo.getById(task.id);
            if (current == null ||
                current.deletedAt != null ||
                current.version != task.version ||
                current.listId != task.listId ||
                current.listGroupId != task.listGroupId ||
                current.parentTaskId != task.parentTaskId) {
              if (context.mounted) {
                AppToast.show(context, message: '任务内容已变化，请重新选择后分享');
              }
              return;
            }
            buffer.writeln(task.title);
            if (task.content.isNotEmpty) buffer.writeln(task.content);
            buffer.writeln();
          }
          final content = buffer.toString().trim();
          if (content.isNotEmpty &&
              context.mounted &&
              _stillValid(context, ref, snapshot)) {
            await SharePlus.instance.share(ShareParams(text: content));
          }
        } catch (error) {
          if (!context.mounted) return;
          AppToast.show(
            context,
            message: SymnexErrorReporter.toUserMessage(error).description,
            type: ToastType.error,
          );
        }
      });

  static Future<void> batchMoveTasks(BuildContext context, WidgetRef ref) =>
      _withSelection(context, ref, (snapshot) async {
        final picked = await CalendarActions.pickChecklistBatchDate(context);
        if (picked == null ||
            !context.mounted ||
            !_stillValid(context, ref, snapshot)) {
          return;
        }
        final date = DateTime(picked.year, picked.month, picked.day);
        final result = await ref
            .read(taskBoardViewModelProvider.notifier)
            .batchMoveTasks(snapshot.tasks, date);
        if (!context.mounted) return;
        _report(context, ref, snapshot, result, '移期');
      });

  static final _toggling = <(Object, int)>{};

  static Future<void> checklistToggle(
    BuildContext context,
    WidgetRef ref,
    Task task,
  ) async {
    final owner = CompanionProfileStore.activePersonaKey;
    final repo = ref.read(tasksRepositoryProvider);
    final key = (repo, task.id);
    if (!_toggling.add(key)) return;
    bool active() =>
        context.mounted &&
        owner == CompanionProfileStore.activePersonaKey &&
        identical(repo, ref.read(tasksRepositoryProvider));
    try {
      if (task.status != 'completed' &&
          !await confirmCompleteWithGuard(context, ref, task)) {
        return;
      }
      if (!active()) return;
      final result = await ref
          .read(taskBoardViewModelProvider.notifier)
          .setChecklistCompletion(task);
      if (!active() || !context.mounted) return;
      final message = result.stale != 0
          ? '任务已变化，未更改完成状态'
          : result.failed.isNotEmpty
          ? '未能保存完成状态，请重试'
          : result.reminderErrors != 0
          ? '完成状态已保存，部分提醒待同步'
          : null;
      if (message != null) {
        AppToast.show(context, type: ToastType.warning, message: message);
      }
    } finally {
      _toggling.remove(key);
    }
  }

  static Future<void> toggleComplete(
    BuildContext context,
    WidgetRef ref,
    Task task,
  ) async {
    final owner = CompanionProfileStore.activePersonaKey;
    final repo = ref.read(tasksRepositoryProvider);
    if (task.status != 'completed' &&
        !await confirmCompleteWithGuard(context, ref, task)) {
      return;
    }
    if (!context.mounted ||
        owner != CompanionProfileStore.activePersonaKey ||
        !identical(repo, ref.read(tasksRepositoryProvider))) {
      return;
    }
    await ref
        .read(taskBoardViewModelProvider.notifier)
        .toggleCompleteTask(task);
  }

  static Future<void> deleteTask(
    BuildContext context,
    WidgetRef ref,
    Task task,
  ) async {
    await ChecklistRemove.confirm(context, ref, task);
  }
}

String _listViewLabel(TaskListViewType v) => switch (v) {
  TaskListViewType.kanban => '看板',
  TaskListViewType.schedule => '按日期',
  TaskListViewType.organized => '按清单',
};

IconData _iconOfListView(TaskListViewType v) => switch (v) {
  TaskListViewType.kanban => AppIcons.columns,
  TaskListViewType.schedule => AppIcons.calendarClock,
  TaskListViewType.organized => AppIcons.listChecks,
};

class _ChecklistBatchSnapshot {
  const _ChecklistBatchSnapshot(
    this.scope,
    this.tasks,
    this.selection,
    this.repo,
    this.owner,
  );
  final Object repo;
  final String owner;
  bool inScope(WidgetRef ref) =>
      owner == CompanionProfileStore.activePersonaKey &&
      identical(repo, ref.read(tasksRepositoryProvider));
  final Object scope;
  final Map<int, Task> tasks;
  final SelectionModeState selection;
}
