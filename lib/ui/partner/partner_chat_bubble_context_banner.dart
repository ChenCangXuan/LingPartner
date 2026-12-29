/// 快聊浮窗顶部那条「当前挂在哪条消息上」的上下文提示条。
///
/// 从对话页外壳里搬出来：它只吃令牌与一句话，不碰外壳的任何状态，
/// 留在一个九百行的装配文件里只会让那个文件更难读。
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_chat_metrics.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/smooth_corner.dart';
import '../../core/theme/partner_theme.dart';
import '../../widgets/common/app_center_dialog.dart';
import '../../widgets/common/app_tap_target.dart';

/// 气泡上下文提示条：两行封顶、超长省略，底色取卡片色微微透出下层。
Widget buildPartnerBubbleContextBanner(
  BuildContext context,
  PartnerTokenColors tokens,
  String contextNote, {
  bool tight = false,
}) {
  return Padding(
    key: const ValueKey<String>('quick_chat_bubble_context'),
    padding: EdgeInsets.fromLTRB(
      PartnerChatMetrics.pageMargin,
      0,
      PartnerChatMetrics.pageMargin,
      tight ? AppSpacing.none : AppSpacing.xs,
    ),
    child: Container(
      width: double.infinity,
      padding: EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: tight ? AppSpacing.half : AppSpacing.xs,
      ),
      decoration: smoothDecoration(
        color: tokens.surfaceCard.withValues(alpha: 0.94),
        radius: context.shape.card,
        borderColor: tokens.borderHairline,
      ),
      child: Row(
        children: <Widget>[
          Icon(
            AppIcons.message,
            size: AppIconSize.sm,
            color: tokens.textSecondary,
          ),
          const SizedBox(width: AppSpacing.xs),
          Expanded(
            child: Text(
              contextNote,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: tokens.textSecondary),
            ),
          ),
        ],
      ),
    ),
  );
}


/// In a tight card the label remains an explicit, independently operable action.
Widget buildPartnerQuickSourceAction(
  BuildContext context, {
  required VoidCallback onOpen,
  required bool detached,
}) {
  final tokens = context.tokenColors;
  final labelStyle =
      TextButtonTheme.of(context).style?.textStyle?.resolve(
        const <WidgetState>{},
      ) ??
      context.textTheme.labelLarge;
  final action = TextFieldTapRegion(
    child: Material(
      type: MaterialType.transparency,
      textStyle: (labelStyle ?? const TextStyle()).copyWith(
        color: tokens.textSecondary,
      ),
      child: AppTapTarget(
        key: const ValueKey<String>('quick_chat_source_action'),
        onTap: onOpen,
        borderRadius: BorderRadius.circular(context.shape.radiusMd),
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            minWidth: PartnerTheme.sizeTouchTarget,
            minHeight: PartnerTheme.sizeTouchTarget,
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xs),
            child: Align(
              widthFactor: 1,
              heightFactor: 1,
              child: const Text('查看来源', maxLines: 1, softWrap: false),
            ),
          ),
        ),
      ),
    ),
  );
  if (!detached) return action;
  return Padding(
    padding: const EdgeInsets.symmetric(horizontal: PartnerChatMetrics.pageMargin),
    child: Align(alignment: Alignment.centerLeft, child: action),
  );
}

DialogRoute<void> buildPartnerQuickSourceRoute(BuildContext context, String source) {
  return DialogRoute<void>(
    context: context,
    requestFocus: true,
    barrierColor: context.tokenColors.surfaceBase.withValues(alpha: 0.6),
    builder: (ctx) => Shortcuts(
      // This reader closes before the app-wide Tooltip shortcut sees Escape.
      shortcuts: const <ShortcutActivator, Intent>{
        SingleActivator(LogicalKeyboardKey.escape, includeRepeats: false):
            DismissIntent(),
      },
      child: Focus(
        autofocus: true,
        debugLabel: 'Quick chat source reader',
        child: Padding(
          padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(ctx).bottom),
          child: AppCenterDialog(
            title: '对话来源',
            child: Text(
              source,
              key: const ValueKey<String>('quick_chat_source_full_text'),
            ),
          ),
        ),
      ),
    ),
  );
}
