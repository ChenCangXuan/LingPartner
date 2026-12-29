part of 'settings_notifications_page.dart';

String _clock(int minutes) {
  final h = (minutes ~/ 60).toString().padLeft(2, '0');
  final m = (minutes % 60).toString().padLeft(2, '0');
  return '$h:$m';
}

String _leadText(int minutes) => minutes == 0 ? '准点' : '提前 $minutes 分钟';

String _dayText(int hour) => hour == 0 ? '0 点 · 按自然日' : '凌晨 $hour 点';

String _windowText(ExcludedTimeWindow w) {
  final nextDay = w.endMinutesOfDay < w.startMinutesOfDay ? '至次日 ' : '至 ';
  return '${_clock(w.startMinutesOfDay)} $nextDay${_clock(w.endMinutesOfDay)}';
}

enum _QuietPreset {
  halfHour,
  hour,
  twoHours,
  morning,
  resume;

  int? minutes(DateTime now) {
    if (this == morning) {
      final eight = DateTime(now.year, now.month, now.day, 8);
      final target = eight.isAfter(now)
          ? eight
          : DateTime(now.year, now.month, now.day + 1, 8);
      final remaining = target.difference(now).inMilliseconds;
      return (remaining + Duration.millisecondsPerMinute - 1) ~/
          Duration.millisecondsPerMinute;
    }
    return switch (this) {
      halfHour => 30,
      hour => 60,
      twoHours => 120,
      _ => null,
    };
  }
}

String _presenceText(OverlayPresenceState? state, DateTime now) {
  if (state == null) return '暂未确认';
  final until = state.untilEpochMs?.toLocal();
  final clock = until == null ? null : _clock(until.hour * 60 + until.minute);
  final later = until != null && !DateUtils.isSameDay(until, now);
  final end = clock == null ? null : '${later ? '次日 ' : ''}$clock';
  return switch (state.mode) {
    OverlayPresenceMode.companion => '未暂停',
    OverlayPresenceMode.quiet => end == null ? '已暂停' : '暂停至 $end',
    OverlayPresenceMode.hiddenManual => '已收起',
    OverlayPresenceMode.hiddenTimed => end == null ? '暂时收起' : '收起至 $end',
  };
}

