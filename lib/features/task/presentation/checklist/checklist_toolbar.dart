import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/extensions/context_extension.dart';
import '../../../../core/settings/logical_day_settings_provider.dart';
import '../../../../core/theme/app_icons.dart';
import '../../../../core/theme/app_icon_size.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/folio_tokens.dart';
import '../../../../core/theme/partner_theme.dart';
import '../../../../core/theme/partner_typography.dart';
import '../../../../data/database/task_database.dart';
import '../../../../data/models/filter_result.dart' show FilterResult;
import '../../../../devtest/legacy_task_keys.dart';
import '../../../../widgets/common/app_bottom_sheet.dart';
import '../../../../widgets/common/app_sheet_content.dart';
import '../../../../widgets/common/app_button.dart';
import '../../../../widgets/common/app_tap_target.dart';
import '../../../../widgets/common/app_empty_state.dart';
import '../../../../widgets/common/app_dialog_actions.dart';
import '../../../../widgets/common/date_range_selector.dart';
import '../../../../widgets/common/folio_tab.dart';
import '../../../../widgets/common/selection_mode_controller_legacy.dart';
import '../../domain/smart_lists.dart';
import '../calendar/providers/calendar_providers.dart';
import '../organization/checklist_drawer.dart' show ChecklistSelection;
import '../organization/checklist_providers.dart';
import '../task_board_view_model.dart' show TaskBoardViewModel;
import 'checklist_projection.dart';
import 'checklist_section_heading.dart';
import '../task_sheet/task_sheet.dart'
    show taskListNamesProvider, taskGroupNamesProvider;
import 'checklist_task_row.dart';

export 'checklist_section_heading.dart';

part 'checklist_kanban_options_button.dart';

class ChecklistToolbar extends ConsumerWidget {
  const ChecklistToolbar({
    super.key,
    required this.searching,
    required this.controller,
    required this.onSearch,
    required this.onCloseSearch,
    required this.onCreate,
    required this.selectionActive,
    this.includeSummary = true,
  });
  final bool searching;
  final TextEditingController controller;
  final VoidCallback onSearch;
  final VoidCallback onCloseSearch;
  final VoidCallback onCreate;
  final bool selectionActive;
  final bool includeSummary;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final options = ref.watch(checklistOptionsProvider);
    final filterLabels = _filterLabels(options);
    final hasFilter = filterLabels.isNotEmpty;
    final kanban =
        ref.watch(taskListViewTypeProvider) == TaskListViewType.kanban;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: FolioTokens.gutter),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!selectionActive && searching)
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const ValueKey('checklist.searchField'),
                    autofocus: true,
                    controller: controller,
                    onChanged: ref
                        .read(checklistOptionsProvider.notifier)
                        .search,
                    textInputAction: TextInputAction.search,
                    decoration: InputDecoration(
                      hintText: '搜标题或正文',
                      prefixIcon: const Icon(AppIcons.search),
                      suffixIcon: AppButton.iconButton(
                        iconData: AppIcons.close,
                        semanticLabel: '清空关键词',
                        onPressed: () {
                          controller.clear();
                          ref
                              .read(checklistOptionsProvider.notifier)
                              .search('');
                        },
                      ),
                    ),
                  ),
                ),
                IntrinsicWidth(
                  child: FolioTab(
                    label: '取消',
                    selected: false,
                    onTap: onCloseSearch,
                  ),
                ),
              ],
            )
          else if (!selectionActive)
            Builder(
              builder: (context) {
                final location = _checklistLocation(ref);
                final create = AppButton(
                  key: const ValueKey<String>(LegacyTaskKeys.taskFabCreate),
                  icon: AppIcons.add,
                  size: AppButtonSize.medium,
                  variant: AppButtonVariant.text,
                  label: '新建任务',
                  onPressed: onCreate,
                );
                final optionsLabel = hasFilter
                    ? '视图与筛选，已设置 ${filterLabels.join('、')}'
                    : '视图与筛选';
                final optionsIcon = hasFilter
                    ? AppIcons.filterClear
                    : AppIcons.filter;
                void openOptions() => showChecklistOptions(context, ref);

                final search = AppButton(
                  key: const ValueKey('checklist.search'),
                  variant: AppButtonVariant.icon,
                  size: AppButtonSize.large,
                  iconData: AppIcons.search,
                  label: '查找任务',
                  onPressed: onSearch,
                );
                final filter = kanban
                    ? _KanbanOptionsButton(
                        key: const ValueKey('checklist.options'),
                        icon: optionsIcon,
                        semanticLabel: optionsLabel,
                        selected: hasFilter,
                        onTap: openOptions,
                      )
                    : AppButton(
                        key: const ValueKey('checklist.options'),
                        variant: AppButtonVariant.icon,
                        size: AppButtonSize.large,
                        iconData: optionsIcon,
                        label: optionsLabel,
                        isSelected: hasFilter,
                        onPressed: openOptions,
                      );
                final actions = Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [search, filter],
                );
                // 让标题和真实按钮一起决定换行，长清单名可以独占一行。
                return OverflowBar(
                  alignment: MainAxisAlignment.spaceBetween,
                  overflowAlignment: OverflowBarAlignment.start,
                  spacing: AppSpacing.sm,
                  overflowSpacing: AppSpacing.xs,
                  children: [
                    _ChecklistLocation(location, allowWrap: true),
                    OverflowBar(
                      spacing: AppSpacing.xs,
                      children: [create, actions],
                    ),
                  ],
                );
              },
            ),
          if (selectionActive &&
              !searching &&
              options == defaultChecklistOptions &&
              ref.watch(taskListViewTypeProvider) == TaskListViewType.organized)
            ConstrainedBox(
              constraints: const BoxConstraints(
                minHeight: PartnerTheme.sizeTouchTarget,
              ),
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: OverflowBar(
                  alignment: MainAxisAlignment.spaceBetween,
                  spacing: AppSpacing.sm,
                  children: [
                    _ChecklistLocation(
                      _checklistLocation(ref),
                      allowWrap: true,
                    ),
                    Text(
                      '拖动已选项时，子任务一起移动',
                      style: FolioTokens.caption(context.tokenColors),
                    ),
                  ],
                ),
              ),
            ),
          if (includeSummary)
            _ChecklistScopeSummary(
              searching: searching,
              selectionActive: selectionActive,
              options: options,
            ),
        ],
      ),
    );
  }
}

