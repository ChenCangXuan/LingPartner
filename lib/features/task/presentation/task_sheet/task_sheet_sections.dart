import 'package:flutter/material.dart';

import '../../../../compat/symnex_names.dart';
import '../../../../core/extensions/context_extension.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/partner_theme.dart';
import '../../../../core/theme/semantic_colors.dart';
import '../../../../core/theme/task_sheet_tokens.dart';
import '../../../../data/database/task_database.dart';
import '../../../../devtest/legacy_task_keys.dart';
import '../../domain/focus_timer.dart';
import '../../domain/task_checklist.dart';
import '../focus/focus_review_sheet.dart';
import './task_sheet_action_bar.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
import 'package:dshpartner/core/theme/smooth_corner.dart';

import '../../../../widgets/common/task_completion_mark.dart';

const double _kSubTaskLineHeight = 1.5;
const double _kParentIconSize = 14;
const double _kFocusTimerIconSize = 14;
const double _kFocusReviewIconSize = 16;

/// 页脚归属路径，清单和分组可以分别更改。
class TaskSheetOrgRow extends StatelessWidget {
  const TaskSheetOrgRow({
    super.key,
    required this.listName,
    required this.groupName,
    required this.isChild,
    required this.onTapList,
    required this.onTapChildGroup,
    required this.onTapGroup,
  });

  final String listName;
  final String groupName;
  final bool isChild;
  final VoidCallback onTapList;
  final VoidCallback onTapChildGroup;
  final VoidCallback onTapGroup;

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    Widget target({
      required String suffix,
      required IconData icon,
      required String label,
      required bool muted,
      required VoidCallback onTap,
    }) {
      return InkWell(
        key: ValueKey('${LegacyTaskKeys.taskSheetPillPrefix}$suffix'),
        borderRadius: BorderRadius.circular(context.shape.radiusMd),
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(
            minWidth: TaskSheetTokens.touch,
            minHeight: TaskSheetTokens.touch,
          ),
          padding: const EdgeInsetsDirectional.only(end: AppSpacing.sm),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: TaskSheetTokens.actionBarIconSize,
                color: colors.textTertiary,
              ),
              const SizedBox(width: AppSpacing.s1_5),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: muted ? colors.textTertiary : colors.textSecondary,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: TaskSheetTokens.gutter),
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          target(
            suffix: 'list',
            icon: AppIcons.folder,
            label: listName.isEmpty ? '未归入清单' : listName,
            muted: listName.isEmpty,
            onTap: onTapList,
          ),
          target(
            suffix: 'group',
            icon: AppIcons.chevronRight,
            label: isChild
                ? '沿用父任务分组'
                : groupName.isEmpty
                ? '未分组'
                : groupName,
            muted: isChild || groupName.isEmpty,
            onTap: isChild ? onTapChildGroup : onTapGroup,
          ),
        ],
      ),
    );
  }
}

/// 标题独占正文宽度，长标题自然换行。
class TaskSheetHeaderRow extends StatelessWidget {
  const TaskSheetHeaderRow({
    super.key,
    required this.controller,
    required this.focusNode,
    required this.onTapTitle,
    required this.onSubmitted,
    required this.onChanged,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final VoidCallback onTapTitle;
  final VoidCallback onSubmitted;
  final VoidCallback onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final title = theme.textTheme.titleLarge?.copyWith(
      fontFamily: SymNexTypography.fontFamilySans,
      fontFamilyFallback: SymNexTypography.fontFamilyFallback,
      fontSize: TaskSheetTokens.titleSize,
      fontWeight: FontWeight.w600,
      height: TaskSheetTokens.titleHeight,
      color: context.tokenColors.textPrimary,
    );
    return TextField(
      key: const ValueKey('task_sheet_title'),
      onTap: onTapTitle,
      controller: controller,
      focusNode: focusNode,
      maxLines: null,
      scrollPadding: const EdgeInsets.all(TaskSheetTokens.touch),
      keyboardType: TextInputType.multiline,
      style: title,
      decoration: taskSheetNoFrameDecoration('标题').copyWith(
        hintStyle: title?.copyWith(color: context.tokenColors.textTertiary),
        contentPadding: const EdgeInsets.symmetric(vertical: AppSpacing.s2_5),
        constraints: const BoxConstraints(minHeight: TaskSheetTokens.touch),
      ),
      textInputAction: TextInputAction.done,
      onSubmitted: (_) => onSubmitted(),
      onChanged: (_) => onChanged(),
    );
  }
}

/// 阅读与编辑共用正文排版和起笔位置。
class TaskSheetDescSection extends StatelessWidget {
  const TaskSheetDescSection({
    super.key,
    required this.text,
    required this.editing,
    required this.controller,
    required this.focusNode,
    required this.onStartEdit,
    required this.onChanged,
    required this.onFinishEdit,
  });

