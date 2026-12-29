import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/partner/todo_batch.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_typography.dart';
import 'partner_card_parts.dart';
import 'partner_todo_editor.dart';

export 'partner_todo_editor.dart' show PartnerTodoEdit;

bool sameTodoPreview(TodoBatch a, TodoBatch b) =>
    identical(a, b) ||
    a.items.length == b.items.length &&
        b.items.indexed.every((e) => mapEquals(a.items[e.$1], e.$2));

/// 按钮渲染和实际点击时各检查一次，防止同一帧内第二个触点确认旧清单。
final class TodoPreviewControls {
  const TodoPreviewControls._(this.pausing, this.paused, this.guard);

  final bool pausing;
  final bool paused;
  final VoidCallback? Function(VoidCallback? action) guard;
}

/// 手机消息、手动确认卡和桌面确认窗共用一份明细和编辑状态。
/// [previewBuilder] 只包预告，不包编辑器。独立使用时由外层通过
/// PartnerTodoEdit.onEditingChanged 管理自己的倒数和确认、取消按钮。
class PartnerTodoList extends StatefulWidget {
  const PartnerTodoList({
    super.key,
    required this.batch,
    this.onPause,
    this.edit,
    this.busy = false,
    this.expired = false,
    this.onEditStart,
    this.previewBuilder,
  });

  final TodoBatch batch;
  final VoidCallback? onPause;
  final PartnerTodoEdit? edit;
  final bool busy;
  final bool expired;
  final VoidCallback? onEditStart;
  final Widget Function(Widget rows, TodoPreviewControls controls)? previewBuilder;

  @override
  State<PartnerTodoList> createState() => _PartnerTodoListState();
}

class _PartnerTodoListState extends State<PartnerTodoList> {
  int _generation = 0;
  Object? _revision;
  bool _pausing = false;
  bool _paused = false;
  String? _error;
  ({int index, TodoEditField field})? _target;
  TodoBatch? _accepted;
  ValueChanged<bool>? _editingChanged;

  @override
  void didUpdateWidget(PartnerTodoList oldWidget) {
    super.didUpdateWidget(oldWidget);
    final edit = widget.edit;
    if (!sameTodoPreview(oldWidget.batch, widget.batch) ||
        widget.expired && !oldWidget.expired ||
        _revision != null && edit != null && _revision != edit.revision ||
        _pausing && edit == null) {
      _generation++;
      _revision = null;
      _paused = false;
      _pausing = false;
      _target = null;
      _accepted = null;
      _error = null;
      final notify = _editingChanged;
      _editingChanged = null;
      if (notify != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _target == null && !_pausing) notify(false);
        });
      }
    }
  }

  bool get _locked =>
      widget.busy ||
      widget.expired ||
      _pausing ||
      _target != null ||
      _accepted != null;

  VoidCallback? _guard(VoidCallback? action) {
    if (action == null || _locked) return null;
    final generation = _generation;
    return () {
      if (mounted && generation == _generation && !_locked) action();
    };
  }

  Future<void> _begin(int index, TodoEditField field) async {
    final edit = widget.edit;
    if (_locked || edit == null) return;
    final generation = _generation;
    setState(() {
      _error = null;
      _pausing = true;
      _revision = edit.revision;
    });
    widget.onEditStart?.call();
    _editingChanged = edit.onEditingChanged;
    _editingChanged?.call(true);
    var ok = false;
    try {
      ok = await edit.onPause();
    } on Object {
      // 丢失回执时原倒计时可能仍在运行。禁止展示底层异常。
    }
    if (!mounted || generation != _generation) return;
    // 回调可能已同步安排换卡或展示写入结果。先消化上层刷新，再决定焦点。
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted || generation != _generation || widget.expired) return;
    setState(() {
      _pausing = false;
      if (ok) {
        _paused = true;
        _target = (index: index, field: field);
      } else {
        _error = edit.failure('还没确认暂停，请先核对这批待办。');
      }
    });
    if (!ok) _release();
  }

  void _release() {
    final notify = _editingChanged;
    _editingChanged = null;
    notify?.call(false);
  }

  void _close(TodoBatch? accepted) {
    setState(() {
      _accepted = accepted;
      _target = null;
    });
    _release();
  }

  @override
  Widget build(BuildContext context) {
    final target = _target;
    if (target != null) {
      return PartnerTodoEditor(
        key: ValueKey(_generation),
        batch: widget.batch,
        index: target.index,
        field: target.field,
        edit: widget.edit,
        busy: widget.busy,
        onClose: _close,
      );
    }
    // 只有电脑接受修改才展示新清单。新版本接管前不允许对旧版本确认或计时。
    final accepted = _accepted;
    if (accepted != null) {
      return SingleChildScrollView(
        primary: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '将新增 ${accepted.items.length} 项',
              style: PartnerTypography.cardTitle(context.tokenColors),
            ),
            Text('正在同步预告…', style: context.textTheme.bodySmall),
            PartnerTodoList(batch: accepted),
          ],
        ),
      );
    }

    final error = _error;
    final canEdit = widget.edit != null && !_locked;
    final rows = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_pausing && widget.previewBuilder == null)
          Semantics(liveRegion: true, child: const Text('正在请求暂停…')),
        for (final (index, item) in widget.batch.items.indexed) ...[
          if (index > 0)
            Divider(
              height: AppSpacing.hairline,
              indent: PartnerCardLabel.indent,
              thickness: AppSpacing.dividerWidth,
              color: context.tokenColors.borderHairline,
            ),
          _TodoLine(
            number: index + 1,
            item: item,
            onPause: widget.edit == null ? _guard(widget.onPause) : null,
            onEdit: canEdit ? (field) => _begin(index, field) : null,
          ),
        ],
        if (error != null)
          Semantics(
            liveRegion: true,
            child: Text(
              error,
              style: context.textTheme.bodySmall?.copyWith(
                color: context.colorScheme.error,
              ),
            ),
          ),
      ],
    );
    final controls = TodoPreviewControls._(_pausing, _paused, _guard);
    return widget.previewBuilder?.call(rows, controls) ?? rows;
  }
}

