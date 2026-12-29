import 'package:flutter/material.dart';

import '../../core/accessibility/motion_helper.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_theme.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_card.dart';
import '../../widgets/common/app_input.dart';
import '../../widgets/common/partner_row_surface.dart';
import '../../widgets/common/partner_surface.dart';
import 'remote_editorial_tokens.dart';

/// 分组和列表都沿正文宽度画线，页面负责左右边距。
class RemoteDivider extends StatelessWidget {
  const RemoteDivider({super.key, this.height = AppSpacing.dividerWidth});

  final double height;

  @override
  Widget build(BuildContext context) => Divider(
    height: height,
    thickness: AppSpacing.dividerWidth,
    color: context.tokenColors.dividerSubtle,
  );
}

/// 连续信息直接排在纸面上。只有整行可打开的条目才响应按压。
class RemotePaperItem extends StatelessWidget {
  const RemotePaperItem({
    super.key,
    required this.child,
    this.onTap,
    this.divided = false,
  });

  final Widget child;
  final VoidCallback? onTap;
  final bool divided;

  @override
  Widget build(BuildContext context) {
    final body = Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
      child: child,
    );
    final item = onTap == null
        ? body
        : AppCard(
            inset: AppCardInset.none,
            selection: AppCardSelection.paper,
            onTap: onTap,
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                minHeight: PartnerTheme.sizeTouchTarget,
              ),
              child: body,
            ),
          );
    if (!divided) return item;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [const RemoteDivider(), item],
    );
  }
}

/// 网络读数和执行轮次共用。折叠状态由内容所有者维护。
class RemoteFoldHeader extends StatelessWidget {
  const RemoteFoldHeader({
    super.key,
    required this.title,
    required this.expanded,
    required this.onTap,
    this.note,
    this.tooltip,
  });

  final String title;
  final bool expanded;
  final VoidCallback onTap;
  final String? note;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    final type = RemoteEditorialTokens(ink);
    final header = Semantics(
      button: true,
      expanded: expanded,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(context.shape.listItemRadius),
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            minHeight: PartnerTheme.sizeTouchTarget,
          ),
          child: Row(
            children: [
              Expanded(child: Text(title, style: type.heading)),
              if (note != null) ...[
                const SizedBox(width: AppSpacing.sm),
                Text(note!, style: type.note),
              ],
              const SizedBox(width: AppSpacing.sm),
              AnimatedRotation(
                turns: expanded ? .5 : 0,
                duration: MotionHelper.effectiveDuration(
                  context,
                  PartnerTheme.fast,
                ),
                child: Icon(
                  AppIcons.chevronDown,
                  color: expanded ? ink.textPrimary : ink.textSecondary,
                  size: AppIconSize.sm,
                ),
              ),
            ],
          ),
        ),
      ),
    );
    return tooltip == null ? header : Tooltip(message: tooltip!, child: header);
  }
}

/// 行尾动作保留独立触摸范围和提示，不借用整行的点击手势。
class RemoteIconAction extends StatelessWidget {
  const RemoteIconAction({
    super.key,
    required this.label,
    required this.icon,
    required this.onPressed,
    this.isSelected = false,
  });

  final String label;
  final IconData icon;
  final VoidCallback? onPressed;
  final bool isSelected;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: label,
    excludeFromSemantics: true,
    child: AppButton(
      variant: AppButtonVariant.icon,
      iconData: icon,
      label: label,
      isSelected: isSelected,
      onPressed: onPressed,
    ),
  );
}

/// 清空与手动删完走同一回调，保留各页自己的筛选、授权和请求时序。
class RemoteSearchField extends StatelessWidget {
  const RemoteSearchField({
    super.key,
    required this.controller,
    required this.hint,
    required this.onChanged,
    this.focusNode,
    this.onSubmitted,
    this.autofocus = false,
    this.showSearchIcon = true,
  });

  final TextEditingController controller;
  final String hint;
  final ValueChanged<String> onChanged;
  final FocusNode? focusNode;
  final ValueChanged<String>? onSubmitted;
  final bool autofocus;
  final bool showSearchIcon;

  @override
  Widget build(BuildContext context) =>
      ValueListenableBuilder<TextEditingValue>(
        valueListenable: controller,
        builder: (context, value, _) => AppInput(
          controller: controller,
          focusNode: focusNode,
          hint: hint,
          prefixIcon: showSearchIcon ? AppIcons.search : null,
          autofocus: autofocus,
          isDense: true,
          textInputAction: TextInputAction.search,
          onChanged: onChanged,
          onSubmitted: onSubmitted,
          suffixIcon: value.text.isEmpty
              ? null
              : RemoteIconAction(
                  label: '清除搜索内容',
                  icon: AppIcons.close,
                  onPressed: () {
                    controller.clear();
                    onChanged('');
                  },
                ),
        ),
      );
}

