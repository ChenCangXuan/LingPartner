import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderProxyBox;
import 'package:flutter/services.dart';

import '../../../../core/domain/task/recurrence.dart';
import '../../../../core/extensions/context_extension.dart';
import '../../../../core/theme/app_icon_size.dart';
import '../../../../widgets/common/task_completion_mark.dart';
import '../../../../core/theme/app_icons.dart';
import '../../../../core/theme/checklist_metrics.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/partner_theme.dart';
import '../../../../core/theme/partner_typography.dart';
import '../../../../widgets/common/partner_row_surface.dart';
import '../../../../data/database/task_database.dart';
import '../../../../widgets/common/day_index.dart';
import '../../../../widgets/common/selection_segment.dart';
import '../../../../widgets/common/task_line_layout.dart';
import '../../domain/task_time_compat.dart';
import 'checklist_landing.dart';

part 'checklist_read_metadata.dart';
part 'checklist_read_outline.dart';

String checklistDetail(
  Task task,
  DateTime today,
  DateTime now, {
  int done = 0,
  int total = 0,
  bool? isOverdue,
  bool includeDate = true,
}) => [
  _checklistMetadata(
    task,
    today,
    now,
    isOverdue: isOverdue,
    includeDate: includeDate,
  ).label,
  if (total > 0) _directProgress(done, total),
].join(' · ');

String _directProgress(int done, int total) => '直接子任务，已完成 $done 项，共 $total 项';

/// The shared reading surface. Data sources, navigation and mutations remain with each host.
class ChecklistTreeRow extends StatelessWidget {
  const ChecklistTreeRow({
    super.key,
    required this.task,
    required this.today,
    required this.open,
    required this.choose,
    required this.toggle,
    this.parent,
    this.isOverdue,
    this.active = false,
    this.selected = false,
    this.onTarget = false,
    this.entered = false,
    this.highlighted = false,
    this.extra = '',
    this.rootGroup,
    this.projectedWithoutParent = false,
    this.trueDepth = 0,
    this.completionTooltip,
    this.dragEligible = false,
    this.expanded = false,
    this.expand,
    this.slot = SelectionSegmentSlot.none,
    this.depth = 0,
    this.compact = false,
    this.paper = true,
    this.quietCompletionMark = false,
    this.branchReading = true,
    this.hasVisibleParent = false,
    this.continuesStem = false,
    this.opensBranch = false,
    this.ancestorStems = const [],
  });
  final Task task;
  final Task? parent;
  final DateTime today;
  final VoidCallback open, choose, toggle;
  final bool? isOverdue;
  final bool active,
      selected,
      onTarget,
      entered,
      highlighted,
      projectedWithoutParent;
  final String extra;
  final String? rootGroup, completionTooltip;
  final int trueDepth;
  final bool dragEligible, expanded, compact, paper, branchReading;
  final bool quietCompletionMark;
  final bool hasVisibleParent, continuesStem, opensBranch;
  final List<ChecklistAncestorStem> ancestorStems;
  final VoidCallback? expand;
  final SelectionSegmentSlot slot;
  final int depth;

