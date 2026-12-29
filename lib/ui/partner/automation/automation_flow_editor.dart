/// 本地安排编辑，保存后由手机核对生效版本。取消不影响原有安排。
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';

import '../../../widgets/common/app_choice_field.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_theme.dart';
import '../../../core/theme/smooth_corner.dart';
import '../../../observe/automation/automation_flow.dart';
import '../../../observe/automation/automation_flow_trial.dart';
import '../../../widgets/common/app_center_dialog.dart';
import '../../../widgets/common/app_bottom_sheet.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_date_time_picker.dart';
import '../../../widgets/common/app_dialog_actions.dart';
import '../../../widgets/common/app_input.dart';
import '../../../widgets/common/app_sheet_content.dart';
import '../../../widgets/common/folio_tab.dart';
import '../partner_card_parts.dart';

AutomationFlow newNotificationSequence() {
  final now = DateTime.now().toIso8601String();
  return AutomationFlow(
    flowId: const Uuid().v4(),
    revision: 0,
    name: '',
    enabled: false,
    targetDevice: 'local',
    timeZone: 'local',
    createdAt: now,
    updatedAt: now,
    trigger: const AutomationFlowTrigger(
      kind: AutomationFlowTriggerKinds.clock,
      minuteOfDay: 480,
      weekdays: [1, 2, 3, 4, 5],
    ),
    startStepId: 'begin',
    steps: const [
      AutomationFlowStep(
        stepId: 'begin',
        kind: AutomationFlowStepKinds.notify,
        label: '显示通知',
        params: {'body': ''},
      ),
    ],
  );
}

Future<AutomationFlow?> showAutomationFlowEditor(
  BuildContext context, {
  required AutomationFlow flow,
}) => AppBottomSheet.showEditor<AutomationFlow>(
  context,
  builder: (_) => _AutomationFlowEditor(flow: flow),
);

class _AutomationFlowEditor extends StatefulWidget {
  const _AutomationFlowEditor({required this.flow});

  final AutomationFlow flow;

  @override
  State<_AutomationFlowEditor> createState() => _AutomationFlowEditorState();
}

class _AutomationFlowEditorState extends State<_AutomationFlowEditor> {
  late final TextEditingController _name;
  late int _minuteOfDay;
  late int _loops;
  late List<AutomationFlowStep> _steps;
  final _bodies = <String, TextEditingController>{};
  final _titles = <String, TextEditingController>{};

  bool _editableBody(AutomationFlowStep step) =>
      step.kind == AutomationFlowStepKinds.notify &&
      step.params['tag'] != 'parcel_digest';
  void _controllers(AutomationFlowStep step) {
    if (!_editableBody(step)) return;
    _bodies[step.stepId] = TextEditingController(
      text: step.params['body'] as String? ?? '',
    );
    _titles[step.stepId] = TextEditingController(
      text: step.params['title'] as String? ?? '',
    );
  }

  void _append(String kind) {
    final wait = kind == AutomationFlowStepKinds.wait;
    final next = AutomationFlowStep(
      stepId: const Uuid().v4(),
      kind: kind,
      label: wait ? '等待' : '显示通知',
      params: wait ? {'seconds': 300} : {'body': ''},
    );
    _controllers(next);
    setState(() => _steps.add(next));
  }

  bool get _linear => _steps.every(
    (s) =>
        s.onSuccess == null &&
        s.onUnknown == null &&
        s.onFailure == null &&
        const {
          AutomationFlowStepKinds.notify,
          AutomationFlowStepKinds.wait,
        }.contains(s.kind),
  );
  int get _totalWait =>
      _steps
          .where((s) => s.kind == AutomationFlowStepKinds.wait)
          .fold<int>(
            0,
            (sum, s) => sum + ((s.params['seconds'] as int?) ?? 300),
          ) *
      _totalAttempts;
  void _remove(int index) {
    final old = _steps.removeAt(index);
    _bodies.remove(old.stepId)?.dispose();
    _titles.remove(old.stepId)?.dispose();
    setState(() {});
  }