String _checklistLocation(WidgetRef ref) {
  switch (ref.watch(taskListViewTypeProvider)) {
    case TaskListViewType.kanban:
      return '看板';
    case TaskListViewType.schedule:
      return '日程';
    case TaskListViewType.organized:
      final active = ref.watch(activeChecklistProvider);
      final smartId = ChecklistSelection.smartIdOf(active);
      final listId = ChecklistSelection.listIdOf(active);
      if (smartId != null) return SmartLists.find(smartId)?.label ?? '任务';
      if (listId != null) {
        return ref.watch(taskListNamesProvider).value?[listId] ?? '任务';
      }
      return '任务';
  }
}

class _ChecklistLocation extends StatelessWidget {
  const _ChecklistLocation(
    this.location, {
    this.inSearch = false,
    this.allowWrap = false,
  });

  final String location;
  final bool inSearch;
  final bool allowWrap;

  @override
  Widget build(BuildContext context) => Semantics(
    header: !inSearch,
    child: Tooltip(
      message: location,
      excludeFromSemantics: true,
      child: Text(
        location,
        key: const ValueKey<String>('task_board_checklist_title'),
        maxLines: allowWrap ? null : 1,
        overflow: allowWrap ? TextOverflow.visible : TextOverflow.ellipsis,
        style: inSearch
            ? FolioTokens.caption(context.tokenColors)
            : context.textTheme.titleMedium?.copyWith(
                fontSize: PartnerTypography.titleLarge,
                fontWeight: FontWeight.w700,
                color: context.tokenColors.textPrimary,
              ),
      ),
    ),
  );
}

List<String> _filterLabels(ChecklistOptions options) => [
  if (options.status != ChecklistStatus.standard) options.status.label,
  if (options.priority != null) _priorityLabel(options.priority!),
  if (options.sort != ChecklistSort.manual) options.sort.label,
];

/// When the keyboard leaves little room, keep this same description in the
/// results scroll area instead of consuming space above it.
class ChecklistSearchScope extends ConsumerWidget {
  const ChecklistSearchScope({super.key, required this.selectionActive});
  final bool selectionActive;

  @override
  Widget build(BuildContext context, WidgetRef ref) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: FolioTokens.gutter),
    child: _ChecklistScopeSummary(
      searching: true,
      selectionActive: selectionActive,
      options: ref.watch(checklistOptionsProvider),
    ),
  );
}