  @override
  Widget build(BuildContext context) {
    const dateWidth = ChecklistMetrics.dateLane;
    final ink = context.tokenColors;
    final complete = task.status == 'completed';
    final checked = active ? selected : complete;
    final title = task.title.trim().isEmpty ? '未命名任务' : task.title;
    final broadTitle =
        paper &&
        MediaQuery.sizeOf(context).width < PartnerTheme.sizeTouchTarget * 8 &&
        MediaQuery.textScalerOf(context).scale(PartnerTypography.bodyLarge) >
            PartnerTypography.bodyLarge * 1.55;
    final date = task.dueDate?.toLocal();
    final isToday = date != null && DateUtils.isSameDay(date, today);
    final deepBranch =
        paper &&
        branchReading &&
        hasVisibleParent &&
        !projectedWithoutParent &&
        depth >= 2;
    final repeatedDate =
        !projectedWithoutParent &&
        branchReading &&
        hasVisibleParent &&
        DateUtils.isSameDay(date, parent?.dueDate?.toLocal());
    // 同日子项沿用左侧简写，跨日时在时刻前补齐日期。
    final includeDate = !paper || broadTitle || !repeatedDate;
    final metadata = _checklistMetadata(
      task,
      today,
      DateTime.now(),
      includeDate: includeDate,
      showUnscheduled: !paper || broadTitle,
      isOverdue: isOverdue,
    );
    final detail = [
      if (metadata.label.isNotEmpty) metadata.label,
      ?rootGroup,
    ].join(' · ');
    final helper = TextStyle(
      fontSize: compact
          ? PartnerTypography.caption
          : PartnerTypography.bodySmall,
      height: ChecklistLineHeight.body,
      leadingDistribution: TextLeadingDistribution.even,
      color: ink.textSecondary,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    final opening = paper && expand != null ? _OutlineOpening() : null;
    final drawOpening = opening != null && opensBranch;
    Widget dateAnchor(Widget child) {
      final marked = opening?.markAnchor(child) ?? child;
      // Do not include this reserve in the measured date anchor. A short
      // parent needs room for the original breath and a visible first stroke.
      return drawOpening
          ? Padding(
              padding: const EdgeInsets.only(
                bottom: AppSpacing.xs + AppSpacing.hairline,
              ),
              child: marked,
            )
          : marked;
    }

    final branchDetail = _outlineSchedule(
      metadata,
      helper,
      danger: ink.statusError,
      datePresent: date != null,
      rootGroup: rootGroup,
    );
    final mainStyle = TextStyle(
      letterSpacing: 0,
      fontSize: compact
          ? PartnerTypography.bodyMedium
          : hasVisibleParent
          ? ChecklistMetrics.childTitle
          : PartnerTypography.bodyLarge,
      color: complete ? ink.textSecondary : ink.textPrimary,
      fontWeight:
          !complete &&
              !deepBranch &&
              (branchReading ? trueDepth == 0 : depth == 0)
          ? FontWeight.w600
          : hasVisibleParent && expand == null
          ? FontWeight.w400
          : FontWeight.w500,
      decoration: complete ? TextDecoration.lineThrough : null,
      height: ChecklistLineHeight.title,
      leadingDistribution: TextLeadingDistribution.even,
    );
    const touch = PartnerTheme.sizeTouchTarget;
    final indent = branchReading
        ? ChecklistOutlineGeometry.rowInset(context, depth)
        : paper
        ? 0.0
        : ChecklistGeometry.indent(depth);
    // 独立事项上下各留 10，子项各留 8。标题换行时仍以首行和第一行附注定位。
    final oneLine =
        detail.isEmpty && extra.isEmpty && expand == null && date == null;
    final verticalPadding = oneLine
        ? ((touch -
                      MediaQuery.textScalerOf(context)
                              .scale(mainStyle.fontSize!) *
                          ChecklistLineHeight.title) /
                  2)
              .clamp(0.0, touch)
              .toDouble()
        : compact
        ? AppSpacing.xs
        : paper && !hasVisibleParent
        ? ChecklistMetrics.outerPad
        : ChecklistMetrics.childPad;
    final scaler = MediaQuery.textScalerOf(context);
    final firstBand = oneLine
        ? touch
        : (verticalPadding * 2 +
                  scaler.scale(mainStyle.fontSize!) *
                      ChecklistLineHeight.title +
                  AppSpacing.half +
                  scaler.scale(helper.fontSize!) * ChecklistLineHeight.body)
              .clamp(touch, double.infinity)
              .toDouble();
    final description = [
      title,
      if (paper && date != null)
        includeDate
            ? DayIndex.weekday(date)
            : '${date.month}月${date.day}日 ${DayIndex.weekday(date)}',
      if (paper && !broadTitle && date == null) '未排期',
      if (detail.isNotEmpty) detail,
      if (extra.isNotEmpty) extra,
      if (trueDepth > 0 && extra.isEmpty)
        '第 ${trueDepth + 1} 层，上级 ${parent?.title ?? "未显示"}',
    ].join('，');
    final quietUnchecked = quietCompletionMark && !active && !checked;
    final tick = Semantics(
      container: true,
      button: true,
      checked: checked,
      label: active
          ? '选择$title'
          : complete
          ? '恢复待办：$title'
          : '完成：$title',
      onTap: toggle,
      child: ExcludeSemantics(
        child: InkWell(
          key: ValueKey('checklist.tick.${task.id}'),
          onTap: toggle,
          customBorder: const CircleBorder(),
          child: SizedBox(
            width: touch,
            height: touch,
            child: Align(
              alignment: const AlignmentDirectional(-.30, 0),
              child: TaskCompletionMark(
                checked: checked,
                size: active
                    ? AppIconSize.lg
                    : quietUnchecked
                    ? AppIconSize.sm
                    : AppIconSize.md,
                outline: active ? ink.textSecondary : ink.textTertiary,
              ),
            ),
          ),
        ),
      ),
    );
    final actions = _ChecklistReadingActions(
      taskId: task.id,
      label: description,
      verticalPadding: verticalPadding,
      open: open,
      choose: choose,
      dragEligible: dragEligible,
    );

    Widget fold() {
      final indicator = TaskDisclosure(
        key: ValueKey('checklist.fold.${task.id}'),
        expanded: expanded,
        title: title,
        onTap: expand!,
      );
      return broadTitle && opening != null
          ? opening.markAnchor(indicator)
          : indicator;
    }

    double branchX(int level) =>
        ChecklistOutlineGeometry.rowInset(context, level) - AppSpacing.s1_5;
    final content = TaskLineLayout(
      bodyBuilder: actions.wrap,
      leading: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (indent > 0) SizedBox(width: indent, height: touch),
          if (!paper) tick,
          if (paper && !broadTitle)
            dateAnchor(
              _outlineDateColumn(
                taskId: task.id,
                date: date,
                dateWidth: dateWidth,
                verticalPadding: verticalPadding,
                mainStyle: mainStyle,
                helper: helper,
                repeatedDate: repeatedDate,
                isToday: isToday,
                foreground: metadata.overdue
                    ? ink.statusError
                    : repeatedDate
                    ? ink.textSecondary
                    : isToday
                    ? ink.primaryText
                    : ink.textPrimary,
              ),
            ),
        ],
      ),
      title: Text(
        title,
        key: onTarget ? ValueKey('checklist.aimTitle.${task.id}') : null,
        style: mainStyle,
        softWrap: true,
      ),
      details: detail.isEmpty && extra.isEmpty
          ? null
          : Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                branchDetail,
                if (extra.isNotEmpty)
                  Text(extra, style: helper.copyWith(color: ink.textPrimary)),
              ],
            ),
      disclosure: expand == null ? null : fold(),
      trailing: paper
          ? SizedBox(
              height: firstBand,
              width: touch,
              child: Center(
                child: entered
                    ? _NestHint(task.id)
                    : completionTooltip == null
                    ? tick
                    : Tooltip(message: completionTooltip!, child: tick),
              ),
            )
          : null,
    );
    final inherited = <double, bool>{};
    for (final stem in ancestorStems) {
      final x = branchX(stem.depth);
      // At the deepest compact indent, coincident axes use the longer stroke.
      inherited[x] = (inherited[x] ?? true) && stem.endAt == task.id;
    }
    final outline = CustomPaint(
      key: ValueKey('checklist.stems.${task.id}'),
      painter: branchReading || drawOpening
          ? ChecklistTreeStems(
              lineColor: ChecklistOutlineGeometry.pen(context),
              pointColor: ink.textTertiary,
              pinY: broadTitle ? touch / 2 : firstBand / 2,
              inheritedXs: inherited.keys.toList(growable: false),
              endingXs: [
                for (final entry in inherited.entries)
                  if (entry.value) entry.key,
              ],
              ownX: hasVisibleParent ? branchX(depth) : null,
              continues: hasVisibleParent && continuesStem,
              openingX: drawOpening ? branchX(depth + 1) : null,
              readOpeningBottom: drawOpening
                  ? () {
                      final bottom = opening.bottom;
                      return bottom == null
                          ? null
                          : bottom + (broadTitle ? 0 : AppSpacing.xs);
                    }
                  : null,
            )
          : indent == 0
          ? null
          : _BranchTurn(ink.dividerLine, indent),
      child: content,
    );
    // 日期和标题始终留在原来的正文列，拖到行上只换底色和末端标记。
    final row = PartnerRowSurface(
      selected: active && selected,
      highlighted: highlighted || entered,
      slot: slot,
      padding: paper
          ? const EdgeInsetsDirectional.only(start: ChecklistMetrics.inset)
          : const EdgeInsetsDirectional.only(end: ChecklistMetrics.inset),
      child: opening?.markRow(outline) ?? outline,
    );
    return row;
  }
}

class _NestHint extends StatelessWidget {
  const _NestHint(this.id);

  final int id;

  @override
  Widget build(BuildContext context) {
    final accent = context.tokenColors.primaryText;
    return SizedBox.expand(
      key: ValueKey('checklist.into.$id'),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(AppIcons.cornerDownRight, size: AppIconSize.md, color: accent),
          Text(
            '子项',
            style: context.textTheme.labelSmall?.copyWith(color: accent),
          ),
        ],
      ),
    );
  }
}
