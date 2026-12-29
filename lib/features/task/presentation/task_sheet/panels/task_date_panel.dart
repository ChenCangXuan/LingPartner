import 'package:drift/drift.dart' as drift;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../../compat/symnex_names.dart';
import '../../../../../core/domain/task/recurrence.dart';
import '../../../../../core/extensions/context_extension.dart';
import '../../../../../core/settings/logical_day_settings_provider.dart'
    show isLogicalToday, logicalTodayProvider;
import '../../../../../core/theme/app_spacing.dart';
import '../../../../../data/database/task_database.dart';
import '../../../../../widgets/common/app_center_dialog.dart';
import '../../../../../widgets/common/app_dialog_actions.dart';
import '../task_sheet_actions.dart';
import '../task_sheet_draft_controller.dart';
import './task_time_picker_panel.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

export './task_time_picker_panel.dart'
    show
        ReminderOverrideSelection,
        showTaskReminderOverrideSheet,
        showTaskSingleTimePicker,
        showTaskTimeRangePicker;

const double _kCalendarNavIconSize = 18;
const double _kCalendarDayCellHeight = 34;

/// 打开日期与时刻面板并接好提醒覆盖/重复/时间事实的写入流程。
Future<void> openTaskDatePanelFlow({
  required BuildContext context,
  required WidgetRef ref,
  required TaskSheetDraftController draft,
  required Task? task,
  required VoidCallback onOpenRepeat,
  required bool Function() canWrite,
  required Future<void> Function(TasksCompanion patch, {String label}) onPatch,
  required ValueChanged<String> onToast,
  required ValueChanged<String> onWarning,
}) {
  final logicalToday = ref.read(logicalTodayProvider);
  return _showTaskDatePanel(
    context,
    task: task,
    initialDate: draft.dateOf(task)?.toLocal() ?? logicalToday,
    logicalToday: logicalToday,
    initialTime: draft.timeOf(task),
    initialEndTime: draft.endTimeOf(task),
    readReminderSummary: () => draft.reminderSummary,
    readReminderMode: () => draft.reminderMode,
    readReminderLeadMinutes: () => draft.reminderLeadMinutes,
    readReminderFixedTime: () => draft.reminderFixedTime,
    onReminderPicked: (picked) async {
      if (!canWrite()) return;
      draft.setReminderOverrideState(
        mode: picked.mode,
        leadMinutes: picked.lead,
        fixedTime: picked.fixed,
      );
      if (!draft.isNew && task != null) {
        await draft.saveReminderOverride(
          ref,
          task.id,
          picked.mode,
          picked.lead,
          picked.fixed,
        );
        if (context.mounted) onToast('提醒已更新为：${draft.reminderSummary}');
      }
    },
    readRepeat: () => draft.repeatOf(task),
    onOpenRepeat: onOpenRepeat,
    onClearRepeat: () {
      onPatch(const TasksCompanion(recurrence: drift.Value(null)));
    },
    onApplyDate: (date, start, end, startEdited, endEdited, inRoute) async {
      bool allowed() => inRoute() && canWrite();
      if (!allowed()) return false;
      var preparationFailed = false;
      final ok = await draft.applyDate(
        ref,
        task,
        date,
        start,
        end,
        startEdited: startEdited,
        endEdited: endEdited,
        canWrite: allowed,
        onPrepareFailed: () => preparationFailed = true,
        onNotificationSyncFailed: () {
          if (canWrite()) onWarning('任务已保存，提醒暂未更新');
        },
      );
      if (!ok && allowed()) {
        onWarning(preparationFailed ? '日期未保存，请重试' : '保存冲突，请重试');
      }
      return ok;
    },
  );
}

