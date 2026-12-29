import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/cockpit_tokens.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/smooth_corner.dart';
import 'partner_context_anchor.dart';

Widget buildPartnerComposerContextRow(
  BuildContext context,
  PartnerTokenColors tokens, {
  required PartnerContextAnchor? anchor,
  required Key? referenceSurfaceKey,
  required VoidCallback? onClear,
  Widget? sourceAction,
}) {
  if (anchor == null) return const SizedBox.shrink();
  final BorderRadius pillRadius = BorderRadius.circular(context.shape.card);
  final BorderRadius barRadius = BorderRadius.circular(
    ContextAnchorChipTokens.accentBarRadius,
  );
  return Padding(
    key: const ValueKey<String>('composer_context_anchor_bar'),
    padding: const EdgeInsets.only(bottom: AppSpacing.xs),
    child: Container(
      key: referenceSurfaceKey,
      padding: const EdgeInsets.fromLTRB(
        ContextAnchorChipTokens.padLeft,
        ContextAnchorChipTokens.padV,
        ContextAnchorChipTokens.padRight,
        ContextAnchorChipTokens.padV,
      ),
      decoration: smoothDecoration(
        color: tokens.surfaceCard,
        borderRadius: pillRadius,
        borderColor: tokens.dividerLine,
        borderWidth: ContextAnchorChipTokens.borderWidth,
      ),
      child: Row(
        children: <Widget>[
          Container(
            width: ContextAnchorChipTokens.accentBarWidth,
            height: ContextAnchorChipTokens.accentBarHeight,
            decoration: BoxDecoration(
              color: tokens.primary,
              borderRadius: barRadius,
            ),
          ),
          const SizedBox(width: ContextAnchorChipTokens.gap),
          Expanded(
            child: Text(
              '${anchor.badgeLabel} · ${anchor.title}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: PartnerTypography.bodySmall,
                fontWeight: FontWeight.w500,
                color: tokens.textPrimary,
              ),
            ),
          ),
          ?sourceAction,
          Semantics(
            button: true,
            label: '取消引用',
            child: SizedBox(
              width: ContextAnchorChipTokens.closeTouchTarget,
              height: ContextAnchorChipTokens.closeTouchTarget,
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  key: const ValueKey<String>('composer_context_anchor_clear'),
                  customBorder: SmoothRectangleBorder(borderRadius: pillRadius),
                  onTap: onClear,
                  child: Center(
                    child: Icon(
                      AppIcons.close,
                      size: ContextAnchorChipTokens.closeIconSize,
                      color: tokens.textTertiary,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}
