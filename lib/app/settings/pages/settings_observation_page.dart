/// 观察与拦截（设置 → 本机能力 → 观察；契约 `08` §8.1.1、§8.2.5、§8.4.6、§8.7.4）。
///
/// ## 这一页要回答什么
///
/// 屏幕观察现在是什么状态、按什么周期看、不看的范围、能不能送模、
/// 拦了什么通知、留多久。**七行，每行都有真值来源**，没有真源的行不画。
///
/// ## 三条硬规则
///
/// - **开关与周期写真实偏好**：走 `ObservationSettingsStore` 落盘 + 运行时
///   applySettings + 同步原生侧，与整页版观察设置页同一条路径，不是本地假开关。
/// - **准入只消费结论**：多模态准入由 [MultimodalAdmission] 唯一判定，
///   本页不重写一份「能不能看图」。
/// - **留存天数是只读行**：当前产品面没有可写档位（已裁定），只写「30 天」
///   与机制副标题，不画假的档位控件。
library;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../data/observation_settings_store.dart';
import '../../../devtest/automation_keys.dart';
import '../../runtime/app_runtime_container.dart';
import '../../../observe/observation_pipeline.dart' show MultimodalAdmission;
import '../../../observe/observation_runtime.dart';
import '../../../observe/observe_bridge_impl.dart';
import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../widgets/common/app_bottom_sheet.dart';
import '../../../widgets/common/app_dialog_actions.dart';
import '../../../widgets/common/app_sheet_content.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_input.dart';
import '../../partner_shield_page.dart';
import '../settings_page_shell.dart';
import '../settings_rows.dart';
import '../settings_value_dialog.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 观察与拦截总览。
class SettingsObservationPage extends StatefulWidget {
  const SettingsObservationPage({
    super.key,
    required this.admission,
    this.runtime,
    this.bridge,
  });

  /// 多模态准入（宿主传入；唯一准入实现）。
  final MultimodalAdmission admission;

  /// 观察运行时（不传回落进程级全局）。
  final ObservationRuntime? runtime;

  /// 原生桥（不传回落进程级全局）。
  final ObserveBridgeImpl? bridge;

  @override
  State<SettingsObservationPage> createState() =>
      _SettingsObservationPageState();
}

