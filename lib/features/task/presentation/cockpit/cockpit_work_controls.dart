import 'dart:convert' show jsonEncode;

import 'package:flutter/material.dart';

import '../../../../app/runtime/app_runtime_container.dart';
import '../../../../app/settings/pages/partner_link_page.dart';
import '../../../../business/logical_day.dart';
import '../../../../core/partner/companion_profile.dart';
import '../../../../core/extensions/context_extension.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/app_icons.dart';
import '../../../../core/theme/partner_typography.dart';
import '../../../../data/database/task_database.dart';
import '../../../../widgets/common/app_button.dart';
import '../../../../worker/mission_board_aggregator.dart';
import '../../../../worker/work_query.dart';
import 'cockpit_ask_and_mission_cards.dart';
import 'cockpit_shared_widgets.dart';
import 'control_cockpit_controller.dart';

class CockpitWorkLoading extends StatelessWidget {
  const CockpitWorkLoading({super.key});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.lg),
      child: Text(
        '正在读取工作',
        style: Theme.of(context).textTheme.bodyMedium
            ?.copyWith(color: context.tokenColors.textSecondary),
      ),
    );
  }
}

class CockpitWorkUnavailable extends StatelessWidget {
  const CockpitWorkUnavailable({super.key});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.md),
      child: Text(
        '查看权限已撤回，工作内容已清空',
        style: Theme.of(context).textTheme.bodyMedium
            ?.copyWith(color: context.tokenColors.textSecondary),
      ),
    );
  }
}

class CockpitWorkFailure extends StatelessWidget {
  const CockpitWorkFailure({super.key, this.onRetry});

  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
      child: Row(
        children: [
          Expanded(
            child: Text(
              '这次没有读到工作，暂无内容可展示',
              style: Theme.of(context).textTheme.bodyMedium
                  ?.copyWith(color: context.tokenColors.textSecondary),
            ),
          ),
          if (onRetry != null)
            AppButton(
              label: '重新读取',
              variant: AppButtonVariant.ghost,
              size: AppButtonSize.small,
              onPressed: onRetry,
            ),
        ],
      ),
    );
  }
}

/// 无论工作查询是否就绪，电脑入口都在相同位置，并以文字标明去向。
class CockpitBoardHeading extends StatelessWidget {
  const CockpitBoardHeading({super.key, this.selected = true, this.onShowAll});

  final bool selected;
  final VoidCallback? onShowAll;

  @override
  Widget build(BuildContext context) {
    final title = Text(
      selected ? '全部交办' : '看全部交办',
      style: PartnerTypography.cardTitle(
        context.tokenColors,
        size: PartnerTypography.h3,
        color: selected
            ? context.tokenColors.textPrimary
            : context.tokenColors.primaryText,
      ),
    );
    return Row(
      children: [
        Expanded(
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: onShowAll == null
                ? title
                : Semantics(
                    button: true,
                    selected: selected,
                    child: InkWell(
                      key: const ValueKey('cockpit_work_filter_all'),
                      borderRadius: BorderRadius.circular(context.shape.button),
                      onTap: onShowAll,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          vertical: AppSpacing.sm,
                        ),
                        child: title,
                      ),
                    ),
                  ),
          ),
        ),
        AppButton(
          key: const ValueKey('cockpit_work_computer'),
          label: '电脑上的交办',
          icon: AppIcons.partnerComputer,
          variant: AppButtonVariant.text,
          size: AppButtonSize.small,
          onPressed: () => openComputerWork(context),
        ),
      ],
    );
  }
}

/// 工作查询的总量和筛选只面向这份快照。其他交办沿用独立的操作和计数。
class CockpitWorkSummary extends StatelessWidget {
  const CockpitWorkSummary({
    super.key,
    required this.snapshot,
    required this.scope,
    required this.onScopeChanged,
    required this.onSearch,
    this.onWorkspace,
    this.onOtherMissions,
    this.showHeading = true,
  });

  final WorkPageSnapshot snapshot;
  final WorkBoardScope scope;
  final ValueChanged<WorkBoardScope> onScopeChanged;
  final VoidCallback onSearch;
  final VoidCallback? onWorkspace;
  final VoidCallback? onOtherMissions;
  final bool showHeading;

