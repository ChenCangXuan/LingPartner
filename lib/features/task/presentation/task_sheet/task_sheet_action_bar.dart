import 'package:flutter/material.dart';

import '../../../../compat/symnex_names.dart';
import '../../../../core/extensions/context_extension.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/semantic_colors.dart';
import '../../../../core/theme/smooth_corner.dart';
import '../../../../core/theme/task_sheet_tokens.dart';
import '../../../../devtest/legacy_task_keys.dart';
import '../../../../widgets/common/app_button.dart';
import './task_sheet_actions.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

import '../../../../widgets/common/task_completion_mark.dart';

/// 无框输入装饰：清空主题输入框的填充与四态描边。
InputDecoration taskSheetNoFrameDecoration(String hint) {
  return InputDecoration(
    hintText: hint,
    border: InputBorder.none,
    enabledBorder: InputBorder.none,
    focusedBorder: InputBorder.none,
    errorBorder: InputBorder.none,
    focusedErrorBorder: InputBorder.none,
    disabledBorder: InputBorder.none,
    filled: false,
    isDense: true,
    contentPadding: EdgeInsets.zero,
  );
}

/// 时间保持紧凑；独立的旗标只改变优先级。
class TaskSheetActionBarRow extends StatelessWidget {
  const TaskSheetActionBarRow({
    super.key,
    required this.priority,
    required this.date,
    required this.startTime,
    required this.endTime,
    this.endDayLabel,
    required this.duration,
    required this.repeat,
    required this.isOverdue,
    required this.timeBlockText,
    required this.onOpenDate,
    required this.onTogglePriority,
  });

  final String priority;
  final DateTime? date;
  final String? startTime;
  final String? endTime;
  final String? endDayLabel;
  final String duration;
  final String? repeat;
  final bool isOverdue;
  final String timeBlockText;
  final VoidCallback onOpenDate;
  final VoidCallback onTogglePriority;