class _ChecklistScopeSummary extends ConsumerWidget {
  const _ChecklistScopeSummary({
    required this.searching,
    required this.selectionActive,
    required this.options,
  });

  final ChecklistOptions options;
  final bool searching;
  final bool selectionActive;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final view = ref.watch(taskListViewTypeProvider);
    final filterLabels = _filterLabels(options);
    final normalKanban =
        view == TaskListViewType.kanban && !searching && !selectionActive;
    if ((view == TaskListViewType.organized && !searching || normalKanban) &&
        filterLabels.isEmpty) {
      return const SizedBox.shrink();
    }
    final scopeLabel = switch (view) {
      TaskListViewType.schedule => '全部清单',
      TaskListViewType.kanban => '范围：看板当前分桶',
      TaskListViewType.organized => '范围：当前清单与分组',
    };
    final searchLocation = searching && !selectionActive
        ? _checklistLocation(ref)
        : null;
    final showSearchLocation =
        searchLocation != null &&
        MediaQuery.sizeOf(context).width >=
            MediaQuery.textScalerOf(context).scale(PartnerTypography.caption) *
                    (scopeLabel.length + searchLocation.length) +
                2 * FolioTokens.gutter +
                AppSpacing.lg;
    final scopeText = Text(
      scopeLabel,
      semanticsLabel: searchLocation != null && !showSearchLocation
          ? '$scopeLabel，$searchLocation'
          : null,
      style: FolioTokens.caption(context.tokenColors),
    );
    final scope = view == TaskListViewType.schedule
        ? Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              scopeText,
              const SizedBox(width: AppSpacing.sm),
              Flexible(
                child: _ScheduleRangeButton(selectionActive: selectionActive),
              ),
            ],
          )
        : scopeText;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
      child: Wrap(
        spacing: AppSpacing.sm,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (showSearchLocation)
            _ChecklistLocation(searchLocation, inSearch: true),
          if (!normalKanban &&
              (view != TaskListViewType.organized || searching))
            if (searchLocation != null && !showSearchLocation)
              Tooltip(
                message: searchLocation,
                excludeFromSemantics: true,
                child: scope,
              )
            else
              scope,
          if (filterLabels.isNotEmpty) ...[
            Text(
              '显示：${filterLabels.join(' · ')}',
              style: FolioTokens.caption(context.tokenColors),
            ),
            if (view == TaskListViewType.organized && !searching)
              Text(
                '清除筛选和排序后可拖动',
                style: FolioTokens.caption(context.tokenColors),
              ),
            if (!selectionActive)
              AppButton(
                variant: AppButtonVariant.neutralText,
                size: AppButtonSize.small,
                label: '清除',
                onPressed: ref
                    .read(checklistOptionsProvider.notifier)
                    .resetFilters,
              ),
          ],
        ],
      ),
    );
  }
}

class _ScheduleRangeButton extends ConsumerWidget {
  const _ScheduleRangeButton({required this.selectionActive});

  final bool selectionActive;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final current = ref.watch(checklistScheduleRangeProvider);
    final range = current?.dateRange;
    final presets = TaskBoardViewModel.taskDatePresets(
      logicalToday: ref.watch(logicalTodayProvider),
    );
    final preset = presets
        .where((p) => p.key == current?.datePresetKey && p.range == range)
        .firstOrNull;
    final label = range == null
        ? '全部时间'
        : preset?.label ?? TaskBoardViewModel.formatScheduleRangeTitle(range);
    if (selectionActive) {
      return Text(label, style: FolioTokens.caption(context.tokenColors));
    }
    return AppButton(
      key: const ValueKey('checklist.schedule.range'),
      variant: AppButtonVariant.neutralText,
      size: AppButtonSize.small,
      icon: AppIcons.calendarRange,
      label: label,
      onPressed: () async {
        final result = await DateRangeSelector.show(
          context: context,
          presets: presets,
          currentRange: range,
          currentPresetKey: preset?.key ?? (range == null ? 'all' : 'custom'),
        );
        if (result == null || !context.mounted) return;
        final notifier = ref.read(checklistScheduleRangeProvider.notifier);
        if (result.range == null) {
          notifier.clear();
        } else {
          notifier.update(
            FilterResult(
              dateRange: result.range,
              datePresetKey: result.presetKey,
            ),
          );
        }
      },
    );
  }
}

String _priorityLabel(String priority) => priority == 'high' ? '高优先级' : '常规';

