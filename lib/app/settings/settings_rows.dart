/// 手机设置列表。业务页只提供真实读数、可用状态和动作。
library;

import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/hub_entry_tokens.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/semantic_colors.dart';
import '../../core/theme/settings_home_tokens.dart';
import '../../core/theme/smooth_corner.dart';
import '../../widgets/common/app_toggle.dart';
import '../../widgets/common/partner_row_surface.dart';
import 'settings_layout.dart';

export 'settings_layout.dart';

/// 连续的设置行共用纸面。透明裁切只约束按压反馈，组与组之间留白。
class SettingsCard extends StatelessWidget {
  const SettingsCard({
    super.key,
    this.title,
    required this.rows,
    this.footnote,
  });

  final String? title;
  final List<Widget> rows;
  final String? footnote;

  bool _hasIcon(Widget row) => row is SettingsRow || row is SettingsSwitchRow;

  @override
  Widget build(BuildContext context) => SettingsSection(
    title: title,
    footnote: footnote,
    children: [
      Material(
        type: MaterialType.transparency,
        shape: SmoothRectangleBorder(
          borderRadius: BorderRadius.circular(context.shape.button),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            for (int i = 0; i < rows.length; i++) ...[
              if (i > 0)
                SettingsRule(
                  indent: _hasIcon(rows[i - 1]) && _hasIcon(rows[i])
                      ? SettingsHomeTokens.rowRuleInset
                      : SettingsHomeTokens.rowInset,
                ),
              rows[i],
            ],
          ],
        ),
      ),
    ],
  );
}

/// 保留图标的对齐列，色相只落在图形上。
class SettingsIconBadge extends StatelessWidget {
  const SettingsIconBadge({super.key, required this.icon, required this.color});

  final IconData icon;
  final Color color;

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: HubEntryTokens.iconContainerSize,
    child: Icon(icon, size: HubEntryTokens.iconSize, color: color),
  );
}

/// 未指定图标色档时继承二级页的语义色，独立使用时回落到次级墨色。
class SettingsTintScope extends InheritedWidget {
  const SettingsTintScope({
    super.key,
    required this.colorSlot,
    required super.child,
  });

  final int colorSlot;

  static int? of(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<SettingsTintScope>()
      ?.colorSlot;

  @override
  bool updateShouldNotify(SettingsTintScope oldWidget) =>
      oldWidget.colorSlot != colorSlot;
}

/// 设置行图标色的统一口径：
/// 不可用 > 显式色档 > 作用域色档 > 显式图标色 > 次级文字色。
Color settingsGlyphColor(
  BuildContext context, {
  required bool enabled,
  int? colorSlot,
  Color? iconColor,
}) {
  final PartnerTokenColors tokens = context.tokenColors;
  if (!enabled) return tokens.disabledWarmFg;
  final int? slot = colorSlot ?? SettingsTintScope.of(context);
  if (slot != null) {
    return SemanticColors.categoryColor(slot, context.isDarkMode);
  }
  return iconColor ?? tokens.textSecondary;
}

TextStyle? _label(BuildContext context, {bool enabled = true}) =>
    Theme.of(context).textTheme.bodyMedium?.copyWith(
      fontSize: PartnerTypography.titleMedium,
      fontWeight: FontWeight.w500,
      color: enabled
          ? context.tokenColors.textPrimary
          : context.tokenColors.disabledWarmFg,
    );

TextStyle? _reading(BuildContext context, {Color? color, bool mono = false}) {
  final ink = color ?? context.tokenColors.textSecondary;
  return mono
      ? PartnerTypography.monoNum(
          ink,
          size: PartnerTypography.bodySmall,
          weight: FontWeight.w400,
        )
      : Theme.of(context).textTheme.bodySmall?.copyWith(
          color: ink,
          fontFeatures: const [FontFeature.tabularFigures()],
        );
}

/// 可操作行。说明独享内容列，右侧仅保留确实存在的操作。
class SettingsRow extends StatelessWidget {
  const SettingsRow({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.value,
    this.action,
    this.valueColor,
    this.monoValue = false,
    this.trailing,
    this.showChevron = true,
    this.endIcon = AppIcons.chevronRight,
    this.expanded,
    required this.onTap,
    this.iconColor,
    this.colorSlot,
    this.rowKey,
    this.onSettingsHome = false,
  });

  final Key? rowKey;
  final bool onSettingsHome;
  final IconData icon;
  final String title;
  final String? subtitle;
  final String? value;

