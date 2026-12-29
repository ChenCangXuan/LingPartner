import 'package:flutter/material.dart';

import '../core/extensions/context_extension.dart';
import '../core/theme/app_icon_size.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_theme.dart';
import '../core/theme/smooth_corner.dart';
import '../widgets/common/app_overflow_menu.dart';
import '../widgets/common/app_toggle.dart';
import '../widgets/common/partner_surface.dart';

/// 设置和二级页共用阅读宽度，滚动与焦点留在当前窗格内。
class DesktopPreferencePage extends StatelessWidget {
  const DesktopPreferencePage({
    super.key,
    required this.title,
    this.leading,
    this.actions = const [],
    this.controller,
    required this.children,
  });

  final String title;
  final Widget? leading;
  final List<Widget> actions;
  final ScrollController? controller;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => FocusTraversalGroup(
    child: SingleChildScrollView(
      controller: controller,
      padding: const EdgeInsets.only(bottom: AppSpacing.section),
      child: PartnerReadingPane(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            PartnerPageHeader(title: title, leading: leading, actions: actions),
            ...children,
          ],
        ),
      ),
    ),
  );
}

/// 宽窗左列放分组名，窄窗改放在内容上方。保留子树位置，缩放窗口
/// 不重建正在编辑的字段，也不让已加载的配置再次向后台发请求。
class DesktopPreferenceGroup extends StatelessWidget {
  const DesktopPreferenceGroup({
    super.key,
    required this.title,
    required this.children,
    this.divided = true,
  });