/// 日期与时刻二级面板：日期/时间段分段 + 月历 + 时间/提醒/重复三行 + 确认/清除。
Future<void> _showTaskDatePanel(
  BuildContext context, {
  required Task? task,
  required DateTime initialDate,
  required DateTime logicalToday,
  required String? initialTime,
  required String? initialEndTime,
  required String Function() readReminderSummary,
  required String Function() readReminderMode,
  required int? Function() readReminderLeadMinutes,
  required String? Function() readReminderFixedTime,
  required Future<void> Function(ReminderOverrideSelection picked)
  onReminderPicked,
  required String? Function() readRepeat,
  required VoidCallback onOpenRepeat,
  required VoidCallback onClearRepeat,
  required Future<bool> Function(
    DateTime? date,
    String? start,
    String? end,
    bool startEdited,
    bool endEdited,
    bool Function() inRoute,
  )
  onApplyDate,
}) {
  final theme = Theme.of(context);
  var pick = initialDate;
  var visibleMonth = DateTime(pick.year, pick.month);
  String? time = initialTime;
  String? endTime = initialEndTime;
  var pickedDate = false;
  var startEdited = false;
  var endEdited = false;
  var saving = false;
  var interrupted = false;

  return AppCenterDialog.showBuilder<void>(
    context,
    builder: (_) => StatefulBuilder(
      builder: (ctx, setSheet) {
        final repeat = readRepeat();
        final route = ModalRoute.of(ctx);
        bool inRoute() => ctx.mounted && route?.isCurrent == true;
        // 保存期间即使已回到这张日期窗，之前被打断的操作也不能恢复写入。
        if (saving && !inRoute()) interrupted = true;
        final previewEnd = task == null
            ? TaskSheetActions.editedEnd(
                TaskSheetActions.combineDraft(pick, time),
                TaskSheetActions.combineDraftEnd(pick, endTime),
              )
            : TaskSheetActions.manualSchedule(
                task,
                pick,
                time,
                endTime,
                startEdited: startEdited,
                endEdited: endEdited,
              )?.end;
        final endLabel = TaskSheetActions.endLabel(pick, previewEnd?.toLocal());
        void setStart(String? value) {
          time = value;
          startEdited = value != initialTime;
        }

        void setEnd(String? value) {
          endTime = value;
          endEdited = value != initialEndTime;
        }

        Future<void> save({bool clear = false}) async {
          if (!inRoute() || saving) return;
          if (!clear && !pickedDate && !startEdited && !endEdited) {
            Navigator.of(ctx).pop();
            return;
          }
          setSheet(() {
            interrupted = false;
            saving = true;
          });
          var ok = false;
          try {
            ok = await onApplyDate(
              clear ? null : pick,
              clear ? null : time,
              clear ? null : endTime,
              startEdited,
              endEdited,
              () => !interrupted && inRoute(),
            );
          } finally {
            if (ctx.mounted) {
              if (!ok && route?.isActive == true) {
                setSheet(() => saving = false);
              } else if (ok && route?.isCurrent == true) {
                Navigator.of(ctx).pop();
              } else if (ok && route != null && route.isActive) {
                // 已保存时只移除被新页面遮住的日期窗，保留当前页面。
                route.navigator!.removeRoute(route);
              }
            }
          }
        }

        final body = AppCenterDialog(
          maxHeightFraction: AppCenterDialog.heightTall,
          actions: AppDialogActions(
            confirmLabel: '确认',
            confirmKey: const ValueKey('task_date_save'),
            confirmLoading: saving,
            onConfirm: saving ? null : save,
            onCancel: () => Navigator.pop(ctx),
            cancelEnabled: !saving,
            clearLabel: '清除日期与时间',
            onClear: () => save(clear: true),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _MonthCalendar(
                theme: theme,
                pick: pick,
                logicalToday: logicalToday,
                visibleMonth: visibleMonth,
                onPick: (day) => setSheet(() {
                  pick = day;
                  pickedDate = true;
                }),
                onBrowse: (month) => setSheet(() => visibleMonth = month),
              ),
              const SizedBox(height: AppSpacing.md),
              TaskDateFieldRow(
                keySuffix: 'time',
                icon: AppIcons.clock,
                label: '时间',
                value: _timeFieldSummary(time, endLabel),
                onTap: () async {
                  final result = await showTaskTimeRangePicker(
                    ctx,
                    time,
                    endTime,
                  );
                  if (result == null || !inRoute()) return;
                  setSheet(() {
                    setStart(result.$1);
                    setEnd(result.$2);
                  });
                },
                onClear: (time == null && endTime == null)
                    ? null
                    : () => setSheet(() {
                        setStart(null);
                        setEnd(null);
                      }),
              ),
              TaskDateFieldRow(
                keySuffix: 'reminder',
                icon: AppIcons.bellRing,
                label: '提醒',
                value: readReminderSummary(),
                onTap: () async {
                  final picked = await showTaskReminderOverrideSheet(
                    ctx,
                    currentMode: readReminderMode(),
                    currentLeadMinutes: readReminderLeadMinutes(),
                    currentFixedTime: readReminderFixedTime(),
                    fallbackTime: time,
                  );
                  if (picked == null) return;
                  await onReminderPicked(picked);
                  if (ctx.mounted) setSheet(() {});
                },
              ),
              TaskDateFieldRow(
                keySuffix: 'repeat',
                icon: AppIcons.repeat,
                label: '重复',
                value: (repeat == null || repeat.isEmpty)
                    ? '无'
                    : (Recurrence.tryParse(repeat)?.displayLabel ?? '自定义'),
                onTap: () {
                  Navigator.pop(ctx);
                  onOpenRepeat();
                },
                onClear: (repeat == null || repeat.isEmpty)
                    ? null
                    : onClearRepeat,
              ),
            ],
          ),
        );
        return PopScope<void>(
          canPop: !saving,
          child: IgnorePointer(ignoring: saving, child: body),
        );
      },
    ),
  );
}

