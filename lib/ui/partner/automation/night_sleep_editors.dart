part of 'night_sleep.dart';

enum _Edit { family, time, reminder }

class _PlanRows extends StatelessWidget {
  const _PlanRows({required this.view, required this.edit});

  final NightSleepView view;
  final ValueChanged<_Edit>? edit;

  @override
  Widget build(BuildContext context) {
    final plan = view.plan;
    final time = plan.restoreTime;
    final active = view.phase == NightPhase.active;
    final selected = view.selected;
    final independent =
        view.finding(NightCheck.offline).verdict == NightVerdict.passed;
    Widget? arrow() => edit == null
        ? null
        : Icon(
            AppIcons.chevronRight,
            color: context.tokenColors.textSecondary,
            size: AppIconSize.sm,
          );
    final divider = Divider(
      height: AppSpacing.hairline,
      thickness: AppSpacing.dividerWidth,
      color: context.tokenColors.borderHairline,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AppSectionTitle(active ? '已确认的安排' : '今晚的计划'),
        PartnerCardSurface(
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.sm,
              vertical: AppSpacing.xs,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                AppSheetRow(
                  icon: AppIcons.users,
                  title: Text(
                    edit == null
                        ? '允许响铃的家人'
                        : view.plan.numberIds.isEmpty
                        ? '响铃名单'
                        : '修改响铃名单',
                  ),
                  subtitle: Text(
                    [
                      for (final person in selected)
                        '${person.name} · ${person.hint}',
                      if (view.familyProblem case final String problem) problem,
                    ].join('\n'),
                  ),
                  trailing: arrow(),
                  onTap: edit == null ? null : () => edit!(_Edit.family),
                ),
                divider,
                const AppSheetRow(
                  icon: AppIcons.readAloudOff,
                  title: Text('其他来电请求静音'),
                  subtitle: Text('保留接听，不改网络和星标。部分手机仍可能振动。'),
                ),
                divider,
                AppSheetRow(
                  icon: plan.remindMissed ? AppIcons.bell : AppIcons.bellOff,
                  title: Text(plan.remindMissed ? '家人未接，再提醒一次' : '不追加未接提醒'),
                  subtitle: Text(
                    plan.remindMissed
                        ? '普通来电不追加提醒。锁屏隐藏身份，不自动拨号。'
                        : '仍可在系统电话中查看未接来电。',
                  ),
                  onTap: edit == null ? null : () => edit!(_Edit.reminder),
                  trailing: edit == null
                      ? null
                      : AppToggle(
                          value: plan.remindMissed,
                          label: '家人未接提醒',
                          onChanged: (_) => edit!(_Edit.reminder),
                        ),
                ),
                divider,
                AppSheetRow(
                  icon: AppIcons.clock,
                  title: Text(
                    time == null ? '选择恢复时间' : '恢复时间 · ${_clock(time)}',
                  ),
                  subtitle: Text(view.restoreNote ?? '只恢复本次改动，保留手动调整和其他规则。'),
                  trailing: arrow(),
                  onTap: edit == null ? null : () => edit!(_Edit.time),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: AppSpacing.sm),
        _Fact(
          icon: AppIcons.smartphone,
          text: independent ? '手机独立执行，电脑可以关机' : '手机能否独立执行还需核实',
        ),
      ],
    );
  }
}

/// 联系人和确认内容必须随手机锁定或新版本即时撤下。
Future<T?> _guardedDialog<T>(
  BuildContext context,
  ValueListenable<NightSleepView> state,
  NightSleepView source,
  WidgetBuilder builder,
) => AppCenterDialog.showBuilder<T>(
  context,
  builder: (dialog) => ValueListenableBuilder<NightSleepView>(
    valueListenable: state,
    builder: (context, view, _) {
      if (identical(view, source) && view.unlocked) return builder(context);
      return AppCenterDialog(
        title: '请重新核对',
        actions: AppDialogActions.dismissOnly(
          label: '返回',
          onDismiss: () => Navigator.of(dialog).pop(),
        ),
        child: Text(view.unlocked ? '手机状态已变化，请返回查看最新安排。' : '请解锁手机后再查看。'),
      );
    },
  ),
);

Future<bool> _ask(
  BuildContext context,
  ValueListenable<NightSleepView> state,
  NightSleepView view, {
  required String title,
  required String confirm,
  required Widget body,
}) async =>
    await _guardedDialog<bool>(
      context,
      state,
      view,
      (dialog) => AppCenterDialog(
        title: title,
        enableDrag: true,
        maxHeightFraction: AppCenterDialog.heightTall,
        actions: AppDialogActions(
          confirmLabel: confirm,
          onCancel: () => Navigator.of(dialog).pop(),
          onConfirm: () => Navigator.of(dialog).pop(true),
        ),
        child: body,
      ),
    ) ==
    true;

