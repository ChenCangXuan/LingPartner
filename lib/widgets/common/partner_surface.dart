import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_typography.dart';

/// Measure the available pane, never the monitor. The same pages can appear
/// alongside a directory, a document or the conversation.
abstract final class PartnerLayout {
  static const double rail = 152;
  static const double wordmark = 132;
  static const double headlineLeading = 1.32;
  static const double rowLeading = 1.45;
  static const double directory = 248;
  static const double readable = 760;
  static const double compact = 560;
  static const double withDirectory = 880;
  static const double withInspector = 1120;
  static double gutter(double width) => width < compact
      ? AppSpacing.lg
      : width < readable
      ? AppSpacing.xl
      : AppSpacing.section;
}

/// Constrains text width only. The caller owns scrolling, focus and restoration.
class PartnerReadingPane extends StatelessWidget {
  const PartnerReadingPane({
    super.key,
    required this.child,
    this.maxWidth = PartnerLayout.readable,
  });
  final Widget child;
  final double maxWidth;
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (_, bounds) => Padding(
      padding: EdgeInsets.symmetric(
        horizontal: PartnerLayout.gutter(bounds.maxWidth),
      ),
      child: Align(
        alignment: Alignment.topCenter,
        heightFactor: 1,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: maxWidth),
          child: SizedBox(width: double.infinity, child: child),
        ),
      ),
    ),
  );
}

/// A content heading, separate from the floating app bar and the partner seat.
class PartnerPageHeader extends StatelessWidget {
  const PartnerPageHeader({
    super.key,
    required this.title,
    this.subtitle,
    this.leading,
    this.actions = const [],
  });
  final String title;
  final String? subtitle;
  final Widget? leading;
  final List<Widget> actions;
  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    final type = Theme.of(context).textTheme;
    return LayoutBuilder(
      builder: (context, bounds) {
        final small = bounds.maxWidth < PartnerLayout.compact;
        final split = small && actions.length > 1;
        final tools = Wrap(
          spacing: AppSpacing.sm,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: actions,
        );
        return Padding(
          padding: EdgeInsets.symmetric(
            vertical: small ? AppSpacing.lg : AppSpacing.xl,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  if (leading != null) ...[
                    leading!,
                    const SizedBox(width: AppSpacing.sm),
                  ],
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Semantics(
                          header: true,
                          child: Text(
                            title,
                            style: type.headlineSmall?.copyWith(
                              fontSize: small
                                  ? PartnerTypography.h3
                                  : PartnerTypography.h1,
                              fontWeight: FontWeight.w600,
                              height: PartnerLayout.headlineLeading,
                              color: colors.textPrimary,
                            ),
                          ),
                        ),
                        if (subtitle != null && subtitle!.isNotEmpty) ...[
                          const SizedBox(height: AppSpacing.xs),
                          Text(
                            subtitle!,
                            style: type.bodyMedium?.copyWith(
                              color: colors.textSecondary,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  if (!split && actions.isNotEmpty) ...[
                    const SizedBox(width: AppSpacing.md),
                    ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth: bounds.maxWidth * .52,
                      ),
                      child: tools,
                    ),
                  ],
                ],
              ),
              if (split) ...[const SizedBox(height: AppSpacing.md), tools],
            ],
          ),
        );
      },
    );
  }
}

/// Use whitespace between groups. Rows within a group draw no exterior card.
class PartnerSection extends StatelessWidget {
  const PartnerSection({
    super.key,
    required this.title,
    this.trailing,
    required this.child,
  });
  final String title;
  final Widget? trailing;
  final Widget child;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: AppSpacing.xl),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Expanded(
              child: Semantics(
                header: true,
                child: Text(
                  title,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    fontSize: PartnerTypography.bodySmall,
                    fontWeight: FontWeight.w500,
                    color: context.tokenColors.textSecondary,
                  ),
                ),
              ),
            ),
            ?trailing,
          ],
        ),
        const SizedBox(height: AppSpacing.sm),
        child,
      ],
    ),
  );
}

class PartnerDisclosure extends StatefulWidget {
  const PartnerDisclosure({
    super.key,
    required this.title,
    required this.child,
    this.icon,
    this.detail,
  });

  final String title;
  final String? detail;
  final IconData? icon;
  final Widget child;

  @override
  State<PartnerDisclosure> createState() => _PartnerDisclosureState();
}

class _PartnerDisclosureState extends State<PartnerDisclosure> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final color = context.tokenColors.textSecondary;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          expanded: _open,
          child: PartnerActionRow(
            title: widget.title,
            icon: widget.icon,
            onTap: () => setState(() => _open = !_open),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (widget.detail case final detail?) ...[
                  Text(
                    detail,
                    style: Theme.of(context).textTheme.bodySmall
                        ?.copyWith(color: color),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                ],
                Icon(
                  _open ? AppIcons.chevronDown : AppIcons.chevronRight,
                  color: color,
                  size: AppIconSize.md,
                ),
              ],
            ),
          ),
        ),
        if (_open)
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.sm,
              vertical: AppSpacing.md,
            ),
            child: widget.child,
          ),
      ],
    );
  }
}