/// 弹层主操作。按下时再取必填正文，其他字段和提交结果仍由表单处理。
class RemoteTextSubmit extends StatelessWidget {
  const RemoteTextSubmit({
    super.key,
    required this.controller,
    required this.label,
    required this.onSubmit,
    this.icon,
  });

  final TextEditingController controller;
  final String label;
  final ValueChanged<String> onSubmit;
  final IconData? icon;

  @override
  Widget build(BuildContext context) =>
      ValueListenableBuilder<TextEditingValue>(
        valueListenable: controller,
        builder: (context, value, _) => AppButton(
          label: label,
          icon: icon,
          variant: AppButtonVariant.primary,
          width: AppButtonWidth.fill,
          corner: AppButtonCorner.dialog,
          onPressed: value.text.trim().isEmpty
              ? null
              : () {
                  final text = controller.text.trim();
                  if (text.isNotEmpty) onSubmit(text);
                },
        ),
      );
}

/// 单选列表的共同触面。内容决定行高，选中或取消都不挪动行内文字。
class RemotePickerSurface extends StatelessWidget {
  const RemotePickerSurface({
    super.key,
    required this.selected,
    required this.onTap,
    required this.child,
    this.semanticsLabel,
  });

  final bool selected;
  final VoidCallback? onTap;
  final Widget child;
  final String? semanticsLabel;

  @override
  Widget build(BuildContext context) => Semantics(
    container: true,
    button: true,
    selected: selected,
    inMutuallyExclusiveGroup: true,
    enabled: onTap != null,
    label: semanticsLabel,
    excludeSemantics: semanticsLabel != null,
    onTap: semanticsLabel == null ? null : onTap,
    child: InkWell(
      borderRadius: BorderRadius.circular(context.shape.selectionRadius),
      onTap: onTap,
      child: PartnerRowSurface(
        selected: selected,
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
        child: child,
      ),
    ),
  );
}

/// 单选项允许长名称换行。图标和勾选各占独立位置，离线项保留名称与状态。
class RemotePickerOption extends StatelessWidget {
  const RemotePickerOption({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.icon,
    this.subtitle,
    this.tooltip,
    this.semanticsLabel,
    this.opensNext = false,
  });

  final String label;
  final bool selected;
  final VoidCallback? onTap;
  final IconData? icon;
  final String? subtitle;
  final String? tooltip;
  final String? semanticsLabel;
  final bool opensNext;

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    final disabled = onTap == null;
    final option = RemotePickerSurface(
      selected: selected,
      semanticsLabel: semanticsLabel,
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(
          minHeight: PartnerTheme.sizeTouchTarget,
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
          child: Row(
            children: [
              if (icon != null) ...[
                Icon(
                  icon,
                  size: AppIconSize.sm,
                  color: disabled ? ink.textTertiary : ink.textSecondary,
                ),
                const SizedBox(width: AppSpacing.sm),
              ],
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      label,
                      style: context.textTheme.bodyMedium?.copyWith(
                        fontWeight: selected
                            ? FontWeight.w600
                            : FontWeight.w400,
                        color: disabled
                            ? ink.textTertiary
                            : selected
                            ? ink.primaryText
                            : ink.textPrimary,
                      ),
                    ),
                    if (subtitle case final description?
                        when description.isNotEmpty) ...[
                      const SizedBox(height: AppSpacing.xs),
                      Text(description, style: RemoteEditorialTokens(ink).note),
                    ],
                  ],
                ),
              ),
              if (selected) ...[
                const SizedBox(width: AppSpacing.sm),
                Icon(
                  AppIcons.check,
                  size: AppIconSize.sm,
                  color: ink.primaryText,
                ),
              ],
              if (opensNext) ...[
                const SizedBox(width: AppSpacing.xs),
                Icon(
                  AppIcons.chevronRight,
                  size: AppIconSize.sm,
                  color: ink.textTertiary,
                ),
              ],
            ],
          ),
        ),
      ),
    );
    return tooltip == null
        ? option
        : Tooltip(message: tooltip!, excludeFromSemantics: true, child: option);
  }
}

/// 消息与输入栏的即时操作留在原流程，行尾不显示跳转箭头。
class RemoteSheetAction extends StatelessWidget {
  const RemoteSheetAction({
    super.key,
    required this.icon,
    required this.title,
    required this.onTap,
    this.subtitle,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: title,
    excludeFromSemantics: true,
    child: Semantics(
      enabled: onTap != null,
      child: ConstrainedBox(
        constraints: const BoxConstraints(
          minHeight: PartnerTheme.sizeTouchTarget,
        ),
        child: PartnerActionRow(
          title: title,
          subtitle: subtitle,
          icon: icon,
          trailing: const SizedBox.shrink(),
          onTap: onTap,
        ),
      ),
    ),
  );
}
