import 'package:flutter/material.dart';

import '../core/extensions/context_extension.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_typography.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/partner_surface.dart';

/// Measure the remaining pane after navigation. A reading measure applies
/// to the page on the desk, never the toolbar or the inspector.
abstract final class DesktopDetailMetrics {
  static const inspector = 320.0;
  static const afterHeading = AppSpacing.lg - AppSpacing.hairline;
  static const split = PartnerLayout.compact + inspector + AppSpacing.section;
  static const paper = PartnerLayout.readable + 2 * AppSpacing.section;
  static const maxDirectory = 360.0;
  static double inset(double width) => width < PartnerLayout.compact
      ? AppSpacing.lg
      : width < split
      ? AppSpacing.xl
      : AppSpacing.xxl;
}

/// Shared by document, task, notes and contact details. The main column
/// stays mounted while the inspector changes from a panel to a drawer.
class DesktopDetailFrame extends StatefulWidget {
  const DesktopDetailFrame({
    super.key,
    required this.header,
    required this.child,
    this.inspector,
    this.trailing,
    this.inspectorLabel = '详情',
  });

  final Widget header;
  final Widget child;
  final Widget? inspector;
  final Widget? trailing;
  final String inspectorLabel;

  @override
  State<DesktopDetailFrame> createState() => _DesktopDetailFrameState();
}

class _DesktopDetailFrameState extends State<DesktopDetailFrame> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    return LayoutBuilder(
      builder: (context, box) {
        final inset = DesktopDetailMetrics.inset(box.maxWidth);
        final side = widget.inspector;
        final dock = side != null && box.maxWidth >= DesktopDetailMetrics.split;
        final overlay = side != null && !dock && _open;
        final rail = side == null
            ? null
            : Material(
                color: colors.surfaceBase,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (!dock)
                      Align(
                        alignment: Alignment.centerRight,
                        child: IconButton(
                          tooltip: '收起详情',
                          icon: const Icon(AppIcons.close),
                          onPressed: () => setState(() => _open = false),
                        ),
                      ),
                    Expanded(child: side),
                  ],
                ),
              );
        final pane = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: EdgeInsets.symmetric(
                horizontal: inset,
                vertical: AppSpacing.lg,
              ),
              child: Row(
                children: [
                  Expanded(child: widget.header),
                  if (side != null && !dock) ...[
                    const SizedBox(width: AppSpacing.sm),
                    AppButton(
                      key: const ValueKey('desktop.detail.inspect'),
                      label: widget.inspectorLabel,
                      size: AppButtonSize.small,
                      variant: AppButtonVariant.neutral,
                      onPressed: () => setState(() => _open = true),
                    ),
                  ],
                  if (widget.trailing != null) ...[
                    const SizedBox(width: AppSpacing.sm),
                    widget.trailing!,
                  ],
                ],
              ),
            ),
            Divider(height: AppSpacing.hairline, color: colors.dividerLine),
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Positioned.fill(
                    right: dock ? DesktopDetailMetrics.inspector : 0,
                    child: widget.child,
                  ),
                  if (overlay)
                    ModalBarrier(
                      color: colors.textPrimary.withValues(alpha: .12),
                      dismissible: true,
                      onDismiss: () => setState(() => _open = false),
                    ),
                  if ((dock || overlay) && rail != null)
                    Align(
                      alignment: Alignment.centerRight,
                      child: Container(
                        width: DesktopDetailMetrics.inspector,
                        decoration: BoxDecoration(
                          border: Border(
                            left: BorderSide(color: colors.dividerLine),
                          ),
                        ),
                        child: rail,
                      ),
                    ),
                ],
              ),
            ),
          ],
        );
        if (box.maxHeight >= PartnerLayout.directory) return pane;
        return SingleChildScrollView(
          child: SizedBox(
            height: PartnerLayout.directory + AppSpacing.section,
            child: pane,
          ),
        );
      },
    );
  }
}

