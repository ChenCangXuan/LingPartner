/// 深浅模式与应用图标独立保存。
library;

import 'package:flutter/material.dart';

import '../../../core/config/app_icon_settings.dart';
import '../../../core/config/appearance_settings.dart';
import '../../../core/platform/app_icon_channel.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_theme.dart';
import '../../../widgets/common/app_segmented_control.dart';
import '../../../widgets/common/app_button.dart';
import '../settings_page_shell.dart';
import '../settings_rows.dart';

/// 「外观」页。
class SettingsAppearancePage extends StatefulWidget {
  const SettingsAppearancePage({
    super.key,
    this.appIconPlatform = const MethodChannelAppIconPlatform(),
  });

  final AppIconPlatform appIconPlatform;

  @override
  State<SettingsAppearancePage> createState() => _SettingsAppearancePageState();
}

String _iconFailureNotice(AppIconUpdateResult result) {
  final AppearanceSettings? confirmed = result.confirmed;
  switch (result.outcome) {
    case AppIconUpdateOutcome.unavailable:
      return '暂时无法读取应用图标设置，还没有切换';
    case AppIconUpdateOutcome.saveFailed:
      if (confirmed == null) {
        return '没能保存应用图标，暂时无法确认当前设置，请重新打开外观页查看';
      }
      if (confirmed.appIcon == result.previous) {
        return '没能保存应用图标，当前图标没有改变';
      }
      return '没能保存应用图标，当前保存为「${confirmed.appIcon.label}」';
    case AppIconUpdateOutcome.applyFailedRestored:
      return '没能切换应用图标，仍使用原来的图标';
    case AppIconUpdateOutcome.applyFailedNotRestored:
      if (confirmed == null) {
        return '没能切换应用图标，也暂时无法确认当前设置，请重新打开外观页查看';
      }
      return '没能立即切换应用图标，当前保存为「${confirmed.appIcon.label}」，下次启动会再尝试应用';
    case AppIconUpdateOutcome.applyFailedUnconfirmed:
      return '没能切换应用图标，也暂时无法确认当前设置，请重新打开外观页查看';
    case AppIconUpdateOutcome.applied:
      return '应用图标已切换';
  }
}

class _SettingsAppearancePageState extends State<SettingsAppearancePage> {
  bool _loading = true;
  bool _unreadable = false;
  int _lastRequested = 0;
  String? _notice;
  bool _iconBusy = false;
  String? _iconNotice;

  @override
  void initState() {
    super.initState();
    _read();
  }

  Future<void> _read() async {
    final int request = ++_lastRequested;
    if (!_loading) setState(() => _loading = true);
    try {
      await appearanceNotifier.value.loadCommitted();
      if (!mounted || request != _lastRequested) return;
      setState(() {
        _loading = false;
        _unreadable = false;
      });
    } on Object {
      if (!mounted || request != _lastRequested) return;
      setState(() {
        _loading = false;
        _unreadable = true;
      });
    }
  }

  Future<void> _choose(
    Future<AppearanceSettings> Function(AppearanceSettings current) save,
    String failure,
  ) async {
    final int request = ++_lastRequested;
    setState(() => _notice = '正在保存');
    try {
      await save(appearanceNotifier.value);
      if (!mounted || request != _lastRequested) return;
      setState(() => _notice = null);
    } on Object {
      if (!mounted || request != _lastRequested) return;
      setState(() => _notice = failure);
    }
  }

  void _setMode(AppearanceThemeMode mode) {
    _choose((config) => config.setThemeMode(mode), '没能保存深浅色，屏幕外观没有应用这次选择');
  }

  Future<void> _setAppIcon(AppIconVariant icon) async {
    if (_iconBusy) return;
    setState(() {
      _iconBusy = true;
      _iconNotice = '正在保存并切换应用图标';
    });

    final AppIconUpdateResult result;
    try {
      result = await appearanceNotifier.value.applyAppIcon(
        icon,
        apply: widget.appIconPlatform.apply,
      );
    } on Object {
      if (!mounted) return;
      setState(() {
        _iconBusy = false;
        _iconNotice = '没能确认应用图标切换结果，请重新打开外观页查看';
      });
      return;
    }
    if (!mounted) return;
    setState(() {
      _iconBusy = false;
      _iconNotice = result.outcome == AppIconUpdateOutcome.applied
          ? null
          : _iconFailureNotice(result);
    });
  }

