import 'package:flutter/gestures.dart' show kMinFlingVelocity;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/palette/oklch.dart';
import '../../core/theme/palette/palette_slots.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/time/testable_clock.dart';
import 'app_button.dart';
import 'app_center_dialog.dart';
import 'app_dialog_actions.dart';
import 'app_input.dart';
import 'common_copy.dart';
import 'day_index.dart';
import 'wheel_time_picker.dart';

part 'app_time_picker.dart';

/// 选择本地公历日。上下界均含当天，旧值越界时只校正初始选中项。
/// 翻月不会改选，取消返回 null，确认后由调用方合并原时段。
class AppDatePicker extends StatefulWidget {
  AppDatePicker({
    super.key,
    required DateTime initialDate,
    required DateTime firstDate,
    required DateTime lastDate,
    DateTime? today,
    this.title = CommonCopy.pickDate,
  }) : initialDate = DateUtils.dateOnly(initialDate),
       firstDate = DateUtils.dateOnly(firstDate),
       lastDate = DateUtils.dateOnly(lastDate),
       today = DateUtils.dateOnly(today ?? TestableClock.now()) {
    if (this.firstDate.isAfter(this.lastDate)) {
      throw ArgumentError('起始日期不能晚于结束日期');
    }
  }

  final DateTime initialDate, firstDate, lastDate, today;
  final String title;

  static Future<DateTime?> show(
    BuildContext context, {
    required DateTime initialDate,
    required DateTime firstDate,
    required DateTime lastDate,
    DateTime? today,
    String title = CommonCopy.pickDate,
  }) => AppCenterDialog.showBuilder<DateTime>(
    context,
    builder: (_) => AppDatePicker(
      initialDate: initialDate,
      firstDate: firstDate,
      lastDate: lastDate,
      today: today,
      title: title,
    ),
  );

  @override
  State<AppDatePicker> createState() => _AppDatePickerState();
}

enum _View { days, years, input }

class _AppDatePickerState extends State<AppDatePicker> {
  final _entry = TextEditingController();
  final _grid = FocusNode();
  final _inputFocus = FocusNode();
  _View _view = _View.days;
  String? _error;
  late DateTime _selected = _clamp(widget.initialDate);
  late DateTime _month = _first(_selected);
  late int _year = _selected.year;

  static DateTime _first(DateTime d) => DateTime(d.year, d.month);
  bool _allows(DateTime d) =>
      !d.isBefore(widget.firstDate) && !d.isAfter(widget.lastDate);
  DateTime _clamp(DateTime d) => d.isBefore(widget.firstDate)
      ? widget.firstDate
      : d.isAfter(widget.lastDate)
      ? widget.lastDate
      : d;
  int get _startYear => _year - (_year - widget.firstDate.year) % 12;
  int get _endYear => (_startYear + 11).clamp(_startYear, widget.lastDate.year);
  bool get _years => _view == _View.years;
  bool get _typing => _view == _View.input;

  @override
  void dispose() {
    _entry.dispose();
    _grid.dispose();
    _inputFocus.dispose();
    super.dispose();
  }

  void _select(DateTime d) {
    setState(() {
      _selected = _clamp(d);
      _month = _first(_selected);
      _view = _View.days;
    });
    _grid.requestFocus();
  }

  void _browse(DateTime month) {
    setState(() {
      _month = _first(_clamp(month));
      _view = _View.days;
    });
    _grid.requestFocus();
  }

  void _moveYear(int delta) {
    setState(() {
      _year = (_year + delta).clamp(
        widget.firstDate.year,
        widget.lastDate.year,
      );
    });
    _grid.requestFocus();
  }

  void _page(int delta) {
    if (_years) {
      _moveYear(delta * 12);
    } else {
      _browse(DateUtils.addMonthsToMonthDate(_month, delta));
    }
  }

  void _moveDay(int days) {
    if (_years) {
      _moveYear(days.abs() == 7 ? days.sign * 3 : days);
      return;
    }
    if (DateUtils.isSameMonth(_month, _selected)) {
      _select(DateUtils.addDaysToDate(_selected, days));
    } else {
      _select(_month);
    }
  }

  void _shift(int months) {
    if (_years) {
      _page(months.sign);
      return;
    }
    final m = DateUtils.addMonthsToMonthDate(_month, months);
    final last = DateUtils.getDaysInMonth(m.year, m.month);
    _select(DateTime(m.year, m.month, _selected.day.clamp(1, last)));
  }

