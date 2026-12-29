import 'package:flutter/material.dart';

import '../../../../devtest/legacy_task_keys.dart';
import '../../domain/task_time_compat.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/semantic_colors.dart';
import '../../../../core/theme/smooth_corner.dart';
import '../../../../data/database/task_database.dart';
import '../../domain/focus_timer.dart';
import '../../../../core/extensions/context_extension.dart';
import '../../../../compat/symnex_names.dart';
import '../../../../widgets/common/app_empty_state.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
/// 专注复盘（Phase 2）：按任务展示累计专注与计划对照。
///
/// 口径约束（handoff §四）：
/// - 只展示当前累计总量，不虚构按日历史。
/// - 有计划 startTime/endTime 时对照计划分钟与实际专注分钟；
///   无计划时明确写「未设计划时长」。
/// - 空态明确（还没专注过就说还没专注过，不显示 0 分钟充数）。
class FocusReviewSheet extends StatelessWidget {
  final Task task;

  const FocusReviewSheet({super.key, required this.task});

  /// 计划时长（分钟）：timed 任务用 start/end 时刻差；其余返回 null。
  int? get _plannedMinutes {
    final start = task.startTime;
    final end = task.endTime;
    if (start == null || end == null) return null;
    if (task.effectiveTimeMode != 'range' && task.effectiveTimeMode != 'point') {
      return null;
    }
    final s = _parseHm(start);
    final e = _parseHm(end);
    if (s == null || e == null || e <= s) return null;
    return (e - s) ~/ 60;
  }

  static int? _parseHm(String raw) {
    final parts = raw.split(':');
    if (parts.length < 2) return null;
    final h = int.tryParse(parts[0]);
    final m = int.tryParse(parts[1]);
    if (h == null || m == null) return null;
    return h * 3600 + m * 60;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final seconds = task.focusSeconds;
    final sessions = task.focusSessions;
    final planned = _plannedMinutes;
    final focusedMinutes = seconds ~/ 60;

    return Column(
      key: const ValueKey(LegacyTaskKeys.focusReviewSheet),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (seconds <= 0)
          const AppEmptyState(
            size: EmptyStateSize.section,
            icon: AppIcons.timerOff,
            title: '还没有专注记录',
            description: '在任务详情的专注入口开始一段计时，结束后会记在这里',
          )
        else ...[
          _metricRow(
            context,
            label: '累计专注',
            value: FocusTimer.formatSeconds(seconds),
            icon: AppIcons.timer,
          ),
          const SizedBox(height: AppSpacing.sm),
          _metricRow(
            context,
            label: '完成会话',
            value: '$sessions 次',
            icon: AppIcons.checkCircle,
          ),
          const SizedBox(height: AppSpacing.sm),
          if (planned != null)
            _metricRow(
              context,
              label: '计划时长',
              value: '$planned 分钟（已专注 $focusedMinutes 分钟）',
              icon: AppIcons.calendarClock,
            )
          else
            _metricRow(
              context,
              label: '计划时长',
              value: '未设计划时长',
              icon: AppIcons.minus,
              muted: true,
            ),
        ],
        const SizedBox(height: AppSpacing.md),
        Text(
          '只统计本任务的累计总量，不按日期拆分历史。',
          style: theme.textTheme.bodySmall?.copyWith(
            fontSize: SymNexTypography.uiSmall,
            color: SymNexColors.textTertiaryOf(context),
          ),
        ),
      ],
    );
  }

  Widget _metricRow(
    BuildContext context, {
    required String label,
    required String value,
    required IconData icon,
    bool muted = false,
  }) {
    final theme = Theme.of(context);
    return Row(
      children: [
        Icon(icon,
            size: 14,
            color: muted
                ? SymNexColors.textTertiaryOf(context)
                : context.tokenColors.primaryText),
        const SizedBox(width: AppSpacing.sm),
        Text(
          label,
          style: theme.textTheme.bodySmall?.copyWith(
            fontSize: SymNexTypography.uiSmall,
            color: SymNexColors.textSecondaryOf(context),
          ),
        ),
        const Spacer(),
        Flexible(
          child: Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.right,
            style: theme.textTheme.bodySmall?.copyWith(
              fontSize: SymNexTypography.uiSmall,
              fontFamily: SymNexTypography.fontFamilySans,
              color: muted
                  ? SymNexColors.textTertiaryOf(context)
                  : theme.colorScheme.onSurface,
            ),
          ),
        ),
      ],
    );
  }
}