  final String text;
  final bool editing;
  final TextEditingController controller;
  final FocusNode focusNode;
  final VoidCallback onStartEdit;
  final VoidCallback onChanged;
  final VoidCallback onFinishEdit;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final empty = text.trim().isEmpty;
    final tokens = context.tokenColors;
    final body = theme.textTheme.bodyLarge?.copyWith(
      fontSize: SymNexTypography.uiLarge,
      height: TaskSheetTokens.bodyHeight,
      color: tokens.textPrimary,
    );
    final hint = body?.copyWith(color: tokens.textTertiary);
    const inset = EdgeInsets.symmetric(vertical: AppSpacing.md);
    if (editing) {
      return TextField(
        key: const ValueKey('task_sheet_body'),
        controller: controller,
        focusNode: focusNode,
        maxLines: null,
        minLines: 4,
        textAlignVertical: TextAlignVertical.top,
        style: body,
        decoration: taskSheetNoFrameDecoration('添加描述')
            .copyWith(hintStyle: hint, contentPadding: inset),
        onChanged: (_) => onChanged(),
        onTapOutside: (_) => onFinishEdit(),
      );
    }

    return Semantics(
      button: true,
      label: '编辑描述',
      child: InkWell(
        key: const ValueKey('${LegacyTaskKeys.taskSheetPillPrefix}desc'),
        borderRadius: BorderRadius.circular(context.shape.radiusMd),
        onTap: onStartEdit,
        child: Container(
          constraints: const BoxConstraints(minHeight: TaskSheetTokens.touch),
          padding: inset,
          child: Text(empty ? '添加描述' : text, style: empty ? hint : body),
        ),
      ),
    );
  }
}

/// 进度紧随分组标题，添加动作独占行尾。
Widget _taskProgressHeading(
  BuildContext context,
  String title,
  int done,
  int total, {
  Widget? action,
  String? summary,
}) {
  final theme = Theme.of(context).textTheme;
  final colors = context.tokenColors;
  return Row(
    children: [
      Expanded(
        child: Semantics(
          container: true,
          header: true,
          child: Text.rich(
            TextSpan(
              children: [
                TextSpan(
                  text: title,
                  style: theme.titleSmall?.copyWith(
                    color: colors.textPrimary,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                TextSpan(
                  text: summary == null ? ' $done/$total' : '  $summary',
                  style: theme.bodySmall?.copyWith(color: colors.textSecondary),
                ),
              ],
            ),
            semanticsLabel: '$title，已完成 $done 项，共 $total 项',
          ),
        ),
      ),
      ?action,
    ],
  );
}

/// 核对步骤随当前任务读取，不参与子任务计数和跳转。
List<Widget> buildTaskSheetChecklistWidgets(BuildContext context, String? raw) {
  final steps = TaskChecklist.parse(raw);
  if (steps.isEmpty) return const [];
  final theme = Theme.of(context).textTheme;
  return [
    const SizedBox(height: AppSpacing.md),
    _taskProgressHeading(
      context,
      '核对清单',
      steps.where((step) => step.d).length,
      steps.length,
      summary: steps.every((step) => step.d)
          ? '全部核对完毕'
          : '还剩 ${steps.where((step) => !step.d).length} 项',
    ),
    for (final step in steps)
      Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: Text(step.n, style: theme.bodyMedium)),
            const SizedBox(width: AppSpacing.sm),
            Text(
              step.d ? '已核对' : '待核对',
              style: theme.bodySmall?.copyWith(
                color: context.tokenColors.textSecondary,
              ),
            ),
          ],
        ),
      ),
  ];
}

List<Widget> buildTaskSheetSubTaskWidgets({
  required BuildContext context,
  required List<Task> children,
  required VoidCallback onAddChild,
  required ValueChanged<Task> onOpenChild,
}) {
  if (children.isEmpty) return const <Widget>[];
  final done = children.where((c) => c.status == 'completed').length;
  return [
    _taskProgressHeading(
      context,
      '子任务',
      done,
      children.length,
      action: SizedBox.square(
        dimension: TaskSheetTokens.touch,
        child: IconButton(
          key: const ValueKey(LegacyTaskKeys.taskSheetOrgAddChild),
          tooltip: '添加子任务',
          onPressed: onAddChild,
          icon: Icon(
            AppIcons.add,
            size: TaskSheetTokens.toolIconSize,
            color: context.tokenColors.textSecondary,
          ),
        ),
      ),
    ),
    for (final child in children)
      _SubTaskRow(child: child, onTap: () => onOpenChild(child)),
  ];
}

class _SubTaskRow extends StatelessWidget {
  const _SubTaskRow({required this.child, required this.onTap});

