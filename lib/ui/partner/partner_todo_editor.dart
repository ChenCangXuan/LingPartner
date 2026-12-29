import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/partner/todo_batch.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/time/testable_clock.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_date_time_picker.dart';
import '../../widgets/common/app_input.dart';
import 'partner_card_parts.dart';
import 'partner_todo_edit.dart';

export 'partner_todo_edit.dart' show PartnerTodoEdit;

enum TodoEditField { title, date, time, body }

/// 只拆已经过 TodoBatch.parse 校验的日历字面值。带偏移的时间如果整体
/// DateTime.parse 再格式化，可能把用户点的那一天移到前一天或后一天。
final class TodoEditSchedule {
  TodoEditSchedule(this.start);
  final String? start;
  static final _offset = RegExp(r'Z|[+-]');
  String? get date => start?.substring(0, 10);
  String? get _tail => (start?.length ?? 0) > 10 ? start!.substring(11) : null;
  String? get time => _tail?.split(_offset).first;
  String? get zoneLabel {
    final tail = _tail;
    if (tail == null) return null;
    final at = tail.indexOf(_offset);
    if (at < 0) return null;
    final zone = tail.substring(at);
    return zone == 'Z' ? 'UTC' : 'UTC$zone';
  }

  static String _two(int n) => n.toString().padLeft(2, '0');

  TodoEditSchedule withDate(DateTime day) {
    final year = day.year.toString().padLeft(4, '0');
    final suffix = start?.substring(10) ?? '';
    return TodoEditSchedule('$year-${_two(day.month)}-${_two(day.day)}$suffix');
  }

  TodoEditSchedule withTime(TimeOfDay value) {
    final clock = '${_two(value.hour)}:${_two(value.minute)}';
    // 选择器只修改时和分，其余精度和偏移保留原样。
    final suffix = _tail?.substring(5) ?? '';
    return TodoEditSchedule('${date!}T$clock$suffix');
  }
}

/// 直接放入清单原位置，日期和时刻沿用两端共用选择器。
class PartnerTodoEditor extends StatefulWidget {
  const PartnerTodoEditor({
    super.key,
    required this.batch,
    required this.index,
    required this.field,
    required this.edit,
    required this.busy,
    required this.onClose,
  });

  final TodoBatch batch;
  final int index;
  final TodoEditField field;
  final PartnerTodoEdit? edit;
  final bool busy;
  final ValueChanged<TodoBatch?> onClose;

  @override
  State<PartnerTodoEditor> createState() => _PartnerTodoEditorState();
}