  DateTime? _parse() {
    final s = _entry.text
        .trim()
        .replaceAll(RegExp(r'[年./]'), '-')
        .replaceAll('月', '-')
        .replaceFirst(RegExp(r'日$'), '');
    final parts =
        RegExp(r'^(\d{4})-(\d{1,2})-(\d{1,2})$').firstMatch(s) ??
        RegExp(r'^(\d{4})(\d{2})(\d{2})$').firstMatch(s);
    if (parts == null) return null;
    final year = int.parse(parts[1]!);
    final month = int.parse(parts[2]!);
    final day = int.parse(parts[3]!);
    final d = DateTime(year, month, day);
    return d.year == year && d.month == month && d.day == day ? d : null;
  }

  DateTime? _validate() {
    final d = _parse();
    if (d != null && _allows(d)) return d;
    setState(() {
      _error = d == null ? '请填写有效日期' : '日期超出可选范围';
    });
    return null;
  }

  void _toggleInput() {
    if (_typing) {
      final day = _validate();
      if (day != null) _select(day);
      return;
    }
    _prefill(_entry, _iso(_selected));
    setState(() {
      _view = _View.input;
      _error = null;
    });
    _inputFocus.requestFocus();
  }

  void _confirm() {
    if (ModalRoute.isCurrentOf(context) != true) return;
    final day = _typing ? _validate() : _selected;
    if (day != null) Navigator.of(context).pop(day);
  }

