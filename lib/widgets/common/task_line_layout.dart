import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/partner_typography.dart';
import 'app_tap_target.dart';

/// 标题走满正文列。展开符号只在附注末尾排版，点击范围不参与测高。
class TaskLineLayout extends StatelessWidget {
  const TaskLineLayout({
    super.key,
    required this.title,
    this.details,
    this.leading,
    this.disclosure,
    this.trailing,
    this.bodyBuilder,
  });
  final Widget title;
  final Widget? details, leading, disclosure, trailing;
  final Widget Function(Widget child)? bodyBuilder;

  @override
  Widget build(BuildContext context) {
    Widget content(Widget child) =>
        bodyBuilder == null ? child : ExcludeSemantics(child: child);
    final zone = disclosure == null ? null : _DisclosureZone();
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        content(title),
        if (details != null || disclosure != null) ...[
          const SizedBox(height: AppSpacing.half),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: content(details ?? const SizedBox.shrink())),
              if (disclosure != null) ...[
                const SizedBox(width: AppSpacing.xs),
                _DisclosureAnchor(zone: zone!, child: disclosure!),
              ],
            ],
          ),
        ],
      ],
    );
    final row = Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ?leading,
        Expanded(child: bodyBuilder?.call(body) ?? body),
        ?trailing,
      ],
    );
    return zone == null ? row : _DisclosureHitArea(zone: zone, child: row);
  }
}

/// 扩展点击范围只影响命中测试。按实际排版定位，标题换行也不会覆盖标题或勾选框。
class _DisclosureZone {
  RenderBox? anchor;
}

class _DisclosureAnchor extends SingleChildRenderObjectWidget {
  const _DisclosureAnchor({required this.zone, required super.child});
  final _DisclosureZone zone;
  @override
  RenderProxyBox createRenderObject(BuildContext context) {
    final anchor = RenderProxyBox();
    zone.anchor = anchor;
    return anchor;
  }

  @override
  void updateRenderObject(BuildContext context, RenderProxyBox renderObject) {
    zone.anchor = renderObject;
  }
}

class _DisclosureHitArea extends SingleChildRenderObjectWidget {
  const _DisclosureHitArea({required this.zone, required super.child});
  final _DisclosureZone zone;
  @override
  _DisclosureHitBox createRenderObject(BuildContext context) =>
      _DisclosureHitBox(zone);
  @override
  void updateRenderObject(
    BuildContext context,
    _DisclosureHitBox renderObject,
  ) {
    renderObject.zone = zone;
  }
}

class _DisclosureHitBox extends RenderProxyBox {
  _DisclosureHitBox(this.zone);
  _DisclosureZone zone;
  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    final mark = zone.anchor;
    if (mark != null && mark.attached && mark.hasSize) {
      final origin = mark.localToGlobal(Offset.zero, ancestor: this);
      final bounds = origin & mark.size;
      final hit = Rect.fromLTRB(
        bounds.right + AppSpacing.s1_5 - PartnerTheme.sizeTouchTarget,
        bounds.top - AppSpacing.half,
        bounds.right + AppSpacing.s1_5,
        bounds.bottom + AppSpacing.md,
      );
      if (hit.contains(position) &&
          result.addWithPaintOffset(
            offset: origin,
            position: position,
            hitTest: (result, local) =>
                mark.hitTest(result, position: mark.size.center(Offset.zero)),
          )) {
        return true;
      }
    }
    return super.hitTestChildren(result, position: position);
  }
}

class TaskDisclosure extends StatelessWidget {
  const TaskDisclosure({
    super.key,
    required this.expanded,
    required this.title,
    required this.onTap,
  });
  final bool expanded;
  final String title;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => AppTapTarget(
    onTap: onTap,
    child: Semantics(
      button: true,
      container: true,
      expanded: expanded,
      label: '${expanded ? "收起" : "展开"}「$title」的子任务',
      onTap: onTap,
      child: ExcludeSemantics(
        child: AnimatedRotation(
          turns: expanded ? .25 : 0,
          duration: PartnerTheme.quick,
          child: Icon(
            AppIcons.chevronRight,
            size: AppIconSize.sm,
            color: context.tokenColors.textSecondary,
          ),
        ),
      ),
    ),
  );
}

/// 日期尚未确定时仍保留可辨识的位置，避免把空白误读为继承父任务日期。
class UnscheduledDateMark extends StatelessWidget {
  const UnscheduledDateMark({super.key});
  @override
  Widget build(BuildContext context) {
    return Text(
      '无',
      semanticsLabel: '未排期',
      maxLines: 1,
      style: TextStyle(
        color: context.tokenColors.textTertiary,
        fontSize: PartnerTypography.bodySmall,
        fontWeight: FontWeight.w500,
      ),
    );
  }
}