Future<void> showChecklistOptions(BuildContext context, WidgetRef ref) async {
  final current = ref.read(checklistOptionsProvider);
  var view = ref.read(taskListViewTypeProvider);
  var sort = current.sort;
  var status = current.status;
  var priority = current.priority ?? '';
  final applied = await AppBottomSheet.show<bool>(
    context,
    title: '视图与筛选',
    actions: Builder(
      builder: (sheetContext) => AppDialogActions(
        confirmLabel: '应用',
        confirmKey: const ValueKey('checklist.applyFilters'),
        onConfirm: () => Navigator.of(sheetContext).pop(true),
        onCancel: () => Navigator.of(sheetContext).pop(),
      ),
    ),
    child: StatefulBuilder(
      builder: (context, setSheet) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            AppSheetChoices(
              label: '视图',
              choices: const {
                TaskListViewType.organized: '分组清单',
                TaskListViewType.kanban: '看板',
                TaskListViewType.schedule: '日程',
              },
              selected: view,
              onPick: (value) => setSheet(() => view = value),
            ),
            AppSheetChoices(
              label: '状态',
              choices: {
                for (final value in ChecklistStatus.values) value: value.label,
              },
              selected: status,
              onPick: (value) => setSheet(() => status = value),
            ),
            AppSheetChoices(
              label: '优先级',
              choices: const {'': '不限', 'high': '高', 'medium': '常规'},
              selected: priority,
              onPick: (value) => setSheet(() => priority = value),
            ),
            AppSheetChoices(
              label: '顺序',
              choices: {
                for (final value in ChecklistSort.values) value: value.label,
              },
              selected: sort,
              onPick: (value) => setSheet(() => sort = value),
            ),
          ],
        );
      },
    ),
  );
  if (applied != true || !context.mounted) return;
  ref.read(selectionModeProvider('task_board').notifier).exitSelectionMode();
  ref
      .read(checklistOptionsProvider.notifier)
      .apply(
        sort: sort,
        status: status,
        priority: priority.isEmpty ? null : priority,
      );
  ref.read(taskListViewTypeProvider.notifier).switchView(view);
}

/// 搜索或显式完成结果：与原列表使用同一 TaskCard 和详情入口。
class ChecklistFlatResult extends ConsumerWidget {
  const ChecklistFlatResult({
    super.key,
    required this.tasks,
    required this.title,
    required this.selState,
    required this.emptyLabel,
    this.originGroups = const {},
    this.scopeSummary,
    this.isSearch = false,
  });
  final List<Task> tasks;
  final String title;
  final SelectionModeState selState;
  final String emptyLabel;
  final Map<int, int> originGroups;
  final Widget? scopeSummary;
  final bool isSearch;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final scope = scopeSummary;
    if (tasks.isEmpty) {
      return ListView(
        padding: const EdgeInsets.only(bottom: kChecklistBottomClearance),
        children: [
          AppEmptyState(
            icon: AppIcons.searchEmpty,
            title: emptyLabel,
            // The actual keyboard can leave room for just one row. Show the
            // answer first; the scope and active filters are still below it.
            showIcon: scope == null,
            size: scope != null
                ? EmptyStateSize.inline
                : isSearch
                ? EmptyStateSize.section
                : EmptyStateSize.page,
          ),
          ?scope,
        ],
      );
    }
    final lists = isSearch ? ref.watch(taskListNamesProvider).value : null;
    final groups = isSearch ? ref.watch(taskGroupNamesProvider).value : null;
    return ListView.builder(
      key: PageStorageKey(title),
      padding: const EdgeInsets.only(bottom: kChecklistBottomClearance),
      itemCount: tasks.length + 1,
      itemBuilder: (context, i) {
        if (i == 0) {
          return Column(
            children: [
              ChecklistSectionHeading(title: title, count: tasks.length),
              ?scope,
            ],
          );
        }
        final task = tasks[i - 1];
        final row = ChecklistKanbanTaskRow(
          task: task,
          keyStr: 'checklist_result_${task.id}',
          selState: selState,
          compact: false,
        );
        final origin = [
          ?lists?[task.listId],
          ?groups?[task.listGroupId ?? originGroups[task.id]],
        ].join(' · ');
        if (origin.isEmpty) return row;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: FolioTokens.gutter,
                vertical: AppSpacing.xs,
              ),
              child: Text(
                origin,
                style: FolioTokens.caption(context.tokenColors),
              ),
            ),
            row,
          ],
        );
      },
    );
  }
}
