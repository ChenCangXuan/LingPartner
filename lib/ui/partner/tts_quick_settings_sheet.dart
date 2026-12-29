/// 朗读快捷设置半页（波次 C「语音朗读上线」）。
///
/// 从顶栏喇叭长按打开，只放最常改的四项：语速、音色、只连耳机时自动念、
/// 进入完整设置。四项都直接读写 [TtsReadAloudController]，改完立刻生效，
/// 不在半页里另存一份副本——两份真源迟早对不上。
///
/// 对外只暴露 [showTtsQuickSettingsSheet] 一个入口，其余都是本文件私有实现。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/settings/pages/settings_persona_page.dart';
import '../../app/settings/pages/tts_cloud_dialogs.dart';
import '../../app/settings/settings_index.dart';
import '../../app/settings/settings_jump.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/tts/tts_models.dart';
import '../../core/tts/tts_read_aloud_controller.dart';
import '../../core/tts/tts_settings_store.dart';
import '../../widgets/common/app_bottom_sheet.dart';
import '../../widgets/common/app_toggle.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 弹出朗读快捷设置。
///
/// 用现有弹层入口，不新造壳：弹层外壳、遮罩与关闭按钮都归 [AppBottomSheet]，
/// 这里只负责正文四行。
Future<void> showTtsQuickSettingsSheet(BuildContext context) {
  return AppBottomSheet.show<void>(
    context,
    title: '朗读设置',
    subtitle: '改完立刻生效',
    child: const _QuickSettingsBody(),
  );
}

/// 正文四行。订阅设置变更，所以从别处（完整设置页）改完再回来也是新值。
class _QuickSettingsBody extends StatefulWidget {
  const _QuickSettingsBody();

  @override
  State<_QuickSettingsBody> createState() => _QuickSettingsBodyState();
}

class _QuickSettingsBodyState extends State<_QuickSettingsBody> {
  final TtsReadAloudController _tts = TtsReadAloudController.shared;

  TtsSettings _settings = TtsReadAloudController.shared.settings.value;

  /// 拖动中的临时档位：只在松手时写一次盘，拖动过程不反复写盘。
  double? _draftRate;

  @override
  void initState() {
    super.initState();
    _tts.settings.addListener(_onSettingsChanged);
    unawaited(_tts.initialize());
  }

  @override
  void dispose() {
    _tts.settings.removeListener(_onSettingsChanged);
    super.dispose();
  }

  void _onSettingsChanged() {
    if (!mounted) return;
    setState(() {
      _settings = _tts.settings.value;
      _draftRate = null;
    });
  }

  /// 音色显示名：统一走云端音色目录真源，未知项不暴露原始 id。
  String get _voiceLabel => cloudTtsVoiceLabel(_settings.defaultVoice);

  Future<void> _pickVoice() async {
    final String? picked = await showCloudVoicePickerDialog(
      context,
      controller: _tts,
    );
    if (picked == null) return;
    await _tts.setVoice(picked);
  }

  String _rateLabel(double rate) => '${rate.toStringAsFixed(1)} 倍';

  Future<void> _openFullSettings() async {
    final NavigatorState navigator = Navigator.of(context);
    navigator.pop();
    // 优先走设置页跳转通道：壳层受理时切到设置 tab 并直达「形象与人格」，
    // 底栏五个按钮仍然可达。壳层没人受理（例如裸 pump 的测试）时退回压栈，
    // 两种情况都是真入口，不做「点了没反应」的样子货。
    if (SettingsJump.handler != null) {
      SettingsJump.to(SettingsPageId.persona);
      return;
    }
    await navigator.push<void>(
      MaterialPageRoute<void>(builder: (_) => const SettingsPersonaPage()),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final double rate = _draftRate ?? _settings.rate;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            Icon(
              AppIcons.sliders,
              size: AppIconSize.md,
              color: tokens.textSecondary,
            ),
            const SizedBox(width: AppSpacing.sm),
            Expanded(
              child: Text(
                '语速',
                style: Theme.of(
                  context,
                ).textTheme.bodyMedium?.copyWith(color: tokens.textPrimary),
              ),
            ),
            Text(
              _rateLabel(rate),
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: tokens.textTertiary),
            ),
          ],
        ),
        Slider(
          min: TtsSettings.minRate,
          max: TtsSettings.maxRate,
          divisions: 7,
          value: rate,
          label: _rateLabel(rate),
          onChanged: (double value) => setState(() => _draftRate = value),
          onChangeEnd: (double value) {
            _tts.setRate(value);
            setState(() => _draftRate = null);
          },
        ),
        const SizedBox(height: AppSpacing.sm),
        _SheetRow(
          icon: AppIcons.readAloud,
          title: '音色',
          value: _voiceLabel,
          subtitle: '点击切换并试听云端音色',
          onTap: _pickVoice,
        ),
        const SizedBox(height: AppSpacing.md),
        AppToggle(
          value: _settings.headphoneOnlyAuto,
          label: '仅连耳机时自动朗读',
          subtitle: '没插耳机时只念你手动点的那一条',
          showAsListTile: true,
          onChanged: (bool value) => _tts.setHeadphoneOnlyAuto(value),
        ),
        AppToggle(
          value: _settings.pauseWhileTyping,
          label: '输入时先停一下',
          subtitle: '打字或说话时先不念，停手再念',
          showAsListTile: true,
          onChanged: (bool value) => _tts.setPauseWhileTyping(value),
        ),
        const SizedBox(height: AppSpacing.md),
        _SheetRow(
          icon: AppIcons.chevronRight,
          title: '进入完整设置',
          subtitle: '总开关、声音来源与离线语音包',
          onTap: _openFullSettings,
        ),
      ],
    );
  }
}

/// 半页里的一行：图标 + 标题 +（可选）当前值 +（可选）副标题。
///
/// 只在本文件用，不对外导出，避免又长出一个「通用行组件」。
class _SheetRow extends StatelessWidget {
  const _SheetRow({
    required this.icon,
    required this.title,
    this.value,
    this.subtitle,
    this.onTap,
  });

  final IconData icon;
  final String title;
  final String? value;
  final String? subtitle;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final Widget row = Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.s2_5),
      child: Row(
        children: <Widget>[
          Icon(icon, size: AppIconSize.md, color: tokens.textSecondary),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text(
                  title,
                  style: Theme.of(
                    context,
                  ).textTheme.bodyMedium?.copyWith(color: tokens.textPrimary),
                ),
                if (subtitle != null) ...<Widget>[
                  const SizedBox(height: AppSpacing.hairline),
                  Text(
                    subtitle!,
                    style: Theme.of(
                      context,
                    ).textTheme.bodySmall?.copyWith(color: tokens.textTertiary),
                  ),
                ],
              ],
            ),
          ),
          if (value != null)
            Text(
              value!,
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(color: tokens.textSecondary),
            ),
        ],
      ),
    );
    if (onTap == null) return row;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: row,
    );
  }
}