class _PartnerTodoEditorState extends State<PartnerTodoEditor>
    with WidgetsBindingObserver {
  late final Map<String, Object?> _item = widget.batch.items[widget.index];
  late final _title = TextEditingController(text: _item['title'] as String);
  late final _body = TextEditingController(
    text: (_item['body'] as String).trim() == _item['title']
        ? ''
        : _item['body'] as String,
  );
  late var _schedule = TodoEditSchedule(_item['start'] as String?);
  final _scroll = ScrollController();
  final _feedback = GlobalKey();
  String? _error;
  bool _saving = false;
  bool _choosing = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || ModalRoute.isCurrentOf(context) == false) return;
      Scrollable.ensureVisible(context, alignment: .5);
      if (widget.field == TodoEditField.date ||
          widget.field == TodoEditField.time) {
        _choose(widget.field);
      }
    });
  }

  @override
  void didChangeMetrics() {
    // 不限高的消息流可能已消费 MediaQuery.viewInsets，键盘变化仍需重算上限。
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _title.dispose();
    _body.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _change(TodoEditSchedule schedule) {
    setState(() {
      _schedule = schedule;
      _error = null;
    });
  }

  Future<void> _choose(TodoEditField field) async {
    if (_saving || _choosing) return;
    _choosing = true;
    FocusScope.of(context).unfocus();
    try {
      if (field == TodoEditField.date) {
        final date = _schedule.date;
        final day = await AppDatePicker.show(
          context,
          initialDate: date == null
              ? TestableClock.now()
              : DateTime.parse(date),
          firstDate: DateTime(0),
          lastDate: DateTime(9999, 12, 31),
        );
        if (mounted && day != null) _change(_schedule.withDate(day));
      } else {
        final clock = _schedule.time;
        final picked = await AppTimePicker.show(
          context,
          initialTime: clock == null
              ? TimeOfDay.fromDateTime(TestableClock.now())
              : TimeOfDay(
                  hour: int.parse(clock.substring(0, 2)),
                  minute: int.parse(clock.substring(3, 5)),
                ),
        );
        if (mounted && picked != null) _change(_schedule.withTime(picked));
      }
    } finally {
      _choosing = false;
    }
  }

  void _fail(String message) {
    setState(() {
      _saving = false;
      _error = message;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final feedback = _feedback.currentContext;
      if (feedback != null) Scrollable.ensureVisible(feedback, alignment: 1);
    });
  }

  void _cancel() {
    if (_saving || _choosing) return;
    FocusScope.of(context).unfocus();
    widget.onClose(null);
  }

  void _clearError(String _) {
    if (_error != null) setState(() => _error = null);
  }

  Future<void> _submit() async {
    final edit = widget.edit;
    if (edit == null || widget.busy || _saving || _choosing) return;
    final title = _title.text.trim();
    final body = _body.text;
    if (title.isEmpty) {
      _fail('请填写待办标题。');
      return;
    }
    if (title.length > 256) {
      _fail('标题太长，请缩短到 256 字以内。');
      return;
    }
    final items = [...widget.batch.items];
    items[widget.index] = {
      'title': title,
      'body': body.trim().isNotEmpty
          ? body
          : title == _item['title'] && (_item['body'] as String).trim() == title
          ? _item['body']
          : title,
      'start': ?_schedule.start,
    };
    final TodoBatch changed;
    try {
      changed = TodoBatch.parse(items);
    } on FormatException {
      _fail('请检查待办是否重复、文字过长或含特殊字符。');
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _error = null;
      _saving = true;
    });
    var accepted = false;
    try {
      accepted = await edit.onRepreview(changed);
    } on Object {
      // 失败或回执不明时保留控制器和本地排期，不自行重发。
    }
    if (!mounted) return;
    if (accepted) {
      widget.onClose(changed);
    } else {
      _fail(edit.failure('没收到新预告，修改已保留。请核对后重试。'));
    }
  }

  Widget _scheduleRow(BuildContext context) {
    final date = _schedule.date;
    final time = _schedule.time;
    final zone = _schedule.zoneLabel;
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: AppSpacing.xs,
      children: [
        AppButton(
          key: const ValueKey('todo.edit.date'),
          label: date ?? '添加日期',
          icon: AppIcons.calendar,
          variant: AppButtonVariant.text,
          size: AppButtonSize.small,
          onPressed: _saving ? null : () => _choose(TodoEditField.date),
        ),
        if (date == null)
          Text('未排期', style: context.textTheme.bodySmall)
        else ...[
          AppButton(
            key: const ValueKey('todo.edit.time'),
            label: time ?? '添加时间',
            icon: AppIcons.clock,
            variant: AppButtonVariant.text,
            size: AppButtonSize.small,
            onPressed: _saving ? null : () => _choose(TodoEditField.time),
          ),
          if (zone != null) Text(zone, style: context.textTheme.bodySmall),
          AppButton.iconButton(
            semanticLabel: '取消排期',
            iconData: AppIcons.close,
            onPressed: _saving ? null : () => _change(TodoEditSchedule(null)),
          ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    final message = widget.edit == null ? '暂时无法重新预告，修改已保留。' : _error;
    final heading = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Wrap(
          spacing: AppSpacing.sm,
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            PartnerCardLabel(
              icon: AppIcons.edit,
              color: colors.primaryText,
              child: Text(
                '修改第 ${widget.index + 1} 项',
                style: PartnerTypography.cardTitle(colors),
              ),
            ),
            Text(
              '共 ${widget.batch.items.length} 项 · 已暂停',
              style: context.textTheme.bodySmall?.copyWith(
                color: colors.textSecondary,
              ),
            ),
          ],
        ),
        const SizedBox(height: AppSpacing.sm),
      ],
    );
    final form = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AppInput(
          key: const ValueKey('todo.edit.title'),
          label: '标题',
          hint: '要做什么',
          controller: _title,
          enabled: !_saving,
          autofocus: widget.field == TodoEditField.title,
          textInputAction: TextInputAction.done,
          onChanged: _clearError,
        ),
        _scheduleRow(context),
        AppInput(
          key: const ValueKey('todo.edit.body'),
          label: '说明',
          hint: '选填',
          controller: _body,
          enabled: !_saving,
          autofocus: widget.field == TodoEditField.body,
          keyboardType: TextInputType.multiline,
          minLines: 1,
          maxLines: 4,
          onChanged: _clearError,
        ),
        if (message != null)
          Padding(
            key: _feedback,
            padding: const EdgeInsets.only(top: AppSpacing.sm),
            child: Semantics(
              liveRegion: true,
              child: Text(
                message,
                style: context.textTheme.bodySmall?.copyWith(
                  color: context.colorScheme.error,
                ),
              ),
            ),
          ),
        const SizedBox(height: AppSpacing.sm),
      ],
    );
    final actions = Wrap(
      alignment: WrapAlignment.end,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: AppSpacing.xs,
      children: [
        AppButton(
          variant: AppButtonVariant.neutralText,
          label: '放弃修改',
          size: AppButtonSize.small,
          onPressed: _saving ? null : _cancel,
        ),
        AppButton(
          label: '重新预告',
          size: AppButtonSize.small,
          loading: _saving,
          loadingLabel: '请稍候',
          onPressed: widget.edit == null || widget.busy || _saving
              ? null
              : _submit,
        ),
      ],
    );

    // 消息流通常不限制高度。按实际窗口（含已被 Scaffold 消费的键盘高度）
    // 限制表单，不给原有对话再垫一次底部空白。
    final window = MediaQueryData.fromView(View.of(context));
    final available =
        window.size.height -
        math.max(
          window.viewInsets.vertical,
          MediaQuery.viewInsetsOf(context).vertical,
        ) -
        window.padding.vertical -
        AppSpacing.xl;
    return PopScope<Object?>(
      canPop: false,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) _cancel();
      },
      child: CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.escape): _cancel},
        child: SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: math.max(kMinInteractiveDimension, available),
            ),
            child: LayoutBuilder(
              builder: (context, bounds) {
                // 将编辑对象固定在可滚区域之外，短屏也能随时看清改的是哪一项。
                final compact = bounds.maxHeight < 320 || bounds.maxWidth < 230;
                final title = compact
                    ? Padding(
                        padding: const EdgeInsets.only(bottom: AppSpacing.sm),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                '第 ${widget.index + 1} 项 · ${_item['title']}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: PartnerTypography.cardTitle(colors),
                              ),
                            ),
                            const SizedBox(width: AppSpacing.xs),
                            Text('已暂停', style: context.textTheme.bodySmall),
                          ],
                        ),
                      )
                    : heading;
                if (bounds.maxHeight <
                    kMinInteractiveDimension * 3 + AppSpacing.sm) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      title,
                      Flexible(
                        child: SingleChildScrollView(
                          controller: _scroll,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [form, actions],
                          ),
                        ),
                      ),
                    ],
                  );
                }
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    title,
                    Flexible(
                      child: SingleChildScrollView(
                        controller: _scroll,
                        child: form,
                      ),
                    ),
                    actions,
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