  late final Set<int> _weekdays;

  @override
  void initState() {
    super.initState();
    _name = TextEditingController(text: widget.flow.name);
    _steps = List.of(widget.flow.steps);
    _loops = widget.flow.maxLoops;
    _steps.forEach(_controllers);
    _minuteOfDay = widget.flow.trigger.minuteOfDay ?? 8 * 60;
    final Iterable<int> base = widget.flow.trigger.weekdays.isEmpty
        ? const <int>[1, 2, 3, 4, 5]
        : widget.flow.trigger.weekdays;
    _weekdays = base.where((int day) => day >= 1 && day <= 7).toSet();
  }

  @override
  void dispose() {
    for (final c in [..._bodies.values, ..._titles.values]) {
      c.dispose();
    }
    _name.dispose();
    super.dispose();
  }

  bool get _valid =>
      _name.text.trim().isNotEmpty &&
      _bodies.values.every((c) => c.text.trim().isNotEmpty) &&
      _totalWait + 60 <= kAutomationFlowMaxTotalSeconds &&
      _steps.last.kind != AutomationFlowStepKinds.wait &&
      (!widget.flow.trigger.isClock || _weekdays.isNotEmpty);

  int get _totalAttempts {
    final bool loop = widget.flow.steps.any(
      (AutomationFlowStep step) => step.kind == AutomationFlowStepKinds.loop,
    );
    return loop ? _loops + 1 : 1;
  }