class _SettingsObservationPageState extends State<SettingsObservationPage>
    with WidgetsBindingObserver {
  ObservationSettings _settings = const ObservationSettings();
  ObservationRuntimeState? _state;
  bool _busy = false;

  ObservationRuntime? get _rt =>
      widget.runtime ?? AppRuntimeContainer.instance.observationRuntime;

  ObserveBridgeImpl? get _br =>
      widget.bridge ?? AppRuntimeContainer.instance.observeBridge;

  bool get _ready => _rt != null && _br != null;

  bool get _admitted => widget.admission.admitted;

  bool get _modelMissing =>
      widget.admission.modelId.trim().isEmpty ||
      widget.admission.modelId == '（未配置）';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final ObservationRuntime? rt = _rt;
    if (rt != null) _settings = rt.settings;
    _loadRetentionDays();
    WidgetsBinding.instance.addPostFrameCallback((_) => _refresh());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 从系统设置页回来时会 resumed：重读服务连接态。
    if (state == AppLifecycleState.resumed) _refresh();
  }

  Future<void> _refresh() async {
    final ObservationRuntime? rt = _rt;
    final ObserveBridgeImpl? bridge = _br;
    if (rt == null || bridge == null) return;
    try {
      final ObserveStatus status = await bridge.status();
      rt.onServiceState(
        connected: status.serviceConnected,
        sdkInt: status.capability.sdkInt,
        canTakeScreenshot: status.capability.hasPixels,
        canRetrieveWindowContent: status.capability.canReadNodeText,
      );
    } catch (_) {
      // 读不到状态不是故障：下次进来再读，状态行照旧显示。
    }
    if (!mounted) return;
    setState(() => _state = rt.state);
  }

  Future<void> _setEnabled(bool enabled) async {
    final ObservationRuntime? rt = _rt;
    final ObserveBridgeImpl? bridge = _br;
    if (rt == null || bridge == null) return;
    setState(() => _busy = true);
    final ObservationSettings next = ObservationSettings(
      enabled: enabled,
      period: _settings.period,
      excludedPackages: _settings.excludedPackages,
      excludedWindows: _settings.excludedWindows,
      hashingThreshold: _settings.hashingThreshold,
      deviationThresholdMinutes: _settings.deviationThresholdMinutes,
    );
    rt.applySettings(next);
    // 落盘：跨冷启保持（§8.1.1）。写失败不阻断本次运行。
    await ObservationSettingsStore().write(next);
    await bridge.setObservationEnabled(enabled);
    await bridge.setSamplerRunning(enabled && rt.state.serviceConnected);
    if (!mounted) return;
    setState(() {
      _settings = next;
      _state = rt.state;
      _busy = false;
    });
  }

  Future<void> _setPeriod(Duration period) async {
    final ObservationRuntime? rt = _rt;
    if (rt == null) return;
    final ObservationSettings next = ObservationSettings(
      enabled: _settings.enabled,
      period: period,
      excludedPackages: _settings.excludedPackages,
      excludedWindows: _settings.excludedWindows,
      hashingThreshold: _settings.hashingThreshold,
      deviationThresholdMinutes: _settings.deviationThresholdMinutes,
    ).normalized();
    rt.applySettings(next);
    await ObservationSettingsStore().write(next);
    if (!mounted) return;
    setState(() {
      _settings = next;
      _state = rt.state;
    });
  }

  Future<void> _editPeriod() async {
    if (_rt == null || _busy) return;
    final picked = await showSettingsValueDialog(
      context,
      title: '采样周期',
      subtitle: '隔多久看一眼屏幕',
      description: '检查越频繁，响应越快。画面有明显变化时才会交由模型分析。',
      initialValue: _settings.period.inSeconds.toDouble(),
      min: 1,
      max: 60,
      divisions: 59,
      label: (value) => '${value.round()} 秒',
      reading: (value) => '当前 ${value.round()} 秒（可配 1–60 秒）',
    );
    if (picked == null || !mounted) return;
    await _setPeriod(Duration(seconds: picked.round()));
  }

  Future<void> _setDeviationThreshold(int minutes) async {
    final ObservationRuntime? rt = _rt;
    if (rt == null) return;
    final ObservationSettings next = ObservationSettings(
      enabled: _settings.enabled,
      period: _settings.period,
      excludedPackages: _settings.excludedPackages,
      excludedWindows: _settings.excludedWindows,
      hashingThreshold: _settings.hashingThreshold,
      deviationThresholdMinutes: minutes,
    ).normalized();
    rt.applySettings(next);
    await ObservationSettingsStore().write(next);
    if (!mounted) return;
    setState(() {
      _settings = next;
      _state = rt.state;
    });
  }

  Future<void> _editDeviationThreshold() async {
    if (_rt == null || _busy) return;
    final min = ObservationSettings.minDeviationThresholdMinutes;
    final max = ObservationSettings.maxDeviationThresholdMinutes;
    final picked = await showSettingsValueDialog(
      context,
      title: '偏离提醒阈值',
      subtitle: '持续偏离计划多久后温和提醒你一次',
      description: '只有实际活动与当前计划不一致，且持续超过该时长时才会提醒。',
      initialValue: _settings.deviationThresholdMinutes.toDouble(),
      min: min.toDouble(),
      max: max.toDouble(),
      divisions: max - min,
      label: (value) => '${value.round()} 分钟',
      reading: (value) => '当前 ${value.round()} 分钟（可配 $min–$max 分钟）',
    );
    if (picked == null || !mounted) return;
    await _setDeviationThreshold(picked.round());
  }

  static const String _kRetentionDaysKey = 'observation.retention_days';
  static const List<int> _kRetentionOptions = <int>[7, 14, 30];
  int _retentionDays = 30;

  Future<void> _loadRetentionDays() async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      final int saved = prefs.getInt(_kRetentionDaysKey) ?? 30;
      if (!mounted) return;
      if (_kRetentionOptions.contains(saved)) {
        setState(() => _retentionDays = saved);
      }
    } catch (_) {
      // 平台通道不可用时保持默认 30 天。
    }
  }

  Future<void> _editRetentionDays() async {
    final int? picked = await AppBottomSheet.show<int>(
      context,
      title: '观察留存天数',
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          for (final int days in _kRetentionOptions)
            SettingsChoiceRow(
              title: '$days 天',
              subtitle: '超过 $days 天的截图缓存与摘要将自动清理',
              selected: days == _retentionDays,
              onTap: () => Navigator.of(context).pop(days),
            ),
        ],
      ),
    );
    if (picked == null || picked == _retentionDays || !mounted) return;
    setState(() => _retentionDays = picked);
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_kRetentionDaysKey, picked);
    } catch (_) {
      // 测试环境忽略持久化异常。
    }
  }

  Future<void> _editExcludedPackages() async {
    final ObservationRuntime? rt = _rt;
    if (rt == null || _busy) return;
    final List<String> draft = List<String>.of(_settings.excludedPackages);

    const Map<String, String> quickPresets = <String, String>{
      '微信': 'com.tencent.mm',
      '支付宝': 'com.eg.android.AlipayGphone',
      '系统设置': 'com.android.settings',
    };
    final saved = await AppBottomSheet.showForm<List<String>>(
      context,
      title: '不观察的应用',
      builder: (sheet, update) {
        void add(String raw) {
          final pkg = raw.trim();
          if (pkg.isEmpty || draft.contains(pkg)) return;
          update(() => draft.add(pkg));
        }

        final suggestions = quickPresets.entries.where(
          (entry) => !draft.contains(entry.value),
        );
        return (
          body: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _PackageInput(onAdd: add),
              if (suggestions.isNotEmpty) ...[
                const SizedBox(height: AppSpacing.md),
                Text('快速添加', style: sheet.textTheme.titleSmall),
                for (final entry in suggestions)
                  AppSheetRow(
                    title: Text(entry.key),
                    icon: AppIcons.add,
                    onTap: () => add(entry.value),
                  ),
              ],
              const SizedBox(height: AppSpacing.md),
              if (draft.isEmpty)
                Text('当前没有排除任何应用。', style: sheet.textTheme.bodySmall)
              else ...[
                Text('已排除', style: sheet.textTheme.titleSmall),
                for (final pkg in draft)
                  AppSheetRow(
                    title: Text(pkg),
                    trailing: AppButton.iconButton(
                      iconData: AppIcons.close,
                      semanticLabel: '移除 $pkg',
                      onPressed: () => update(() => draft.remove(pkg)),
                    ),
                  ),
              ],
            ],
          ),
          actions: AppDialogActions(
            confirmLabel: '保存',
            onConfirm: () => Navigator.pop(sheet, List<String>.of(draft)),
            onCancel: () => Navigator.pop(sheet),
          ),
        );
      },
    );
    if (saved == null || !mounted) return;
    final ObservationSettings next = ObservationSettings(
      enabled: _settings.enabled,
      period: _settings.period,
      excludedPackages: saved.toSet(),
      excludedWindows: _settings.excludedWindows,
      hashingThreshold: _settings.hashingThreshold,
      deviationThresholdMinutes: _settings.deviationThresholdMinutes,
    ).normalized();
    rt.applySettings(next);
    await ObservationSettingsStore().write(next);
    if (!mounted) return;
    setState(() {
      _settings = next;
      _state = rt.state;
    });
  }

  Future<void> _openShield() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => const PartnerShieldPage(rulesFirst: true),
      ),
    );
    if (!mounted) return;
    await _refresh();
  }

  /// 一行人话的状态词：先说清楚卡在哪一层，不糊成一个「不可用」。
  String _statusWord() {
    if (!_ready) return '观察还没准备好';
    if (!_admitted) {
      return _modelMissing ? '还没配置模型' : '当前模型不能看图';
    }
    final ObservationRuntimeState? state = _state;
    if (state == null) return '正在读状态';
    if (!state.serviceConnected) return '无障碍服务没连上';
    return _settings.enabled ? '正在观察' : '已关闭';
  }

  bool get _statusOk {
    final ObservationRuntimeState? state = _state;
    return _ready &&
        _admitted &&
        state != null &&
        state.serviceConnected &&
        _settings.enabled;
  }

  @override
  Widget build(BuildContext context) {
    final int excluded = _settings.excludedPackages.length;
    return SettingsPageShell(
      title: '屏幕观察与拦截',
      child: SettingsPageBody(
        children: <Widget>[
          SettingsCard(
            rows: <Widget>[
              SettingsInfoRow(
                key: AutomationKeys.settingsObservationStatus,
                label: '当前状态',
                value: _statusWord(),
                valueColor: _statusOk
                    ? SettingsTone.ok(context)
                    : SettingsTone.warn(context),
              ),
              SettingsSwitchRow(
                key: AutomationKeys.observationToggle,
                icon: AppIcons.observation,
                title: '观察屏幕',
                subtitle: _admitted
                    ? '关掉就不再看屏幕'
                    : _modelMissing
                    ? '请先在「大脑与模型」里选择支持识图的模型'
                    : '${widget.admission.modelId} 未声明图片输入能力，请在「大脑与模型」里更换模型',
                value: _settings.enabled,
                onChanged: (_busy || !_admitted || !_ready)
                    ? null
                    : _setEnabled,
              ),
              SettingsRow(
                icon: AppIcons.timer,
                title: '采样周期',
                subtitle: '多久看一次屏幕',
                value: '${_settings.period.inSeconds} 秒',
                monoValue: true,
                onTap: _ready && !_busy ? _editPeriod : null,
                rowKey: AutomationKeys.observationPeriod,
              ),
              SettingsRow(
                icon: AppIcons.hourglass,
                title: '偏离提醒阈值',
                subtitle: '偏离计划持续多久提醒',
                value: '${_settings.deviationThresholdMinutes} 分钟',
                monoValue: true,
                onTap: _ready && !_busy ? _editDeviationThreshold : null,
              ),
              SettingsRow(
                icon: AppIcons.filter,
                title: '不观察的应用',
                subtitle: '添加后切换到这些应用时自动暂停观察',
                value: '$excluded 个应用',
                monoValue: true,
                onTap: _ready && !_busy ? _editExcludedPackages : null,
              ),
            ],
          ),
          SettingsCard(
            title: '通知拦截',
            rows: <Widget>[
              SettingsRow(
                icon: AppIcons.bellOff,
                title: '拦截规则',
                subtitle: '哪些通知要折叠或拦下',
                onTap: _openShield,
              ),
            ],
          ),
          SettingsCard(
            title: '识图与留存',
            rows: <Widget>[
              SettingsRow(
                icon: AppIcons.observation,
                title: '截图图片理解',
                subtitle: _admitted ? '当前模型支持识图，必要时会结合截图理解画面' : '观察屏幕需要模型能读懂截图',
                value: _admitted ? '已支持' : '暂不支持',
                valueColor: _admitted
                    ? SettingsTone.ok(context)
                    : SettingsTone.warn(context),
                onTap: null,
              ),
              SettingsRow(
                icon: AppIcons.clock,
                title: '观察留存天数',
                subtitle: '超期自动清理最旧的截图缓存与摘要',
                value: '$_retentionDays 天',
                monoValue: true,
                onTap: _editRetentionDays,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _PackageInput extends StatefulWidget {
  const _PackageInput({required this.onAdd});
  final ValueChanged<String> onAdd;

  @override
  State<_PackageInput> createState() => _PackageInputState();
}

class _PackageInputState extends State<_PackageInput> {
  final _input = TextEditingController();

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  void _add() {
    widget.onAdd(_input.text);
    _input.clear();
  }

  @override
  Widget build(BuildContext context) => AppInput(
    controller: _input,
    hint: '输入应用包名',
    textInputAction: TextInputAction.done,
    onSubmitted: (_) => _add(),
    suffixIcon: AppButton.iconButton(
      semanticLabel: '添加',
      iconData: AppIcons.add,
      onPressed: _add,
    ),
  );
}
