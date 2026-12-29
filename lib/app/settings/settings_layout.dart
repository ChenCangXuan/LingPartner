import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/semantic_colors.dart';
import '../../core/theme/settings_home_tokens.dart';
import '../../core/theme/smooth_corner.dart';

/// 分组只排标题、说明和内容。表单可自行安排间距，连续的行交给 SettingsCard。
class SettingsSection extends StatelessWidget {
  const SettingsSection({
    super.key,
    this.title,
    this.detail,
    this.footnote,
    required this.children,
  });

  final String? title;
  final String? detail;
  final String? footnote;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: SettingsHomeTokens.sectionGap),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (title != null) SettingsHeading(title!),
        if (detail != null) SettingsCaption(detail!),
        ...children,
        if (footnote != null) SettingsCaption(footnote!),
      ],
    ),
  );
}

class SettingsHeading extends StatelessWidget {
  const SettingsHeading(this.title, {super.key});

  final String title;

  @override
  Widget build(BuildContext context) => Semantics(
    header: true,
    child: Padding(
      padding: const EdgeInsetsDirectional.only(
        start: SettingsHomeTokens.rowInset,
        bottom: SettingsHomeTokens.labelGap,
      ),
      child: Text(
        title,
        style: Theme.of(context).textTheme.bodySmall?.copyWith(
          fontSize: PartnerTypography.bodySmall,
          fontWeight: FontWeight.w600,
          color: context.tokenColors.textSecondary,
        ),
      ),
    ),
  );
}

/// 反馈紧跟触发它的选项，读屏单独播报，避免把段落说明读成按钮名。
class SettingsCaption extends StatelessWidget {
  const SettingsCaption(
    this.text, {
    super.key,
    this.live = false,
    this.error = false,
  });

  /// 编辑时保留填写提示，提交时以进度文案替换，失败后在原处提示重试。
  factory SettingsCaption.edit({
    Key? key,
    required String hint,
    String? progress,
    String? error,
  }) => SettingsCaption(
    progress ?? error ?? hint,
    key: key,
    live: progress != null || error != null,
    error: progress == null && error != null,
  );

  final String text;
  final bool live;
  final bool error;

  @override
  Widget build(BuildContext context) => Semantics(
    liveRegion: live || error,
    child: Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: SettingsHomeTokens.rowInset,
        vertical: AppSpacing.xs,
      ),
      child: Text(
        text,
        style: Theme.of(context).textTheme.bodySmall?.copyWith(
          color: error
              ? SemanticColors.statusErrorOf(context)
              : context.tokenColors.textSecondary,
        ),
      ),
    ),
  );
}

class SettingsRule extends StatelessWidget {
  const SettingsRule({super.key, this.indent = SettingsHomeTokens.rowInset});

  final double indent;

  @override
  Widget build(BuildContext context) => Divider(
    indent: indent,
    endIndent: SettingsHomeTokens.rowInset,
    height: AppSpacing.dividerWidth,
    thickness: AppSpacing.dividerWidth,
    color: context.tokenColors.dividerSubtle,
  );
}

/// 统一整行点按。自动化键跟随真正接收手势的 InkWell。
class SettingsTap extends StatelessWidget {
  const SettingsTap({
    super.key,
    this.rowKey,
    this.minimumExtent = PartnerTheme.sizeTouchTarget,
    this.padding = const EdgeInsets.symmetric(
      horizontal: SettingsHomeTokens.rowInset,
      vertical: SettingsHomeTokens.compactInset,
    ),
    required this.onTap,
    required this.child,
  });

  final Key? rowKey;
  final double minimumExtent;
  final EdgeInsetsGeometry padding;
  final VoidCallback? onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) => Material(
    type: MaterialType.transparency,
    child: InkWell(
      key: rowKey,
      customBorder: SmoothRectangleBorder(
        borderRadius: BorderRadius.circular(context.shape.button),
      ),
      onTap: onTap,
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: minimumExtent),
        child: Padding(
          padding: padding,
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            heightFactor: 1,
            child: child,
          ),
        ),
      ),
    ),
  );
}

/// 标题与当前值分别使用自然宽度。排不下就让值从标题首字下方另起一行。
class SettingsPair extends StatelessWidget {
  const SettingsPair({super.key, required this.label, required this.reading});

  final Widget label;
  final Widget reading;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: double.infinity,
    child: Wrap(
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: AppSpacing.md,
      runSpacing: AppSpacing.half,
      children: [label, reading],
    ),
  );
}

/// 两个并列操作，窄容器中按原顺序纵排。
class SettingsActions extends StatelessWidget {
  const SettingsActions({
    super.key,
    required this.secondary,
    required this.primary,
  });

  final Widget secondary;
  final Widget primary;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, bounds) {
      if (bounds.maxWidth <
          SettingsHomeTokens.dualColumnMinWidth - AppSpacing.section) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            secondary,
            const SizedBox(height: AppSpacing.sm),
            primary,
          ],
        );
      }
      return Row(
        children: [
          Expanded(child: secondary),
          const SizedBox(width: AppSpacing.md),
          Expanded(child: primary),
        ],
      );
    },
  );
}