  @override
  Widget build(BuildContext context) {
    final page = snapshot.page();
    final other = onOtherMissions == null
        ? null
        : CockpitMinimalTextLink(
            key: const ValueKey('cockpit_other_missions'),
            label: '其他交办',
            onTap: onOtherMissions!,
          );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (showHeading)
          CockpitBoardHeading(
            selected: scope == WorkBoardScope.all,
            onShowAll: () => onScopeChanged(WorkBoardScope.all),
          ),
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Expanded(
              child: Align(
                alignment: Alignment.centerLeft,
                child: page.total == 0 && other != null
                    ? other
                    : _TotalScope(
                        count: page.total,
                        selected: scope == WorkBoardScope.all,
                        onTap: () => onScopeChanged(WorkBoardScope.all),
                      ),
              ),
            ),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (snapshot.workspaces.isNotEmpty && onWorkspace != null)
                  AppButton(
                    key: const ValueKey('cockpit_work_workspace'),
                    label: '工作区',
                    icon: AppIcons.folder,
                    variant: AppButtonVariant.neutralText,
                    size: AppButtonSize.small,
                    onPressed: onWorkspace,
                  ),
                Tooltip(
                  message: '查找工作',
                  child: AppButton(
                    key: const ValueKey('cockpit_work_search'),
                    label: '搜索',
                    icon: AppIcons.search,
                    variant: AppButtonVariant.neutralText,
                    size: AppButtonSize.small,
                    onPressed: onSearch,
                  ),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: AppSpacing.xs),
        Wrap(
          spacing: AppSpacing.md,
          runSpacing: AppSpacing.xs,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (page.people > 0 || scope == WorkBoardScope.decisions)
              _MetricScope(
                key: const ValueKey('cockpit_work_filter_decisions'),
                label: '${page.people} 件等我决定',
                suffix: ' · ${page.questions} 个问题',
                selected: scope == WorkBoardScope.decisions,
                emphasized: page.people > 0,
                onTap: () => onScopeChanged(WorkBoardScope.decisions),
              ),
            if (page.riskOnly > 0 || scope == WorkBoardScope.risk)
              _MetricScope(
                key: const ValueKey('cockpit_work_filter_risk'),
                label: '${page.riskOnly} 件有风险',
                selected: scope == WorkBoardScope.risk,
                emphasized: page.riskOnly > 0,
                onTap: () => onScopeChanged(WorkBoardScope.risk),
              ),
            if (page.muted > 0) _PassiveStatus(label: '${page.muted} 件静音'),
            if (page.total > 0 && other != null) other,
            if (onWorkspace == null && snapshot.workspaces.length > 1)
              _PassiveStatus(label: '${snapshot.workspaces.length} 个工作区'),
          ],
        ),
        const SizedBox(height: AppSpacing.sm),
      ],
    );
  }
}

class _TotalScope extends StatelessWidget {
  const _TotalScope({
    required this.count,
    required this.selected,
    required this.onTap,
  });

  final int count;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    return Semantics(
      button: true,
      selected: selected,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(context.shape.button),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
          child: Text.rich(
            TextSpan(
              style: Theme.of(context).textTheme.bodyMedium
                  ?.copyWith(color: tokens.textSecondary),
              children: [
                TextSpan(
                  text: '$count',
                  style: PartnerTypography.dayNumber.copyWith(
                    fontSize: PartnerTypography.bodyMedium,
                    color: tokens.textSecondary,
                  ),
                ),
                TextSpan(
                  text: ' 件未完',
                  style: PartnerTypography.cardTitle(
                    tokens,
                    size: PartnerTypography.bodyMedium,
                    weight: FontWeight.w500,
                    color: tokens.textSecondary,
                  ),
                ),
              ],
            ),
            key: const ValueKey('cockpit_work_summary_total'),
          ),
        ),
      ),
    );
  }
}

class _MetricScope extends StatelessWidget {
  const _MetricScope({
    super.key,
    required this.label,
    required this.selected,
    required this.emphasized,
    required this.onTap,
    this.suffix,
  });

