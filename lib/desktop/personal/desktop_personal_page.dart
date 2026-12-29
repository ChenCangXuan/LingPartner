import 'dart:async';

import '../desktop_shortcuts.dart';

import 'dart:math' as math;

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../business/logical_day.dart';
import '../../business/task_time.dart';
import '../../features/task/presentation/task_directory_icon.dart';
import '../../features/task/presentation/checklist/checklist_tree_row.dart';
import '../../core/time/calendar_month_layout.dart';
import '../../core/time/calendar_task_order.dart';
import '../../core/accessibility/motion_helper.dart';
import '../../features/task/presentation/calendar/widgets/mini_month_calendar.dart';
import '../../core/domain/task/recurrence.dart';
import '../../core/domain/task/task_schedule_shift.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/checklist_metrics.dart';
import '../../core/theme/calendar_tokens.dart';
import '../../core/theme/desktop_personal_metrics.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/partner_typography.dart';
import '../../data/db/databases.dart' show TaskRow;
import '../../widgets/common/app_button.dart';
import '../../widgets/common/calendar_year_overview.dart';
import '../../widgets/common/app_center_dialog.dart';
import '../../widgets/common/app_confirm_dialog.dart';
import '../../widgets/common/app_date_time_picker.dart';
import '../../widgets/common/task_time_range_dialog.dart';
import '../../widgets/common/app_dialog_actions.dart';
import '../../widgets/common/app_input.dart';
import '../../widgets/common/app_overflow_menu.dart';
import '../../widgets/common/app_segmented_control.dart';
import '../../widgets/common/task_completion_mark.dart';
import '../../widgets/common/task_line_layout.dart';
import '../../widgets/common/partner_surface.dart';
import '../../widgets/common/partner_directory.dart';
import '../desktop_dialog_fields.dart';
import '../desktop_panes.dart';
import 'personal_store.dart';

export 'personal_store.dart';

part 'personal_agenda.dart';
part 'personal_editor.dart';
part 'personal_detail.dart';
part 'personal_calendar.dart';
part 'personal_timeline.dart';

class DesktopPersonalPage extends StatefulWidget {
  const DesktopPersonalPage({
    super.key,
    required this.calendar,
    required this.onAsk,
    required this.onDelegate,
    this.store,
    this.onReminder,
    this.onAttachments,
    this.onReturnToChat,
    this.windowControlsDirectory = false,
  });
  final bool calendar;
  final VoidCallback? onReturnToChat;
  final bool windowControlsDirectory;
  final ValueChanged<String> onAsk, onDelegate;
  final DesktopPersonalStore? store;
  final ValueChanged<int>? onReminder, onAttachments;
  @override
  State<DesktopPersonalPage> createState() => _PersonalState();
}

enum _Scope {
  near('近三日', AppIcons.calendarDays),
  today('今天', AppIcons.calendarCheck),
  all('全部', AppIcons.list),
  done('已完成', AppIcons.checkCircle),
  inbox('收集箱', AppIcons.inbox),
  list('清单', AppIcons.folder);

  const _Scope(this.label, this.icon);
  final String label;
  final IconData icon;
}

DateTime _date(DateTime value) => LogicalDay.calendarDateOf(value);
DateTime _add(DateTime d, int days) => DateTime(d.year, d.month, d.day + days);
String _weekday(DateTime d) => '周${'一二三四五六日'[d.weekday - 1]}';
String _monthDay(DateTime d) => '${d.month}月${d.day}日';
String _two(int n) => n.toString().padLeft(2, '0');
String _clock(DateTime d) => '${_two(d.hour)}:${_two(d.minute)}';
bool _done(TaskRow t) => t.status == 'completed';
DateTime? _day(TaskRow t) =>
    t.plannedStart == null ? null : _date(t.plannedStart!);
String _time(TaskRow t) {
  final start = t.plannedStart;
  if (start == null) return '未定日期';
  final end = t.plannedEnd;
  if (end == null) return start == _date(start) ? '全天' : _clock(start);
  return '${_clock(start)} – ${_date(end) == _date(start) ? "" : "${_monthDay(end)} "}${_clock(end)}';
}

/// 窗口退出时只查询编辑状态，草稿和输入焦点仍由弹窗持有。
abstract class DesktopPersonalPageState extends State<DesktopPersonalPage> {
  void toggleDirectory();
  void reloadPersonal();
  void openTask(int id);
  bool get hasDraft;
  bool get saving;
}

