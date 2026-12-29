/// 云端朗读音色试听弹窗与云端密钥配置弹窗（契约 `08` §8.20）。
///
/// 供设置页「朗读」卡片与顶栏长按快捷设置半页共用，保证两处看到的音色清单、
/// 试听行为与密钥状态口径完全一致。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/tts/tts_models.dart';
import '../../../core/tts/tts_read_aloud_controller.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_center_dialog.dart';
import '../../../widgets/common/app_dialog_actions.dart';
import '../../../widgets/common/app_input.dart';
import '../settings_rows.dart';

/// 把云端密钥来源翻译为人话短词。
String cloudTtsKeySourceShortLabel(TtsCloudKeySource source) {
  switch (source) {
    case TtsCloudKeySource.user:
      return '已自定义';
    case TtsCloudKeySource.personal:
      return '个人配置';
    case TtsCloudKeySource.none:
      return '未配置';
  }
}

/// 把云端密钥来源翻译为详细说明。
String cloudTtsKeySourceDescription(TtsCloudKeySource source) {
  switch (source) {
    case TtsCloudKeySource.user:
      return '当前使用手填密钥，可随时测试或更换';
    case TtsCloudKeySource.personal:
      return '当前使用从电脑领取的朗读密钥，也可另外填写';
    case TtsCloudKeySource.none:
      return '还没有可用的云端朗读密钥，填写后即可使用高音质朗读';
  }
}

/// 把一次云端测试 / 音色试听结果翻译为清晰人话提示。
String describeCloudTtsTestResult(
  TtsCloudTestResult result, {
  String? voiceLabel,
}) {
  if (result.ok) {
    final String who = (voiceLabel == null || voiceLabel.isEmpty)
        ? '云端朗读'
        : '「$voiceLabel」';
    final int? ms = result.firstChunkMs;
    if (ms != null && ms >= 0) {
      return '$who连通正常，首包 $ms 毫秒';
    }
    return '$who连通正常';
  }
  switch (result.errorKind) {
    case TtsCloudTestErrorKind.notConfigured:
      return '还没有配置云端朗读密钥，请先填写后再试听';
    case TtsCloudTestErrorKind.authFail:
      return '云端密钥无效或没有权限，请检查密钥是否正确';
    case TtsCloudTestErrorKind.timeout:
      return '连接云端超时，请检查网络后再试';
    case TtsCloudTestErrorKind.serviceError:
      final int? code = result.httpStatus;
      return code == null ? '云端服务拒绝了这次请求，请稍后再试' : '云端服务返回异常（$code），请稍后再试';
    case TtsCloudTestErrorKind.networkError:
      return '连不上云端朗读服务，请检查手机网络';
    case TtsCloudTestErrorKind.emptyAudio:
      return '云端没有返回声音片段，请稍后再试';
    case TtsCloudTestErrorKind.cancelled:
      return '已停止试听';
    case null:
      return '云端试听失败，请稍后再试';
  }
}

/// 打开「默认音色」选择弹窗：9 把云端音色均支持行内独立试听，点行即选。
///
/// 返回选中的规范音色名；点关闭或外部取消时返回 `null`。
Future<String?> showCloudVoicePickerDialog(
  BuildContext context, {
  TtsReadAloudController? controller,
}) async {
  final TtsReadAloudController tts = controller ?? TtsReadAloudController.shared;
  final String? picked = await AppCenterDialog.showWithTitle<String>(
    context,
    title: '默认音色',
    subtitle: '先试听对比，点哪一把就用哪一把',
    maxHeightFraction: AppCenterDialog.heightTall,
    child: _CloudVoicePickerBody(controller: tts),
  );
  // 弹窗关闭后若仍在试听，自动停播避免残留背景音。
  final String? activeSource = tts.currentSourceId;
  if (activeSource != null && activeSource.startsWith('preview:cloud:')) {
    await tts.stop();
  }
  return picked;
}

class _CloudVoicePickerBody extends StatefulWidget {
  const _CloudVoicePickerBody({required this.controller});