  final String label;
  final String? suffix;
  final bool selected;
  final bool emphasized;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    return Semantics(
      button: true,
      selected: selected,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(context.shape.button),
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(
                color: selected ? tokens.primaryText : Colors.transparent,
                width: AppSpacing.dividerWidth,
              ),
            ),
          ),
          child: Text.rich(
            TextSpan(
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: selected
                    ? tokens.primaryText
                    : emphasized
                    ? tokens.textPrimary
                    : tokens.textSecondary,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
              ),
              children: [
                TextSpan(text: label),
                if (suffix != null)
                  TextSpan(
                    text: suffix,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: tokens.textSecondary,
                      fontWeight: FontWeight.w400,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _PassiveStatus extends StatelessWidget {
  const _PassiveStatus({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
      child: Text(
        label,
        style: Theme.of(context).textTheme.bodyMedium
            ?.copyWith(color: context.tokenColors.textSecondary),
      ),
    );
  }
}

class CockpitSwipeReadBar extends StatelessWidget {
  const CockpitSwipeReadBar({
    super.key,
    required this.count,
    required this.failures,
    required this.committing,
    required this.onUndo,
  });

  final int count;
  final int failures;
  final bool committing;
  final VoidCallback onUndo;

  @override
  Widget build(BuildContext context) {
    final text = [
      if (failures > 0) '标为已读 $failures 条报错',
      if (count > failures) '标为已读 ${count - failures} 项交付',
    ].join('、');
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.pageMargin),
      child: Row(
        children: [
          Expanded(
            child: Semantics(
              liveRegion: true,
              child: Text(committing ? '正在核对任务…' : '3 秒后$text'),
            ),
          ),
          AppButton(
            label: '撤销',
            variant: AppButtonVariant.neutralText,
            size: AppButtonSize.small,
            onPressed: committing ? null : onUndo,
          ),
        ],
      ),
    );
  }
}

/// Binds a running card's completion action to the current account, board,
/// connection and ask generation rather than to a list position.
Record cockpitCompletionScope(ControlCockpitController controller) {
  final port = AppRuntimeContainer.instance.remoteSessionPort;
  return (
    activeCompanionNotifier.value,
    controller.effectiveAggregator,
    port,
    port?.activeHostId,
    port?.isHostConnected,
    jsonEncode([
      for (final ask in controller.snapshot.needsYouAsks)
        if (ask.isPending) [ask.request.sessionId, ask.request.eventId],
    ]),
  );
}

VoidCallback cockpitCompletionAction({
  required ControlCockpitController controller,
  required RootMissionItem opened,
  required Record scope,
  required bool Function() isMounted,
}) {
  return () {
    if (!isMounted() ||
        controller.isMissionBusy(opened.id) ||
        scope != cockpitCompletionScope(controller)) {
      return;
    }
    final board = controller.snapshot;
    final current = board.runningMissions
        .where((mission) => mission.id == opened.id)
        .singleOrNull;
    if (current == null ||
        current.mutedOnBoard ||
        CockpitRunningCard.completionIdentity(current) !=
            CockpitRunningCard.completionIdentity(opened)) {
      return;
    }
    final unique = board.allMissions.where(
      (mission) =>
          mission.id == opened.id ||
          (opened.assignmentId?.isNotEmpty == true &&
              mission.assignmentId == opened.assignmentId) ||
          (opened.rootSessionId?.isNotEmpty == true &&
              mission.rootSessionId == opened.rootSessionId),
    );
    if (unique.singleOrNull == null) return;
    controller.completeMission(current);
  };
}

({List<Task> pending, int doneCount, int totalCount})
resolveCockpitTodayTaskProgress({
  required List<Task>? override,
  required Map<String, List<Task>>? bucketed,
  required DateTime now,
}) {
  if (override != null) {
    final pending = <Task>[];
    var doneCount = 0;
    for (final task in override) {
      if (task.status == 'dropped') continue;
      if (task.status == 'completed') {
        doneCount++;
      } else {
        pending.add(task);
      }
    }
    return (
      pending: pending,
      doneCount: doneCount,
      totalCount: pending.length + doneCount,
    );
  }
  if (bucketed == null) {
    return (pending: const <Task>[], doneCount: 0, totalCount: 0);
  }
  final merged = <int, Task>{};
  for (final key in const ['overdue', 'today']) {
    for (final task in bucketed[key] ?? const <Task>[]) {
      if (task.status == 'completed' || task.status == 'dropped') continue;
      merged.putIfAbsent(task.id, () => task);
    }
  }
  var doneToday = 0;
  for (final task in bucketed['completed'] ?? const <Task>[]) {
    final time = (task.completedAt ?? task.updatedAt).toLocal();
    if (LogicalDay.isSameLogicalDay(time, now)) doneToday++;
  }
  final pending = merged.values.toList(growable: false);
  return (
    pending: pending,
    doneCount: doneToday,
    totalCount: pending.length + doneToday,
  );
}
