import 'package:flutter/material.dart';

import '../core/extensions/context_extension.dart';
import '../core/theme/app_icon_size.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/folio_tokens.dart';
import '../core/theme/partner_theme.dart';
import '../core/theme/partner_typography.dart';
import '../core/theme/smooth_corner.dart';

/// 专属页的页眉、刻线和边注来自周历与掌控共用的 Folio 令牌。
/// 不给每个段落再盖一层卡片。大字按字宽换行，不靠缩放内容来适配。
class FolioHeading extends StatelessWidget {
  const FolioHeading(this.title, {super.key, this.note, this.action});

  final String title;
  final String? note;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: AppSpacing.xxl),
      child: Row(
        children: [
          Expanded(
            child: Wrap(
              spacing: AppSpacing.sm,
              runSpacing: AppSpacing.xs,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Semantics(
                  header: true,
                  child: Text(title, style: FolioTokens.heading(ink)),
                ),
                if (note != null) Text(note!, style: FolioTokens.caption(ink)),
              ],
            ),
          ),
          if (action != null) ...[
            const SizedBox(width: AppSpacing.md),
            action!,
          ],
        ],
      ),
    );
  }
}

class FolioRule extends StatelessWidget {
  const FolioRule({super.key});
  @override
  Widget build(BuildContext context) => Divider(
    color: context.tokenColors.dividerLine,
    height: FolioTokens.rule,
    thickness: FolioTokens.rule,
  );
}

class FolioAction extends StatelessWidget {
  const FolioAction({
    super.key,
    required this.icon,
    required this.title,
    required this.open,
    this.primary = false,
  });

  final IconData icon;
  final String title;
  final VoidCallback open;
  final bool primary;

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    final radius = BorderRadius.circular(context.shape.topBarPebble);
    return Semantics(
      button: true,
      child: InkWell(
        customBorder: SmoothRectangleBorder(borderRadius: radius),
        onTap: open,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: FolioTokens.entrySpace),
          child: Row(
            children: [
              Container(
                width: PartnerTheme.sizeTouchTarget,
                height: PartnerTheme.sizeTouchTarget,
                decoration: smoothDecoration(
                  color: primary ? ink.primaryTint1 : ink.surfaceCard,
                  borderRadius: radius,
                ),
                child: Icon(
                  icon,
                  size: AppIconSize.md,
                  color: primary ? ink.primaryText : ink.textSecondary,
                ),
              ),
              const SizedBox(width: AppSpacing.md),
              Expanded(
                child: Text(
                  title,
                  style: PartnerTypography.cardTitle(
                    ink,
                    weight: primary ? FontWeight.w600 : FontWeight.w500,
                  ),
                ),
              ),
              Icon(
                AppIcons.chevronRight,
                size: AppIconSize.sm,
                color: ink.textTertiary,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 文字分段按最宽标签预留空间，是否横滚由公共分段控件决定。
double folioSegmentWidth(BuildContext context, Iterable<String> labels) {
  final painter = TextPainter(
    maxLines: 1,
    textDirection: Directionality.of(context),
    textScaler: MediaQuery.textScalerOf(context),
    locale: Localizations.maybeLocaleOf(context),
  );
  final text = Theme.of(context).textTheme.bodyMedium
      ?.copyWith(fontWeight: FontWeight.w600);
  final style = DefaultTextStyle.of(context).style.merge(text);
  var widest = 0.0;
  try {
    for (final label in labels) {
      painter.text = TextSpan(text: label, style: style);
      painter.layout();
      if (widest < painter.width) widest = painter.width;
    }
  } finally {
    painter.dispose();
  }
  return widest.ceilToDouble() + 2 * AppSpacing.sm;
}

class FolioLine extends StatelessWidget {
  const FolioLine({super.key, required this.caption, required this.actions});
  final Widget caption;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final trailing = Wrap(
      spacing: AppSpacing.sm,
      runSpacing: AppSpacing.xs,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: actions,
    );
    return LayoutBuilder(
      builder: (context, bounds) {
        final unit = MediaQuery.textScalerOf(context)
            .scale(PartnerTypography.bodyMedium);
        // 主信息至少能排下十个字；多操作或字号较大时，避免挤短正文。
        if (bounds.maxWidth < unit * (actions.length > 1 ? 25 : 17)) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              caption,
              const SizedBox(height: AppSpacing.sm),
              trailing,
            ],
          );
        }
        return Row(
          children: [
            Expanded(child: caption),
            const SizedBox(width: AppSpacing.md),
            trailing,
          ],
        );
      },
    );
  }
}