  final TtsReadAloudController controller;

  @override
  State<_CloudVoicePickerBody> createState() => _CloudVoicePickerBodyState();
}

class _CloudVoicePickerBodyState extends State<_CloudVoicePickerBody> {
  String? _loadingVoiceId;
  String? _statusMessage;
  bool _statusIsError = false;

  @override
  void initState() {
    super.initState();
    widget.controller.playback.addListener(_onPlaybackChanged);
  }

  @override
  void dispose() {
    widget.controller.playback.removeListener(_onPlaybackChanged);
    super.dispose();
  }

  void _onPlaybackChanged() {
    if (!mounted) return;
    setState(() {});
  }

  Future<void> _previewVoice(TtsCloudVoiceOption option) async {
    final String sourceId =
        TtsReadAloudController.cloudVoicePreviewSourceId(option.id);
    if (widget.controller.isSpeakingSource(sourceId)) {
      await widget.controller.stop();
      if (!mounted) return;
      setState(() {
        _loadingVoiceId = null;
        _statusMessage = '已停止试听';
        _statusIsError = false;
      });
      return;
    }

    setState(() {
      _loadingVoiceId = option.id;
      _statusMessage = '正在连接云端试听「${option.label}」…';
      _statusIsError = false;
    });
    final TtsCloudTestResult result = await widget.controller.previewCloudVoice(
      option.id,
    );
    if (!mounted) return;
    setState(() {
      if (_loadingVoiceId == option.id) {
        _loadingVoiceId = null;
      }
      if (result.isCancelled) {
        _statusMessage = '已停止试听';
        _statusIsError = false;
      } else {
        _statusMessage = describeCloudTtsTestResult(
          result,
          voiceLabel: option.label,
        );
        _statusIsError = !result.ok;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final String currentVoice = normalizeCloudVoiceId(
      widget.controller.settings.value.defaultVoice,
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (_statusMessage != null) ...<Widget>[
          Padding(
            padding: const EdgeInsets.only(bottom: AppSpacing.sm),
            child: Text(
              _statusMessage!,
              key: const ValueKey<String>('ttsVoicePickerStatus'),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: _statusIsError
                    ? Theme.of(context).colorScheme.error
                    : SettingsTone.ok(context),
              ),
            ),
          ),
        ],
        for (final TtsCloudVoiceOption option in kCloudTtsVoices)
          _buildVoiceRow(context, tokens, option, currentVoice),
      ],
    );
  }

  Widget _buildVoiceRow(
    BuildContext context,
    PartnerTokenColors tokens,
    TtsCloudVoiceOption option,
    String currentVoice,
  ) {
    final bool selected = option.id == currentVoice;
    final String sourceId =
        TtsReadAloudController.cloudVoicePreviewSourceId(option.id);
    final bool speaking = widget.controller.isSpeakingSource(sourceId);
    final bool loading = _loadingVoiceId == option.id && !speaking;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
      child: Row(
        children: <Widget>[
          Expanded(
            child: InkWell(
              key: ValueKey<String>('ttsVoiceOption.${option.id}'),
              onTap: () => Navigator.of(context).pop(option.id),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Text(
                            option.label,
                            style: Theme.of(context).textTheme.bodyMedium
                                ?.copyWith(
                                  color: tokens.textPrimary,
                                  fontWeight: selected
                                      ? FontWeight.w600
                                      : FontWeight.w400,
                                ),
                          ),
                          const SizedBox(height: AppSpacing.half),
                          Text(
                            option.description,
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(color: tokens.textSecondary),
                          ),
                        ],
                      ),
                    ),
                    if (selected)
                      Padding(
                        padding: const EdgeInsets.only(right: AppSpacing.xs),
                        child: Icon(
                          AppIcons.checkCircle,
                          size: AppIconSize.md,
                          color: tokens.primaryText,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(width: AppSpacing.xs),
          AppButton(
            key: ValueKey<String>('ttsVoicePreview.${option.id}'),
            label: speaking ? '停止' : '试听',
            iconData: speaking ? AppIcons.stop : AppIcons.play,
            variant: speaking ? AppButtonVariant.secondary : AppButtonVariant.ghost,
            size: AppButtonSize.small,
            loading: loading,
            loadingLabel: '连接中',
            onPressed: () => unawaited(_previewVoice(option)),
          ),
        ],
      ),
    );
  }
}

/// 打开「云端朗读密钥」配置与测试弹窗。
///
/// 返回 `true` 表示密钥状态发生了变更（保存或清除），调用方应刷新卡片状态。
Future<bool> showCloudTtsKeyDialog(
  BuildContext context, {
  TtsReadAloudController? controller,
}) async {
  final TtsReadAloudController tts = controller ?? TtsReadAloudController.shared;
  final bool? changed = await AppCenterDialog.showWithTitle<bool>(
    context,
    title: '云端朗读密钥',
    subtitle: '用于连接小米云端朗读，密钥加密保存在本机安全存储中',
    maxHeightFraction: AppCenterDialog.heightRegular,
    child: _CloudTtsKeyDialogBody(controller: tts),
  );
  final String? activeSource = tts.currentSourceId;
  if (activeSource != null && activeSource.startsWith('preview:cloud:')) {
    await tts.stop();
  }
  return changed == true;
}

class _CloudTtsKeyDialogBody extends StatefulWidget {
  const _CloudTtsKeyDialogBody({required this.controller});