Widget _buildNotificationPage(SettingsNotificationsPageState s) {
  final ready = s._ready;
  final idle = ready && !s._busy;
  final hasPersona = s._reminderKnown && s._personaKey != null;
  final windows = s._windows;
  final checked = s._checkedAt;
  final inWindow =
      checked != null &&
      windows != null &&
      windows.any((window) => window.contains(checked));
  return SettingsPageShell(
    title: '通知与提醒',
    child: SettingsPageBody(
      children: <Widget>[
        SettingsSection(
          title: '任务默认提醒',
          detail: '给当前伙伴设置默认值，不改已经单独设定的提醒。',
          children: <Widget>[
            _NotificationRow(
              rowKey: AutomationKeys.settingsNotificationsLead,
              icon: AppIcons.bell,
              title: '提醒提前量',
              value: !ready
                  ? '读取中'
                  : hasPersona
                  ? _leadText(s._defaults.timedLeadMinutes)
                  : '暂不可用',
              onTap: idle && hasPersona ? s._pickLead : null,
            ),
            if (s._leadNotice case final notice?)
              SettingsCaption(notice, live: true),
            const SettingsRule(indent: SettingsHomeTokens.rowRuleInset),
            _NotificationRow(
              rowKey: AutomationKeys.settingsNotificationsAlldayTime,
              icon: AppIcons.clock,
              title: '全天提醒时间',
              value: !ready
                  ? '读取中'
                  : hasPersona
                  ? s._defaults.alldayTime
                  : '暂不可用',
              onTap: idle && hasPersona ? s._pickAllday : null,
            ),
            if (s._alldayNotice case final notice?)
              SettingsCaption(notice, live: true),
            if (ready && !hasPersona)
              _NotificationRow(
                icon: AppIcons.clock,
                title: '重新读取任务默认提醒',
                onTap: idle ? () => s._load(retry: true) : null,
              ),
          ],
        ),
        const WakePreviewCard(),
        SettingsSection(
          title: '少被打扰',
          children: <Widget>[
            _NotificationRow(
              rowKey: !ready || windows != null
                  ? AutomationKeys.settingsNotificationsQuietHours
                  : null,
              icon: AppIcons.moon,
              title: '定时免打扰',
              detail: '伙伴不主动联系，任务提醒、系统勿扰照常。',
              value: !ready
                  ? '正在读取时段…'
                  : windows == null
                  ? '暂时读不到时段。'
                  : windows.isEmpty
                  ? '还没有设定时段'
                  : inWindow
                  ? '上次检查：在免打扰时段内'
                  : '上次检查：不在免打扰时段内',
              trailingLabel: !ready
                  ? null
                  : windows == null
                  ? '重新读取时段'
                  : '添加时段',
              onTap: !idle
                  ? null
                  : windows == null
                  ? () => s._load(refreshQuiet: true)
                  : s._addWindow,
            ),
            if (ready)
              for (final window in windows ?? const <ExcludedTimeWindow>[])
                _NotificationRow(
                  title: _windowText(window),
                  value: '删除',
                  actionLabel: '删除时段 ${_windowText(window)}',
                  endIcon: AppIcons.delete,
                  onTap: idle ? () => s._removeWindow(window) : null,
                ),
            if (s._quietNotice case final notice?)
              SettingsCaption(notice, live: true),
            const SizedBox(height: AppSpacing.xs),
            const SettingsRule(indent: SettingsHomeTokens.rowRuleInset),
            const SizedBox(height: AppSpacing.xs),
            _NotificationRow(
              rowKey: AutomationKeys.settingsNotificationsOverlayQuiet,
              icon: AppIcons.navConversation,
              title: '临时暂停悬浮气泡',
              detail: '仍可打开对话，任务提醒不变。',
              value: _presenceText(s._overlay, s._now()),
              trailingLabel: s._overlay?.mode == OverlayPresenceMode.quiet
                  ? '调整或恢复'
                  : '选择时长',
              onTap: idle ? s._pickOverlayQuiet : null,
            ),
            if (s._overlayNotice case final notice?)
              SettingsCaption(notice, live: true),
          ],
        ),
        SettingsSection(
          title: '日期归属',
          detail: '例如凌晨 4 点换日，凌晨 2 点仍算前一天。已有记录不重排。',
          children: <Widget>[
            _NotificationRow(
              icon: AppIcons.calendarClock,
              title: '每天几点换日',
              value: _dayText(LogicalDay.currentSettings.effectiveStartHour),
              onTap: idle ? s._pickLogicalDay : null,
            ),
            if (s._dayNotice case final notice?)
              SettingsCaption(notice, live: true),
          ],
        ),
        if (EditionPorts.personal) const TodoCreationRow(),
        const QuickChatWakeCard(),
      ],
    ),
  );
}

class _NotificationRow extends StatelessWidget {
  const _NotificationRow({
    this.rowKey,
    this.icon,
    required this.title,
    this.value,
    this.actionLabel,
    this.detail,
    this.trailingLabel,
    this.endIcon = AppIcons.chevronDown,
    required this.onTap,
  });

  final Key? rowKey;
  final IconData? icon;
  final String title;
  final String? value;
  final String? actionLabel;
  final String? detail;
  final String? trailingLabel;
  final IconData endIcon;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final trailing = trailingLabel;
    final explanation = detail;
    final row = icon != null
        ? SettingsRow(
            rowKey: rowKey,
            icon: icon!,
            title: title,
            subtitle: explanation,
            value: value,
            action: trailing,
            endIcon: endIcon,
            onTap: onTap,
          )
        : SettingsTap(
            rowKey: rowKey,
            onTap: onTap,
            padding: const EdgeInsetsDirectional.only(
              start: SettingsHomeTokens.rowRuleInset,
              end: SettingsHomeTokens.rowInset,
              top: AppSpacing.sm,
              bottom: AppSpacing.sm,
            ),
            child: SettingsPair(
              label: Text(title, style: context.textTheme.bodyMedium),
              reading: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (value != null)
                    Text(value!, style: context.textTheme.bodySmall),
                  if (onTap != null) ...[
                    const SizedBox(width: AppSpacing.xs),
                    Icon(
                      endIcon,
                      size: AppIconSize.sm,
                      color: context.tokenColors.textSecondary,
                    ),
                  ],
                ],
              ),
            ),
          );
    return Semantics(
      container: true,
      excludeSemantics: true,
      button: true,
      enabled: onTap != null,
      label: actionLabel ?? (trailing == null ? title : '$title，$trailing'),
      value: actionLabel == null ? value : null,
      hint: explanation,
      onTap: onTap,
      child: row,
    );
  }
}