class _PersonalState extends State<DesktopPersonalPage>
    implements DesktopPersonalPageState {
  bool Function()? _draftChanged;

  @override
  void openTask(int id) {
    if (!mounted || _busy) return;
    _choose(_Scope.all);
    _requestedTask = id;
    if (!_loading) unawaited(_load());
  }

  int? _requestedTask;

  @override
  void reloadPersonal() {
    if (mounted && !_busy && !_loading) unawaited(_load());
  }

  @override
  void toggleDirectory() {
    if (!mounted || _busy || _loading || _failed) return;
    if (widget.calendar) {
      AppCenterDialog.showBuilder<void>(
        context,
        builder: (dialog) => Align(
          alignment: Alignment.centerLeft,
          child: SizedBox(
            width: DesktopDirectoryStyle.width,
            child: _calendarDirectory(close: () => Navigator.of(dialog).pop()),
          ),
        ),
      );
      return;
    }
    final width = context.size?.width ?? 0;
    final side =
        _sidebar &&
        DesktopPersonalMetrics.fitsDirectory(
          width,
          withDetail: _detail != null,
        );
    _directoryButton(side);
  }

  @override
  bool get hasDraft => _draftChanged?.call() ?? false;

  @override
  bool get saving => _busy;

  late DesktopPersonalStore _store;
  PersonalSnapshot _data = PersonalSnapshot();
  bool _loading = true, _failed = false, _busy = false;
  _Scope _scope = _Scope.near;
  int? _list, _group, _detail;
  bool _hideDone = false,
      _overview = false,
      _sidebar = true,
      _multi = false,
      _searching = false;
  final _selected = <int>{}, _folded = <int>{};
  String _query = '';
  final _find = TextEditingController();
  final _searchFocus = FocusNode();
  _Scale _scale = _Scale.week;
  double _weekDirection = 1;
  DateTime _focus = LogicalDay.logicalTodayAt(DateTime.now());
  DateTime get _today => LogicalDay.logicalTodayAt(DateTime.now());
  Timer? _rollover;
  ColorScheme get _colors => Theme.of(context).colorScheme;
  Color get _muted => _colors.onSurfaceVariant;
  Color get _rule => _colors.outlineVariant.withValues(alpha: .52);
  TextStyle _number(double size, [Color? color]) =>
      PartnerTypography.dayNumber.copyWith(
        fontSize: size,
        fontWeight: FontWeight.w600,
        color: color ?? _colors.onSurface,
      );
  TextStyle get _small => PartnerTypography.fieldValue.copyWith(
    fontSize: PartnerTypography.caption,
    color: _muted,
  );
  void _update(VoidCallback fn) {
    if (mounted) setState(fn);
  }

  @override
  void initState() {
    super.initState();
    _store = widget.store ?? PersonalSessionStore();
    _load();
    _scheduleDay();
  }

  void _scheduleDay() {
    final now = DateTime.now();
    final previous = _today;
    _rollover = Timer(
      LogicalDay.nextBoundaryAt(now).difference(now) +
          const Duration(seconds: 1),
      () {
        _update(() {
          if (_focus == previous) _focus = _today;
        });
        _scheduleDay();
      },
    );
  }

  @override
  void didUpdateWidget(DesktopPersonalPage old) {
    super.didUpdateWidget(old);
    if (old.store != widget.store) {
      _store = widget.store ?? PersonalSessionStore();
      _data = PersonalSnapshot();
      _resetSelection();
      _folded.clear();
      _scope = _Scope.near;
      _list = _group = null;
      _clearSearch();
      _busy = false;
      _loading = true;
      _load();
    } else if (old.calendar != widget.calendar) {
      _resetSelection();
    }
  }

  @override
  void dispose() {
    _rollover?.cancel();
    _find.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _resetSelection() {
    _multi = false;
    _selected.clear();
    _detail = null;
  }

  void _clearSearch() {
    _searching = false;
    _query = '';
    _find.clear();
  }

  void _message(String text) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _load() async {
    final source = _store;
    try {
      final data = await source.load();
      if (!mounted || !identical(source, _store)) return;
      _update(() {
        _data = data;
        _loading = _failed = false;
        if (_requestedTask case final id?) {
          _requestedTask = null;
          if (data.tasks.containsKey(id)) {
            _detail = id;
          } else {
            _message('这条待办已经不在列表中。');
          }
        }
        if (!data.tasks.containsKey(_detail)) _detail = null;
        _selected.retainAll(data.tasks.keys);
        _folded.retainAll(data.tasks.keys);
        if (_list != null && !data.lists.containsKey(_list)) {
          _scope = _Scope.near;
          _list = null;
        }
        if (!data.groups.containsKey(_group)) _group = null;
      });
    } catch (_) {
      if (identical(source, _store)) {
        _update(() {
          _loading = false;
          _failed = true;
        });
      }
    }
  }

  Future<bool> _change(
    Future<void> Function(DesktopPersonalStore store) action, {
    VoidCallback? after,
  }) async {
    if (_busy || !mounted) return false;
    final source = _store;
    _update(() => _busy = true);
    var saved = false;
    try {
      await action(source);
      saved = true;
    } catch (_) {
      if (identical(source, _store)) _message('部分更改未保存，请核对最新待办。');
    }
    if (!mounted || !identical(source, _store)) return false;
    await _load();
    if (!mounted || !identical(source, _store)) return false;
    _update(() {
      _busy = false;
      if (saved) {
        _selected.clear();
        _multi = false;
        if (!_failed) after?.call();
      }
    });
    return saved;
  }

  void _open(TaskRow t) => _update(() {
    if (_multi) {
      if (!_selected.add(t.id)) _selected.remove(t.id);
    } else {
      _detail = t.id;
    }
  });

  void _choose(_Scope scope, [int? id]) => _update(() {
    _scope = scope;
    _list = id;
    _group = null;
    _overview = false;
    _resetSelection();
    _clearSearch();
  });

  void _search() {
    if (widget.calendar || _multi) return;
    _update(() => _searching = true);
    _searchFocus.requestFocus();
  }

  Widget _icon(
    String tooltip,
    IconData icon,
    VoidCallback? tap, {
    bool selected = false,
  }) => Tooltip(
    message: tooltip,
    child: Semantics(
      button: true,
      enabled: tap != null,
      child: InkWell(
        onTap: tap,
        customBorder: const CircleBorder(),
        child: SizedBox.square(
          dimension: AppSpacing.dateFieldRowHeight,
          child: Icon(
            icon,
            size: AppIconSize.md,
            color: tap == null
                ? context.tokenColors.disabledWarmFg
                : selected
                ? context.tokenColors.primaryText
                : context.tokenColors.textSecondary,
          ),
        ),
      ),
    ),
  );

  Widget _completion(TaskRow task) {
    final done = _done(task);
    return Semantics(
      checked: done,
      child: Tooltip(
        message: done ? '取消完成' : '完成待办',
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: () => _change((s) => s.complete(task, !done)),
          child: SizedBox.square(
            dimension: AppSpacing.dateFieldRowHeight,
            child: Center(child: TaskCompletionMark(checked: done)),
          ),
        ),
      ),
    );
  }

  Widget _line() => VerticalDivider(
    width: AppSpacing.hairline,
    thickness: PartnerTheme.borderWidthThin,
    color: _rule,
  );

  @override
  Widget build(BuildContext context) {
    final kind = widget.calendar
        ? DesktopPaneKind.calendar
        : DesktopPaneKind.tasks;
    if (_loading) {
      return DesktopPanes(
        kind: kind,
        child: const Center(child: CircularProgressIndicator()),
      );
    }
    if (_failed) {
      return DesktopPanes(
        kind: kind,
        child: Center(
          child: AppButton(
            variant: AppButtonVariant.text,
            icon: AppIcons.refresh,
            label: '待办读取失败，重新加载',
            onPressed: () {
              _update(() => _loading = true);
              _load();
            },
          ),
        ),
      );
    }
    return CallbackShortcuts(
      bindings: {
        ...DesktopKeyScope.bindings(context, {
          DesktopAction.create: () {
            if (!_busy) _edit();
          },
          DesktopAction.find: _search,
        }),
        const SingleActivator(LogicalKeyboardKey.escape):
            widget.onReturnToChat ??
            () => _update(() {
              if (_detail != null || _multi) {
                _resetSelection();
              } else {
                _clearSearch();
              }
            }),
      },
      child: Focus(
        autofocus: true,
        child: LayoutBuilder(
          builder: (context, box) {
            final task = _data.tasks[_detail];
            final side = widget.calendar
                ? widget.windowControlsDirectory &&
                      kind.fits(context, box.maxWidth)
                : (widget.windowControlsDirectory
                      ? kind.fits(context, box.maxWidth)
                      : _sidebar &&
                            DesktopPersonalMetrics.fitsDirectory(
                              box.maxWidth,
                              withDetail: task != null,
                            ));
            return DesktopPanes(
              kind: kind,
              directory: side
                  ? AbsorbPointer(
                      absorbing: _busy,
                      child: widget.calendar
                          ? _calendarDirectory()
                          : _directory(),
                    )
                  : null,
              child: Column(
                children: [
                  if (_busy)
                    const LinearProgressIndicator(minHeight: AppSpacing.half),
                  Expanded(
                    child: AbsorbPointer(
                      absorbing: _busy,
                      child: LayoutBuilder(
                        builder: (_, content) {
                          if (task != null &&
                              content.maxWidth <
                                  DesktopPersonalMetrics.splitMinWidth) {
                            return _details(task);
                          }
                          return Row(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Expanded(
                                child: widget.calendar
                                    ? _calendar(
                                        hasDirectory:
                                            side &&
                                            (DesktopPaneHost.of(context)
                                                    ?.expanded ??
                                                true),
                                      )
                                    : PartnerReadingPane(child: _agenda(side)),
                              ),
                              if (task != null) ...[
                                _line(),
                                SizedBox(
                                  width: DesktopPersonalMetrics.detailWidth,
                                  child: _details(task),
                                ),
                              ],
                            ],
                          );
                        },
                      ),
                    ),
                  ),
                  if (_store.temporary)
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        vertical: AppSpacing.s1_5,
                      ),
                      child: Text('待办暂存到退出应用，关闭详情不会清除', style: _small),
                    ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}