class DesktopDetailHeader extends StatelessWidget {
  const DesktopDetailHeader({
    super.key,
    required this.title,
    this.titleKey,
    this.leading,
    this.caption,
    this.actions = const [],
    this.selectable = false,
  });
  final String title;
  final Key? titleKey;
  final Widget? leading;
  final Widget? caption;
  final List<Widget> actions;
  final bool selectable;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final compact =
          box.maxWidth < PartnerLayout.directory + PartnerLayout.rail &&
          actions.isNotEmpty;
      final style = context.textTheme.headlineSmall?.copyWith(
        fontSize: compact ? PartnerTypography.h3 : PartnerTypography.h2,
        fontWeight: FontWeight.w600,
        height: PartnerLayout.headlineLeading,
      );
      final tools = Wrap(
        spacing: AppSpacing.sm,
        crossAxisAlignment: WrapCrossAlignment.center,
        runSpacing: AppSpacing.xs,
        children: actions,
      );
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              if (leading != null) ...[
                leading!,
                const SizedBox(width: AppSpacing.md),
              ],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Semantics(
                      header: true,
                      child: LayoutBuilder(
                        builder: (context, available) {
                          final text = selectable
                              ? SelectableText(
                                  title,
                                  key: titleKey,
                                  minLines: 1,
                                  maxLines: 2,
                                  style: style,
                                )
                              : Text(
                                  title,
                                  key: titleKey,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: style,
                                );
                          final measure = TextPainter(
                            text: TextSpan(text: title, style: style),
                            textDirection: Directionality.of(context),
                            textScaler: MediaQuery.textScalerOf(context),
                            maxLines: 2,
                          )..layout(maxWidth: available.maxWidth);
                          final clipped = measure.didExceedMaxLines;
                          measure.dispose();
                          return clipped
                              ? Tooltip(message: title, child: text)
                              : text;
                        },
                      ),
                    ),
                    if (caption != null) ...[
                      const SizedBox(height: AppSpacing.xs),
                      DefaultTextStyle(
                        style: context.textTheme.bodySmall!.copyWith(
                          color: context.tokenColors.textSecondary,
                        ),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        child: caption!,
                      ),
                    ],
                  ],
                ),
              ),
              if (!compact && actions.isNotEmpty) ...[
                const SizedBox(width: AppSpacing.lg),
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: box.maxWidth * .52),
                  child: tools,
                ),
              ],
            ],
          ),
          if (compact) ...[
            const SizedBox(height: AppSpacing.sm),
            Align(alignment: Alignment.centerRight, child: tools),
          ],
        ],
      );
    },
  );
}

/// A bounded scrollable document on a muted canvas. Tables and images
/// use the whole available surface, and narrow windows drop the frame.
class DesktopDocumentSurface extends StatelessWidget {
  const DesktopDocumentSurface({
    super.key,
    required this.child,
    this.fluid = false,
  });
  final Widget child;
  final bool fluid;

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    return LayoutBuilder(
      builder: (context, box) {
        final frame =
            !fluid &&
            box.maxWidth >= PartnerLayout.compact &&
            box.maxHeight > PartnerLayout.directory;
        final inset = DesktopDetailMetrics.inset(box.maxWidth);
        return ColoredBox(
          color: frame ? colors.surfaceSunken : colors.surfaceBase,
          child: Padding(
            padding: EdgeInsets.all(frame ? inset : AppSpacing.none),
            child: Align(
              alignment: Alignment.topCenter,
              child: Container(
                width: double.infinity,
                height: double.infinity,
                constraints: BoxConstraints(
                  maxWidth: fluid
                      ? double.infinity
                      : DesktopDetailMetrics.paper,
                ),
                decoration: BoxDecoration(
                  color: frame ? colors.surfaceCard : colors.surfaceBase,
                  border: frame ? Border.all(color: colors.dividerLine) : null,
                  borderRadius: frame
                      ? BorderRadius.circular(context.shape.radiusMd)
                      : null,
                ),
                padding: EdgeInsets.all(
                  fluid
                      ? AppSpacing.lg
                      : frame
                      ? AppSpacing.section
                      : AppSpacing.lg,
                ),
                child: child,
              ),
            ),
          ),
        );
      },
    );
  }
}