  final TtsReadAloudController controller;

  @override
  State<_CloudTtsKeyDialogBody> createState() => _CloudTtsKeyDialogBodyState();
}

class _CloudTtsKeyDialogBodyState extends State<_CloudTtsKeyDialogBody> {
  final TextEditingController _keyController = TextEditingController();
  TtsCloudKeySource _source = TtsCloudKeySource.none;
  bool _hasPersonal = false;
  bool _loadingState = true;
  bool _obscure = true;
  bool _testing = false;
  bool _saving = false;
  bool _changed = false;
  String? _statusText;
  bool _statusIsError = false;

  @override
  void initState() {
    super.initState();
    unawaited(_refreshState());
  }

  @override
  void dispose() {
    _keyController.dispose();
    super.dispose();
  }

  Future<void> _refreshState() async {
    final TtsCloudKeySource source = await widget.controller.getCloudKeySource();
    final bool hasPersonal = await widget.controller.hasPersonalCloudKey();
    if (!mounted) return;
    setState(() {
      _source = source;
      _hasPersonal = hasPersonal;
      _loadingState = false;
    });
  }

  Future<void> _runTest() async {
    if (_testing || _saving) return;
    final String typed = _keyController.text.trim();
    setState(() {
      _testing = true;
      _statusText = typed.isNotEmpty
          ? '正在用新输入的密钥测试云端朗读…'
          : '正在用当前生效密钥测试云端朗读…';
      _statusIsError = false;
    });
    final TtsCloudTestResult result = await widget.controller.testCloudTts(
      apiKeyOverride: typed.isNotEmpty ? typed : null,
      playAudio: true,
    );
    if (!mounted) return;
    setState(() {
      _testing = false;
      _statusText = describeCloudTtsTestResult(result);
      _statusIsError = !result.ok && !result.isCancelled;
    });
  }

  Future<void> _saveKey() async {
    if (_saving || _testing) return;
    final String typed = _keyController.text.trim();
    if (typed.isEmpty) {
      setState(() {
        _statusText = '请先输入要保存的云端朗读密钥';
        _statusIsError = true;
      });
      return;
    }
    setState(() {
      _saving = true;
      _statusText = null;
      _statusIsError = false;
    });
    final bool ok = await widget.controller.setCloudApiKey(typed);
    if (!mounted) return;
    if (!ok) {
      setState(() {
        _saving = false;
        _statusText = '密钥没有写进去，请重试';
        _statusIsError = true;
      });
      return;
    }
    _changed = true;
    Navigator.of(context).pop(true);
  }

