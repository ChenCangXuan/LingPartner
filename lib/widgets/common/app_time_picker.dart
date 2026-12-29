part of 'app_date_time_picker.dart';

/// 24 小时时刻。手机先展示已有滚轮，桌面先选中数字，随时可互换。
class AppTimePicker extends StatefulWidget {
  const AppTimePicker({
    super.key,
    required this.initialTime,
    this.title = CommonCopy.pickTime,
  });

  final TimeOfDay initialTime;
  final String title;

  static Future<TimeOfDay?> show(
    BuildContext context, {
    required TimeOfDay initialTime,
    String title = CommonCopy.pickTime,
  }) => AppCenterDialog.showBuilder<TimeOfDay>(
    context,
    builder: (_) => AppTimePicker(initialTime: initialTime, title: title),
  );

  @override
  State<AppTimePicker> createState() => _AppTimePickerState();
}

class _AppTimePickerState extends State<AppTimePicker> {
  late TimeOfDay _time = widget.initialTime;
  final _entry = TextEditingController();
  final _wheelFocus = FocusNode();
  final _inputFocus = FocusNode();
  bool? _typing;
  int _wheelRevision = 0;
  String? _error;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_typing != null) return;
    _typing = switch (Theme.of(context).platform) {
      TargetPlatform.windows ||
      TargetPlatform.linux ||
      TargetPlatform.macOS => true,
      _ => false,
    };
    _prefill(_entry, _format(_time));
  }

  @override
  void dispose() {
    _entry.dispose();
    _wheelFocus.dispose();
    _inputFocus.dispose();
    super.dispose();
  }

  String _format(TimeOfDay t) => '${_two(t.hour)}:${_two(t.minute)}';

  TimeOfDay? _parseTime() {
    final match = RegExp(r'^(\d{1,2})[:：]?(\d{2})$')
        .firstMatch(_entry.text.trim());
    if (match == null) return null;
    final h = int.parse(match[1]!);
    final m = int.parse(match[2]!);
    if (h > 23 || m > 59) return null;
    return TimeOfDay(hour: h, minute: m);
  }

  bool _valid() {
    if (!_typing!) return true;
    final parsed = _parseTime();
    if (parsed == null) {
      setState(() => _error = '请输入 00:00 至 23:59 的时间');
      return false;
    }
    _time = parsed;
    return true;
  }

  void _confirm() {
    if (ModalRoute.isCurrentOf(context) == true && _valid()) {
      Navigator.of(context).pop(_time);
    }
  }

  void _toggleMode() {
    if (!_valid()) return;
    setState(() {
      _typing = !_typing!;
      _prefill(_entry, _format(_time));
      _error = null;
    });
    (_typing! ? _inputFocus : _wheelFocus).requestFocus();
  }

  void _step(int minutes) {
    if (!_valid()) return;
    final total = (_time.hour * 60 + _time.minute + minutes) % (24 * 60);
    setState(() {
      _time = TimeOfDay(hour: total ~/ 60, minute: total % 60);
      // 滚轮只读取初值。键盘步进后重定位，手势滚动期间保留原滚动状态。
      if (!_typing!) _wheelRevision++;
      _prefill(_entry, _format(_time));
      _error = null;
    });
  }

  Widget _stepper(String unit, int minutes) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      _icon('减少一$unit', AppIcons.minus, () => _step(-minutes)),
      Text(
        unit,
        style: context.textTheme.bodyMedium?.copyWith(
          color: context.tokenColors.textSecondary,
        ),
      ),
      _icon('增加一$unit', AppIcons.add, () => _step(minutes)),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final typing = _typing!;
    return _PickerDialog(
      title: widget.title,
      modeLabel: typing ? '滚轮选择' : '输入时间',
      modeIcon: typing ? AppIcons.clock : AppIcons.edit,
      onMode: _toggleMode,
      onConfirm: _confirm,
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.arrowUp): () => _step(1),
          const SingleActivator(LogicalKeyboardKey.arrowDown): () => _step(-1),
          const SingleActivator(LogicalKeyboardKey.pageUp): () => _step(60),
          const SingleActivator(LogicalKeyboardKey.pageDown): () => _step(-60),
          if (!typing) ...{
            const SingleActivator(LogicalKeyboardKey.enter): _confirm,
            const SingleActivator(LogicalKeyboardKey.numpadEnter): _confirm,
          },
        },
        child: typing
            ? Column(
                children: [
                  AppInput(
                    key: const ValueKey('time.input'),
                    focusNode: _inputFocus,
                    textStyle: PartnerTypography.dayNumber.copyWith(
                      color: context.tokenColors.textPrimary,
                    ),
                    textAlign: TextAlign.center,
                    controller: _entry,
                    autofocus: true,
                    keyboardType: TextInputType.datetime,
                    hint: '时:分',
                    errorText: _error,
                    onChanged: (_) {
                      if (_error != null) setState(() => _error = null);
                    },
                    onSubmitted: (_) => _confirm(),
                  ),
                  const SizedBox(height: AppSpacing.sm),
                  Wrap(
                    alignment: WrapAlignment.center,
                    spacing: AppSpacing.sm,
                    children: [_stepper('小时', 60), _stepper('分钟', 1)],
                  ),
                ],
              )
            : Focus(
                focusNode: _wheelFocus,
                autofocus: true,
                child: Center(
                  child: WheelTimePicker(
                    key: ValueKey(_wheelRevision),
                    initialHour: _time.hour,
                    initialMinute: _time.minute,
                    onChanged: (h, m) => _time = TimeOfDay(hour: h, minute: m),
                  ),
                ),
              ),
      ),
    );
  }
}