  final String title;
  final List<Widget> children;
  final bool divided;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, bounds) {
      final wide = bounds.maxWidth >= PartnerLayout.compact;
      final labelWidth = wide
          ? (bounds.maxWidth * .22).floorToDouble()
          : bounds.maxWidth;
      return DecoratedBox(
        decoration: BoxDecoration(
          border: Border(
            top: BorderSide(
              width: AppSpacing.dividerWidth,
              color: context.tokenColors.dividerLine,
            ),
          ),
        ),
        child: Padding(
          padding: EdgeInsets.symmetric(
            vertical: wide ? AppSpacing.space5 : AppSpacing.md,
          ),
          child: Wrap(
            runSpacing: AppSpacing.xs,
            children: [
              SizedBox(
                width: labelWidth,
                child: Padding(
                  padding: EdgeInsets.only(
                    top: wide ? AppSpacing.s2_5 : AppSpacing.xs,
                    right: AppSpacing.md,
                  ),
                  child: Semantics(
                    header: true,
                    child: Text(
                      title,
                      style: context.textTheme.bodyMedium?.copyWith(
                        color: context.tokenColors.textSecondary,
                        fontWeight: FontWeight.w600,
                        height: PartnerLayout.rowLeading,
                      ),
                    ),
                  ),
                ),
              ),
              SizedBox(
                width: wide ? bounds.maxWidth - labelWidth : bounds.maxWidth,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final (index, child) in children.indexed) ...[
                      if (index > 0 && divided)
                        Divider(
                          height: AppSpacing.hairline,
                          thickness: AppSpacing.dividerWidth,
                          indent:
                              AppSpacing.sm + AppIconSize.lg + AppSpacing.md,
                          endIndent: AppSpacing.sm,
                          color: context.tokenColors.dividerSubtle,
                        ),
                      child,
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
}

/// 整行和右侧开关共用一个点击、键盘和读屏入口。
class DesktopPreferenceToggle extends StatelessWidget {
  const DesktopPreferenceToggle({
    super.key,
    required this.title,
    required this.value,
    required this.onChanged,
    this.subtitle,
    this.icon,
  });

  final String title;
  final String? subtitle;
  final IconData? icon;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) => MergeSemantics(
    child: Semantics(
      toggled: value,
      enabled: onChanged != null,
      child: PartnerActionRow(
        title: title,
        subtitle: subtitle,
        icon: icon,
        onTap: onChanged == null ? null : () => onChanged!(!value),
        trailing: ExcludeSemantics(
          child: IgnorePointer(
            child: AppToggle(value: value, onChanged: onChanged),
          ),
        ),
      ),
    ),
  );
}

/// 展开式单选，完整展示可区分选项的文字，例如网卡名称和地址。
class DesktopPreferenceChoice extends StatelessWidget {
  const DesktopPreferenceChoice({
    super.key,
    required this.label,
    required this.leading,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final Widget leading;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    final shape = SmoothRectangleBorder(
      borderRadius: BorderRadius.circular(context.shape.button),
    );
    return Semantics(
      selected: selected,
      enabled: onTap != null,
      inMutuallyExclusiveGroup: true,
      button: true,
      child: Material(
        shape: shape,
        color: selected ? colors.primaryTint1 : Colors.transparent,
        child: InkWell(
          customBorder: shape,
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              minHeight: PartnerTheme.sizeTouchTarget,
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.md,
                vertical: AppSpacing.sm,
              ),
              child: Row(
                children: [
                  leading,
                  const SizedBox(width: AppSpacing.md),
                  Expanded(
                    child: Text(
                      label,
                      style: context.textTheme.bodyMedium?.copyWith(
                        height: PartnerLayout.rowLeading,
                        fontWeight: selected
                            ? FontWeight.w600
                            : FontWeight.w400,
                        color: colors.textPrimary,
                      ),
                    ),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  Icon(
                    selected
                        ? AppIcons.checkCircleBold
                        : AppIcons.uncheckedCircle,
                    size: AppIconSize.md,
                    color: selected ? colors.primaryText : colors.textTertiary,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 单行配置编辑。地址和凭据保留原文，始终关闭纠错和输入建议。
class DesktopPreferenceField extends StatelessWidget {
  const DesktopPreferenceField({
    super.key,
    required this.label,
    required this.controller,
    required this.icon,
    this.hint,
    this.enabled = true,
    this.obscureText = false,
    this.keyboardType,
    this.focusNode,
    this.onSubmitted,
    this.action = TextInputAction.done,
  });

  final String label;
  final String? hint;
  final TextEditingController controller;
  final IconData icon;
  final bool enabled;
  final bool obscureText;
  final TextInputType? keyboardType;
  final FocusNode? focusNode;
  final ValueChanged<String>? onSubmitted;
  final TextInputAction action;

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    final border = SmoothOutlineInputBorder(
      borderRadius: BorderRadius.circular(context.shape.radius2xl),
      borderSide: BorderSide(color: colors.dividerSubtle),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ExcludeSemantics(
          child: Text(
            label,
            style: context.textTheme.bodySmall?.copyWith(
              color: colors.textSecondary,
            ),
          ),
        ),
        const SizedBox(height: AppSpacing.xs),
        Semantics(
          label: label,
          child: TextField(
            contextMenuBuilder: AppTextSelectionMenu.editable,
            controller: controller,
            focusNode: focusNode,
            enabled: enabled,
            keyboardType: keyboardType,
            textInputAction: action,
            onSubmitted: onSubmitted,
            obscureText: obscureText,
            autocorrect: false,
            enableSuggestions: false,
            style: context.textTheme.bodyMedium?.copyWith(
              color: colors.textPrimary,
            ),
            decoration: InputDecoration(
              hintText: hint,
              prefixIcon: Icon(
                icon,
                size: AppIconSize.md,
                color: colors.textSecondary,
              ),
              filled: true,
              fillColor: colors.fieldFill,
              contentPadding: const EdgeInsets.all(AppSpacing.md),
              constraints: const BoxConstraints(
                minHeight: PartnerTheme.sizeTouchTarget,
              ),
              border: border,
              enabledBorder: border,
              disabledBorder: border,
              focusedBorder: SmoothOutlineInputBorder(
                borderRadius: border.borderRadius,
                borderSide: BorderSide(
                  color: colors.borderStrong,
                  width: PartnerTheme.borderWidthMedium,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class DesktopPreferenceNotice extends StatelessWidget {
  const DesktopPreferenceNotice(this.message, {super.key, this.error = false});

  final String message;
  final bool error;

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    final color = error ? context.colorScheme.error : colors.textSecondary;
    return Semantics(
      liveRegion: true,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            error ? AppIcons.error : AppIcons.info,
            size: AppIconSize.md,
            color: color,
          ),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Text(
              message,
              style: context.textTheme.bodySmall?.copyWith(
                color: color,
                height: AppSpacing.textLineHeightCompact,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
