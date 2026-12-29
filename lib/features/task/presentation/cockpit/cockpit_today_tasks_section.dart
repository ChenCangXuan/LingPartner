/// 掌控驾驶舱第四段：今日待办、定时例行任务与本机自动触发规则卡片。
library;

import 'package:flutter/material.dart';

import '../../../../business/logical_day.dart';
import '../../../../business/task_time.dart' show isTaskDateOverdue;
import '../../../../core/extensions/context_extension.dart';
import '../../../../core/theme/app_radius.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/compact_task_card_tokens.dart';
import '../../../../core/theme/partner_theme.dart';
import '../../../../core/theme/partner_token_colors.dart';
import '../../../../core/theme/partner_typography.dart';
import '../../../../data/database/task_database.dart';
import '../../../../data/db/databases.dart' show RoutineRow;
import '../../../../observe/automation/automation_rule_store.dart';
import '../../../../ui/partner/partner_context_anchor.dart';
import '../../../../widgets/common/app_card.dart';
import '../../../../widgets/common/app_empty_state.dart';
import '../../../../widgets/common/app_info_pill.dart';
import '../../../../widgets/common/app_tap_target.dart';
import './cockpit_shared_widgets.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

const int _kMaxTodayTasksShown = 6;

/// 构建第四段「今日排期与自动化」卡片列表（直接展平进主 ListView）。
List<Widget> buildCockpitScheduleAndAutomationCards({
  required List<Task> todayTasks,
  required List<RoutineRow> routines,
  required List<AutomationRule> rules,
  required DateTime now,
  required VoidCallback onSwitchToChecklist,
  required void Function(Task task) onToggleTodayTask,
  required void Function(Task task) onOpenTodayTask,
  required void Function(PartnerContextAnchor anchor) onAskPartner,
}) {
  if (todayTasks.isEmpty && routines.isEmpty && rules.isEmpty) {
    return <Widget>[
      AppCard(
        key: const ValueKey<String>('cockpit_schedule_empty_card'),
        inset: AppCardInset.none,
        selection: AppCardSelection.paper,
        child: AppEmptyState(
          size: EmptyStateSize.inline,
          showIcon: false,
          title: '今天暂无到期安排，也没有开启中的自动规则。',
        ),
      ),
    ];
  }

  final List<Widget> cards = <Widget>[];
  if (todayTasks.isNotEmpty) {
    cards.add(
      CockpitTodayTasksCard(
        tasks: todayTasks,
        now: now,
        onSwitchToChecklist: onSwitchToChecklist,
        onToggleTask: onToggleTodayTask,
        onOpenTask: onOpenTodayTask,
        onAskPartner: onAskPartner,
      ),
    );
  }
  if (routines.isNotEmpty) {
    if (cards.isNotEmpty) {
      cards.add(const SizedBox(height: CockpitCardTokens.cardGap));
    }
    cards.add(
      CockpitRoutinesCard(
        routines: routines,
        now: now,
        onAskPartner: onAskPartner,
      ),
    );
  }
  if (rules.isNotEmpty) {
    if (cards.isNotEmpty) {
      cards.add(const SizedBox(height: CockpitCardTokens.cardGap));
    }
    cards.add(
      CockpitAutomationRulesCard(rules: rules, onAskPartner: onAskPartner),
    );
  }
  return cards;
}

/// 今日待办分组卡片。
class CockpitTodayTasksCard extends StatelessWidget {
  const CockpitTodayTasksCard({
    super.key,
    required this.tasks,
    required this.now,
    required this.onSwitchToChecklist,
    required this.onToggleTask,
    required this.onOpenTask,
    required this.onAskPartner,
  });

  final List<Task> tasks;
  final DateTime now;
  final VoidCallback onSwitchToChecklist;
  final void Function(Task task) onToggleTask;
  final void Function(Task task) onOpenTask;
  final void Function(PartnerContextAnchor anchor) onAskPartner;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final List<Task> visible = tasks.take(_kMaxTodayTasksShown).toList();
    final int overflow = tasks.length - visible.length;