Future<T?> _optionDialog<T>(
  BuildContext context,
  String title,
  String subtitle,
  Map<T, String> options, {
  T? selected,
}) => AppCenterDialog.showWithTitle<T>(
  context,
  title: title,
  subtitle: subtitle,
  child: Builder(
    builder: (dialogContext) => Column(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        for (final entry in options.entries)
          SettingsChoiceRow(
            title: entry.value,
            selected: selected == entry.key,
            onTap: () => Navigator.of(dialogContext).pop(entry.key),
          ),
      ],
    ),
  ),
);

class _CompactClockPicker extends StatefulWidget {
  const _CompactClockPicker(this.initial, this.title);
  final TimeOfDay initial;
  final String title;

  @override
  State<_CompactClockPicker> createState() => _CompactClockPickerState();
}

class _CompactClockPickerState extends State<_CompactClockPicker> {
  late final TextEditingController _hours;
  late final TextEditingController _minutes;
  String? _problem;

  @override
  void initState() {
    super.initState();
    _hours = TextEditingController(
      text: widget.initial.hour.toString().padLeft(2, '0'),
    );
    _minutes = TextEditingController(
      text: widget.initial.minute.toString().padLeft(2, '0'),
    );
  }

  @override
  void dispose() {
    _hours.dispose();
    _minutes.dispose();
    super.dispose();
  }

  void _accept() {
    final hour = int.tryParse(_hours.text.trim());
    final minute = int.tryParse(_minutes.text.trim());
    if (hour == null ||
        minute == null ||
        hour < 0 ||
        hour > 23 ||
        minute < 0 ||
        minute > 59) {
      setState(() => _problem = '小时输 0 到 23，分钟输 0 到 59。');
      return;
    }
    Navigator.of(context).pop(TimeOfDay(hour: hour, minute: minute));
  }

  Widget _timeField(
    String label,
    TextEditingController controller, {
    required bool inlineLabel,
  }) => Semantics(
    label: inlineLabel ? label : null,
    child: AppInput(
      label: inlineLabel ? null : label,
      hint: inlineLabel ? '00' : null,
      suffixIcon: inlineLabel
          ? Padding(
              padding: const EdgeInsets.only(right: AppSpacing.md),
              child: Center(
                widthFactor: 1,
                child: ExcludeSemantics(child: SettingsCaption(label)),
              ),
            )
          : null,
      isDense: inlineLabel,
      controller: controller,
      keyboardType: TextInputType.number,
      textAlign: TextAlign.center,
    ),
  );

  @override
  Widget build(BuildContext context) {
    final bottom = MediaQuery.viewInsetsOf(context).bottom;
    final editing = bottom > 0;
    // At 320dp + large text, an inline unit would take the second digit's
    // width. Stack it in portrait; landscape has room for inline units.
    final inlineLabel =
        MediaQuery.orientationOf(context) == Orientation.landscape;
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(bottom: bottom),
        child: AppCenterDialog(
          title: editing ? null : widget.title,
          showClose: !editing,
          maxHeightFraction: AppCenterDialog.heightTall,
          actions: AppDialogActions(
            confirmLabel: inlineLabel ? '选用此时间' : '确定',
            onConfirm: _accept,
            onCancel: () => Navigator.of(context).pop(),
          ),
          child: Semantics(
            label: editing ? widget.title : null,
            container: editing,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    Expanded(
                      child: _timeField('小时', _hours, inlineLabel: inlineLabel),
                    ),
                    const SizedBox(width: AppSpacing.md),
                    Expanded(
                      child: _timeField(
                        '分钟',
                        _minutes,
                        inlineLabel: inlineLabel,
                      ),
                    ),
                  ],
                ),
                if (_problem case final problem?) ...<Widget>[
                  const SizedBox(height: AppSpacing.sm),
                  SettingsCaption(problem, error: true),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
