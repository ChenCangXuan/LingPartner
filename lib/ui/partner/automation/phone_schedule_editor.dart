part of 'phone_schedule.dart';

Future<bool?> _showScheduleEditor(
  BuildContext context, {
  required PhoneSchedulePort port,
  PhoneSchedule? existing,
  PhoneSchedule? draft,
}) {
  assert(existing == null || draft == null);
  return AppBottomSheet.showEditor<bool>(
    context,
    builder: (_) =>
        _PhoneScheduleEditor(port: port, existing: existing, draft: draft),
  );
}

class _PhoneScheduleEditor extends StatefulWidget {
  const _PhoneScheduleEditor({required this.port, this.existing, this.draft});

  final PhoneSchedulePort port;
  final PhoneSchedule? existing;
  final PhoneSchedule? draft;

  @override
  State<_PhoneScheduleEditor> createState() => _PhoneScheduleEditorState();
}

class _PhoneScheduleEditorState extends State<_PhoneScheduleEditor> {
  late final TextEditingController _title;
  late final TextEditingController _message;
  late int _minuteOfDay;
  late final Set<int> _weekdays;
  bool _saving = false;
  bool _deleting = false;
  String? _error;

  bool get _isExisting => widget.existing != null;
  bool get _isDraft => !_isExisting && widget.draft != null;
  bool get _busy => _saving || _deleting;

  @override
  void initState() {
    super.initState();
    final base = widget.existing ?? widget.draft;
    _title = TextEditingController(text: base?.title ?? '');
    _message = TextEditingController(text: base?.message ?? '');
    _minuteOfDay = base?.minuteOfDay ?? 8 * 60;
    _weekdays = base == null
        ? <int>{1, 2, 3, 4, 5, 6, 7}
        : _validWeekdays(base.weekdays).toSet();
  }

  @override
  void dispose() {
    _title.dispose();
    _message.dispose();
    super.dispose();
  }

  bool get _valid =>
      _title.text.trim().isNotEmpty &&
      _message.text.trim().isNotEmpty &&
      _weekdays.isNotEmpty &&
      _minuteOfDay >= 0 &&
      _minuteOfDay < 24 * 60;

  String get _editorTitle => _isExisting
      ? '编辑固定安排'
      : _isDraft
      ? '确认固定安排'
      : '新建固定安排';

  Future<void> _pickTime() async {
    if (_busy) return;
    final safeMinute = _minuteOfDay.clamp(0, 24 * 60 - 1).toInt();
    final picked = await AppTimePicker.show(
      context,
      initialTime: TimeOfDay(hour: safeMinute ~/ 60, minute: safeMinute % 60),
      title: '选择本地时间',
    );
    if (picked == null || !mounted) return;
    setState(() => _minuteOfDay = picked.hour * 60 + picked.minute);
  }

  void _toggleWeekday(int day) {
    if (_busy) return;
    setState(() {
      if (!_weekdays.add(day)) _weekdays.remove(day);
      _error = null;
    });
  }