Future<NightPlan?> _editPlan(
  BuildContext context,
  ValueListenable<NightSleepView> state,
  NightSleepView view,
  _Edit field,
) async {
  final plan = view.plan;
  var ids = plan.numberIds;
  var time = plan.restoreTime;
  var remind = plan.remindMissed;
  switch (field) {
    case _Edit.family:
      final selection = await _pickFamily(context, state, view);
      if (selection == null) return null;
      ids = selection;
    case _Edit.time:
      final result = await _pickTime(context, state, view);
      if (result == null) return null;
      time = result;
    case _Edit.reminder:
      final confirmed = await _ask(
        context,
        state,
        view,
        title: remind ? '今晚不追加未接提醒？' : '家人未接再提醒一次？',
        confirm: '保存并重查',
        body: Text(
          remind
              ? '如果没接到家人的电话，今晚不会再提醒。家人来电能否响铃仍需单独核实。'
              : '只在确认是家人的未接来电后再提醒一次。锁屏隐藏身份，不自动拨号。',
        ),
      );
      if (!confirmed) return null;
      remind = !remind;
  }
  return NightPlan(numberIds: ids, restoreTime: time, remindMissed: remind);
}

Future<Set<String>?> _pickFamily(
  BuildContext context,
  ValueListenable<NightSleepView> state,
  NightSleepView view,
) {
  final selected = view.selected.map((n) => n.id).toSet();
  final selectable = view.selectable;
  final missing = view.plan.numberIds.length - selected.length;
  var query = '';
  return _guardedDialog<Set<String>>(
    context,
    state,
    view,
    (dialog) => StatefulBuilder(
      builder: (context, change) => AppCenterDialog(
        title: '允许谁的来电响铃',
        enableDrag: true,
        maxHeightFraction: AppCenterDialog.heightTall,
        actions: AppDialogActions(
          confirmLabel: '保存并检查',
          onCancel: () => Navigator.of(dialog).pop(),
          onConfirm: selected.isEmpty
              ? null
              : () => Navigator.of(dialog).pop(Set<String>.of(selected)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('按号码勾选，不修改联系人星标。', style: context.textTheme.bodySmall),
            if (view.finding(NightCheck.family).detail case final String detail)
              _Fact(icon: AppIcons.info, text: detail),
            if (missing > 0)
              _Fact(
                icon: AppIcons.warning,
                text: '$missing 个原号码无法核实。保存后只保留勾选的号码。',
              ),
            if (selectable.isEmpty)
              const _Fact(icon: AppIcons.users, text: '没有可核对的号码，请先检查联系人。')
            else if (selectable.length != view.choices.length)
              const _Fact(icon: AppIcons.warning, text: '缺少尾号或无法区分的号码暂不可选。'),
            if (selectable.length > 8)
              TextField(
                decoration: const InputDecoration(hintText: '搜索姓名或尾号'),
                onChanged: (value) =>
                    change(() => query = value.trim().toLowerCase()),
              ),
            for (final person
                in selectable
                    .where(
                      (person) =>
                          query.isEmpty ||
                          person.name.toLowerCase().contains(query) ||
                          person.suffix.contains(query),
                    )
                    .take(64))
              _NumberChoice(
                number: person,
                checked: selected.contains(person.id),
                onTap: () => change(() {
                  if (!selected.remove(person.id)) selected.add(person.id);
                }),
              ),
          ],
        ),
      ),
    ),
  );
}

class _NumberChoice extends StatelessWidget {
  const _NumberChoice({
    required this.number,
    required this.checked,
    required this.onTap,
  });
  final NightFamilyNumber number;
  final bool checked;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    checked: checked,
    child: AppSheetRow(
      title: Text(number.name),
      subtitle: Text(number.hint),
      trailing: Icon(
        checked ? AppIcons.checkCircleBold : AppIcons.uncheckedCircle,
        color: checked
            ? context.tokenColors.primaryText
            : context.tokenColors.textTertiary,
        size: AppIconSize.xl,
      ),
      onTap: onTap,
    ),
  );
}

Future<TimeOfDay?> _pickTime(
  BuildContext context,
  ValueListenable<NightSleepView> state,
  NightSleepView view,
) async {
  // 尚未选时间时，从可选范围的起点滚动。关闭或取消不会采用滚轮初值。
  var initial = view.plan.restoreTime ?? const TimeOfDay(hour: 0, minute: 0);
  while (identical(state.value, view)) {
    if (!context.mounted) return null;
    final time = await AppTimePicker.show(
      context,
      initialTime: initial,
      title: '早晨恢复时间',
    );
    if (!context.mounted || !identical(state.value, view) || time == null) {
      return null;
    }
    final valid = time.hour < 12;
    final agreed = await _ask(
      context,
      state,
      view,
      title: valid ? '改在 ${_clock(time)} 恢复？' : '请选早晨的时间',
      confirm: valid ? '保存并重查' : '重新选择',
      body: Text(
        valid ? '只调整今晚的安排。手机会重新检查能否按时恢复。' : '请选择 00:00 到 11:59 之间的时间。',
      ),
    );
    if (!agreed) return null;
    if (valid) return time;
    initial = time;
  }
  return null;
}