  Future<void> _clearCustomKey() async {
    if (_saving || _testing) return;
    setState(() {
      _saving = true;
      _statusText = null;
      _statusIsError = false;
    });
    await widget.controller.clearCloudApiKey();
    _changed = true;
    await _refreshState();
    if (!mounted) return;
    setState(() {
      _saving = false;
      _keyController.clear();
      _statusText = _source == TtsCloudKeySource.personal
          ? '已清除自定义密钥，已切回个人配置'
          : '已清除自定义密钥';
      _statusIsError = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final ThemeData theme = Theme.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            Icon(
              _source.isConfigured ? AppIcons.verified : AppIcons.securityAlert,
              size: AppIconSize.md,
              color: _source.isConfigured
                  ? SettingsTone.ok(context)
                  : SettingsTone.warn(context),
            ),
            const SizedBox(width: AppSpacing.sm),
            Expanded(
              child: Text(
                _loadingState
                    ? '正在读取密钥状态…'
                    : '当前来源：${cloudTtsKeySourceShortLabel(_source)}',
                key: const ValueKey<String>('settingsTtsCloudKeySource'),
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: tokens.textPrimary,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: AppSpacing.xs),
        Text(
          cloudTtsKeySourceDescription(_source),
          style: theme.textTheme.bodySmall?.copyWith(
            color: tokens.textSecondary,
          ),
        ),
        const SizedBox(height: AppSpacing.md),
        AppInput(
          key: const ValueKey<String>('settingsTtsCloudKeyInput'),
          controller: _keyController,
          label: '云端朗读密钥',
          hint: _source.isConfigured ? '留空则继续用当前密钥，填写后保存覆盖' : '粘贴你的小米云端朗读密钥',
          obscureText: _obscure,
          enabled: !_saving && !_testing,
          suffixIcon: IconButton(
            tooltip: _obscure ? '显示密钥' : '隐藏密钥',
            icon: Icon(
              _obscure ? AppIcons.observation : AppIcons.eyeOff,
              size: AppIconSize.md,
              color: tokens.textSecondary,
            ),
            onPressed: () => setState(() => _obscure = !_obscure),
          ),
        ),
        const SizedBox(height: AppSpacing.md),
        Wrap(
          spacing: AppSpacing.sm,
          runSpacing: AppSpacing.sm,
          children: <Widget>[
            AppButton(
              key: const ValueKey<String>('settingsTtsCloudKeyTest'),
              label: '测试并试听',
              iconData: AppIcons.play,
              variant: AppButtonVariant.secondary,
              size: AppButtonSize.small,
              loading: _testing,
              loadingLabel: '测试中',
              onPressed: _saving ? null : () => unawaited(_runTest()),
            ),
            if (_source == TtsCloudKeySource.user)
              AppButton(
                key: const ValueKey<String>('settingsTtsCloudKeyClear'),
                label: _hasPersonal ? '使用个人配置' : '清除密钥',
                variant: AppButtonVariant.neutralText,
                size: AppButtonSize.small,
                onPressed: _saving || _testing
                    ? null
                    : () => unawaited(_clearCustomKey()),
              ),
          ],
        ),
        if (_statusText != null) ...<Widget>[
          const SizedBox(height: AppSpacing.sm),
          Text(
            _statusText!,
            key: const ValueKey<String>('settingsTtsCloudKeyStatus'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: _statusIsError
                  ? theme.colorScheme.error
                  : SettingsTone.ok(context),
            ),
          ),
        ],
        const SizedBox(height: AppSpacing.lg),
        AppDialogActions(
          confirmLabel: '保存密钥',
          confirmKey: const ValueKey<String>('settingsTtsCloudKeySave'),
          confirmLoading: _saving,
          onConfirm: _testing ? null : () => unawaited(_saveKey()),
          onCancel: () => Navigator.of(context).pop(_changed),
        ),
      ],
    );
  }
}
