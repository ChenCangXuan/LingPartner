part of 'night_sleep.dart';

enum _CallChoice { dialer, later }

typedef _SendCallAction = Future<void> Function(
  NightSleepView view,
  NightAction? action, {
  String? snoozeId,
  bool expectUpdate,
});

class _MissedSection extends StatelessWidget {
  const _MissedSection({
    required this.view,
    required this.state,
    required this.busy,
    required this.actions,
    required this.snoozed,
    required this.send,
  });
  final NightSleepView view;
  final ValueListenable<NightSleepView> state;
  final bool busy;
  final NightSleepActions actions;
  final Map<String, String> snoozed;
  final _SendCallAction send;

  @override
  Widget build(BuildContext context) {
    final calls = view.familyMissed;
    final numbers = {for (final person in view.selected) person.id: person};
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: AppSpacing.lg),
        AppSectionTitle(
          '家人未接',
          trailing: actions.onRefreshMissed == null
              ? null
              : AppButton(
                  size: AppButtonSize.small,
                  variant: AppButtonVariant.text,
                  label: '刷新记录',
                  onPressed: busy
                      ? null
                      : () => send(view, actions.onRefreshMissed),
                ),
        ),
        if (calls == null)
          const _Fact(icon: AppIcons.info, text: '暂时无法核实家人未接记录。')
        else if (calls.isEmpty)
          const _Fact(icon: AppIcons.history, text: '本次没有家人未接来电。')
        else
          PartnerCardSurface(
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.sm,
                vertical: AppSpacing.xs,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final call in calls)
                    _entry(context, call, numbers[call.numberId]!),
                ],
              ),
            ),
          ),
      ],
    );
  }

  Widget _entry(
    BuildContext context,
    NightMissedCall call,
    NightFamilyNumber person,
  ) {
    final time = call.occurredAt;
    final when =
        '${time.month} 月 ${time.day} 日 ${_clock(TimeOfDay.fromDateTime(time))}';
    final later =
        view.phase == NightPhase.active &&
            view.plan.remindMissed &&
            call.canSnooze &&
            snoozed[call.id] != view.revision
        ? actions.onSnooze
        : null;
    final dialer = actions.onOpenDialer;
    final available = !busy && (dialer != null || later != null);
    return AppSheetRow(
      icon: AppIcons.bell,
      title: Text('${person.name} · ${person.hint}'),
      subtitle: Text(
        [
          '$when 未接',
          if (call.reminderNote case final String note) note,
        ].join('\n'),
      ),
      trailing: available
          ? Icon(
              AppIcons.chevronRight,
              size: AppIconSize.sm,
              color: context.tokenColors.textSecondary,
            )
          : null,
      onTap: !available
          ? null
          : () async {
              final choice = await _guardedDialog<_CallChoice>(
                context,
                state,
                view,
                (dialog) => AppCenterDialog(
                  title: '家人未接来电',
                  enableDrag: true,
                  maxHeightFraction: AppCenterDialog.heightTall,
                  actions: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (later != null)
                        AppButton(
                          label: '10 分钟后提醒',
                          variant: dialer == null
                              ? AppButtonVariant.primary
                              : AppButtonVariant.neutral,
                          width: AppButtonWidth.fill,
                          onPressed: () =>
                              Navigator.of(dialog).pop(_CallChoice.later),
                        ),
                      if (later != null && dialer != null)
                        const SizedBox(height: AppSpacing.sm),
                      if (dialer != null)
                        AppButton(
                          label: '打开拨号页',
                          width: AppButtonWidth.fill,
                          onPressed: () =>
                              Navigator.of(dialog).pop(_CallChoice.dialer),
                        ),
                    ],
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      PartnerCardEntry(
                        title: '${person.name} · ${person.hint}',
                        body: '$when 来电未接',
                      ),
                      if (dialer != null)
                        const _Fact(
                          icon: AppIcons.smartphone,
                          text: '打开系统拨号页，由你决定是否拨出。',
                        ),
                      if (later != null)
                        const _Fact(
                          icon: AppIcons.bellRing,
                          text: '只为这通电话再提醒一次。',
                        ),
                    ],
                  ),
                ),
              );
              if (!context.mounted || !identical(state.value, view)) return;
              if (choice == _CallChoice.dialer && dialer != null) {
                await send(view, (v) => dialer(v, call), expectUpdate: false);
              } else if (choice == _CallChoice.later && later != null) {
                await send(view, (v) => later(v, call), snoozeId: call.id);
              }
            },
    );
  }
}
