/// 「记忆与成长」二级页：人物、巩固、备份与记忆维护。
library;

import '../../../widgets/common/app_date_time_picker.dart';

import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/partner/companion_profile.dart';
import '../../../core/partner/partner_copy.dart';
import '../../../data/memory/memory_store.dart';
import '../../../data/memory/memory_trash.dart';
import '../../../data/memory/person_table.dart';
import '../../../data/partner_data_layer.dart';
import '../../../devtest/automation_keys.dart';
import '../../runtime/app_runtime_container.dart';
import '../../runtime/memory_interval_preferences.dart';
import '../../../present/backup_scheduler.dart';
import '../../../router/consolidation.dart' show ConsolidationRunResult;
import '../../../router/consolidation_schedule.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/common_copy.dart';
import '../../../widgets/common/app_dialog_actions.dart';
import '../../../widgets/common/app_center_dialog.dart';
import '../../../widgets/common/app_confirm_dialog.dart';
import '../../../widgets/common/app_input.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/semantic_colors.dart';
import '../../../widgets/common/app_empty_state.dart';
import '../../../widgets/common/app_tap_target.dart';
import '../../../widgets/common/wheel_time_picker_dialog.dart';
import '../../../widgets/common/app_toast.dart';
import '../../../worker/consolidation_assembly.dart';
import '../../backup_page.dart';
import '../../bundle_page.dart';
import '../../kept_unsnapshotted_page.dart';
import '../../memory_forget_page.dart';
import '../../memory_trash_page.dart';
import '../../partner_fingerprint_page.dart';
import '../../partner_settings_sections.dart'
    show consolidateOutcomeWord, kMemoryToolsNotReadyNote;
import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_typography.dart';
import '../settings_page_shell.dart';
import '../settings_rows.dart';
import 'memory_clear_runner.dart'
    show ClearMemoryOutcome, describeClearScope, runClearMemory;

import 'package:dshpartner/core/theme/app_icons.dart';

/// 记忆页。四个依赖可注入，缺省取全局装配。
class SettingsMemoryPage extends StatefulWidget {
  const SettingsMemoryPage({
    super.key,
    this.layer,
    this.personaKey,
    this.consolidationReader,
    this.assemblyReader,
    this.clock,
  });

  final PartnerDataLayer? layer;
  final String? personaKey;
  final MutableConsolidationConfigReader? consolidationReader;
  final ConsolidationAssembly? Function()? assemblyReader;
  final DateTime Function()? clock;

  @override
  State<SettingsMemoryPage> createState() => _SettingsMemoryPageState();
}

class _SettingsMemoryPageState extends State<SettingsMemoryPage> {
  String _peopleWord = '正在读';
  String _keptWord = '正在读';
  String _trashWord = '正在读';
  String? _runWord;
  bool _busy = false;

  PartnerDataLayer? get _layer =>
      widget.layer ?? AppRuntimeContainer.instance.partnerDataLayer;

  MutableConsolidationConfigReader? get _reader =>
      widget.consolidationReader ??
      AppRuntimeContainer.instance.consolidationConfigReader;

  ConsolidationAssembly? Function()? get _assemblyReader =>
      widget.assemblyReader ??
      () => AppRuntimeContainer.instance.consolidationAssembly;

  String? get _personaKey {
    final String? explicit = widget.personaKey;
    if (explicit != null && explicit.isNotEmpty) return explicit;
    final PartnerDataLayer? layer = _layer;
    if (layer == null || layer.personaKeys.isEmpty) return null;
    return CompanionProfileStore.resolveActiveKey(layer.personaKeys);
  }