  @override
  Widget build(BuildContext context) {
    final high = priority == 'high';
    final priorityLabel = high ? '高' : '常规';
    final color = high
        ? SemanticColors.errorOf(context)
        : context.tokenColors.textSecondary;
    return Row(
      children: [
        Expanded(
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: _TimeActionBar(
              date: date,
              startTime: startTime,
              endTime: endTime,
              endDayLabel: endDayLabel,
              duration: duration,
              repeat: repeat,
              isOverdue: isOverdue,
              timeBlockText: timeBlockText,
              onTap: onOpenDate,
            ),
          ),
        ),
        const SizedBox(width: AppSpacing.sm),
        Semantics(
          button: true,
          label: '优先级$priorityLabel',
          child: InkWell(
            key: const ValueKey(
              '${LegacyTaskKeys.taskSheetPillPrefix}priority',
            ),
            onTap: onTogglePriority,
            borderRadius: BorderRadius.circular(context.shape.radiusMd),
            child: SizedBox.square(
              dimension: TaskSheetTokens.touch,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    high ? AppIcons.flagBold : AppIcons.flag,
                    size: TaskSheetTokens.actionBarIconSize,
                    color: color,
                  ),
                  const SizedBox(width: AppSpacing.xs),
                  Text(
                    priorityLabel,
                    style: Theme.of(context).textTheme.labelMedium
                        ?.copyWith(color: color, fontWeight: FontWeight.w500),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// 标题可持续编辑，状态与关闭分别留在固定栏的两端。
class TaskSheetStatus extends StatelessWidget {
  const TaskSheetStatus({super.key, required this.status, required this.onTap});

  final String? status;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final done = status == 'completed';
    final dropped = status == 'dropped';
    final color = done
        ? SemanticColors.statusSuccessOf(context)
        : context.tokenColors.textSecondary;
    final label = Text(
      status == null
          ? '新建任务'
          : done
          ? '已完成'
          : dropped
          ? '已放弃'
          : '待完成',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: theme.textTheme.labelLarge?.copyWith(
        fontWeight: FontWeight.w500,
        color: color,
      ),
    );
    if (status == null) {
      return Padding(
        padding: const EdgeInsetsDirectional.only(start: AppSpacing.s2_5),
        child: label,
      );
    }
    return Semantics(
      button: true,
      toggled: done,
      label: done ? '标记为未完成' : '标记为完成',
      child: InkWell(
        key: const ValueKey(LegacyTaskKeys.taskSheetDoneToggle),
        onTap: onTap,
        borderRadius: BorderRadius.circular(context.shape.radiusMd),
        child: Container(
          constraints: const BoxConstraints(minHeight: TaskSheetTokens.touch),
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.s2_5),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              TaskCompletionMark(
                checked: done,
                outline: color,
                fill: color,
                foreground: theme.colorScheme.surface,
              ),
              const SizedBox(width: AppSpacing.sm),
              Flexible(child: label),
            ],
          ),
        ),
      ),
    );
  }
}

class _TimeActionBar extends StatelessWidget {
  const _TimeActionBar({
    required this.date,
    required this.startTime,
    required this.endTime,
    required this.endDayLabel,
    required this.duration,
    required this.repeat,
    required this.isOverdue,
    required this.timeBlockText,
    required this.onTap,
  });

  final DateTime? date;
  final String? startTime;
  final String? endTime;
  final String? endDayLabel;
  final String duration;
  final String? repeat;
  final bool isOverdue;
  final String timeBlockText;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final hasDate = date != null;
    final fg = isOverdue
        ? SemanticColors.errorOf(context)
        : (hasDate ? tokens.textPrimary : tokens.textTertiary);
    final secondary = Theme.of(context).textTheme.bodyMedium?.copyWith(
      fontSize: SymNexTypography.uiBase,
      height: AppSpacing.textLineHeightCompact,
      color: tokens.textSecondary,
    );
    final period = Wrap(
      spacing: TaskSheetTokens.actionBarGap,
      runSpacing: AppSpacing.xs,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Text(
          hasDate ? TaskSheetActions.formatMonthDay(date!) : '为任务安排时间',
          style: secondary?.copyWith(
            fontWeight: hasDate ? FontWeight.w600 : FontWeight.w400,
            color: fg,
          ),
        ),
        if (hasDate)
          Text(TaskSheetActions.weekdayLabel(date!), style: secondary),
        if (hasDate && startTime != null)
          Text(
            endTime == null || (endDayLabel == null && endTime == startTime)
                ? startTime!
                : "$startTime–${endDayLabel ?? ''}$endTime",
            style: secondary,
          ),
        if (hasDate && duration.isNotEmpty)
          Text(
            duration,
            style: secondary?.copyWith(fontSize: SymNexTypography.uiSmall),
          ),
        if (repeat != null && repeat!.isNotEmpty)
          Icon(
            AppIcons.repeat,
            size: TaskSheetTokens.actionBarIconSize,
            semanticLabel: '重复任务',
            color: tokens.textSecondary,
          ),
      ],
    );

    return Semantics(
      button: true,
      label: hasDate ? '时间：$timeBlockText' : '添加日期与时间',
      child: InkWell(
        key: const ValueKey('${LegacyTaskKeys.taskSheetPillPrefix}schedule'),
        customBorder: SmoothRectangleBorder(
          borderRadius: BorderRadius.circular(context.shape.radiusMd),
        ),
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: TaskSheetTokens.touch),
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            widthFactor: 1,
            heightFactor: 1,
            child: Container(
              constraints: const BoxConstraints(
                minHeight: TaskSheetTokens.actionBarChipHeight,
              ),
              padding: const EdgeInsets.symmetric(
                horizontal: TaskSheetTokens.actionBarPadH,
                vertical: AppSpacing.xs,
              ),
              decoration: smoothDecoration(
                color: tokens.surfaceSunken,
                borderRadius: BorderRadius.circular(context.shape.radiusMd),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    isOverdue
                        ? AppIcons.calendarOff
                        : hasDate
                        ? AppIcons.calendar
                        : AppIcons.calendarPlus,
                    size: TaskSheetTokens.actionBarIconSize,
                    color: fg,
                  ),
                  const SizedBox(width: TaskSheetTokens.actionBarGap),
                  Flexible(child: period),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 底部操作行：**工具簇（左）+ 确认/更多（右）**。
class TaskSheetFooterBar extends StatelessWidget {
  const TaskSheetFooterBar({
    super.key,
    required this.isNew,
    required this.isFull,
    required this.canUndo,
    required this.canRedo,
    required this.onOpenAttachments,
    required this.onUndo,
    required this.onRedo,
    required this.onCreateDraft,
    required this.onAskPartner,
    this.onHandoff,
    required this.onOpenMore,
  });

  final bool isNew;
  final bool isFull;
  final bool canUndo;
  final bool canRedo;
  final VoidCallback onOpenAttachments;
  final VoidCallback onUndo;
  final VoidCallback onRedo;
  final VoidCallback onCreateDraft;
  final VoidCallback onAskPartner;
  final VoidCallback? onHandoff;
  final VoidCallback onOpenMore;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.s1_5,
        AppSpacing.xs,
        AppSpacing.md,
        AppSpacing.xs,
      ),
      child: OverflowBar(
        alignment: MainAxisAlignment.spaceBetween,
        overflowAlignment: OverflowBarAlignment.end,
        children: [
          Wrap(
            children: [
              _footerIcon(
                icon: AppIcons.paperclip,
                tooltip: '附件',
                automationKey: '${LegacyTaskKeys.taskSheetIconPrefix}attach',
                onPressed: onOpenAttachments,
              ),
              if (isFull) ...[
                _footerIcon(
                  icon: AppIcons.undo,
                  tooltip: '撤销',
                  automationKey: '${LegacyTaskKeys.taskSheetIconPrefix}undo',
                  onPressed: canUndo ? onUndo : null,
                ),
                _footerIcon(
                  icon: AppIcons.redo,
                  tooltip: '重做',
                  automationKey: '${LegacyTaskKeys.taskSheetIconPrefix}redo',
                  onPressed: canRedo ? onRedo : null,
                ),
              ],
              if (!isNew)
                _footerIcon(
                  icon: AppIcons.more,
                  tooltip: '更多',
                  automationKey: '${LegacyTaskKeys.taskSheetIconPrefix}more',
                  onPressed: onOpenMore,
                ),
            ],
          ),
          if (isNew)
            AppButton(
              key: const ValueKey(LegacyTaskKeys.taskSheetConfirm),
              variant: AppButtonVariant.primary,
              label: '创建',
              onPressed: onCreateDraft,
            )
          else
            Wrap(
              alignment: WrapAlignment.end,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: AppSpacing.xs,
              children: [
                Tooltip(
                  message: '带着任务引用聊一聊',
                  child: AppButton(
                    key: const ValueKey<String>('task_sheet_ask_partner'),
                    variant: AppButtonVariant.neutralText,
                    icon: AppIcons.message,
                    label: '问伙伴',
                    onPressed: onAskPartner,
                  ),
                ),
                if (onHandoff != null)
                  Tooltip(
                    message: '先核对交办内容，再到对话里发送',
                    child: AppButton(
                      key: const ValueKey('task_sheet_handoff'),
                      variant: AppButtonVariant.secondary,
                      label: '交给伙伴',
                      onPressed: onHandoff,
                    ),
                  ),
              ],
            ),
        ],
      ),
    );
  }

  /// 底部行动条图标按钮唯一规格来源。
  Widget _footerIcon({
    required IconData icon,
    required String tooltip,
    required VoidCallback? onPressed,
    required String automationKey,
  }) {
    return SizedBox.square(
      dimension: TaskSheetTokens.touch,
      child: IconButton(
        key: ValueKey<String>(automationKey),
        onPressed: onPressed,
        icon: Icon(icon, size: TaskSheetTokens.toolIconSize),
        tooltip: tooltip,
      ),
    );
  }
}