  Future<void> _submit() async {
    if (_busy || !_valid) return;
    final existing = widget.existing;
    final days = _validWeekdays(_weekdays);
    final oldDays = _validWeekdays(existing?.weekdays ?? const []);
    final timingChanged =
        existing == null ||
        existing.minuteOfDay != _minuteOfDay ||
        !_sameWeekdayList(oldDays, days);
    final candidate = PhoneSchedule(
      id: existing?.id ?? '',
      title: _title.text.trim(),
      message: _message.text.trim(),
      minuteOfDay: _minuteOfDay,
      weekdays: days,
      enabled: existing?.enabled ?? true,
      revision: existing?.revision ?? 0,
      next: existing != null && !timingChanged ? existing.next : null,
      lastOutcome: existing?.lastOutcome,
    );
    FocusScope.of(context).unfocus();
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.port.save(candidate);
    } catch (error) {
      if (!mounted) return;
      final message = await _explainFailure(context, error, '没有保存成功，请重试。');
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = message;
      });
      return;
    }
    if (!mounted) return;
    Navigator.of(context).pop(true);
  }

  Future<void> _confirmDelete() async {
    final existing = widget.existing;
    if (_busy || existing == null) return;
    final confirmed = await AppConfirmDialog.show(
      context,
      title: '删除固定安排',
      content: '删除后，到点不会再显示这条通知。',
      confirmLabel: '删除',
      destructive: true,
      irreversible: true,
    );
    if (confirmed != true || !mounted || _busy) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _deleting = true;
      _error = null;
    });
    try {
      await widget.port.remove(existing);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _deleting = false;
        _error = '没有删除成功，请重试。';
      });
      return;
    }
    if (!mounted) return;
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final radius = Radius.circular(context.shape.radius3xl);
    const names = ['一', '二', '三', '四', '五', '六', '日'];
    return PopScope<bool>(
      canPop: !_busy,
      child: LayoutBuilder(
        builder: (context, bounds) {
          final screenHeight = bounds.hasBoundedHeight
              ? bounds.maxHeight
              : MediaQuery.sizeOf(context).height;
          final maxHeight = math.max(
            0.0,
            math.min(
              screenHeight * AppCenterDialog.heightTall,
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
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(
                          AppSpacing.lg,
                          AppSpacing.md,
                          AppSpacing.sm,
                          AppSpacing.sm,
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Semantics(
                                header: true,
                                child: Text(
                                  _editorTitle,
                                  style: context.textTheme.titleLarge,
                                ),
                              ),
                            ),
                            AppButton.iconButton(
                              iconData: AppIcons.close,
                              semanticLabel: '关闭',
                              onPressed: _busy
                                  ? null
                                  : () => Navigator.of(context).pop(),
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
                            children: [
                              _LocalNotificationNote(pending: _isDraft),
                              const SizedBox(height: AppSpacing.lg),
                              AppInput(
                                key: const ValueKey(
                                  'phone_schedule_title_input',
                                ),
                                controller: _title,
                                label: '名称',
                                hint: '例如：出门前带钥匙',
                                maxLength: 24,
                                textInputAction: TextInputAction.next,
                                onChanged: (_) => setState(() {
                                  _error = null;
                                }),
                              ),
                              const SizedBox(height: AppSpacing.md),
                              AppInput(
                                key: const ValueKey(
                                  'phone_schedule_message_input',
                                ),
                                controller: _message,
                                label: '提醒正文',
                                hint: '到时通知里显示的内容',
                                maxLength: 120,
                                minLines: 2,
                                maxLines: 3,
                                textInputAction: TextInputAction.newline,
                                onChanged: (_) => setState(() {
                                  _error = null;
                                }),
                              ),
                              const SizedBox(height: AppSpacing.lg),
                              PartnerCardSurface(
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    AppSheetRow(
                                      key: const ValueKey(
                                        'phone_schedule_time_row',
                                      ),
                                      icon: AppIcons.clock,
                                      title: const Text('本地时间'),
                                      value: _clockText(_minuteOfDay),
                                      trailing: Icon(
                                        AppIcons.chevronRight,
                                        size: AppIconSize.sm,
                                        color: colors.textSecondary,
                                      ),
                                      onTap: _busy ? null : _pickTime,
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
                                        children: [
                                          Text(
                                            '星期',
                                            style: context.textTheme.titleSmall,
                                          ),
                                          const SizedBox(height: AppSpacing.sm),
                                          Row(
                                            children: [
                                              for (var day = 1; day <= 7; day++)
                                                Expanded(
                                                  child: Semantics(
                                                    label:
                                                        '星期${names[day - 1]}',
                                                    child: FolioTab(
                                                      key: ValueKey(
                                                        'phone_schedule_weekday_$day',
                                                      ),
                                                      label: names[day - 1],
                                                      selected: _weekdays
                                                          .contains(day),
                                                      selectionVisual:
                                                          FolioTabSelectionVisual
                                                              .warmFill,
                                                      onTap: () =>
                                                          _toggleWeekday(day),
                                                    ),
                                                  ),
                                                ),
                                            ],
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              if (!_valid) ...[
                                const SizedBox(height: AppSpacing.sm),
                                Text(
                                  '请填写名称和提醒正文，并至少选择一天。',
                                  style: context.textTheme.bodySmall?.copyWith(
                                    color: colors.textSecondary,
                                  ),
                                ),
                              ],
                              if (_error case final error?) ...[
                                const SizedBox(height: AppSpacing.md),
                                Semantics(
                                  liveRegion: true,
                                  child: Row(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Icon(
                                        AppIcons.warning,
                                        size: AppIconSize.md,
                                        color: colors.statusError,
                                      ),
                                      const SizedBox(width: AppSpacing.sm),
                                      Expanded(
                                        child: Text(
                                          error,
                                          style: context.textTheme.bodySmall
                                              ?.copyWith(
                                                color: colors.statusError,
                                              ),
                                        ),
                                      ),
                                    ],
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
                          confirmLabel: _isExisting ? '保存修改' : '保存',
                          confirmKey: const ValueKey('phone_schedule_save'),
                          cancelKey: const ValueKey('phone_schedule_cancel'),
                          confirmLoading: _busy,
                          confirmLoadingLabel: _deleting ? '正在删除' : '正在保存',
                          onConfirm: _valid && !_busy ? _submit : null,
                          onCancel: () => Navigator.of(context).pop(),
                          cancelEnabled: !_busy,
                          clearLabel: _isExisting ? '删除安排' : null,
                          onClear: _isExisting && !_busy
                              ? _confirmDelete
                              : null,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

bool _sameWeekdayList(List<int> left, List<int> right) {
  if (left.length != right.length) return false;
  for (var index = 0; index < left.length; index++) {
    if (left[index] != right[index]) return false;
  }
  return true;
}
