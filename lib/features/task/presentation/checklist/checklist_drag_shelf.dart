import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../../core/extensions/context_extension.dart';
import '../../../../core/theme/app_elevation.dart';
import '../../../../core/theme/app_icon_size.dart';
import '../../../../core/theme/app_icons.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/partner_theme.dart';
import '../../../../core/theme/partner_typography.dart';
import '../../../../core/theme/smooth_corner.dart';
import '../../../../devtest/legacy_task_keys.dart';
import 'checklist_drag_coordinator.dart';
import 'checklist_landing.dart';

/// 拖动时只拦截新的触点，原指针仍由清单外层 Listener 接收。
class ChecklistDragShelf extends AbsorbPointer {
  ChecklistDragShelf({
    super.key,
    required ChecklistDragCoordinator coordinator,
    super.child,
  }) : super(absorbing: coordinator.drag.confirmed);
}

/// 在清单自身的坐标系绘制。长按、移动、查看另一分组共用同一张浮签。
class ChecklistDragFeedback extends StatelessWidget {
  const ChecklistDragFeedback({super.key, required this.coordinator});
  final ChecklistDragCoordinator coordinator;

  @override
  Widget build(BuildContext context) {
    final press = coordinator.press;
    final point = coordinator.dragPoint;
    if (press == null || point == null) return const SizedBox.shrink();
    final task = press.all[coordinator.drag.state.primaryTaskId];
    if (task == null) return const SizedBox.shrink();

    final origin = coordinator.dragLayerOrigin();
    final hit = coordinator.landing;
    final target = hit.target;
    final local = point - origin;
    final avoid = coordinator.feedbackAvoid?.shift(-origin);
    final lineY = target == null || hit.byDate || coordinator.crossGroup != null
        ? null
        : target.indicatorY - origin.dy;
    final ink = context.tokenColors;
    final extra = press.movingTree.length - 1;
    final hint = switch (hit.aim) {
      ChecklistAim.up || ChecklistAim.root when hit.byDate => hit.note,
      ChecklistAim.up => target?.parentTaskId == null ? '主事项' : '上一级',
      ChecklistAim.root => '主事项',
      ChecklistAim.none when hit == ChecklistLanding.cancel => '松手取消',
      ChecklistAim.none when hit.blocked => '无法移到这里',
      ChecklistAim.none when hit.groupId != null => '停留查看分组',
      _ => null,
    };
    final title = press.title(task);
    return Stack(
      fit: StackFit.expand,
      children: [
        if (target != null && lineY != null)
          Positioned(
            left: target.indicatorLeftX - origin.dx - AppSpacing.s1_5 / 2,
            top: lineY - AppSpacing.s1_5 / 2,
            width:
                target.indicatorRightX -
                target.indicatorLeftX +
                AppSpacing.s1_5 / 2,
            height: AppSpacing.s1_5,
            child: Row(
              key: const ValueKey('checklist.insertion'),
              children: [
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: ink.accent,
                    shape: BoxShape.circle,
                  ),
                  child: const SizedBox.square(dimension: AppSpacing.s1_5),
                ),
                Expanded(
                  child: ColoredBox(
                    color: ink.accent,
                    child: const SizedBox(height: AppSpacing.quarter),
                  ),
                ),
              ],
            ),
          ),
        CustomSingleChildLayout(
          delegate: _CarryLayout(local, avoid, lineY),
          child: Semantics(
            liveRegion: true,
            excludeSemantics: true,
            label: [title, if (extra > 0) '另有 $extra 项', hit.note].join('，'),
            child: DecoratedBox(
              key: const ValueKey(LegacyTaskKeys.taskDragOverlay),
              decoration: smoothDecoration(
                color: ink.surfaceCard,
                borderColor: ink.dividerLine,
                borderWidth: AppSpacing.dividerWidth,
                borderRadius: BorderRadius.circular(context.shape.radiusXl),
                shadows: AppElevation.shadowMd(context),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.md,
                  vertical: AppSpacing.sm,
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      switch (hit.aim) {
                        ChecklistAim.inside => AppIcons.cornerDownRight,
                        ChecklistAim.up ||
                        ChecklistAim.root => AppIcons.cornerUpLeft,
                        _ => AppIcons.listTree,
                      },
                      size: AppIconSize.sm,
                      color: hit.valid ? ink.accent : ink.textSecondary,
                    ),
                    const SizedBox(width: AppSpacing.sm),
                    Flexible(
                      child: Text(
                        title,
                        key: const ValueKey(LegacyTaskKeys.taskDragGhost),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: ink.textPrimary,
                          fontSize: PartnerTypography.bodyMedium,
                          height: ChecklistLineHeight.title,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    if (extra > 0 || hint != null) ...[
                      const SizedBox(width: AppSpacing.sm),
                      Text(
                        [if (extra > 0) '+$extra', ?hint].join(' · '),
                        maxLines: 1,
                        style: TextStyle(
                          color: ink.textSecondary,
                          fontSize: PartnerTypography.caption,
                          height: ChecklistLineHeight.caption,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _CarryLayout extends SingleChildLayoutDelegate {
  const _CarryLayout(this.point, this.avoid, this.lineY);
  final Offset point;
  final Rect? avoid;
  final double? lineY;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints c) => BoxConstraints(
    maxWidth: math.max(
      0.0,
      math.min(c.maxWidth - AppSpacing.xxl, PartnerTheme.sizeTouchTarget * 6),
    ),
    maxHeight: c.maxHeight,
  );

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final free = size.width - childSize.width;
    final inset = math.min(AppSpacing.lg, free / 2);
    final x = (point.dx - childSize.width / 2)
        .clamp(inset, free - inset)
        .toDouble();
    final bottom = size.height - childSize.height;
    final upper = point.dy - PartnerTheme.sizeTouchTarget - childSize.height;
    final lower = point.dy + PartnerTheme.sizeTouchTarget;
    final above = math.min(
      upper,
      (avoid?.top ?? point.dy) - childSize.height - AppSpacing.sm,
    );
    final below = math.max(lower, (avoid?.bottom ?? point.dy) + AppSpacing.sm);
    // 先让出整行和插入线。超长任务占满屏幕时，仍给手指留出一枚触控区。
    final line = lineY;
    bool clear(double y) =>
        y >= 0 &&
        y <= bottom &&
        (line == null ||
            y + childSize.height + AppSpacing.sm <= line ||
            y >= line + AppSpacing.sm);
    // 同级排序按整支计算，行尾可能在光标下面几项。浮签靠近真实插入线，
    // 同时为被指向的任务和手指本身留出空间。
    if (line != null) {
      final near = line >= point.dy
          ? line + AppSpacing.sm
          : line - childSize.height - AppSpacing.sm;
      final bounds = Offset(x, near) & childSize;
      final finger = Rect.fromCircle(
        center: point,
        radius: PartnerTheme.sizeTouchTarget / 2,
      );
      if (clear(near) &&
          !bounds.overlaps(finger) &&
          avoid?.inflate(AppSpacing.sm).overlaps(bounds) != true) {
        return bounds.topLeft;
      }
    }
    for (final y in [above, below, upper, lower]) {
      if (clear(y)) return Offset(x, y);
    }
    return Offset(x, point.dy > size.height / 2 ? 0 : bottom);
  }

  @override
  bool shouldRelayout(_CarryLayout old) =>
      old.point != point || old.avoid != avoid || old.lineY != lineY;
}
