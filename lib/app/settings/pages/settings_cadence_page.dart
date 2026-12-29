/// 「沟通与协同」二级页：六个档位全部真写盘。
///
/// ## 2026-11-23 批 UI-W4：档位弹窗统一
///
/// 修前这一页的档位选择走 `showDialog + SimpleDialog`（原生 Material 弹窗，
/// 与本工程的圆角浮层不是一套皮肤），沉默兜底又单独用 `AlertDialog`。
/// 现在全部走 [AppCenterDialog]，输入项用 [AppInput]，按钮用 [AppButton]；
/// 既有自动化键（行键、输入键、保存键）与越界词一字未改。
///
/// ## 2026-11-23 批 IDLE-IMPL 第 6 步：安静模式开关
///
/// 「节奏」卡末尾加一行开关（[SettingsSwitchRow]），一键写盘，不设保存按钮。
/// 状态存在 `lib/data/partner_idle_quiet_store.dart`，键 [kPartnerIdleQuietKey]，
/// **不进** `AppConfigKeys`——那是模型可自调的键表，开关是用户的观感偏好。
/// 「×2.0 倍率、上限 20 秒」在 present 层的 `IdleRhythmConfig`，本页只读写开关。
library;

import 'package:flutter/material.dart';

import '../../../data/partner_control_prefs_store.dart';
import '../../../data/partner_idle_quiet_store.dart';
import '../../../data/partner_progress_cadence_store.dart';
import '../../../data/partner_silence_limit_store.dart';
import '../../../data/partner_steward_prefs_store.dart';
import '../../../devtest/automation_keys.dart';
import '../../runtime/steward/steward_gate.dart';
import '../../runtime/app_runtime_container.dart';
import '../../../present/presence_coordinator.dart';
import '../../../present/speak_deadline_watch.dart' show kDefaultSilenceLimit;
import '../../../worker/host_kit_sync.dart'
    show
        ProgressNudgeSaveResult,
        readCommittedProgressNudge,
        saveProgressNudgeMinutes;
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/settings_home_tokens.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_dialog_actions.dart';
import '../../../widgets/common/app_center_dialog.dart';
import '../../../widgets/common/app_input.dart';
import '../settings_page_shell.dart';
import '../settings_rows.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 沟通节奏页。三个存储依赖按缺省构造，页面对外保持无参 const。
class SettingsCadencePage extends StatefulWidget {
  const SettingsCadencePage({super.key});

  @override
  State<SettingsCadencePage> createState() => _SettingsCadencePageState();
}

enum _CadenceField { nudge, sync, debounce, summarize, steward, silence, quiet }

class _SettingsCadencePageState extends State<SettingsCadencePage> {
  late final PartnerProgressCadenceStore _cadence =
      PartnerProgressCadenceStore();
  late final PartnerSilenceLimitStore _silence = PartnerSilenceLimitStore();
  late final PartnerControlPrefsStore _control = PartnerControlPrefsStore();
  late final PartnerIdleQuietStore _quiet = PartnerIdleQuietStore();
  late final PartnerStewardPrefsStore _steward = PartnerStewardPrefsStore();