/// 专注时长选择面板（15/25/30/60 分钟）。
class FocusDurationPicker extends StatelessWidget {
  final void Function(int minutes) onPicked;

  const FocusDurationPicker({super.key, required this.onPicked});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Wrap(
      spacing: AppSpacing.sm,
      runSpacing: AppSpacing.sm,
      children: [
        for (final minutes in FocusTimer.presetMinutes)
          Semantics(
            button: true,
            label: '$minutes 分钟',
            child: InkWell(
              key: ValueKey('${LegacyTaskKeys.focusDurationPrefix}$minutes'),
              customBorder: SmoothRectangleBorder(
                borderRadius: BorderRadius.circular(
                  context.shape.dialogInnerBlock,
                ),
              ),
              onTap: () => onPicked(minutes),
              child: Container(
                width: 72,
                padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
                decoration: smoothDecoration(
                  color: theme.colorScheme.primary.withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(
                    context.shape.dialogInnerBlock,
                  ),
                ),
                child: Column(
                  children: [
                    Text(
                      '$minutes',
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontFamily: SymNexTypography.fontFamilySans,
                        color: context.tokenColors.primaryText,
                      ),
                    ),
                    Text(
                      '分钟',
                      style: theme.textTheme.labelSmall?.copyWith(
                        fontSize: SymNexTypography.uiSmall,
                        color: SymNexColors.textTertiaryOf(context),
                      ),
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

/// 进行中的专注条（剩余时间 + 暂停/继续 + 提前结束 + 取消）。
class FocusRunningBar extends StatelessWidget {
  final FocusSession session;
  final VoidCallback onPause;
  final VoidCallback onResume;
  final VoidCallback onFinishEarly;
  final VoidCallback onCancel;

  const FocusRunningBar({
    super.key,
    required this.session,
    required this.onPause,
    required this.onResume,
    required this.onFinishEarly,
    required this.onCancel,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final remaining = session.remainingAt(DateTime.now());
    return Container(
      key: const ValueKey(LegacyTaskKeys.focusRunningBar),
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: AppSpacing.sm,
      ),
      decoration: smoothDecoration(
        color: SemanticColors.statusSuccessTintOf(context),
        borderRadius: BorderRadius.circular(context.shape.dialogInnerBlock),
      ),
      child: Row(
        children: [
          Icon(
            session.paused ? AppIcons.pause : AppIcons.timer,
            size: 16,
            color: SemanticColors.statusSuccessOf(context),
          ),
          const SizedBox(width: AppSpacing.sm),
          Text(
            FocusTimer.formatRemaining(remaining),
            style: theme.textTheme.titleSmall?.copyWith(
              fontFamily: SymNexTypography.fontFamilySans,
              color: SemanticColors.statusSuccessOf(context),
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          Text(
            session.paused ? '已暂停' : '${session.plannedMinutes} 分钟计划',
            style: theme.textTheme.labelSmall?.copyWith(
              fontSize: SymNexTypography.uiSmall,
              color: SymNexColors.textTertiaryOf(context),
            ),
          ),
          const Spacer(),
          IconButton(
            key: const ValueKey(LegacyTaskKeys.focusPauseResume),
            visualDensity: VisualDensity.compact,
            tooltip: session.paused ? '继续' : '暂停',
            onPressed: session.paused ? onResume : onPause,
            icon: Icon(
              session.paused ? AppIcons.play : AppIcons.pause,
              size: 16,
            ),
          ),
          IconButton(
            key: const ValueKey(LegacyTaskKeys.focusFinishEarly),
            visualDensity: VisualDensity.compact,
            tooltip: '提前结束并记录',
            onPressed: onFinishEarly,
            icon: const Icon(AppIcons.uncheckedSquare, size: 14),
          ),
          IconButton(
            key: const ValueKey(LegacyTaskKeys.focusCancel),
            visualDensity: VisualDensity.compact,
            tooltip: '取消（不记录）',
            onPressed: onCancel,
            icon: Icon(
              AppIcons.close,
              size: 16,
              color: SymNexColors.textTertiaryOf(context),
            ),
          ),
        ],
      ),
    );
  }
}