  @override
  Widget build(BuildContext context) {
    return SettingsPageShell(
      title: '应用外观',
      child: SettingsPageBody(
        children: <Widget>[
          if (_loading)
            const SettingsCaption('正在读取外观设置', live: true)
          else if (_unreadable) ...<Widget>[
            const SettingsCaption('暂时读不到外观设置。已在使用的主题不受影响。', live: true),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: AppButton(
                label: '重新读取',
                variant: AppButtonVariant.text,
                onPressed: _read,
              ),
            ),
          ] else
            ValueListenableBuilder<AppearanceSettings>(
              valueListenable: appearanceNotifier,
              builder: (BuildContext context, AppearanceSettings selected, _) {
                final bool dark =
                    Theme.of(context).brightness == Brightness.dark;
                final String currentMode = dark ? '深色' : '浅色';
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    SettingsSection(
                      title: '深浅色',
                      children: [
                        _ModeControl(
                          selected: selected.themeMode,
                          onChanged: _setMode,
                        ),
                        SettingsCaption(
                          selected.themeMode == AppearanceThemeMode.system
                              ? '跟随系统 · 当前$currentMode'
                              : '当前$currentMode',
                        ),
                        if (_notice != null)
                          SettingsCaption(_notice!, error: true),
                      ],
                    ),
                    SettingsSection(
                      title: '应用图标',
                      children: [
                        for (final variant in AppIconVariant.values) ...[
                          if (variant != AppIconVariant.values.first)
                            const SettingsRule(),
                          SettingsChoiceRow(
                            key: ValueKey<String>(
                              'appearanceIcon_${variant.wire}',
                            ),
                            leading: ExcludeSemantics(
                              child: Image.asset(
                                variant.previewAsset,
                                width: AppIconSize.huge,
                                height: AppIconSize.huge,
                                filterQuality: FilterQuality.high,
                              ),
                            ),
                            title: variant.label,
                            selected: variant == selected.appIcon,
                            selectedLabel: '使用中',
                            onTap: _iconBusy
                                ? null
                                : () => _setAppIcon(variant),
                          ),
                        ],
                        SettingsCaption.edit(
                          hint: '图标与深浅色分别保存。',
                          progress: _iconBusy ? _iconNotice : null,
                          error: _iconBusy ? null : _iconNotice,
                        ),
                      ],
                    ),
                  ],
                );
              },
            ),
        ],
      ),
    );
  }
}

class _ModeControl extends StatelessWidget {
  const _ModeControl({required this.selected, required this.onChanged});
  final AppearanceThemeMode selected;
  final ValueChanged<AppearanceThemeMode> onChanged;

  bool _fits(BuildContext context, double width) {
    final TextPainter painter = TextPainter(
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      locale: Localizations.maybeLocaleOf(context),
      maxLines: 1,
    );
    try {
      // formField 轨道的内衬、等宽分段及标签左右留白与实际组件一致。
      final double perItem =
          (width - 2 * AppSpacing.half) / AppearanceThemeMode.values.length;
      for (final FontWeight weight in const <FontWeight>[
        FontWeight.w500,
        FontWeight.w600,
      ]) {
        for (final AppearanceThemeMode item in AppearanceThemeMode.values) {
          painter.text = TextSpan(
            text: item.label,
            style: Theme.of(context).textTheme.bodyMedium
                ?.copyWith(fontWeight: weight),
          );
          painter.layout();
          if (painter.width.ceil() + AppSpacing.sm * 2 > perItem ||
              painter.height.ceil() >
                  PartnerTheme.sizeTouchTarget - AppSpacing.md) {
            return false;
          }
        }
      }
      return true;
    } finally {
      painter.dispose();
    }
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      key: const ValueKey<String>('appearanceThemeMode'),
      builder: (BuildContext context, BoxConstraints c) {
        if (_fits(context, c.maxWidth)) {
          return AppSegmentedControl<AppearanceThemeMode>(
            placement: SegmentedPlacement.formField,
            segments: <SegmentItem<AppearanceThemeMode>>[
              for (final AppearanceThemeMode mode in AppearanceThemeMode.values)
                SegmentItem<AppearanceThemeMode>(
                  value: mode,
                  label: mode.label,
                ),
            ],
            selected: <AppearanceThemeMode>{selected},
            onSelectionChanged: (Set<AppearanceThemeMode> values) {
              if (values.isNotEmpty) onChanged(values.first);
            },
          );
        }
        return Column(
          key: const ValueKey<String>('appearanceThemeModeStack'),
          children: <Widget>[
            for (final AppearanceThemeMode mode in AppearanceThemeMode.values)
              SettingsChoiceRow(
                title: mode.label,
                selected: mode == selected,
                onTap: () => onChanged(mode),
              ),
          ],
        );
      },
    );
  }
}