class _TodoLine extends StatelessWidget {
  const _TodoLine({
    required this.number,
    required this.item,
    required this.onPause,
    required this.onEdit,
  });

  final int number;
  final Map<String, Object?> item;
  final VoidCallback? onPause;
  final ValueChanged<TodoEditField>? onEdit;

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    final start = TodoEditSchedule(item['start'] as String?);
    final small = PartnerTypography.monoNum(
      colors.textSecondary,
      size: PartnerTypography.uiSmall,
    );
    final title = item['title'] as String;
    final body = item['body'] as String;
    final edit = onEdit;
    final action = edit == null ? onPause : () => edit(TodoEditField.title);
    final radius = BorderRadius.circular(context.shape.radiusMd);

    Widget target(TodoEditField field, String label, Widget child) {
      if (edit == null) return child;
      return Semantics(
        button: true,
        onTapHint: '暂停并修改第 $number 项的$label',
        child: InkWell(
          borderRadius: radius,
          onTap: () => edit(field),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
            child: child,
          ),
        ),
      );
    }

    final detail = Wrap(
      spacing: AppSpacing.s1_5,
      runSpacing: AppSpacing.half,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        target(
          TodoEditField.date,
          '日期',
          Text(start.date ?? '未排期', style: small),
        ),
        if (start.time != null)
          target(
            TodoEditField.time,
            '时间',
            Text(start.time!, style: small.copyWith(color: colors.textPrimary)),
          ),
        if (start.zoneLabel != null)
          target(
            TodoEditField.time,
            '时间',
            Text(start.zoneLabel!, style: small),
          ),
        if (edit != null)
          Icon(AppIcons.edit, size: AppIconSize.sm, color: colors.primaryText),
      ],
    );
    return Semantics(
      button: action != null,
      enabled: action == null ? null : true,
      onTapHint: edit != null
          ? '暂停并修改第 $number 项'
          : onPause == null
          ? null
          : '暂缓整批待办',
      child: InkWell(
        onTap: action,
        borderRadius: radius,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: AppSpacing.space12),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: PartnerCardLabel.indent,
                  child: Padding(
                    padding: const EdgeInsets.only(top: AppSpacing.half),
                    child: Text(
                      '$number',
                      semanticsLabel: '第 $number 项',
                      style: PartnerTypography.monoNum(
                        colors.primaryText,
                        size: PartnerTypography.uiSmall,
                        weight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      PartnerCardEntry(
                        title: title,
                        detail: detail,
                        body: edit != null || body.trim() == title
                            ? null
                            : body,
                      ),
                      if (edit != null && body.trim() != title)
                        target(
                          TodoEditField.body,
                          '说明',
                          Text(
                            body,
                            style: context.textTheme.bodySmall?.copyWith(
                              color: colors.textSecondary,
                              height: AppSpacing.textLineHeightCompact,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
