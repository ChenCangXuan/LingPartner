/// 「形象与人格」页里的朗读设置卡（契约 `08` §8.20）。
///
/// 这一张卡就是朗读的全部开关：总开关、声音来源、云端朗读密钥、默认音色
/// （支持每把音色就地试听）、一键测试云端朗读、语速、远控播报范围、
/// 只连耳机时自动念，外加通往离线语音包页的入口。每一项都直接读写播放控制器，
/// 改完立刻生效，不在页面里另存副本。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/partner/partner_copy.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/tts/tts_models.dart';
import '../../../core/tts/tts_read_aloud_controller.dart';
import '../../../core/tts/tts_settings_store.dart';
import '../../../widgets/common/app_center_dialog.dart';
import '../../../widgets/common/app_toast.dart';
import '../settings_rows.dart';
import '../settings_value_dialog.dart';
import 'tts_cloud_dialogs.dart';
import 'tts_voice_packs_page.dart';

/// 朗读设置卡。
class TtsSettingsCard extends StatefulWidget {
  const TtsSettingsCard({super.key, this.controller});

  /// 仅供测试注入；缺省使用全局单例 [TtsReadAloudController.shared]。
  final TtsReadAloudController? controller;

  @override
  State<TtsSettingsCard> createState() => _TtsSettingsCardState();
}

class _TtsSettingsCardState extends State<TtsSettingsCard> {
  late final TtsReadAloudController _tts =
      widget.controller ?? TtsReadAloudController.shared;

  late TtsSettings _settings = _tts.settings.value;
  TtsCloudKeySource _cloudKeySource = TtsCloudKeySource.none;
  bool _testingCloud = false;
  String? _lastTestSummary;
  bool _lastTestFailed = false;

  @override
  void initState() {
    super.initState();
    _tts.settings.addListener(_onSettingsChanged);
    unawaited(_bootstrap());
  }

  @override
  void dispose() {
    _tts.settings.removeListener(_onSettingsChanged);
    super.dispose();
  }

  Future<void> _bootstrap() async {
    await _tts.initialize();
    await _refreshCloudKeySource();
  }

  Future<void> _refreshCloudKeySource() async {
    final TtsCloudKeySource source = await _tts.getCloudKeySource();
    if (!mounted) return;
    setState(() => _cloudKeySource = source);
  }

  void _onSettingsChanged() {
    if (!mounted) return;
    setState(() => _settings = _tts.settings.value);
  }

  Future<void> _setEnabled(bool enabled) => _tts.setEnabled(enabled);

  Future<void> _setHeadphoneOnly(bool value) =>
      _tts.setHeadphoneOnlyAuto(value);
  Future<void> _setPauseWhileTyping(bool value) =>
      _tts.setPauseWhileTyping(value);

