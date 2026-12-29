import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/smooth_corner.dart';

/// 一条消息中的整组内容共用一张底面，明细直接排在上面。
class PartnerCardSurface extends StatelessWidget {
  const PartnerCardSurface({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    return Material(
      color: colors.surfaceCard,
      clipBehavior: Clip.antiAlias,
      shape: SmoothRectangleBorder(
        borderRadius: BorderRadius.circular(context.shape.card),
        side: BorderSide(color: colors.borderHairline),
      ),
      child: child,
    );
  }
}

/// 状态图标和文字始终一起换行，右侧留给整组计时或打开详情的箭头。
class PartnerCardLabel extends StatelessWidget {
  const PartnerCardLabel({
    super.key,
    required this.icon,
    required this.color,
    required this.child,
  });

  final IconData icon;
  final Color color;
  final Widget child;

  static const indent = AppIconSize.md + AppSpacing.s1_5;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: AppIconSize.md, color: color),
        const SizedBox(width: AppSpacing.s1_5),
        Flexible(child: child),
      ],
    );
  }
}

/// 标题不与日期、正文或右侧操作争宽度，前后两种状态沿用相同阅读顺序。
class PartnerCardEntry extends StatelessWidget {
  const PartnerCardEntry({
    super.key,
    required this.title,
    this.detail,
    this.body,
  });

  final String title;
  final Widget? detail;
  final String? body;

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _EntryTitle(title),
        if (detail != null) ...[
          const SizedBox(height: AppSpacing.half),
          detail!,
        ],
        if (body != null) ...[
          const SizedBox(height: AppSpacing.xs),
          Text(
            body!,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: colors.textSecondary,
              height: AppSpacing.textLineHeightCompact,
            ),
          ),
        ],
      ],
    );
  }
}

/// 避免中文标题末尾一两个字单独成行。仅在不增加行数时收短首行，
/// 文本仍是原字符串，复制、读屏和字号设置照常生效。
class _EntryTitle extends StatelessWidget {
  const _EntryTitle(this.title);
  final String title;
  @override
  Widget build(BuildContext context) {
    final style = PartnerTypography.cardTitle(context.tokenColors);
    final text = Text(title, style: style);
    return LayoutBuilder(
      builder: (context, bounds) {
        final width = bounds.maxWidth;
        final scaler = MediaQuery.textScalerOf(context);
        final em = scaler.scale(style.fontSize ?? PartnerTypography.bodyMedium);
        if (!width.isFinite ||
            width < em * 10 ||
            title.length * em < width ||
            title.contains('\n')) {
          return text;
        }
        final painter = TextPainter(
          text: TextSpan(
            text: title,
            style: DefaultTextStyle.of(context).style.merge(style),
          ),
          textDirection: Directionality.of(context),
          textScaler: scaler,
          locale: Localizations.maybeLocaleOf(context),
        );
        try {
          painter.layout(maxWidth: width);
          final lines = painter.computeLineMetrics();
          if (lines.length != 2 || lines.last.width >= 2.5 * em) return text;
          final inset = (width * .2).clamp(0.0, 4 * em);
          painter.layout(maxWidth: width - inset);
          final adjusted = painter.computeLineMetrics();
          if (adjusted.length != 2 || adjusted.last.width <= lines.last.width) {
            return text;
          }
          return Padding(
            padding: EdgeInsetsDirectional.only(end: inset),
            child: text,
          );
        } finally {
          painter.dispose();
        }
      },
    );
  }
}