  /// 行内动作与状态分列显示，整行触发同一个操作。
  final String? action;
  final Color? valueColor;
  final bool monoValue;
  final Widget? trailing;
  final bool showChevron;
  final IconData endIcon;

  /// 同页展开的内容同时向读屏和可视箭头传递展开状态。
  final bool? expanded;
  final VoidCallback? onTap;
  final Color? iconColor;
  final int? colorSlot;

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null;
    final label = Text(title, style: _label(context, enabled: enabled));
    final reading = value == null || trailing != null
        ? null
        : Text(
            value!,
            style: _reading(
              context,
              color: enabled ? valueColor : context.tokenColors.disabledWarmFg,
              mono: monoValue,
            ),
          );
    final arrow = switch (expanded) {
      true => AppIcons.chevronUp,
      false => AppIcons.chevronDown,
      null => endIcon,
    };
    final row = SettingsTap(
      rowKey: rowKey,
      onTap: onTap,
      padding: EdgeInsets.symmetric(
        horizontal: SettingsHomeTokens.rowInset,
        vertical: onSettingsHome
            ? AppSpacing.sm
            : SettingsHomeTokens.compactInset,
      ),
      child: _Line(
        leading: SettingsIconBadge(
          icon: icon,
          color: settingsGlyphColor(
            context,
            enabled: enabled,
            colorSlot: colorSlot,
            iconColor: iconColor,
          ),
        ),
        heading: reading == null || action != null
            ? label
            : SettingsPair(label: label, reading: reading),
        subtitle: subtitle,
        enabled: enabled,
        footer: action == null
            ? null
            : SettingsPair(
                label: reading ?? const SizedBox.shrink(),
                reading: Text(
                  action!,
                  style: _reading(
                    context,
                    color: enabled
                        ? context.tokenColors.primaryText
                        : context.tokenColors.disabledWarmFg,
                  )?.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
        trailing: trailing,
        endIcon: enabled && showChevron && action == null ? arrow : null,
      ),
    );
    return expanded == null ? row : Semantics(expanded: expanded, child: row);
  }
}

class _Line extends StatelessWidget {
  final bool enabled;
  const _Line({
    this.enabled = true,
    this.leading,
    required this.heading,
    this.footer,
    this.subtitle,
    this.trailing,
    this.endIcon,
  });

  final Widget? leading;
  final Widget heading;
  final Widget? footer;
  final String? subtitle;
  final Widget? trailing;
  final IconData? endIcon;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      if (leading != null) ...[leading!, const SizedBox(width: AppSpacing.md)],
      Expanded(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            heading,
            if (subtitle != null && subtitle!.isNotEmpty) ...[
              const SizedBox(height: AppSpacing.half),
              Text(
                subtitle!,
                style: _reading(
                  context,
                  color: enabled ? null : context.tokenColors.disabledWarmFg,
                ),
              ),
            ],
            if (footer != null) ...[
              const SizedBox(height: AppSpacing.xs),
              footer!,
            ],
          ],
        ),
      ),
      if (trailing != null) ...[
        const SizedBox(width: AppSpacing.sm),
        trailing!,
      ],
      if (endIcon != null) ...[
        const SizedBox(width: AppSpacing.xs),
        Icon(
          endIcon,
          size: HubEntryTokens.chevronSize,
          color: context.tokenColors.textTertiary,
        ),
      ],
    ],
  );
}