class PartnerActionRow extends StatefulWidget {
  const PartnerActionRow({
    super.key,
    required this.title,
    this.subtitle,
    this.icon,
    this.leading,
    this.trailing,
    this.onTap,
    this.selected = false,
    this.directoryEntry = false,
  });
  final String title;
  final String? subtitle;
  final IconData? icon;
  final Widget? leading;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool selected;
  final bool directoryEntry;

  @override
  State<PartnerActionRow> createState() => _PartnerActionRowState();
}

class _PartnerActionRowState extends State<PartnerActionRow> {
  bool _hovered = false;
  bool _pressed = false;
  bool _focused = false;

  bool get _keyboardFocused =>
      _focused &&
      FocusManager.instance.highlightMode == FocusHighlightMode.traditional;

  void _highlightChanged() {
    if (mounted) setState(() {});
  }

  void _focusChanged(bool value) {
    if (_focused == value) return;
    if (value) {
      FocusManager.instance.addListener(_highlightChanged);
    } else {
      FocusManager.instance.removeListener(_highlightChanged);
    }
    setState(() {
      _focused = value;
      if (!value) _pressed = false;
    });
  }

  void _press(bool value) {
    if (_pressed == value) return;
    setState(() => _pressed = value);
  }

  void _leave() {
    if (!_hovered && !_pressed) return;
    setState(() {
      _hovered = false;
      _pressed = false;
    });
  }

  @override
  void dispose() {
    if (_focused) FocusManager.instance.removeListener(_highlightChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.tokenColors;
    final type = Theme.of(context).textTheme;
    final before =
        widget.leading ??
        (widget.icon == null
            ? null
            : Icon(widget.icon, color: c.textSecondary, size: AppIconSize.lg));
    final after =
        widget.trailing ??
        (widget.onTap == null
            ? null
            : Icon(
                AppIcons.chevronRight,
                size: AppIconSize.sm,
                color: c.textTertiary,
              ));
    final radius = BorderRadius.circular(context.shape.button);
    final base = !widget.selected
        ? Colors.transparent
        : widget.directoryEntry
        ? c.primaryTint2
        : c.surfaceCard;
    final fill = _pressed
        ? Color.alphaBlend(c.iconPressedBg, base)
        : _hovered
        ? Color.alphaBlend(c.iconHoverBg, base)
        : base;
    Widget body = ConstrainedBox(
      constraints: const BoxConstraints(
        minHeight: AppSpacing.section + AppSpacing.xs,
      ),
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: AppSpacing.sm,
          vertical: widget.directoryEntry && widget.trailing is! SizedBox
              ? AppSpacing.half
              : AppSpacing.s2_5,
        ),
        child: Row(
          children: [
            if (before != null) ...[
              before,
              const SizedBox(width: AppSpacing.md),
            ],
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    widget.title,
                    maxLines: widget.directoryEntry ? 2 : null,
                    overflow: widget.directoryEntry
                        ? TextOverflow.ellipsis
                        : null,
                    style: type.bodyMedium?.copyWith(
                      color: c.textPrimary,
                      fontWeight: widget.selected
                          ? FontWeight.w600
                          : FontWeight.w500,
                      height: PartnerLayout.rowLeading,
                    ),
                  ),
                  if (widget.subtitle != null &&
                      widget.subtitle!.isNotEmpty) ...[
                    const SizedBox(height: AppSpacing.xs),
                    Text(
                      widget.subtitle!,
                      maxLines: widget.directoryEntry ? 2 : null,
                      overflow: widget.directoryEntry
                          ? TextOverflow.ellipsis
                          : null,
                      style: type.bodySmall?.copyWith(
                        color: c.textSecondary,
                        height: PartnerLayout.rowLeading,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (after != null) ...[const SizedBox(width: AppSpacing.sm), after],
          ],
        ),
      ),
    );
    if (_keyboardFocused) {
      body = CustomPaint(
        key: const ValueKey('partner.row.focusRing'),
        foregroundPainter: _RowFocusRingPainter(
          c.focusRing,
          context.shape.button,
        ),
        child: body,
      );
    }
    return Semantics(
      selected: widget.selected,
      button: widget.onTap != null,
      child: MouseRegion(
        onExit: (_) => _leave(),
        child: Material(
          color: fill,
          borderRadius: radius,
          child: InkWell(
            onTap: widget.onTap,
            onHover: widget.onTap == null
                ? null
                : (value) {
                    if (_hovered == value) return;
                    setState(() => _hovered = value);
                  },
            onFocusChange: widget.onTap == null ? null : _focusChanged,
            onTapDown: widget.onTap == null ? null : (_) => _press(true),
            onTapCancel: widget.onTap == null ? null : () => _press(false),
            onTapUp: widget.onTap == null ? null : (_) => _press(false),
            borderRadius: radius,
            hoverColor: Colors.transparent,
            focusColor: Colors.transparent,
            highlightColor: Colors.transparent,
            splashFactory: NoSplash.splashFactory,
            child: body,
          ),
        ),
      ),
    );
  }
}

class _RowFocusRingPainter extends CustomPainter {
  const _RowFocusRingPainter(this.color, this.radius);

  final Color color;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = (Offset.zero & size).deflate(AppSpacing.hairline);
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, Radius.circular(radius)),
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = AppSpacing.hairline,
    );
  }

  @override
  bool shouldRepaint(_RowFocusRingPainter old) =>
      old.color != color || old.radius != radius;
}