  /// 声音来源：三档的差别是「没网/没密钥时先试谁」，所以每一项都写清代价。
  Future<void> _pickEngine() async {
    final TtsEnginePreference? picked =
        await AppCenterDialog.showWithTitle<TtsEnginePreference>(
          context,
          title: '声音从哪来',
          subtitle: '同一句话，谁先念',
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              for (final TtsEnginePreference preference
                  in TtsEnginePreference.values)
                SettingsChoiceRow(
                  title: _engineTitle(preference),
                  subtitle: _engineSubtitle(preference),
                  selected: preference == _settings.enginePreference,
                  onTap: () => Navigator.of(context).pop(preference),
                ),
            ],
          ),
        );
    if (picked == null) return;
    await _tts.setEnginePreference(picked);
  }

  /// 云端朗读密钥配置与测试弹窗。
  Future<void> _configureCloudKey() async {
    final bool changed = await showCloudTtsKeyDialog(context, controller: _tts);
    await _refreshCloudKeySource();
    if (changed && mounted) {
      AppToast.show(context, message: '云端朗读密钥已更新', type: ToastType.success);
    }
  }

  /// 默认音色：打开带每行试听按钮的音色选择器。
  Future<void> _pickVoice() async {
    final String? picked = await showCloudVoicePickerDialog(
      context,
      controller: _tts,
    );
    if (picked == null) return;
    await _tts.setVoice(picked);
  }

  /// 一键实测当前云端朗读配置与默认音色。
  Future<void> _testCloudReadAloud() async {
    if (_testingCloud) {
      await _tts.stop();
      if (!mounted) return;
      setState(() {
        _testingCloud = false;
        _lastTestSummary = '已停止试听';
        _lastTestFailed = false;
      });
      return;
    }
    final String voiceLabel = cloudTtsVoiceLabel(_settings.defaultVoice);
    setState(() {
      _testingCloud = true;
      _lastTestSummary = '正在测试云端「$voiceLabel」…';
      _lastTestFailed = false;
    });
    final TtsCloudTestResult result = await _tts.testCloudTts(
      voiceId: _settings.defaultVoice,
      playAudio: true,
    );
    await _refreshCloudKeySource();
    if (!mounted) return;
    final String summary = describeCloudTtsTestResult(
      result,
      voiceLabel: voiceLabel,
    );
    setState(() {
      _testingCloud = false;
      _lastTestSummary = summary;
      _lastTestFailed = !result.ok && !result.isCancelled;
    });
    if (!result.isCancelled) {
      AppToast.show(
        context,
        message: summary,
        type: result.ok ? ToastType.success : ToastType.warning,
      );
    }
  }

  /// 语速：先给一个能听到的档位范围，保存才生效（拖动过程不反复写盘）。
  Future<void> _pickRate() async {
    final picked = await showSettingsValueDialog(
      context,
      title: '语速',
      subtitle: '慢一点更清楚，快一点更省时间',
      description: '保存后，正在念的那一条也会立刻变速。',
      initialValue: _settings.rate,
      min: TtsSettings.minRate,
      max: TtsSettings.maxRate,
      divisions: 7,
      label: _rateLabel,
      confirmKey: const ValueKey<String>('settingsTtsRateSave'),
    );
    if (picked == null) return;
    await _tts.setRate(picked);
  }

  Future<void> _pickRemoteMode() async {
    final TtsRemoteBroadcastMode? picked =
        await AppCenterDialog.showWithTitle<TtsRemoteBroadcastMode>(
          context,
          title: '远控播报范围',
          subtitle: '电脑上跑任务时，念到哪一步',
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              for (final TtsRemoteBroadcastMode mode
                  in TtsRemoteBroadcastMode.values)
                SettingsChoiceRow(
                  title: _remoteModeTitle(mode),
                  subtitle: _remoteModeSubtitle(mode),
                  selected: mode == _settings.remoteMode,
                  onTap: () => Navigator.of(context).pop(mode),
                ),
            ],
          ),
        );
    if (picked == null) return;
    await _tts.setRemoteMode(picked);
  }

  Future<void> _openVoicePacks() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(builder: (_) => const TtsVoicePacksPage()),
    );
    if (mounted) setState(() => _settings = _tts.settings.value);
  }

  @override
  Widget build(BuildContext context) {
    final TtsSettings settings = _settings;
    final bool hasPack = settings.activeVoicePackId != null;
    final Color keyTone = _cloudKeySource.isConfigured
        ? SettingsTone.ok(context)
        : SettingsTone.warn(context);
    return SettingsCard(
      key: const ValueKey<String>('settingsTtsCard'),
      title: '朗读',
      footnote: settings.enabled
          ? '念的时候会在通知栏显示，随时可以停下。'
          : '打开后，${PartnerCopy.pronoun}的回复可以直接念出来。',
      rows: <Widget>[
        SettingsSwitchRow(
          key: const ValueKey<String>('settingsTtsEnabled'),
          icon: AppIcons.audio,
          title: '朗读回复',
          subtitle: '把${PartnerCopy.pronoun}的回复念出来',
          value: settings.enabled,
          onChanged: _setEnabled,
        ),
        SettingsRow(
          icon: AppIcons.sliders,
          title: '声音从哪来',
          subtitle: _engineSubtitle(settings.enginePreference),
          value: _engineTitle(settings.enginePreference),
          rowKey: const ValueKey<String>('settingsTtsEngine'),
          onTap: _pickEngine,
        ),
        SettingsRow(
          icon: AppIcons.lock,
          title: '云端朗读密钥',
          subtitle: cloudTtsKeySourceDescription(_cloudKeySource),
          value: cloudTtsKeySourceShortLabel(_cloudKeySource),
          valueColor: keyTone,
          rowKey: const ValueKey<String>('settingsTtsCloudKey'),
          onTap: _configureCloudKey,
        ),
        SettingsRow(
          icon: AppIcons.readAloud,
          title: '默认音色',
          subtitle: '点开可逐个试听云端嗓子',
          value: cloudTtsVoiceLabel(settings.defaultVoice),
          rowKey: const ValueKey<String>('settingsTtsVoice'),
          onTap: _pickVoice,
        ),
        SettingsRow(
          icon: _testingCloud ? AppIcons.stop : AppIcons.play,
          title: '测试云端朗读',
          subtitle: _lastTestSummary ?? '用当前密钥和音色真念一句试试',
          value: _testingCloud ? '停止' : '试听',
          valueColor: _lastTestFailed
              ? Theme.of(context).colorScheme.error
              : (_testingCloud ? SettingsTone.ok(context) : null),
          rowKey: const ValueKey<String>('settingsTtsCloudTest'),
          onTap: _testCloudReadAloud,
        ),
        SettingsRow(
          icon: AppIcons.gauge,
          title: '语速',
          subtitle: '慢一点更清楚',
          value: _rateLabel(settings.rate),
          rowKey: const ValueKey<String>('settingsTtsRate'),
          onTap: _pickRate,
        ),
        SettingsRow(
          icon: AppIcons.remoteWorkbench,
          title: '远控播报',
          subtitle: _remoteModeSubtitle(settings.remoteMode),
          value: _remoteModeTitle(settings.remoteMode),
          rowKey: const ValueKey<String>('settingsTtsRemoteMode'),
          onTap: _pickRemoteMode,
        ),
        SettingsSwitchRow(
          key: const ValueKey<String>('settingsTtsHeadphoneOnly'),
          icon: AppIcons.smartphone,
          title: '只连耳机时自动念',
          subtitle: '外放时不主动出声，手动点播照常',
          value: settings.headphoneOnlyAuto,
          onChanged: _setHeadphoneOnly,
        ),
        SettingsSwitchRow(
          key: const ValueKey<String>('settingsTtsPauseWhileTyping'),
          icon: AppIcons.edit,
          title: '输入时先停一下',
          subtitle: '你在打字或说话时先不念，停手几秒后接着念',
          value: settings.pauseWhileTyping,
          onChanged: _setPauseWhileTyping,
        ),
        SettingsRow(
          icon: AppIcons.hardDrive,
          title: '离线语音包',
          subtitle: '没网的时候也能念',
          value: hasPack ? '已启用' : '未启用',
          valueColor: hasPack ? SettingsTone.ok(context) : null,
          rowKey: const ValueKey<String>('settingsTtsVoicePacks'),
          onTap: _openVoicePacks,
        ),
      ],
    );
  }

  static String _engineTitle(TtsEnginePreference preference) {
    switch (preference) {
      case TtsEnginePreference.preferCloud:
        return '优先云端';
      case TtsEnginePreference.forceOffline:
        return '只用离线包';
      case TtsEnginePreference.forceSystem:
        return '只用手机语音';
    }
  }

  static String _engineSubtitle(TtsEnginePreference preference) {
    switch (preference) {
      case TtsEnginePreference.preferCloud:
        return '联网时最好听，没网自动换下一档';
      case TtsEnginePreference.forceOffline:
        return '不出网，包里没有才退手机语音';
      case TtsEnginePreference.forceSystem:
        return '不联网也不读包，最省电';
    }
  }

  static String _rateLabel(double rate) => '${rate.toStringAsFixed(1)} 倍速';

  static String _remoteModeTitle(TtsRemoteBroadcastMode mode) {
    switch (mode) {
      case TtsRemoteBroadcastMode.conclusionOnly:
        return '只念结论';
      case TtsRemoteBroadcastMode.progressAndConclusion:
        return '结论和进展都念';
    }
  }

  static String _remoteModeSubtitle(TtsRemoteBroadcastMode mode) {
    switch (mode) {
      case TtsRemoteBroadcastMode.conclusionOnly:
        return '跑完一段才开口，不打断思路';
      case TtsRemoteBroadcastMode.progressAndConclusion:
        return '每一步都念，适合盯着跑';
    }
  }
}