class _MonthCalendar extends StatelessWidget {
  const _MonthCalendar({
    required this.theme,
    required this.pick,
    required this.logicalToday,
    required this.visibleMonth,
    required this.onPick,
    required this.onBrowse,
  });

  final ThemeData theme;
  final DateTime pick;
  final DateTime logicalToday;
  final DateTime visibleMonth;
  final ValueChanged<DateTime> onPick;
  final ValueChanged<DateTime> onBrowse;

  @override
  Widget build(BuildContext context) {
    final first = visibleMonth;
    final offset = first.weekday % 7;
    final days = DateTime(first.year, first.month + 1, 0).day;
    return Column(
      children: [
        Row(
          children: [
            IconButton(
              visualDensity: VisualDensity.compact,
              tooltip: '上个月',
              onPressed: () => onBrowse(DateTime(first.year, first.month - 1)),
              icon: const Icon(
                AppIcons.chevronLeft,
                size: _kCalendarNavIconSize,
              ),
            ),
            Expanded(
              child: Center(
                child: Text(
                  '${first.year}年${first.month}月',
                  style: theme.textTheme.titleSmall,
                ),
              ),
            ),
            IconButton(
              visualDensity: VisualDensity.compact,
              tooltip: '下个月',
              onPressed: () => onBrowse(DateTime(first.year, first.month + 1)),
              icon: const Icon(
                AppIcons.chevronRight,
                size: _kCalendarNavIconSize,
              ),
            ),
          ],
        ),
        const SizedBox(height: AppSpacing.xs),
        Row(
          children: [
            for (final w in ['日', '一', '二', '三', '四', '五', '六'])
              Expanded(
                child: Center(
                  child: Text(
                    w,
                    style: theme.textTheme.labelSmall?.copyWith(
                      fontSize: SymNexTypography.uiSmall,
                    ),
                  ),
                ),
              ),
          ],
        ),
        for (var week = 0; week < (offset + days + 6) ~/ 7; week++)
          Row(
            children: [
              for (var i = 0; i < 7; i++)
                Expanded(
                  child: Builder(
                    builder: (ctx) {
                      final dayIdx = week * 7 + i - offset + 1;
                      if (dayIdx < 1 || dayIdx > days) {
                        return const SizedBox(height: _kCalendarDayCellHeight);
                      }
                      final d = DateTime(first.year, first.month, dayIdx);
                      final isToday = isLogicalToday(d, logicalToday);
                      final isSel =
                          d.year == pick.year &&
                          d.month == pick.month &&
                          d.day == pick.day;
                      return InkWell(
                        key: ValueKey(('task_date_day', d)),
                        onTap: () => onPick(d),
                        child: Container(
                          height: _kCalendarDayCellHeight,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: isSel
                                ? theme.colorScheme.primary
                                : Colors.transparent,
                          ),
                          child: Text(
                            '$dayIdx',
                            style: theme.textTheme.bodySmall?.copyWith(
                              fontSize: SymNexTypography.uiSmall,
                              color: isSel
                                  ? theme.colorScheme.onPrimary
                                  : isToday
                                  ? ctx.tokenColors.primaryText
                                  : null,
                              fontWeight: isToday || isSel
                                  ? FontWeight.w600
                                  : null,
                              fontFamily: SymNexTypography.fontFamilySans,
                              fontFamilyFallback:
                                  SymNexTypography.fontFamilyFallback,
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
            ],
          ),
      ],
    );
  }
}

String _timeFieldSummary(String? start, String? end) {
  if (start == null) return '全天';
  if (end == null) return start;
  return '$start–$end';
}