  int _nudge = kPartnerProgressNudgeDefaultMinutes;
  int _nudgeSync = kPartnerProgressSyncIntervalDefaultMinutes;
  int _silenceMinutes = kDefaultSilenceLimit.inMinutes;
  int _debounceSeconds = kPartnerHostAskDebounceDefaultSeconds;
  bool _nudgeDefault = true;
  bool _syncDefault = true;
  bool _silenceDefault = true;
  bool _debounceDefault = true;
  bool _quietMode = false;
  bool _summarizeHostTasks = true;
  int _stewardSilenceMinutes = kPartnerStewardSilenceDefaultMinutes;
  bool _stewardSilenceDefault = true;
  final Map<_CadenceField, String> _messages = <_CadenceField, String>{};
  bool _loading = true;
  bool _readError = false;
  int _nudgeSelection = 0;
  bool _nudgeKnown = false;
  bool _nudgeWaiting = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (!_loading) {
      setState(() {
        _loading = true;
        _readError = false;
      });
    }
    try {
      final (saved: nudge, :pending) = await readCommittedProgressNudge(
        _cadence,
      );
      final bool nudgeWaiting = pending != null;
      final int? sync = await _cadence.readProgressSyncIntervalMinutes();
      final int? silence = await _silence.readMinutes();
      final int? debounce = await _control.readHostAskDebounceSeconds();
      final bool? quiet = await _quiet.read();
      final bool? summarize = await _steward.readSummarizeHostTasks();
      final int? stewardSilence = await _steward.readSilenceMinutes();
      if (!mounted) return;
      setState(() {
        _loading = false;
        _readError = false;
        _nudge = nudge ?? kPartnerProgressNudgeDefaultMinutes;
        _nudgeSync = sync ?? kPartnerProgressSyncIntervalDefaultMinutes;
        _silenceMinutes = silence ?? kDefaultSilenceLimit.inMinutes;
        _debounceSeconds = debounce ?? kPartnerHostAskDebounceDefaultSeconds;
        _nudgeDefault = nudge == null;
        _nudgeKnown = true;
        _nudgeWaiting = nudgeWaiting;
        _syncDefault = sync == null;
        _silenceDefault = silence == null;
        _debounceDefault = debounce == null;
        // 读不到（null）就保持关：默认值口径不在这里造第二份。
        _quietMode = quiet ?? false;
        // 汇总默认开：出厂口径写在 `steward_settings.dart`，这里只按它回显。
        _summarizeHostTasks = summarize ?? true;
        _stewardSilenceMinutes =
            stewardSilence ?? kPartnerStewardSilenceDefaultMinutes;
        _stewardSilenceDefault = stewardSilence == null;
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _readError = true;
      });
    }
  }

  /// 档位弹窗。三个节奏项都用「关闭」或「N 分钟」说话，不暴露内部档位。
  Future<int?> _chooseMinutes({
    required String title,
    required String subtitle,
    required List<int> choices,
    required int current,
  }) async {
    return AppCenterDialog.showWithTitle<int>(
      context,
      title: title,
      subtitle: subtitle,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          for (final int value in choices)
            SettingsChoiceRow(
              title: value == 0 ? '关闭' : '$value 分钟',
              selected: value == current,
              onTap: () => Navigator.of(context).pop(value),
            ),
        ],
      ),
    );
  }

  /// 审批提醒档位在界面上按分钟显示，写盘前由调用方乘回秒。
  Future<int?> _chooseApprovalMinutes({
    required String title,
    required String subtitle,
    required List<int> choices,
    required int currentSeconds,
  }) async {
    return AppCenterDialog.showWithTitle<int>(
      context,
      title: title,
      subtitle: subtitle,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          for (final int value in choices)
            SettingsChoiceRow(
              title: _approvalMinutesLabel(value),
              selected: value == currentSeconds,
              onTap: () => Navigator.of(context).pop(value ~/ 60),
            ),
        ],
      ),
    );
  }

  static String _approvalMinutesLabel(int seconds) {
    final int minutes = (seconds / 60).round();
    return '$minutes 分钟';
  }

  Future<void> _editNudge() async {
    final int? value = await _chooseMinutes(
      title: '电脑助手补报进展',
      subtitle: '设为关闭只影响电脑催报，不关手机跟进。',
      choices: kPartnerProgressNudgeChoices,
      current: _nudge,
    );
    if (value == null) return;
    final int selection = ++_nudgeSelection;
    final ProgressNudgeSaveResult result = await saveProgressNudgeMinutes(
      value,
      store: _cadence,
      currentClient: () =>
          AppRuntimeContainer.instance.remoteSessionPort?.client,
      onStored: (hasRetryMarker) {
        if (!mounted || selection != _nudgeSelection) return;
        setState(() {
          _nudge = value;
          _nudgeDefault = false;
          _nudgeKnown = true;
          _nudgeWaiting = hasRetryMarker;
          _messages[_CadenceField.nudge] = '已保存在手机，正在检查电脑同步';
        });
      },
    );
    if (!mounted || selection != _nudgeSelection) return;
    if (result == ProgressNudgeSaveResult.superseded) return;
    if (result == ProgressNudgeSaveResult.notSaved) {
      try {
        final (saved: local, :pending) = await readCommittedProgressNudge(
          _cadence,
        );
        final bool waiting = pending != null;
        if (!mounted || selection != _nudgeSelection) return;
        setState(() {
          _nudge = local ?? kPartnerProgressNudgeDefaultMinutes;
          _nudgeDefault = local == null;
          _nudgeKnown = true;
          _nudgeWaiting = waiting;
          _messages[_CadenceField.nudge] = '没能确认此次保存，当前档位已重新读取';
        });
      } on Object {
        if (!mounted || selection != _nudgeSelection) return;
        setState(() {
          _nudgeKnown = false;
          _nudgeWaiting = false;
          _messages[_CadenceField.nudge] = '暂时读不到当前档位，稍后重试';
        });
      }
      return;
    }
    final String local = value == 0 ? '电脑催报已设为关闭' : '已设为 $value 分钟';
    setState(() {
      _nudge = value;
      _nudgeDefault = false;
      _nudgeKnown = true;
      _nudgeWaiting = result == ProgressNudgeSaveResult.waitingToSync;
      _messages[_CadenceField.nudge] = switch (result) {
        ProgressNudgeSaveResult.waitingToSync => '$local。刚才未能同步到电脑，连上会重试。',
        ProgressNudgeSaveResult.savedWithoutRetry => '$local（未能记录自动同步）',
        ProgressNudgeSaveResult.syncedStillPending =>
          '$local，电脑已应用。下次连接时可能再同步一次。',
        _ => local,
      };
    });
  }

  Future<void> _editSync() async {
    final int? value = await _chooseMinutes(
      title: '进展汇报最短间隔',
      subtitle: '审批和阻塞不受这个间隔限制。',
      choices: kPartnerProgressSyncIntervalChoices,
      current: _nudgeSync,
    );
    if (value == null) return;
    final bool ok = await _cadence.writeProgressSyncIntervalMinutes(value);
    if (!mounted) return;
    if (!ok) {
      setState(() => _messages[_CadenceField.sync] = '没改成');
      return;
    }
    setState(() {
      _nudgeSync = value;
      _syncDefault = false;
      _messages[_CadenceField.sync] = '已改成每 $value 分钟';
    });
  }

  Future<void> _editSilence() async {
    final int? value = await AppCenterDialog.showWithTitle<int>(
      context,
      title: '静默上限',
      subtitle: '仅经典模式生效，不影响任务监控。',
      child: _SilenceDialog(initialMinutes: _silenceMinutes),
    );
    if (value == null) return;
    if (value < kPartnerSilenceLimitMinMinutes ||
        value > kPartnerSilenceLimitMaxMinutes) {
      if (!mounted) return;
      setState(
        () => _messages[_CadenceField.silence] = '沉默上限 没改成：只接受 5 到 60 的整数',
      );
      return;
    }
    final bool ok = await _silence.writeMinutes(value);
    if (!mounted) return;
    if (!ok) {
      setState(
        () => _messages[_CadenceField.silence] = '沉默上限 没改成：只接受 5 到 60 的整数',
      );
      return;
    }
    setState(() {
      _silenceMinutes = value;
      _silenceDefault = false;
      _messages[_CadenceField.silence] = '已改成 $value 分钟';
    });
  }

  Future<void> _editDebounce() async {
    // 弹窗给出的是分钟数；写盘前乘回秒，允许档位与默认值仍由存储层守。
    final int? minutes = await _chooseApprovalMinutes(
      title: '等你批准的提醒',
      subtitle: '人自己开着的会话，审批卡等多久还没人答就提醒你一次',
      choices: kPartnerHostAskDebounceChoices,
      currentSeconds: _debounceSeconds,
    );
    if (minutes == null) return;
    final int value = minutes * 60;
    final bool ok = await _control.writeHostAskDebounceSeconds(value);
    if (!ok) {
      if (mounted) setState(() => _messages[_CadenceField.debounce] = '没改成');
      return;
    }
    await AppRuntimeContainer.instance.refreshHostAskDebounceSecondsFromPrefs();
    if (!mounted) return;
    setState(() {
      _debounceSeconds = value;
      _debounceDefault = false;
      _messages[_CadenceField.debounce] = '已改成 $minutes 分钟';
    });
  }

  /// 开关：点一下立刻写盘，不设保存按钮（本页既有纪律）。
  ///
  /// 写盘失败只改页脚提示，**不动**开关位置——界面显示的状态必须是盘上真状态，
  /// 否则用户看到「开着」而盘上没写进去，下次冷启又变回来。
  Future<void> _toggleQuiet(bool value) async {
    final bool ok = await _quiet.write(value);
    if (!ok) {
      if (mounted) setState(() => _messages[_CadenceField.quiet] = '安静模式 没改成');
      return;
    }
    // 拨完立刻让在场协调器重读一次盘（设计 §2.4）。
    //
    // 协调器把安静模式缓存成一个布尔（停顿决策走同步定时器路径，读不了盘），
    // 缓存只在启动与这里刷新。**不轮询**：这个开关只有本页能改，轮询是白耗电。
    // 协调器没起来（冷启未到伙伴页）时它是 null，下次启动读盘自然生效。
    await PresenceCoordinator.active?.refreshQuietMode();
    if (!mounted) return;
    setState(() {
      _quietMode = value;
      _messages[_CadenceField.quiet] = value ? '安静模式已开启' : '安静模式已关闭';
    });
  }

  /// 汇总开关：拨一下就生效，不等保存按钮。
  Future<void> _toggleSummarize(bool value) async {
    final bool ok = await _steward.writeSummarizeHostTasks(value);
    if (!ok) {
      if (mounted) setState(() => _messages[_CadenceField.summarize] = '没改成');
      return;
    }
    // 判据在进程里缓存了这两个开关（静止窗走同步定时器路径，读不了盘），
    // 拨完立刻推一份进去；没起来（冷启未进远控页）时下次启动读盘自然生效。
    final StewardGate? gate = StewardGate.instance;
    gate?.applySettings(gate.settings.copyWith(summarizeHostTasks: value));
    if (!mounted) return;
    setState(() {
      _summarizeHostTasks = value;
      _messages[_CadenceField.summarize] = value
          ? '电脑上的活干完了会由伙伴说一声'
          : '电脑上的活干完了只提醒，不进对话';
    });
  }

  /// 静止等待时长：电脑上的活收尾后，人工静止多久才由伙伴接管。
  Future<void> _editStewardSilence() async {
    final int? value = await _chooseMinutes(
      title: '电脑上的活干完后等多久说',
      subtitle: '你还在看或还在打字就往后顺延',
      choices: kPartnerStewardSilenceChoices,
      current: _stewardSilenceMinutes,
    );
    if (value == null) return;
    final bool ok = await _steward.writeSilenceMinutes(value);
    if (!ok) {
      if (mounted) setState(() => _messages[_CadenceField.steward] = '没改成');
      return;
    }
    final StewardGate? gate = StewardGate.instance;
    gate?.applySettings(
      gate.settings.copyWith(silenceWindow: Duration(minutes: value)),
    );
    if (!mounted) return;
    setState(() {
      _stewardSilenceMinutes = value;
      _stewardSilenceDefault = false;
      _messages[_CadenceField.steward] = '已改成等 $value 分钟';
    });
  }

  String _withDefault(int value, bool isDefault) {
    return isDefault ? '$value 分钟（默认）' : '$value 分钟';
  }

  String _approvalLabel(int seconds, bool isDefault) {
    final String label = _approvalMinutesLabel(seconds);
    return isDefault ? '$label（默认）' : label;
  }

  Widget _withFeedback(_CadenceField field, Widget row) {
    final String? message = _messages[field];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        row,
        if (message != null) SettingsCaption(message, live: true),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return SettingsPageShell(
      title: '沟通与协同',
      child: SettingsPageBody(
        children: <Widget>[
          if (_loading)
            const SettingsCaption('正在读取沟通设置', live: true)
          else if (_readError) ...<Widget>[
            const SettingsCaption('暂时读不到当前设置。没有更改任何档位。', live: true),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: AppButton(
                label: '重新读取',
                variant: AppButtonVariant.text,
                onPressed: _load,
              ),
            ),
          ] else ...<Widget>[
            const SettingsHeading(
              '电脑工作',
              key: AutomationKeys.partnerSettingsHotConfig,
            ),
            _withFeedback(
              _CadenceField.nudge,
              SettingsRow(
                endIcon: AppIcons.chevronDown,
                icon: AppIcons.bellRing,
                title: '电脑助手补报进展',
                value: !_nudgeKnown
                    ? '未读取'
                    : _nudge == 0
                    ? '关闭'
                    : _withDefault(_nudge, _nudgeDefault),
                rowKey: AutomationKeys.settingsCadenceNudge,
                onTap: _nudgeKnown ? _editNudge : _load,
                subtitle:
                    _nudgeWaiting && !_messages.containsKey(_CadenceField.nudge)
                    ? '进入本页时尚未同步'
                    : null,
              ),
            ),
            const SettingsRule(indent: SettingsHomeTokens.rowRuleInset),
            _withFeedback(
              _CadenceField.sync,
              SettingsRow(
                endIcon: AppIcons.chevronDown,
                icon: AppIcons.repeat,
                title: '进展汇报最短间隔',
                value: _withDefault(_nudgeSync, _syncDefault),
                rowKey: AutomationKeys.settingsCadenceSyncInterval,
                onTap: _editSync,
              ),
            ),
            const SettingsRule(indent: SettingsHomeTokens.rowRuleInset),
            _withFeedback(
              _CadenceField.debounce,
              SettingsRow(
                endIcon: AppIcons.chevronDown,
                icon: AppIcons.navConversation,
                title: '等你批准的提醒',
                value: _approvalLabel(_debounceSeconds, _debounceDefault),
                rowKey: AutomationKeys.partnerHotConfigAskDebounce,
                onTap: _editDebounce,
              ),
            ),
            const SettingsRule(indent: SettingsHomeTokens.rowRuleInset),
            _withFeedback(
              _CadenceField.summarize,
              SettingsSwitchRow(
                icon: AppIcons.navConversation,
                title: '干完了让伙伴说一声',
                subtitle: _summarizeHostTasks ? '汇报进对话' : '只发提醒',
                value: _summarizeHostTasks,
                onChanged: _toggleSummarize,
              ),
            ),
            const SettingsRule(indent: SettingsHomeTokens.rowRuleInset),
            _withFeedback(
              _CadenceField.steward,
              SettingsRow(
                endIcon: AppIcons.chevronDown,
                icon: AppIcons.timerOff,
                title: '干完后等多久说',
                value: _withDefault(
                  _stewardSilenceMinutes,
                  _stewardSilenceDefault,
                ),
                subtitle: '开启完成汇报时使用',
                onTap: _editStewardSilence,
              ),
            ),
            const SizedBox(height: AppSpacing.xl),
            const SettingsHeading('伙伴主动沟通'),
            _withFeedback(
              _CadenceField.silence,
              SettingsRow(
                endIcon: AppIcons.chevronDown,
                icon: AppIcons.timerOff,
                title: '经典静默上限',
                value: _withDefault(_silenceMinutes, _silenceDefault),
                subtitle: '不影响当前任务监控',
                rowKey: AutomationKeys.partnerHotConfigSilenceLimit,
                onTap: _editSilence,
              ),
            ),
            const SettingsRule(indent: SettingsHomeTokens.rowRuleInset),
            _withFeedback(
              _CadenceField.quiet,
              SettingsSwitchRow(
                icon: AppIcons.moon,
                title: '安静模式',
                subtitle: '少做主动动作',
                value: _quietMode,
                onChanged: _toggleQuiet,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 沉默兜底输入：分钟数 + 取消/保存。
class _SilenceDialog extends StatefulWidget {
  const _SilenceDialog({required this.initialMinutes});

  final int initialMinutes;

  @override
  State<_SilenceDialog> createState() => _SilenceDialogState();
}

class _SilenceDialogState extends State<_SilenceDialog> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: '${widget.initialMinutes}');
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        AppInput(
          key: AutomationKeys.partnerHotConfigSilenceLimit,
          label: '分钟（5 到 60）',
          hint: '例如 20',
          controller: _controller,
          autofocus: true,
          keyboardType: TextInputType.number,
        ),
        const SizedBox(height: AppSpacing.lg),
        AppDialogActions(
          confirmLabel: '保存',
          confirmKey: AutomationKeys.partnerHotConfigSilenceLimitSave,
          onConfirm: () =>
              Navigator.of(context).pop(int.tryParse(_controller.text)),
          onCancel: () => Navigator.of(context).pop(),
        ),
      ],
    );
  }
}