    return AppCard(
      key: const ValueKey<String>('cockpit_today_tasks_card'),
      inset: AppCardInset.none,
      selection: AppCardSelection.paper,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          CockpitGroupedCardHeader(
            icon: AppIcons.listChecks,
            title: '今日待办',
            count: tasks.length,
          ),
          for (int i = 0; i < visible.length; i++) ...<Widget>[
            _CockpitTodayTaskRow(
              task: visible[i],
              now: now,
              onToggle: () => onToggleTask(visible[i]),
              onOpen: () => onOpenTask(visible[i]),
              onAskPartner: onAskPartner,
            ),
            if (i < visible.length - 1)
              Divider(
                height: AppSpacing.hairline,
                thickness: AppSpacing.dividerWidth,
                indent: AppSpacing.md,
                endIndent: AppSpacing.md,
                color: tokens.dividerSubtle,
              ),
          ],
          if (overflow > 0) ...<Widget>[
            Divider(
              height: AppSpacing.hairline,
              thickness: AppSpacing.dividerWidth,
              indent: AppSpacing.md,
              endIndent: AppSpacing.md,
              color: tokens.dividerSubtle,
            ),
            Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.xs,
                vertical: AppSpacing.sm,
              ),
              child: Align(
                alignment: Alignment.centerRight,
                child: CockpitMinimalTextLink(
                  label: '在清单查看其余 $overflow 项',
                  onTap: onSwitchToChecklist,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _CockpitTodayTaskRow extends StatelessWidget {
  const _CockpitTodayTaskRow({
    required this.task,
    required this.now,
    required this.onToggle,
    required this.onOpen,
    required this.onAskPartner,
  });

  final Task task;
  final DateTime now;
  final VoidCallback onToggle;
  final VoidCallback onOpen;
  final void Function(PartnerContextAnchor anchor) onAskPartner;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final bool isHigh = task.priority == 'high';
    final String? timeHint = _formatTaskTimeHint(task, now);
    final bool isOverdue = _isTaskOverdue(task, now);
    final String titleText = task.title.trim().isEmpty
        ? '未命名任务'
        : task.title.trim();

    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.xs,
        vertical: AppSpacing.sm,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          AppTapTarget(
            key: ValueKey<String>('cockpit_today_task_toggle_${task.id}'),
            borderRadius: AppRadius.borderFull,
            onTap: onToggle,
            child: Padding(
              padding: const EdgeInsets.all(AppSpacing.xs),
              child: Container(
                width: TaskCardTokens.checkboxSize,
                height: TaskCardTokens.checkboxSize,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: isHigh
                        ? tokens.accent
                        : tokens.textTertiary.withValues(alpha: 0.7),
                    width: PartnerTheme.borderWidthMedium,
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: AppSpacing.xs),
          Expanded(
            child: AppTapTarget(
              key: ValueKey<String>('cockpit_today_task_open_${task.id}'),
              borderRadius: BorderRadius.circular(context.shape.listItemRadius),
              onTap: onOpen,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: AppSpacing.half),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      titleText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: PartnerTypography.cardTitle(
                        tokens,
                        size: PartnerTypography.bodyMedium,
                        weight: FontWeight.w500,
                      ),
                    ),
                    if (timeHint != null) ...<Widget>[
                      const SizedBox(height: AppSpacing.xs),
                      Text(
                        timeHint,
                        style: PartnerTypography.monoNum(
                          isOverdue ? tokens.statusError : tokens.textSecondary,
                          size: PartnerTypography.caption,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(width: AppSpacing.xs),
          CockpitAskPartnerAction(
            key: ValueKey<String>('cockpit_today_task_ask_${task.id}'),
            onTap: () => onAskPartner(
              PartnerContextAnchor(
                kind: PartnerContextAnchorKind.task,
                targetId: '${task.id}',
                badgeLabel: '任务',
                title: titleText,
                subtitle: timeHint,
                fallbackSnapshot: task.content.trim().isEmpty
                    ? null
                    : task.content.trim(),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 定时例行任务分组卡片。
class CockpitRoutinesCard extends StatelessWidget {
  const CockpitRoutinesCard({
    super.key,
    required this.routines,
    required this.now,
    required this.onAskPartner,
  });

  final List<RoutineRow> routines;
  final DateTime now;
  final void Function(PartnerContextAnchor anchor) onAskPartner;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return AppCard(
      key: const ValueKey<String>('cockpit_routines_card'),
      inset: AppCardInset.none,
      selection: AppCardSelection.paper,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          CockpitGroupedCardHeader(
            icon: AppIcons.repeat,
            title: '定时例行任务',
            count: routines.length,
          ),
          for (int i = 0; i < routines.length; i++) ...<Widget>[
            _buildRoutineRow(context, routines[i]),
            if (i < routines.length - 1)
              Divider(
                height: AppSpacing.hairline,
                thickness: AppSpacing.dividerWidth,
                indent: AppSpacing.md,
                endIndent: AppSpacing.md,
                color: tokens.dividerSubtle,
              ),
          ],
        ],
      ),
    );
  }

  Widget _buildRoutineRow(BuildContext context, RoutineRow routine) {
    final PartnerTokenColors tokens = context.tokenColors;
    final String nextLabel = _formatRoutineNextTime(
      routine.nextOccurrenceUtc,
      now,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.xs,
        vertical: AppSpacing.sm,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  routine.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: PartnerTypography.cardTitle(
                    tokens,
                    size: PartnerTypography.bodyMedium,
                    weight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: AppSpacing.xs),
                Text(
                  nextLabel,
                  style: PartnerTypography.monoNum(
                    tokens.textSecondary,
                    size: PartnerTypography.caption,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          CockpitAskPartnerAction(
            key: ValueKey<String>('cockpit_routine_ask_${routine.id}'),
            onTap: () => onAskPartner(
              PartnerContextAnchor(
                kind: PartnerContextAnchorKind.automationRule,
                targetId: routine.id,
                badgeLabel: '例行任务',
                title: routine.title,
                subtitle: nextLabel,
                fallbackSnapshot: routine.prompt.trim().isEmpty
                    ? null
                    : routine.prompt.trim(),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 本机自动触发规则分组卡片。
class CockpitAutomationRulesCard extends StatelessWidget {
  const CockpitAutomationRulesCard({
    super.key,
    required this.rules,
    required this.onAskPartner,
  });

  final List<AutomationRule> rules;
  final void Function(PartnerContextAnchor anchor) onAskPartner;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return AppCard(
      key: const ValueKey<String>('cockpit_automation_rules_card'),
      inset: AppCardInset.none,
      selection: AppCardSelection.paper,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          CockpitGroupedCardHeader(
            icon: AppIcons.zap,
            title: '本机自动触发规则',
            count: rules.length,
          ),
          for (int i = 0; i < rules.length; i++) ...<Widget>[
            _buildAutomationRuleRow(context, rules[i]),
            if (i < rules.length - 1)
              Divider(
                height: AppSpacing.hairline,
                thickness: AppSpacing.dividerWidth,
                indent: AppSpacing.md,
                endIndent: AppSpacing.md,
                color: tokens.dividerSubtle,
              ),
          ],
        ],
      ),
    );
  }

  Widget _buildAutomationRuleRow(BuildContext context, AutomationRule rule) {
    final PartnerTokenColors tokens = context.tokenColors;
    final String subtitle = _automationRuleSubtitle(rule);

    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.xs,
        vertical: AppSpacing.sm,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  rule.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: PartnerTypography.cardTitle(
                    tokens,
                    size: PartnerTypography.bodyMedium,
                    weight: FontWeight.w500,
                  ),
                ),
                const SizedBox(height: AppSpacing.xs),
                Wrap(
                  spacing: AppSpacing.xs,
                  runSpacing: AppSpacing.xs,
                  children: <Widget>[
                    AppInfoPill(
                      label: _triggerKindLabel(rule.triggerKind),
                      tone: AppInfoPillTone.secondary,
                    ),
                    AppInfoPill(
                      label: _trackKindLabel(rule.trackKind),
                      tone: AppInfoPillTone.tertiary,
                    ),
                    if (rule.window != null)
                      AppInfoPill(
                        icon: AppIcons.clock,
                        label:
                            '${rule.window!.startTime}-${rule.window!.endTime}',
                        tone: AppInfoPillTone.tertiary,
                      ),
                    if (rule.fireCount > 0)
                      AppInfoPill(
                        label: '已触发 ${rule.fireCount} 次',
                        tone: AppInfoPillTone.primary,
                      ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          CockpitAskPartnerAction(
            key: ValueKey<String>('cockpit_automation_ask_${rule.ruleId}'),
            onTap: () => onAskPartner(
              PartnerContextAnchor(
                kind: PartnerContextAnchorKind.automationRule,
                targetId: rule.ruleId,
                badgeLabel: '自动规则',
                title: rule.name,
                subtitle: subtitle,
                fallbackSnapshot: _automationRuleFallback(rule),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

String _triggerKindLabel(String kind) => switch (kind) {
  AutomationTriggerKinds.bluetooth => '蓝牙触发',
  AutomationTriggerKinds.wifi => '无线网络触发',
  AutomationTriggerKinds.charging => '充电触发',
  AutomationTriggerKinds.battery => '电量触发',
  AutomationTriggerKinds.screen => '屏幕触发',
  AutomationTriggerKinds.audio => '音频触发',
  AutomationTriggerKinds.appForeground => '打开应用触发',
  AutomationTriggerKinds.notification => '收到通知触发',
  AutomationTriggerKinds.sms => '收到短信触发',
  _ => '事件触发',
};

String _trackKindLabel(String kind) => switch (kind) {
  AutomationTrackKinds.fastShell => '快速执行',
  AutomationTrackKinds.smartWorker => '智能处理',
  _ => '自动执行',
};

String _automationRuleSubtitle(AutomationRule rule) {
  final List<String> parts = <String>[
    _triggerKindLabel(rule.triggerKind),
    _trackKindLabel(rule.trackKind),
  ];
  if (rule.window != null) {
    parts.add('${rule.window!.startTime}-${rule.window!.endTime}');
  }
  if (rule.fireCount > 0) {
    parts.add('已触发 ${rule.fireCount} 次');
  }
  return parts.join(' · ');
}

String _automationRuleFallback(AutomationRule rule) {
  final StringBuffer sb = StringBuffer()
    ..writeln('触发条件：${_triggerKindLabel(rule.triggerKind)}')
    ..writeln('执行方式：${_trackKindLabel(rule.trackKind)}')
    ..writeln('冷却间隔：${rule.cooldownSeconds} 秒');
  if (rule.window != null) {
    sb.writeln('生效时段：${rule.window!.startTime} 至 ${rule.window!.endTime}');
  }
  return sb.toString().trimRight();
}

bool _isTaskOverdue(Task task, DateTime now) {
  final DateTime? target = task.plannedStart ?? task.plannedEnd;
  return isTaskDateOverdue(target, status: task.status, now: now);
}

String? _formatTaskTimeHint(Task task, DateTime now) {
  final DateTime? target = task.plannedStart ?? task.plannedEnd;
  if (target == null) return null;
  final DateTime local = target.toLocal();
  final bool isAllDay = local.hour == 0 && local.minute == 0;
  final String hhmm =
      '${local.hour.toString().padLeft(2, '0')}:'
      '${local.minute.toString().padLeft(2, '0')}';
  if (_isTaskOverdue(task, now)) {
    return isAllDay
        ? '已逾期 · ${local.month}/${local.day}'
        : '已逾期 · ${local.month}/${local.day} $hhmm';
  }
  if (isAllDay) {
    return '今天全天';
  }
  final DateTime today = LogicalDay.logicalTodayAt(now);
  final DateTime day = LogicalDay.calendarDateOf(local);
  if (day == today) return '今天 $hhmm';
  return '${local.month}/${local.day} $hhmm';
}

String _formatRoutineNextTime(String isoUtc, DateTime now) {
  final DateTime? parsed = DateTime.tryParse(isoUtc)?.toLocal();
  if (parsed == null) return '定时自动执行';
  final DateTime today = LogicalDay.calendarDateOf(now);
  final DateTime day = LogicalDay.calendarDateOf(parsed);
  final String hhmm =
      '${parsed.hour.toString().padLeft(2, '0')}:'
      '${parsed.minute.toString().padLeft(2, '0')}';
  if (day == today) return '今天 $hhmm';
  if (day == today.add(const Duration(days: 1))) return '明天 $hhmm';
  return '${parsed.month}/${parsed.day} $hhmm';
}