  @override
  Widget build(BuildContext context) {
    final d = _selected;
    final colors = context.tokenColors;
    final caption = '${d.year}年${d.month}月${d.day}日  ${DayIndex.weekday(d)}';
    return _PickerDialog(
      title: widget.title,
      modeLabel: _typing ? '返回月历' : '输入日期',
      modeIcon: _typing ? AppIcons.calendar : AppIcons.edit,
      onMode: _toggleInput,
      onConfirm: _years ? _acceptGrid : _confirm,
      child: _typing
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                AppInput(
                  key: const ValueKey('date.input'),
                  focusNode: _inputFocus,
                  controller: _entry,
                  hint: '年-月-日',
                  autofocus: true,
                  keyboardType: TextInputType.datetime,
                  errorText: _error,
                  onChanged: (_) {
                    if (_error != null) setState(() => _error = null);
                  },
                  onSubmitted: (_) => _confirm(),
                ),
                const SizedBox(height: AppSpacing.sm),
                Text(
                  '${_iso(widget.firstDate)} 至 ${_iso(widget.lastDate)}',
                  style: PartnerTypography.fieldValue.copyWith(
                    color: colors.textSecondary,
                  ),
                ),
              ],
            )
          : Column(
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Semantics(
                        liveRegion: true,
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerLeft,
                          child: Text(
                            caption,
                            style: PartnerTypography.dayNumber.copyWith(
                              fontSize: PartnerTypography.titleLarge,
                              color: colors.textPrimary,
                            ),
                          ),
                        ),
                      ),
                    ),
                    if (_allows(widget.today))
                      AppButton(
                        label: '今天',
                        size: AppButtonSize.small,
                        variant: AppButtonVariant.text,
                        onPressed: () => _select(widget.today),
                      ),
                  ],
                ),
                Divider(
                  height: AppSpacing.sm,
                  thickness: AppSpacing.dividerWidth,
                  color: colors.dividerSubtle,
                ),
                _navigation(context),
                CallbackShortcuts(
                  bindings: {
                    const SingleActivator(LogicalKeyboardKey.arrowLeft): () =>
                        _moveDay(-1),
                    const SingleActivator(LogicalKeyboardKey.arrowRight): () =>
                        _moveDay(1),
                    const SingleActivator(LogicalKeyboardKey.arrowUp): () =>
                        _moveDay(-7),
                    const SingleActivator(LogicalKeyboardKey.arrowDown): () =>
                        _moveDay(7),
                    const SingleActivator(LogicalKeyboardKey.pageUp): () =>
                        _shift(-1),
                    const SingleActivator(LogicalKeyboardKey.pageDown): () =>
                        _shift(1),
                    const SingleActivator(
                      LogicalKeyboardKey.pageUp,
                      control: true,
                    ): () =>
                        _shift(-12),
                    const SingleActivator(
                      LogicalKeyboardKey.pageDown,
                      control: true,
                    ): () =>
                        _shift(12),
                    if (_allows(widget.today))
                      const SingleActivator(LogicalKeyboardKey.home): () =>
                          _select(widget.today),
                    const SingleActivator(LogicalKeyboardKey.enter):
                        _acceptGrid,
                    const SingleActivator(LogicalKeyboardKey.numpadEnter):
                        _acceptGrid,
                    const SingleActivator(LogicalKeyboardKey.space):
                        _acceptGrid,
                  },
                  child: Focus(
                    focusNode: _grid,
                    autofocus: true,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onHorizontalDragEnd: (details) {
                        final speed = details.primaryVelocity ?? 0;
                        if (speed.abs() >= kMinFlingVelocity) {
                          _page(speed < 0 ? 1 : -1);
                        }
                      },
                      child: _years ? _yearGrid() : _monthGrid(context),
                    ),
                  ),
                ),
              ],
            ),
    );
  }

  void _acceptGrid() {
    if (_years) {
      _browse(DateTime(_year, _month.month));
    } else {
      _confirm();
    }
  }

  Widget _navigation(BuildContext context) {
    final back = _years
        ? _startYear > widget.firstDate.year
        : _month.isAfter(_first(widget.firstDate));
    final forward = _years
        ? _endYear < widget.lastDate.year
        : _month.isBefore(_first(widget.lastDate));
    final label = _years
        ? '$_startYear – $_endYear'
        : '${_month.year}年${_month.month}月';
    return Row(
      children: [
        _icon(
          _years ? '上一组年份' : '上个月',
          AppIcons.chevronLeft,
          back ? () => _page(-1) : null,
        ),
        Expanded(
          child: Tooltip(
            message: _years ? '返回月历' : '选择年份',
            child: InkWell(
              customBorder: context.shape.smoothShape(context.shape.button),
              onTap: () {
                if (_years) {
                  _browse(_month);
                } else {
                  setState(() {
                    _year = _month.year;
                    _view = _View.years;
                  });
                  _grid.requestFocus();
                }
              },
              child: SizedBox(
                height: AppSpacing.dateFieldRowHeight,
                child: Center(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(label, style: context.textTheme.titleSmall),
                        const SizedBox(width: AppSpacing.xs),
                        Icon(
                          _years ? AppIcons.chevronUp : AppIcons.chevronDown,
                          size: AppIconSize.sm,
                          color: context.tokenColors.textSecondary,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        _icon(
          _years ? '下一组年份' : '下个月',
          AppIcons.chevronRight,
          forward ? () => _page(1) : null,
        ),
      ],
    );
  }

  Widget _yearGrid() => Column(
    children: [
      for (var row = 0; row < 4; row++)
        Row(
          children: [
            for (var col = 0; col < 3; col++)
              Expanded(child: _yearCell(_startYear + row * 3 + col)),
          ],
        ),
    ],
  );

  Widget _yearCell(int year) {
    if (year > _endYear) return const SizedBox(height: AppSpacing.space16);
    return _CalendarCell(
      label: '$year年',
      value: '$year',
      selected: year == _year,
      current: year == widget.today.year,
      year: true,
      onTap: () => _browse(DateTime(year, _month.month)),
    );
  }

  Widget _monthGrid(BuildContext context) {
    final start = DateUtils.firstDayOffset(
      _month.year,
      _month.month,
      MaterialLocalizations.of(context),
    );
    final anchor = DateUtils.addDaysToDate(_month, -start);
    return Column(
      children: [
        SizedBox(
          height: AppSpacing.xl,
          child: Row(
            children: [
              for (int i = 0; i < 7; i++)
                Expanded(
                  child: Center(
                    child: Text(
                      '一二三四五六日'[(anchor.weekday - 1 + i) % 7],
                      style: context.textTheme.labelMedium?.copyWith(
                        color: context.tokenColors.textSecondary,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
        for (int r = 0; r < 6; r++)
          Row(
            children: [
              for (int col = 0; col < 7; col++)
                Expanded(
                  child: _day(DateUtils.addDaysToDate(anchor, r * 7 + col)),
                ),
            ],
          ),
      ],
    );
  }

  Widget _day(DateTime d) {
    final today = d == widget.today;
    return _CalendarCell(
      key: ValueKey(('date.day', d)),
      label:
          '${d.year}年${d.month}月${d.day}日，${DayIndex.weekday(d)}${today ? '，今天' : ''}',
      value: '${d.day}',
      current: today,
      selected: d == _selected,
      muted: d.month != _month.month,
      onTap: _allows(d) ? () => _select(d) : null,
    );
  }
}

class _CalendarCell extends StatelessWidget {
  const _CalendarCell({
    super.key,
    required this.value,
    required this.label,
    required this.selected,
    required this.current,
    required this.onTap,
    this.year = false,
    this.muted = false,
  });

  final String value, label;
  final bool selected, current, year, muted;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.tokenColors;
    final ink = selected
        ? c.surfaceCard
        : onTap == null
        ? c.disabledWarmFg
        : current
        ? c.primaryText
        : muted
        ? c.textTertiary
        : c.textPrimary;
    const side = AppSpacing.xxl;
    final shape = context.shape.smoothShape(
      year ? context.shape.dialogButton : PaletteShape.pebbleRadiusFor(side),
    );
    return Semantics(
      button: true,
      enabled: onTap != null,
      selected: selected,
      label: label,
      onTap: onTap,
      excludeSemantics: true,
      child: InkWell(
        canRequestFocus: false,
        customBorder: shape,
        onTap: onTap,
        child: SizedBox(
          height: year ? AppSpacing.space16 : AppSpacing.dateFieldRowHeight,
          child: Center(
            child: Container(
              width: year ? AppSpacing.space16 : side,
              height: side,
              alignment: Alignment.center,
              decoration: selected
                  ? ShapeDecoration(color: c.textPrimary, shape: shape)
                  : null,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  value,
                  style: PartnerTypography.monoNum(
                    ink,
                    size: PartnerTypography.bodyLarge,
                    weight: current || selected
                        ? FontWeight.w700
                        : FontWeight.w500,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

String _two(int value) => value.toString().padLeft(2, '0');
String _iso(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${_two(d.month)}-${_two(d.day)}';

void _prefill(TextEditingController controller, String text) {
  controller.value = TextEditingValue(
    text: text,
    selection: TextSelection(baseOffset: 0, extentOffset: text.length),
  );
}

Widget _icon(String label, IconData icon, VoidCallback? action) => Tooltip(
  message: label,
  child: AppButton(
    variant: AppButtonVariant.icon,
    size: AppButtonSize.small,
    label: label,
    iconData: icon,
    onPressed: action,
  ),
);

class _PickerDialog extends StatelessWidget {
  const _PickerDialog({
    required this.title,
    required this.modeLabel,
    required this.modeIcon,
    required this.onMode,
    required this.onConfirm,
    required this.child,
  });

  final String title, modeLabel;
  final IconData modeIcon;
  final VoidCallback onMode, onConfirm;
  final Widget child;

  void _dismiss(BuildContext context) {
    if (ModalRoute.isCurrentOf(context) == true) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final c = context.tokenColors;
    Widget actions = AppDialogActions(
      confirmLabel: CommonCopy.confirm,
      onConfirm: onConfirm,
      onCancel: () => _dismiss(context),
    );
    // 部分预设的品牌填充与反白字不足 4.5:1，仅调整动作区的对应色对。
    if (Oklch.contrastRatio(scheme.onPrimary, scheme.primary) < 4.5) {
      actions = Theme(
        data: theme.copyWith(
          colorScheme: scheme.copyWith(
            primary: c.primaryText,
            onPrimary: c.surfaceCard,
          ),
        ),
        child: actions,
      );
    }
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            _dismiss(context),
        const SingleActivator(LogicalKeyboardKey.keyE, control: true): onMode,
      },
      child: Center(
        child: ConstrainedBox(
          // 七列的上限由单日命中区决定，桌面不拉伸到整张表单宽。
          constraints: const BoxConstraints(
            maxWidth:
                PartnerTheme.sizeTouchTarget * 7 +
                AppSpacing.lg * 2 +
                AppSpacing.pageMargin * 4,
          ),
          child: AppCenterDialog(
            maxHeightFraction: AppCenterDialog.heightTall,
            actions: actions,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Semantics(
                        header: true,
                        child: Text(
                          title,
                          style: context.textTheme.titleMedium?.copyWith(
                            color: c.textPrimary,
                          ),
                        ),
                      ),
                    ),
                    _icon(modeLabel, modeIcon, onMode),
                  ],
                ),
                const SizedBox(height: AppSpacing.xs),
                child,
              ],
            ),
          ),
        ),
      ),
    );
  }
}