  Widget _stepEditor(int index, AutomationFlowStep step) {
    final params = step.params;
    final kind = step.kind;
    Widget choice(String label, String key, Map<int, String> options) {
      final value = params[key] as int?;
      return AppChoiceField<int>(
        label: label,
        value: value,
        options: {
          ...options,
          if (value != null && !options.containsKey(value))
            value: '$value${key == 'seconds' ? ' 秒' : ''}',
        },
        onChanged: (next) => setState(
          () => _steps[index] = step.copyWith(params: {...params, key: next}),
        ),
      );
    }

    final inputs = <Widget>[
      if (_editableBody(step)) ...[
        AppInput(
          controller: _titles[step.stepId]!,
          label: '通知标题',
          hint: '默认使用规则名称',
          maxLength: 48,
        ),
        AppInput(
          controller: _bodies[step.stepId]!,
          label: '通知内容',
          hint: '写下提醒内容',
          maxLength: 240,
          maxLines: 2,
          onChanged: (_) => setState(() {}),
        ),
      ] else if (kind == AutomationFlowStepKinds.wait)
        choice('等待时间', 'seconds', {
          for (final mins in [1, 2, 3, 5, 10, 15, 20, 30])
            mins * 60: '$mins 分钟',
        })
      else if (kind == AutomationFlowStepKinds.loop)
        AppChoiceField<int>(
          label: '最多提醒（含第一次）',
          value: _loops,
          options: {
            for (final i in {1, 2, 3, 4, 5, 9, _loops}) i: '${i + 1} 次',
          },
          onChanged: (v) => setState(() => _loops = v),
        )
      else if (kind == AutomationFlowStepKinds.collect) ...[
        choice('从几点开始整理', 'sinceHour', {
          for (var h = 0; h < 24; h++) h: '${h.toString().padLeft(2, '0')}:00',
        }),
        choice('最多列出', 'maxItems', {
          for (final n in [3, 5, 8, 10, 15, 20]) n: '$n 件',
        }),
      ] else if (kind == AutomationFlowStepKinds.branch)
        for (final key in ['onTrue', 'onFalse', 'onUnknown'])
          if (params.containsKey(key))
            AppChoiceField<String>(
              label: switch (key) {
                'onTrue' => '满足时',
                'onFalse' => '不满足时',
                _ => '无法确认时',
              },
              value: params[key] as String?,
              options: {
                for (final s in _steps.skip(index + 1)) s.stepId: s.label,
              },
              onChanged: (v) => setState(
                () =>
                    _steps[index] = step.copyWith(params: {...params, key: v}),
              ),
            ),
    ];
    return PartnerCardSurface(
      key: ValueKey(step.stepId),
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    '${index + 1}. ${kind == AutomationFlowStepKinds.wait ? '等待' : step.label}',
                    style: context.textTheme.bodyMedium,
                  ),
                ),
                if (_linear && index > 0)
                  AppButton(
                    label: '移除',
                    variant: AppButtonVariant.neutralText,
                    size: AppButtonSize.small,
                    onPressed: () => _remove(index),
                  ),
              ],
            ),
            for (final input in inputs) ...[
              const SizedBox(height: AppSpacing.sm),
              input,
            ],
          ],
        ),
      ),
    );
  }

  Future<void> _pickTime() async {
    final int safe = _minuteOfDay.clamp(0, 24 * 60 - 1);
    final TimeOfDay? picked = await AppTimePicker.show(
      context,
      initialTime: TimeOfDay(hour: safe ~/ 60, minute: safe % 60),
      title: '选择本地时间',
    );
    if (picked == null || !mounted) return;
    setState(() => _minuteOfDay = picked.hour * 60 + picked.minute);
  }

  AutomationFlow _draft() {
    final List<int> days = _weekdays.toList()..sort();
    return widget.flow.copyWith(
      name: _name.text.trim(),
      maxLoops: _loops,
      totalTimeoutSeconds: math.max(
        widget.flow.totalTimeoutSeconds,
        _totalWait + 60,
      ),
      steps: [
        for (final s in _steps)
          if (!_editableBody(s))
            s
          else
            s.copyWith(
              params: {
                ...s.params,
                'title': _titles[s.stepId]!.text.trim().isEmpty
                    ? _name.text.trim()
                    : _titles[s.stepId]!.text.trim(),
                'body': _bodies[s.stepId]!.text.trim(),
              },
            ),
      ],
      trigger: widget.flow.trigger.isClock
          ? AutomationFlowTrigger(
              kind: AutomationFlowTriggerKinds.clock,
              minuteOfDay: _minuteOfDay,
              weekdays: days,
              filter: widget.flow.trigger.filter,
            )
          : widget.flow.trigger,
    );
  }

  void _save() {
    if (_valid) Navigator.of(context).pop(_draft());
  }

  Future<void> _trial() async {
    if (!_valid) return;
    FocusScope.of(context).unfocus();
    final draft = _draft();
    final parcels = draft.steps.any(
      (s) => s.kind == AutomationFlowStepKinds.collect,
    );
    List<TrialReminder>? events;
    try {
      events = await rehearseReminders(draft);
    } on Object {
      events = null;
    }
    if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
    final font = context.textTheme;
    String two(int n) => n.toString().padLeft(2, '0');
    String time(TrialReminder item) =>
        '${item.dayOffset == 0 ? "" : "次日 "}${two(item.at.hour)}:${two(item.at.minute)}';
    final reminders = events ?? const <TrialReminder>[];
    final repeated =
        reminders.length > 1 &&
        reminders.every(
          (item) =>
              item.title == reminders.first.title &&
              item.body == reminders.first.body,
        );
    await AppCenterDialog.showWithTitle<void>(
      context,
      title: '试运行',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            parcels ? '使用示例取件通知。没有包裹时不会提醒。' : '按手机当地时间预演，不保存也不发通知。',
            style: font.bodySmall,
          ),
          if (events == null)
            const Text('这条规则无法预演，请核对步骤。')
          else if (events.isEmpty)
            const Text('本次没有需要提醒的内容。')
          else if (repeated) ...[
            const SizedBox(height: AppSpacing.md),
            Wrap(
              spacing: AppSpacing.lg,
              runSpacing: AppSpacing.xs,
              children: [
                for (final event in events)
                  Text(time(event), style: font.titleMedium),
              ],
            ),
            const SizedBox(height: AppSpacing.sm),
            Text(events.first.title, style: font.titleSmall),
            Text(events.first.body, style: font.bodyMedium),
          ] else
            for (final event in events)
              Padding(
                padding: const EdgeInsets.only(top: AppSpacing.md),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(time(event), style: font.labelLarge),
                    const SizedBox(width: AppSpacing.md),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(event.title, style: font.titleSmall),
                          Text(event.body, style: font.bodyMedium),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    final double keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final Radius radius = Radius.circular(context.shape.radius3xl);
    const List<String> names = <String>['一', '二', '三', '四', '五', '六', '日'];
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints bounds) {
        final double screenHeight = bounds.hasBoundedHeight
            ? bounds.maxHeight
            : MediaQuery.sizeOf(context).height;
        final double maxHeight = math.max(
          0,
          math.min(
            screenHeight * 0.82,
            screenHeight - keyboard - AppSpacing.xl,
          ),
        );
        return Padding(
          padding: EdgeInsets.only(bottom: keyboard),
          child: Material(
            color: colors.surfaceCard,
            clipBehavior: Clip.antiAlias,
            shape: SmoothRectangleBorder(
              borderRadius: BorderRadius.vertical(top: radius),
              side: BorderSide(
                color: colors.dividerLine,
                width: PartnerTheme.borderWidthThin,
              ),
            ),
            child: SafeArea(
              top: false,
              child: ConstrainedBox(
                constraints: BoxConstraints(maxHeight: maxHeight),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                        AppSpacing.lg,
                        AppSpacing.md,
                        AppSpacing.sm,
                        AppSpacing.sm,
                      ),
                      child: Row(
                        children: <Widget>[
                          Expanded(
                            child: Text(
                              widget.flow.revision == 0 ? '新建自动化规则' : '编辑规则',
                              style: context.textTheme.titleLarge,
                            ),
                          ),
                          AppButton(
                            label: '试运行',
                            variant: AppButtonVariant.neutralText,
                            size: AppButtonSize.small,
                            onPressed: _valid ? _trial : null,
                          ),
                          AppButton.iconButton(
                            iconData: AppIcons.close,
                            semanticLabel: '关闭',
                            onPressed: () => Navigator.of(context).pop(),
                          ),
                        ],
                      ),
                    ),
                    Flexible(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.fromLTRB(
                          AppSpacing.lg,
                          0,
                          AppSpacing.lg,
                          AppSpacing.lg,
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: <Widget>[
                            AppInput(
                              key: const ValueKey('automation_flow_name_input'),
                              controller: _name,
                              label: '名称',
                              hint: '例如：出门前拿钥匙',
                              maxLength: 24,
                              textInputAction: TextInputAction.done,
                              onChanged: (_) => setState(() {}),
                            ),
                            if (widget.flow.trigger.isClock) ...<Widget>[
                              const SizedBox(height: AppSpacing.lg),
                              PartnerCardSurface(
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: <Widget>[
                                    AppSheetRow(
                                      key: const ValueKey(
                                        'automation_flow_time_row',
                                      ),
                                      icon: AppIcons.clock,
                                      title: const Text('本地时间'),
                                      value: _clockText(_minuteOfDay),
                                      trailing: Icon(
                                        AppIcons.chevronRight,
                                        size: AppIconSize.sm,
                                        color: colors.textSecondary,
                                      ),
                                      onTap: _pickTime,
                                    ),
                                    Divider(
                                      height: PartnerTheme.borderWidthThin,
                                      thickness: AppSpacing.dividerWidth,
                                      indent: AppSpacing.lg,
                                      endIndent: AppSpacing.lg,
                                      color: colors.dividerLine,
                                    ),
                                    Padding(
                                      padding: const EdgeInsets.fromLTRB(
                                        AppSpacing.lg,
                                        AppSpacing.md,
                                        AppSpacing.lg,
                                        AppSpacing.md,
                                      ),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.stretch,
                                        children: <Widget>[
                                          Text(
                                            '星期',
                                            style: context.textTheme.titleSmall,
                                          ),
                                          const SizedBox(height: AppSpacing.sm),
                                          Row(
                                            children: <Widget>[
                                              for (int day = 1; day <= 7; day++)
                                                Expanded(
                                                  child: FolioTab(
                                                    key: ValueKey(
                                                      'automation_flow_weekday_$day',
                                                    ),
                                                    label: names[day - 1],
                                                    selected: _weekdays
                                                        .contains(day),
                                                    selectionVisual:
                                                        FolioTabSelectionVisual
                                                            .warmFill,
                                                    onTap: () => setState(() {
                                                      if (!_weekdays.add(day)) {
                                                        _weekdays.remove(day);
                                                      }
                                                    }),
                                                  ),
                                                ),
                                            ],
                                          ),
                                          const SizedBox(height: AppSpacing.sm),
                                          Text(
                                            _weekdayText(_weekdays),
                                            style: context.textTheme.bodySmall
                                                ?.copyWith(
                                                  color: colors.textSecondary,
                                                ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                            const SizedBox(height: AppSpacing.lg),
                            Text('执行步骤', style: context.textTheme.titleSmall),
                            for (final (index, step) in _steps.indexed) ...[
                              const SizedBox(height: AppSpacing.sm),
                              _stepEditor(index, step),
                            ],
                            if (_linear &&
                                _steps.length < kAutomationFlowMaxSteps)
                              Wrap(
                                children: [
                                  AppButton(
                                    label: '添加通知',
                                    variant: AppButtonVariant.text,
                                    onPressed: () =>
                                        _append(AutomationFlowStepKinds.notify),
                                  ),
                                  AppButton(
                                    label: '添加等待',
                                    variant: AppButtonVariant.text,
                                    onPressed:
                                        _steps.last.kind ==
                                            AutomationFlowStepKinds.wait
                                        ? null
                                        : () => _append(
                                            AutomationFlowStepKinds.wait,
                                          ),
                                  ),
                                ],
                              ),
                            if (!_valid) ...<Widget>[
                              const SizedBox(height: AppSpacing.sm),
                              Text(
                                _steps.last.kind == AutomationFlowStepKinds.wait
                                    ? '等待后请添加一条通知。'
                                    : _totalWait + 60 >
                                          kAutomationFlowMaxTotalSeconds
                                    ? '等待总时长过长，请缩短间隔或减少次数。'
                                    : '请填写名称和通知内容，并至少选择一天。',
                                style: context.textTheme.bodySmall?.copyWith(
                                  color: colors.textSecondary,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                        AppSpacing.lg,
                        AppSpacing.sm,
                        AppSpacing.lg,
                        AppSpacing.lg,
                      ),
                      child: AppDialogActions(
                        confirmLabel: widget.flow.revision == 0
                            ? '保存为暂停'
                            : '保存修改',
                        confirmKey: const ValueKey('automation_flow_save'),
                        onConfirm: _valid ? _save : null,
                        onCancel: () => Navigator.of(context).pop(),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

String _clockText(int minuteOfDay) {
  if (minuteOfDay < 0 || minuteOfDay >= 24 * 60) return '--:--';
  final String hour = (minuteOfDay ~/ 60).toString().padLeft(2, '0');
  final String minute = (minuteOfDay % 60).toString().padLeft(2, '0');
  return '$hour:$minute';
}

String _weekdayText(Set<int> days) {
  final List<int> sorted = days.toList()..sort();
  if (sorted.isEmpty) return '还没选星期';
  if (sorted.length == 7) return '每天';
  if (sorted.length == 5 && sorted.every((int day) => day <= 5)) {
    return '工作日';
  }
  if (sorted.length == 2 && sorted[0] == 6 && sorted[1] == 7) {
    return '周末';
  }
  const List<String> names = <String>['一', '二', '三', '四', '五', '六', '日'];
  return '每${sorted.map((int day) => '周${names[day - 1]}').join('、')}';
}