  final Task child;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final done = child.status == 'completed';
    final dropped = child.status == 'dropped';
    final markColor = done
        ? SemanticColors.statusSuccessOf(context)
        : dropped
        ? theme.colorScheme.outlineVariant
        : theme.colorScheme.outline;
    return Semantics(
      button: true,
      label: child.title,
      child: InkWell(
        key: ValueKey('${LegacyTaskKeys.taskSheetPillPrefix}sub_${child.id}'),
        customBorder: SmoothRectangleBorder(
          borderRadius: BorderRadius.circular(context.shape.radiusSm),
        ),
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: TaskSheetTokens.touch),
          alignment: AlignmentDirectional.centerStart,
          padding: const EdgeInsets.symmetric(vertical: AppSpacing.s2_5),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: AppSpacing.s0_75),
                child: TaskCompletionMark(
                  checked: done,
                  size: AppSpacing.lg,
                  outline: markColor,
                  fill: markColor,
                  foreground: theme.colorScheme.surface,
                ),
              ),
              const SizedBox(width: AppSpacing.md),
              Expanded(
                child: Text(
                  child.title,
                  softWrap: true,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontSize: SymNexTypography.uiBase,
                    height: _kSubTaskLineHeight,
                    decoration: done ? TextDecoration.lineThrough : null,
                    color: done || dropped
                        ? SymNexColors.textTertiaryOf(context)
                        : null,
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              Padding(
                padding: const EdgeInsets.only(top: AppSpacing.half),
                child: Icon(
                  AppIcons.chevronRight,
                  size: TaskSheetTokens.actionBarIconSize,
                  color: context.tokenColors.textTertiary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 上级任务与当前标题同屏，可点按更改归属。
class TaskSheetParentFooter extends StatelessWidget {
  const TaskSheetParentFooter({
    super.key,
    required this.label,
    required this.onTap,
  });

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    return Semantics(
      button: true,
      label: '上级任务，$label，点按更改',
      excludeSemantics: true,
      onTap: onTap,
      child: InkWell(
        key: const ValueKey('${LegacyTaskKeys.taskSheetPillPrefix}parent'),
        customBorder: SmoothRectangleBorder(
          borderRadius: BorderRadius.circular(context.shape.radiusMd),
        ),
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: TaskSheetTokens.touch),
          alignment: AlignmentDirectional.centerStart,
          padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
          child: Row(
            children: [
              Icon(
                AppIcons.cornerDownRight,
                size: _kParentIconSize,
                color: tokens.textTertiary,
              ),
              const SizedBox(width: AppSpacing.xs),
              Flexible(
                child: Text(
                  label,
                  softWrap: true,
                  style: TextStyle(
                    fontSize: SymNexTypography.uiSmall,
                    color: tokens.textTertiary,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 专注区（全屏态）：无会话时展示累计、复盘入口与时长选择；有会话时展示运行条。
class TaskSheetFocusSection extends StatelessWidget {
  const TaskSheetFocusSection({
    super.key,
    required this.session,
    required this.otherActive,
    required this.isFinished,
    required this.focusSeconds,
    required this.focusSessions,
    required this.onPause,
    required this.onResume,
    required this.onFinishEarly,
    required this.onCancel,
    required this.onStartMinutes,
    required this.onOpenReview,
  });

  final FocusSession? session;
  final bool otherActive;
  final bool isFinished;
  final int focusSeconds;
  final int focusSessions;
  final VoidCallback onPause;
  final VoidCallback onResume;
  final VoidCallback onFinishEarly;
  final VoidCallback onCancel;
  final ValueChanged<int> onStartMinutes;
  final VoidCallback onOpenReview;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      key: const ValueKey('${LegacyTaskKeys.taskSheetSectionPrefix}focus'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (session != null)
          FocusRunningBar(
            session: session!,
            onPause: onPause,
            onResume: onResume,
            onFinishEarly: onFinishEarly,
            onCancel: onCancel,
          )
        else ...[
          Row(
            key: const ValueKey(LegacyTaskKeys.taskSheetFocusEntry),
            children: [
              Icon(
                AppIcons.timer,
                size: _kFocusTimerIconSize,
                color: isFinished
                    ? SymNexColors.textTertiaryOf(context)
                    : context.tokenColors.primaryText,
              ),
              const SizedBox(width: AppSpacing.sm),
              Flexible(
                child: Text(
                  focusSeconds <= 0
                      ? '还没有专注记录'
                      : '已专注 ${FocusTimer.formatSeconds(focusSeconds)} · $focusSessions 次',
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontSize: SymNexTypography.uiSmall,
                    color: isFinished
                        ? SymNexColors.textTertiaryOf(context)
                        : SymNexColors.textSecondaryOf(context),
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              IconButton(
                key: const ValueKey(LegacyTaskKeys.focusReviewOpen),
                visualDensity: VisualDensity.standard,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(
                  minWidth: PartnerTheme.sizeTouchTarget,
                  minHeight: PartnerTheme.sizeTouchTarget,
                ),
                tooltip: '专注复盘',
                onPressed: onOpenReview,
                icon: const Icon(
                  AppIcons.barChart,
                  size: _kFocusReviewIconSize,
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.sm),
          if (isFinished)
            Text(
              '任务已完成，不能再开始新的专注（累计已保留）',
              style: theme.textTheme.bodySmall?.copyWith(
                fontSize: SymNexTypography.uiSmall,
                color: SymNexColors.textTertiaryOf(context),
              ),
            )
          else if (otherActive)
            Text(
              '已有进行中的专注，先结束它再开始新的',
              style: theme.textTheme.bodySmall?.copyWith(
                fontSize: SymNexTypography.uiSmall,
                color: SemanticColors.warningOf(context),
              ),
            )
          else
            FocusDurationPicker(onPicked: onStartMinutes),
        ],
      ],
    );
  }
}
