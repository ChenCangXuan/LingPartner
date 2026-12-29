import 'package:flutter/material.dart';

import '../../../../core/extensions/context_extension.dart';
import '../../../../core/theme/app_icons.dart';
import '../../../../core/theme/app_icon_size.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/partner_theme.dart';
import '../../../../core/theme/partner_typography.dart';
import '../../../../data/database/task_database.dart';
import '../../../../widgets/common/app_button.dart';
import 'checklist_drag_coordinator.dart';
import 'checklist_landing.dart';
import 'checklist_read_row.dart';

/// Temporary destination reader; selecting a preview never writes a task.
class ChecklistCrossGroupView extends StatelessWidget {
  const ChecklistCrossGroupView({
    super.key,
    required this.coordinator,
    required this.groups,
  });

  final ChecklistDragCoordinator coordinator;
  final List<TaskListGroup> groups;

  @override
  Widget build(BuildContext context) {
    final group = coordinator.crossGroup;
    final witness = coordinator.press;
    if (group == null || witness == null || witness.roots.isEmpty) {
      return const SizedBox.shrink();
    }
    final name = groups.where((entry) => entry.id == group).firstOrNull?.name;
    if (name == null) return const SizedBox.shrink();
    final ink = context.tokenColors;
    return ColoredBox(
      color: ink.surfaceBase,
      child: LayoutBuilder(
        builder: (context, size) {
          final compact = size.maxHeight < PartnerTheme.sizeTouchTarget * 5;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: size.maxHeight < PartnerTheme.sizeTouchTarget
                      ? size.maxHeight
                      : PartnerTheme.sizeTouchTarget,
                ),
                child: SingleChildScrollView(
                  key: coordinator.crossGroupsViewport,
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.pageMargin,
                  ),
                  child: Row(
                    children: [
                      for (final entry in groups)
                        Container(
                          key: coordinator.crossGroupKey(entry.id),
                          alignment: Alignment.center,
                          padding: const EdgeInsets.symmetric(
                            horizontal: AppSpacing.md,
                          ),
                          decoration: BoxDecoration(
                            border: Border(
                              bottom: BorderSide(
                                color: group == entry.id
                                    ? ink.accent
                                    : Colors.transparent,
                                width: AppSpacing.hairline,
                              ),
                            ),
                          ),
                          child: Text(
                            entry.name,
                            style: Theme.of(context).textTheme.bodyMedium
                                ?.copyWith(
                                  color: group == entry.id
                                      ? ink.accent
                                      : ink.textSecondary,
                                ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              if (!compact)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.pageMargin,
                  ),
                  child: _groupRoot(context, name),
                ),
              Expanded(
                child: SizedBox.expand(
                  key: coordinator.crossViewport,
                  child: ListView(
                    controller: coordinator.crossScroll,
                    physics: const NeverScrollableScrollPhysics(),
                    padding: const EdgeInsets.only(
                      left: AppSpacing.pageMargin,
                      right: AppSpacing.pageMargin,
                      bottom: PartnerTheme.sizeTouchTarget,
                    ),
                    children: [
                      if (compact) _groupRoot(context, name),
                      ..._section(context, null, 1),
                    ],
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  List<Widget> _section(BuildContext context, Task? parent, int level) {
    final witness = coordinator.press!;
    final nodes = coordinator.crossChildren(parent?.id);
    final trailingId = nodes.lastOrNull?.id;
    final inset = ChecklistOutlineGeometry.inset(context, level - 1);
    return [
      for (final (index, row) in nodes.indexed) ...[
        _slot(context, ChecklistAim.before, row.id, inset: inset),
        _row(
          context,
          row,
          level,
          witness.title(row),
          branchFirst: index == 0 && parent != null,
        ),
        if (coordinator.crossOpen(row.id)) _children(context, row, level + 1),
      ],
      if (parent != null && trailingId != null)
        _slot(context, ChecklistAim.after, trailingId, inset: inset),
    ];
  }

  Widget _children(BuildContext context, Task parent, int level) {
    final column = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: _section(context, parent, level),
    );
    if (level != 2) return column;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: ChecklistOutlineGeometry.paper(context),
        borderRadius: BorderRadius.circular(context.shape.radiusMd),
      ),
      child: column,
    );
  }

  Widget _groupRoot(BuildContext context, String name) {
    final ink = context.tokenColors;
    final active =
        coordinator.landing.aim == ChecklistAim.group &&
        coordinator.landing.valid;
    return Row(
      children: [
        Expanded(
          child: Container(
            key: coordinator.crossZoneKey(ChecklistAim.group, null),
            constraints: const BoxConstraints(
              minHeight: PartnerTheme.sizeTouchTarget,
            ),
            alignment: Alignment.centerLeft,
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(
                  color: active ? ink.accent : ink.dividerLine,
                  width: active ? AppSpacing.quarter : AppSpacing.dividerWidth,
                ),
              ),
            ),
            child: Text(
              '移到「$name」组尾',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodyMedium
                  ?.copyWith(color: active ? ink.accent : ink.textSecondary),
            ),
          ),
        ),
        SizedBox(
          key: coordinator.crossCancel,
          height: PartnerTheme.sizeTouchTarget,
          width: PartnerTheme.sizeTouchTarget + AppSpacing.md,
          child: Center(
            child: Text('取消', style: TextStyle(color: ink.textSecondary)),
          ),
        ),
      ],
    );
  }

  Widget _slot(
    BuildContext context,
    ChecklistAim aim,
    int? id, {
    required double inset,
  }) {
    final ink = context.tokenColors;
    final active =
        coordinator.landing.aim == aim &&
        coordinator.landing.rowId == id &&
        coordinator.landing.valid;
    return Padding(
      padding: EdgeInsets.only(left: inset),
      child: SizedBox(
        key: coordinator.crossZoneKey(aim, id),
        height: AppSpacing.lg + AppSpacing.xs,
        child: Divider(
          thickness: active ? AppSpacing.quarter : AppSpacing.dividerWidth,
          color: active ? ink.accent : ink.dividerSubtle,
        ),
      ),
    );
  }

  Widget _row(
    BuildContext context,
    Task row,
    int level,
    String title, {
    required bool branchFirst,
  }) {
    final ink = context.tokenColors;
    final depth = level - 1;
    final inset = ChecklistOutlineGeometry.inset(context, depth);
    final expandable = coordinator.crossChildren(row.id).isNotEmpty;
    final active =
        coordinator.landing.aim == ChecklistAim.inside &&
        coordinator.landing.rowId == row.id &&
        coordinator.landing.valid;
    return CustomPaint(
      painter: branchFirst
          ? ChecklistOutlineTurn(
              ChecklistOutlineGeometry.pen(context),
              inset,
              ChecklistOutlineGeometry.inset(context, depth - 1),
            )
          : null,
      child: Padding(
        padding: EdgeInsets.only(left: inset),
        child: Container(
          key: coordinator.crossZoneKey(ChecklistAim.inside, row.id),
          constraints: const BoxConstraints(
            minHeight: PartnerTheme.sizeTouchTarget,
          ),
          color: active ? ink.primaryTint2 : null,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox.square(
                dimension: PartnerTheme.sizeTouchTarget,
                child: Center(
                  child: active
                      ? Icon(
                          AppIcons.cornerDownRight,
                          size: AppIconSize.sm,
                          color: ink.accent,
                        )
                      : expandable
                      ? Icon(
                          coordinator.crossOpen(row.id)
                              ? AppIcons.chevronDown
                              : AppIcons.chevronRight,
                          size: AppIconSize.sm,
                          color: ink.textSecondary,
                        )
                      : DecoratedBox(
                          decoration: BoxDecoration(
                            color: level == 1 ? ink.accent : ink.borderStrong,
                            shape: BoxShape.circle,
                          ),
                          child: const SizedBox.square(
                            dimension: AppSpacing.s1_5,
                          ),
                        ),
                ),
              ),
              Expanded(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      vertical: AppSpacing.sm,
                    ),
                    child: Text(
                      title,
                      style: PartnerTypography.cardTitle(ink).copyWith(
                        fontWeight: level == 1 || expandable
                            ? FontWeight.w600
                            : FontWeight.w500,
                      ),
                    ),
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

class ChecklistCrossReceipt extends StatelessWidget {
  const ChecklistCrossReceipt({super.key, required this.coordinator});
  final ChecklistDragCoordinator coordinator;

  @override
  Widget build(BuildContext context) {
    final result = coordinator.crossResult;
    if (result == null) return const SizedBox.shrink();
    return ColoredBox(
      color: context.tokenColors.surfaceSunken,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.pageMargin),
        child: Row(
          children: [
            Expanded(
              child: Text(
                '已移动 ${result.label}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            AppButton(
              key: const ValueKey('checklist.cross.undo'),
              variant: AppButtonVariant.neutralText,
              label: '撤销',
              onPressed: result.undo,
            ),
            AppButton(
              key: const ValueKey('checklist.cross.done'),
              variant: AppButtonVariant.text,
              label: '完成',
              onPressed: coordinator.dismissCrossResult,
            ),
          ],
        ),
      ),
    );
  }
}