  PersonTable? get _table {
    final PartnerDataLayer? layer = _layer;
    final String? key = _personaKey;
    if (layer == null || key == null) return null;
    return PersonTable(
      partnerDatabase: layer.partnerDatabase,
      clock: widget.clock,
    );
  }

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final String? key = _personaKey;
    final PersonTable? table = _table;
    String people = '读不到';
    if (key != null && table != null) {
      try {
        final List<PersonRow> rows = await table.list(key);
        people = '${rows.length} 位';
      } on Object {
        people = '读不到';
      }
    }
    final PartnerDataLayer? layer = _layer;
    String trash = '读不到';
    if (key != null && layer != null) {
      try {
        trash = '${MemoryTrashService(jail: layer.jail).list(key).length} 项';
      } on Object {
        trash = '读不到';
      }
    }
    String kept = '读不到';
    if (key != null && layer != null) {
      try {
        final List<MemoryRepairOutcome> pending = await layer.memoryStore
            .pendingKeptUnsnapshotted(key);
        kept = pending.isEmpty ? '没有等你决定的记录' : '${pending.length} 条记录等你决定去留';
      } on Object {
        kept = '读不到';
      }
    }
    if (!mounted) return;
    setState(() {
      _peopleWord = people;
      _trashWord = trash;
      _keptWord = kept;
    });
  }

  Future<void> _editInterval() async {
    final MutableConsolidationConfigReader? reader = _reader;
    if (reader == null) return;
    await AppCenterDialog.showBuilder<bool>(
      context,
      builder: (_) => _MemoryIntervalDialog(
        initialHours: reader.read().minIntervalHours,
        onSave: (int hours) async {
          final result = await saveMemoryIntervalHours(
            reader: reader,
            hours: hours,
          );
          if (mounted && result == MemoryIntervalSaveResult.saved) {
            setState(() {});
          }
          return result;
        },
      ),
    );
  }

  Future<void> _editSuppress() async {
    final MutableConsolidationConfigReader? reader = _reader;
    if (reader == null) return;
    final List<SuppressWindow>? next =
        await AppCenterDialog.showWithTitle<List<SuppressWindow>>(
          context,
          title: '抑制时段',
          subtitle: '这几段时间里不做记忆整理',
          child: _SuppressWindowsDialog(windows: reader.read().suppressWindows),
        );
    if (next == null) return;
    reader.config = reader.read().copyWith(suppressWindows: next);
    if (!mounted) return;
    setState(() => _runWord = '抑制时段现在是 ${next.length} 段');
  }

  Future<void> _runOnce() async {
    final ConsolidationAssembly? assembly = _assemblyReader?.call();
    final String? key = _personaKey;
    if (assembly == null || key == null || _busy) return;
    setState(() {
      _busy = true;
      _runWord = '正在跑一轮';
    });
    String? skipped;
    String? portraitFailure;
    final ConsolidationRunResult? result = await runConsolidationOnce(
      assembly: assembly,
      personaKey: key,
      ignoreScheduleGates: true,
      onSkipped: (String code) => skipped = code,
      onPortraitFailed: (String code) => portraitFailure = code,
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      _runWord = consolidateOutcomeWord(
        result: result,
        skippedCode: skipped,
        portraitFailure: portraitFailure,
      );
    });
  }

  Future<void> _push(Widget page) async {
    await Navigator.of(context)
        .push<void>(MaterialPageRoute<void>(builder: (_) => page));
    if (mounted) await _load();
  }

  Future<void> _openPeople() async {
    final PartnerDataLayer? layer = _layer;
    final String? key = _personaKey;
    if (layer == null || key == null) return;
    await _push(PartnerFingerprintPage(personaKey: key, personTable: _table));
  }

  Future<void> _openClear() async {
    final PartnerDataLayer? layer = _layer;
    final PersonTable? table = _table;
    final String? key = _personaKey;
    if (layer == null || table == null || key == null || _busy) return;
    final String scope = await describeClearScope(
      layer: layer,
      table: table,
      personaKey: key,
    );
    if (!mounted) return;
    final bool? confirmed = await AppConfirmDialog.show(
      context,
      title: '清空记忆',
      content: scope,
      confirmLabel: '清空',
      destructive: true,
      irreversible: true,
    );
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true);
    final ClearMemoryOutcome outcome = await runClearMemory(
      layer: layer,
      table: table,
      personaKey: key,
      context: context,
    );
    if (!mounted) return;
    final (String word, ToastType toastType) = switch (outcome) {
      ClearMemoryOutcome.cleared => (
        '已清空${PartnerCopy.pronoun}的记忆并重建基础骨架',
        ToastType.success,
      ),
      ClearMemoryOutcome.deleteFailed => ('没清干净，删库或删目录这一步没过', ToastType.error),
      ClearMemoryOutcome.rebuildFailed => (
        '旧记忆已删，但重建基础骨架没成功，请重试',
        ToastType.warning,
      ),
    };
    setState(() {
      _busy = false;
      _runWord = word;
    });
    AppToast.show(context, message: word, type: toastType);
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final PartnerDataLayer? layer = _layer;
    final String? key = _personaKey;
    final bool ready = layer != null && key != null;
    final String toolsNote = kMemoryToolsNotReadyNote;
    final MutableConsolidationConfigReader? reader = _reader;
    final ConsolidationScheduleConfig? config = reader?.read();
    final ConsolidationAssembly? assembly = _assemblyReader?.call();
    final BackupScheduler? scheduler = BackupScheduler.shared;
    const notReady = '记忆暂时无法读取';
    return SettingsPageShell(
      title: '记忆与成长',
      child: SettingsPageBody(
        children: <Widget>[
          Column(
            key: AutomationKeys.partnerSettingsMemory,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SettingsCard(
                title: '${PartnerCopy.pronoun}的记忆',
                rows: [
                  SettingsRow(
                    icon: AppIcons.users,
                    title: '人物表',
                    subtitle: '${PartnerCopy.pronoun}记住的人、关系、宠物、地点',
                    value: _peopleWord,
                    monoValue: _peopleWord.endsWith('位'),
                    rowKey: AutomationKeys.settingsMemoryOpenPeople,
                    onTap: ready ? _openPeople : null,
                  ),
                  SettingsRow(
                    icon: AppIcons.history,
                    title: '待确认记忆',
                    subtitle: '上次中断尚未保存完整的记录',
                    value: _keptWord,
                    rowKey: AutomationKeys.partnerMemoryKeptUnsnapshotted,
                    onTap: ready
                        ? () => _push(
                            KeptUnsnapshottedPage(
                              store: layer.memoryStore,
                              personaKey: key,
                            ),
                          )
                        : null,
                  ),
                ],
              ),
              SettingsCard(
                title: '整理安排',
                rows: [
                  SettingsRow(
                    icon: AppIcons.timer,
                    title: '记忆整理频率',
                    subtitle: '两轮之间至少隔多久',
                    value: config == null
                        ? '读不到'
                        : '${config.minIntervalHours} 小时',
                    monoValue: config != null,
                    rowKey: AutomationKeys.partnerConsolidateInterval,
                    onTap: reader == null ? null : _editInterval,
                  ),
                  SettingsRow(
                    icon: AppIcons.bellOff,
                    title: '抑制时段',
                    subtitle: '这些时段暂停自动整理',
                    value: config == null
                        ? '读不到'
                        : '${config.suppressWindows.length} 段',
                    monoValue: config != null,
                    rowKey: AutomationKeys.partnerConsolidateSuppress,
                    onTap: reader == null ? null : _editSuppress,
                  ),
                  SettingsRow(
                    icon: AppIcons.play,
                    title: '手动跑一次',
                    subtitle: assembly == null ? '记忆整理服务暂未就绪' : '现在运行一轮记忆整理',
                    value: _runWord ?? '点这里跑一轮',
                    showChevron: false,
                    rowKey: AutomationKeys.partnerConsolidateRunOnce,
                    onTap: assembly == null || !ready || _busy
                        ? null
                        : _runOnce,
                  ),
                ],
              ),
              SettingsCard(
                title: '备份与迁移',
                rows: [
                  SettingsRow(
                    icon: AppIcons.archive,
                    title: '备份',
                    subtitle: '立即备份或按日期恢复',
                    value: scheduler == null ? '自动备份未运行' : '自动备份已运行',
                    rowKey: AutomationKeys.partnerMemoryBackup,
                    onTap: () => _push(BackupPage(scheduler: scheduler)),
                  ),
                  SettingsRow(
                    icon: AppIcons.arrowLeftRight,
                    title: '导出与导入',
                    subtitle: ready
                        ? '打包备份或从文件恢复${PartnerCopy.pronoun}的记忆'
                        : notReady,
                    rowKey: AutomationKeys.partnerMemoryExport,
                    onTap: ready
                        ? () => _push(BundlePage(dataLayer: layer))
                        : null,
                  ),
                ],
              ),
              SettingsCard(
                title: '删除记忆',
                rows: [
                  SettingsRow(
                    icon: AppIcons.delete,
                    title: '忘掉这件事',
                    subtitle: ready ? '立即移除所选记忆，相关记忆标为过期' : toolsNote,
                    rowKey: AutomationKeys.partnerMemoryForget,
                    onTap: ready
                        ? () => _push(
                            MemoryForgetPage(
                              store: layer.memoryStore,
                              personaKey: key,
                            ),
                          )
                        : null,
                  ),
                  SettingsRow(
                    icon: AppIcons.recycle,
                    title: '回收站',
                    subtitle: ready ? '仅供查看，保留七天，无法恢复' : toolsNote,
                    value: _trashWord,
                    monoValue: _trashWord.endsWith('项'),
                    rowKey: AutomationKeys.partnerMemoryTrash,
                    onTap: ready
                        ? () => _push(
                            MemoryTrashPage(
                              trash: MemoryTrashService(jail: layer.jail),
                              personaKey: key,
                            ),
                          )
                        : null,
                  ),
                  SettingsRow(
                    icon: AppIcons.eraser,
                    title: '清空记忆',
                    subtitle: '删记忆、画像与日记，二次确认',
                    value: ready ? null : toolsNote,
                    rowKey: AutomationKeys.partnerMemoryClear,
                    onTap: ready && !_busy ? _openClear : null,
                  ),
                ],
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 抑制时段增删对话框：列出既有区间，可删、可按 ISO 时间新增。
class _SuppressWindowsDialog extends StatefulWidget {
  const _SuppressWindowsDialog({required this.windows});

  final List<SuppressWindow> windows;

  @override
  State<_SuppressWindowsDialog> createState() => _SuppressWindowsDialogState();
}

class _SuppressWindowsDialogState extends State<_SuppressWindowsDialog> {
  late List<SuppressWindow> _windows = List<SuppressWindow>.of(widget.windows);
  late DateTime _start = _defaultStart();
  late DateTime _end = _defaultStart().add(const Duration(hours: 2));
  String? _hint;

  /// 默认起点：下一个整点；默认终点：起点后两小时。
  static DateTime _defaultStart() {
    final DateTime now = DateTime.now();
    return DateTime(now.year, now.month, now.day, now.hour + 1);
  }

  static String _format(DateTime value) {
    final String hh = value.hour.toString().padLeft(2, '0');
    final String mm = value.minute.toString().padLeft(2, '0');
    return '${value.month}月${value.day}日 $hh:$mm';
  }

  /// 先选日期再选时间，两步都取消则返回 null。
  Future<DateTime?> _pickDateTime(DateTime initial) async {
    final DateTime? date = await AppDatePicker.show(
      context,
      initialDate: initial,
      firstDate: DateTime(initial.year - 1),
      lastDate: DateTime(initial.year + 2),
      title: '选择日期',
    );
    if (date == null || !mounted) return null;
    final TimeOfDay? time = await WheelTimePickerDialog.show(
      context,
      initialTime: TimeOfDay(hour: initial.hour, minute: initial.minute),
    );
    if (time == null || !mounted) return null;
    return DateTime(date.year, date.month, date.day, time.hour, time.minute);
  }

  Future<void> _pickStart() async {
    final DateTime? picked = await _pickDateTime(_start);
    if (picked == null || !mounted) return;
    setState(() {
      _start = picked;
      // 起点推后之后终点必须跟着走，否则这一段会变成负长度。
      if (!_end.isAfter(_start)) {
        _end = _start.add(const Duration(hours: 1));
      }
      _hint = null;
    });
  }

  Future<void> _pickEnd() async {
    final DateTime? picked = await _pickDateTime(_end);
    if (picked == null || !mounted) return;
    if (!picked.isAfter(_start)) {
      setState(() => _hint = '结束时间要晚于开始时间');
      return;
    }
    setState(() {
      _end = picked;
      _hint = null;
    });
  }

  void _add() {
    if (!_end.isAfter(_start)) {
      setState(() => _hint = '结束时间要晚于开始时间');
      return;
    }
    final bool duplicated = _windows.any(
      (SuppressWindow w) => w.start == _start && w.end == _end,
    );
    if (duplicated) {
      setState(() => _hint = '这一段已经设过了');
      return;
    }
    setState(() {
      _windows = List<SuppressWindow>.of(_windows)
        ..add(SuppressWindow(start: _start, end: _end));
      _hint = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (_windows.isEmpty)
          const Padding(
            padding: EdgeInsets.only(bottom: AppSpacing.sm),
            child: AppEmptyState(
              size: EmptyStateSize.inline,
              showIcon: false,
              title: '还没有抑制时段',
              description: '选好起止时间，再点「添加一段」',
            ),
          ),
        for (int i = 0; i < _windows.length; i++)
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  '${_format(_windows[i].start)} 至 ${_format(_windows[i].end)}',
                  style: PartnerTypography.monoNum(
                    context.tokenColors.textPrimary,
                    size: PartnerTypography.bodySmall,
                    weight: FontWeight.w400,
                  ),
                ),
              ),
              AppTapTarget(
                onTap: () => setState(
                  () =>
                      _windows = List<SuppressWindow>.of(_windows)..removeAt(i),
                ),
                child: Tooltip(
                  message: '删除这一段',
                  child: Icon(
                    AppIcons.delete,
                    size: AppIconSize.md,
                    color: context.tokenColors.textSecondary,
                  ),
                ),
              ),
            ],
          ),
        const SizedBox(height: AppSpacing.sm),
        SettingsRow(
          icon: AppIcons.calendarClock,
          title: '开始',
          value: _format(_start),
          monoValue: true,
          rowKey: const ValueKey<String>('memory.suppress.start'),
          onTap: _pickStart,
        ),
        SettingsRow(
          icon: AppIcons.clock,
          title: '结束',
          value: _format(_end),
          monoValue: true,
          rowKey: const ValueKey<String>('memory.suppress.end'),
          onTap: _pickEnd,
        ),
        if (_hint != null) ...<Widget>[
          const SizedBox(height: AppSpacing.sm),
          Text(
            _hint!,
            style: theme.textTheme.bodySmall?.copyWith(
              color: SemanticColors.statusErrorOf(context),
            ),
          ),
        ],
        const SizedBox(height: AppSpacing.sm),
        Align(
          alignment: Alignment.centerLeft,
          child: AppButton(
            label: '添加一段',
            variant: AppButtonVariant.text,
            size: AppButtonSize.small,
            corner: AppButtonCorner.dialog,
            onPressed: _add,
          ),
        ),
        const SizedBox(height: AppSpacing.lg),
        AppDialogActions(
          confirmLabel: '保存',
          onConfirm: () => Navigator.of(context).pop(_windows),
          onCancel: () => Navigator.of(context).pop(),
        ),
      ],
    );
  }
}

class _MemoryIntervalDialog extends StatefulWidget {
  const _MemoryIntervalDialog({
    required this.initialHours,
    required this.onSave,
  });

  final int initialHours;
  final Future<MemoryIntervalSaveResult> Function(int) onSave;

  @override
  State<_MemoryIntervalDialog> createState() => _MemoryIntervalDialogState();
}

class _MemoryIntervalDialogState extends State<_MemoryIntervalDialog> {
  static const int _lower =
      ConsolidationScheduleConfig.minIntervalHoursLowerBound;
  static const int _upper =
      ConsolidationScheduleConfig.minIntervalHoursUpperBound;
  late final TextEditingController _draft = TextEditingController(
    text: '${widget.initialHours}',
  );
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _draft.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_saving) return;
    final int? hours = int.tryParse(_draft.text.trim(), radix: 10);
    if (hours == null || !isMemoryIntervalHoursValid(hours)) {
      setState(() => _error = '请输入 $_lower–$_upper 小时的整数。');
      return;
    }
    final ModalRoute<bool>? route = ModalRoute.of<bool>(context);
    setState(() {
      _saving = true;
      _error = null;
    });
    final result = await widget.onSave(hours);
    if (!mounted || route == null || !route.isActive) return;
    if (result == MemoryIntervalSaveResult.saved) {
      final navigator = Navigator.of(context);
      if (route.isCurrent) {
        navigator.pop(true);
      } else {
        navigator.removeRoute(route, true);
      }
      return;
    }
    setState(() {
      _saving = false;
      _error = result == MemoryIntervalSaveResult.busy
          ? '上一笔保存还在进行，请稍后重试。'
          : '未确认保存。当前间隔未改，请重试。';
    });
  }

  @override
  Widget build(BuildContext context) => PopScope<bool>(
    canPop: !_saving,
    child: AppCenterDialog(
      title: '两轮记忆整理之间至少隔多久',
      showClose: !_saving,
      actions: AppDialogActions(
        confirmLabel: CommonCopy.save,
        confirmLoading: _saving,
        confirmLoadingLabel: '正在保存',
        onConfirm: () => unawaited(_submit()),
        onCancel: () => Navigator.of(context).pop(),
        cancelEnabled: !_saving,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          AppInput(
            key: const ValueKey<String>('memory.number.input'),
            label: '间隔（小时）',
            controller: _draft,
            autofocus: true,
            enabled: !_saving,
            keyboardType: TextInputType.number,
            onSubmitted: (_) => unawaited(_submit()),
            onChanged: (_) {
              if (_error != null) setState(() => _error = null);
            },
          ),
          const SizedBox(height: AppSpacing.sm),
          SettingsCaption.edit(
            hint: '可填写 $_lower–$_upper 小时的整数。',
            error: _error,
          ),
        ],
      ),
    ),
  );
}