/// 一行开关（右侧是 [AppToggle]，没有箭头）。
class SettingsSwitchRow extends StatelessWidget {
  const SettingsSwitchRow({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    required this.value,
    required this.onChanged,
    this.iconColor,
    this.colorSlot,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final bool value;

  /// null = 不可切换（会画成灰）。
  final ValueChanged<bool>? onChanged;

  /// 图标色。null = 走 [SettingsTintScope] 的色档，再无则用 `textSecondary`。
  final Color? iconColor;

  /// 语义色档。null = 继承 [SettingsTintScope]。
  final int? colorSlot;

  @override
  Widget build(BuildContext context) {
    final changed = onChanged;
    final VoidCallback? toggle = changed == null ? null : () => changed(!value);
    return Semantics(
      container: true,
      excludeSemantics: true,
      enabled: changed != null,
      label: title,
      hint: subtitle,
      toggled: value,
      onTap: toggle,
      child: SettingsTap(
        onTap: toggle,
        padding: const EdgeInsets.symmetric(
          horizontal: SettingsHomeTokens.rowInset,
          vertical: AppSpacing.xs,
        ),
        child: _Line(
          leading: SettingsIconBadge(
            icon: icon,
            color: settingsGlyphColor(
              context,
              enabled: changed != null,
              colorSlot: colorSlot,
              iconColor: iconColor,
            ),
          ),
          heading: Text(
            title,
            style: _label(context, enabled: changed != null),
          ),
          subtitle: subtitle,
          trailing: AppToggle(value: value, onChanged: changed),
        ),
      ),
    );
  }
}

/// 即选即用的单选项。预览放左端，勾始终在右端，不使用跳转箭头。
class SettingsChoiceRow extends StatelessWidget {
  const SettingsChoiceRow({
    super.key,
    this.rowKey,
    required this.title,
    this.subtitle,
    this.detail,
    this.leading,
    required this.selected,
    this.selectedLabel,
    required this.onTap,
  });

  final Key? rowKey;
  final String title;
  final String? subtitle;

  /// 同名选项的标识单列，保持完整可辨。
  final String? detail;
  final Widget? leading;
  final bool selected;
  final String? selectedLabel;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors.primaryText;
    final titleWidget = Text(
      title,
      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
        fontSize: PartnerTypography.titleMedium,
        fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
        color: selected ? ink : context.tokenColors.textPrimary,
      ),
    );
    return Semantics(
      container: true,
      button: true,
      selected: selected,
      inMutuallyExclusiveGroup: true,
      enabled: onTap != null,
      child: PartnerRowSurface(
        selected: selected,
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
        child: SettingsTap(
          rowKey: rowKey,
          onTap: onTap,
          child: _Line(
            leading: leading,
            heading: selected && selectedLabel != null
                ? SettingsPair(
                    label: titleWidget,
                    reading: Text(
                      selectedLabel!,
                      style: _reading(context, color: ink),
                    ),
                  )
                : titleWidget,
            subtitle: subtitle,
            footer: detail == null
                ? null
                : Text(detail!, style: _reading(context, mono: true)),
            trailing: SizedBox.square(
              dimension: AppIconSize.md,
              child: selected
                  ? Icon(AppIcons.check, size: AppIconSize.md, color: ink)
                  : null,
            ),
          ),
        ),
      ),
    );
  }
}

/// 一行只读信息（无箭头、不可点）：用于「版本号」「当前状态」这类。
class SettingsInfoRow extends StatelessWidget {
  const SettingsInfoRow({
    super.key,
    required this.label,
    required this.value,
    this.valueColor,
    this.monoValue = false,
  });

  final String label;
  final String value;
  final Color? valueColor;

  /// 值是否为数字/版本号/容量/计数等需要等宽对齐的读数。
  final bool monoValue;

  @override
  Widget build(BuildContext context) {
    final title = Text(label, style: _label(context));
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: SettingsHomeTokens.rowInset,
        vertical: AppSpacing.md,
      ),
      child: value.isEmpty
          ? title
          : SettingsPair(
              label: title,
              reading: Text(
                value,
                style: _reading(context, color: valueColor, mono: monoValue),
              ),
            ),
    );
  }
}

/// 上下双行的只读信息行：标签在上、值在下。
///
/// 用于值本身是长文本（对话标题、路径、描述）的场景：左右分栏会把标签列压成
/// 单字竖排，值也只剩半行可读。
class SettingsInfoRowStacked extends StatelessWidget {
  const SettingsInfoRowStacked({
    super.key,
    required this.label,
    required this.value,
    this.valueColor,
  });

  final String label;
  final String value;
  final Color? valueColor;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(
      horizontal: SettingsHomeTokens.rowInset,
      vertical: AppSpacing.md,
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: _label(context)),
        const SizedBox(height: AppSpacing.xs),
        Text(value, style: _reading(context, color: valueColor)),
      ],
    ),
  );
}

/// 「状态标记」的两种语义色：已就绪 / 需要处理。
///
/// 收敛在一处，避免每个页面各判一次 `isDark` 取色（契约 `07` §7.1.1 D4）。
abstract final class SettingsTone {
  static Color ok(BuildContext context) =>
      SemanticColors.statusSuccessOf(context);

  static Color warn(BuildContext context) => SemanticColors.warningOf(context);

  static Color muted(BuildContext context) => context.tokenColors.textTertiary;
}
