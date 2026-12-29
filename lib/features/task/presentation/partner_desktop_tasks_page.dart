import 'package:drift/drift.dart' show Value;
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

import '../../../business/logical_day.dart';
import '../../../business/task_time.dart' show isTaskDateOverdue;
import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../widgets/common/task_completion_mark.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/checklist_metrics.dart';
import '../../../core/theme/partner_theme.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../core/time/testable_clock.dart';
import '../../../data/db/databases.dart' show TaskRow;
import '../../../desktop/personal/personal_store.dart'
    show DesktopPersonalStore, PersonalSnapshot;
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_center_dialog.dart';
import '../../../widgets/common/app_confirm_dialog.dart';
import '../../../widgets/common/app_date_time_picker.dart';
import '../../../widgets/common/app_empty_state.dart';
import '../../../widgets/common/app_error_state.dart';
import '../../../widgets/common/app_input.dart';
import '../../../widgets/common/app_loading_state.dart';
import '../../../widgets/common/app_segmented_control.dart';
import '../../../widgets/common/app_top_bar.dart';
import '../../../widgets/common/app_overflow_menu.dart';
import '../../../widgets/common/day_index.dart';
import '../../../widgets/common/primary_page_scaffold.dart';
import '../../../widgets/common/task_line_layout.dart';

part 'partner_desktop_tasks_editor.dart';
part 'partner_desktop_tasks_list.dart';

/// 从手机的待办或日历临时进入。此页不接入本机清单、提醒或筛选状态。
class PartnerDesktopTasksPage extends StatefulWidget {
  const PartnerDesktopTasksPage({
    super.key,
    required this.store,
    required this.editable,
    this.calendar = false,
    this.newDraftStore,
    this.accountRevision,
  });

  final DesktopPersonalStore store;
  final bool editable;
  final DesktopPersonalStore Function()? newDraftStore;
  final bool calendar;
  final ValueListenable<int>? accountRevision;

  @override
  State<PartnerDesktopTasksPage> createState() =>
      _PartnerDesktopTasksPageState();
}

class _PartnerDesktopTasksPageState extends State<PartnerDesktopTasksPage> {
  late final int? _revision;
  var _navigator = GlobalKey<NavigatorState>();
  bool _expired = false;

  @override
  void initState() {
    super.initState();
    _revision = widget.accountRevision?.value;
    widget.accountRevision?.addListener(_accountChanged);
  }

  void _accountChanged() {
    if (!_expired && widget.accountRevision?.value != _revision) {
      setState(() => _expired = true);
    }
  }

  @override
  void didUpdateWidget(PartnerDesktopTasksPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.accountRevision, widget.accountRevision)) {
      oldWidget.accountRevision?.removeListener(_accountChanged);
      widget.accountRevision?.addListener(_accountChanged);
      _expired = true;
    }
    if (!identical(widget.store, oldWidget.store)) _expired = true;
    if (widget.editable != oldWidget.editable ||
        widget.calendar != oldWidget.calendar) {
      _navigator = GlobalKey<NavigatorState>();
    }
  }

  @override
  void dispose() {
    widget.accountRevision?.removeListener(_accountChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_expired || widget.accountRevision?.value != _revision) {
      return const PrimaryPageScaffold(
        title: '电脑上的安排',
        showBack: true,
        contentPadding: PageInset.pageMargin,
        body: Center(
          child: SingleChildScrollView(
            child: AppEmptyState(
              icon: AppIcons.lock,
              title: '连接已切换',
              description: '请返回手机，在当前账号下重新打开电脑上的安排。',
            ),
          ),
        ),
      );
    }
    // 让编辑页、确认框和日期弹窗同属一个账号。切换时整棵移除，
    // 不逐层退栈，也不让尚未返回的请求或旧按钮继续访问电脑。
    final scope = _navigator;
    return NavigatorPopHandler<Object?>(
      onPopWithResult: (_) => scope.currentState?.maybePop(),
      child: Navigator(
        key: scope,
        onGenerateRoute: (_) => MaterialPageRoute<void>(
          builder: (_) => _Agenda(
            store: widget.store,
            newDraftStore: widget.newDraftStore,
            editable: widget.editable,
            calendar: widget.calendar,
            active: () =>
                mounted &&
                !_expired &&
                scope == _navigator &&
                widget.accountRevision?.value == _revision,
            leave: () => Navigator.of(context).maybePop(),
          ),
        ),
      ),
    );
  }
}

DateTime get _today => LogicalDay.logicalTodayAt(TestableClock.now());

DateTime _shift(DateTime day, int offset) =>
    DateTime(day.year, day.month, day.day + offset);

String _dateText(DateTime day) => '${day.year}年${day.month}月${day.day}日';

String _clock(DateTime time) =>
    '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';

bool _midnight(DateTime time) => time.hour == 0 && time.minute == 0;

Future<DateTime?> _pickDay(BuildContext context, DateTime day) =>
    AppDatePicker.show(
      context,
      initialDate: day,
      firstDate: DateTime(1900),
      lastDate: DateTime(2199, 12, 31),
      today: _today,
    );

enum _SaveOutcome { saved, unconfirmed, toggleCompletion }

class _Agenda extends StatefulWidget {
  const _Agenda({
    required this.store,
    required this.editable,
    required this.calendar,
    required this.active,
    required this.leave,
    required this.newDraftStore,
  });
  final DesktopPersonalStore store;
  final DesktopPersonalStore Function()? newDraftStore;
  final bool editable, calendar;
  final bool Function() active;
  final VoidCallback leave;

  @override
  State<_Agenda> createState() => _AgendaState();
}

class _AgendaState extends State<_Agenda> {
  PersonalSnapshot? _snapshot;
  late bool _calendar = widget.calendar;
  DateTime _day = _today;
  bool _threeDays = false;
  final _folded = <int>{};
  String? _progress, _error;
  bool _opening = false, _completing = false;

  bool get _active => mounted && widget.active();
  bool get _busy => _progress != null;
  bool get _ready => _active && !_busy && !_opening && _snapshot != null;

  @override
  void initState() {
    super.initState();
    _read();
  }

  Future<void> _read({bool saved = false}) async {
    if (!_active || _busy || _opening) return;
    setState(() {
      _progress = saved ? '已保存，正在刷新' : '正在读取电脑上的安排';
      _error = null;
    });
    try {
      final result = await widget.store.load();
      if (!_active) return;
      setState(() {
        _snapshot = result;
        _progress = null;
      });
    } catch (_) {
      if (!_active) return;
      setState(() {
        _snapshot = null;
        _progress = null;
        _error = saved ? '已保存到电脑，暂时读不到最新安排' : '暂时读不到电脑上的安排';
      });
    }
  }

  Future<void> _complete(TaskRow task) async {
    if (!_ready || !widget.editable || _snapshot!.tasks[task.id] != task) {
      return;
    }
    final done = task.status != 'completed';
    final view = _snapshot!;
    if (done && view.children.containsKey(task.id)) {
      final pending = view
          .branch([task.id])
          .where((id) => id != task.id && view.tasks[id]?.status != 'completed')
          .length;
      if (pending > 0) {
        final confirmed = await AppConfirmDialog.show(
          context,
          title: '还有 $pending 个子任务未完成',
          content: '完成「${_titleOf(task)}」后，子任务仍会保留在待办里。',
          confirmLabel: '只完成这一项',
          cancelLabel: '先不完成',
        );
        if (confirmed != true || !_ready || _snapshot != view) return;
      }
    }
    setState(() {
      _completing = true;
      _progress = done ? '正在标记完成' : '正在取消完成';
    });
    try {
      await widget.store.complete(task, done);
    } catch (_) {
      if (!_active) return;
      setState(() {
        _completing = false;
        _progress = null;
        _snapshot = null;
        _error = '未能确认完成状态，请刷新核对';
      });
      return;
    }
    if (!_active) return;
    _completing = false;
    _progress = null;
    await _read(saved: true);
  }

  Future<void> _open([TaskRow? task]) async {
    if (!_ready || task == null && !widget.editable) return;
    final view = _snapshot!;
    if (task != null && view.tasks[task.id] != task) return;
    final editorStore = task == null
        ? widget.newDraftStore?.call() ?? widget.store
        : widget.store;
    _opening = true;
    final outcome = await Navigator.of(context).push<_SaveOutcome>(
      MaterialPageRoute<_SaveOutcome>(
        builder: (_) => _TaskEditor(
          store: editorStore,
          active: widget.active,
          editable: widget.editable,
          task: task,
          snapshot: view,
          initialDay: _calendar ? _day : null,
          onRefresh: (fresh) {
            if (_active) setState(() => _snapshot = fresh);
          },
        ),
      ),
    );
    if (!_active) return;
    setState(() => _opening = false);
    if (outcome == _SaveOutcome.toggleCompletion && task != null) {
      await _complete(task);
    } else if (outcome != null) {
      await _read(saved: outcome == _SaveOutcome.saved);
    }
  }

  Future<void> _selectDay() async {
    if (!_ready) return;
    final selected = await _pickDay(context, _day);
    if (_active && selected != null) setState(() => _day = selected);
  }

  Widget _tabs() => AppSegmentedToolbarRule(
    child: Row(
      children: [
        Expanded(
          child: AppSegmentedControl.singleValue<bool>(
            placement: SegmentedPlacement.sharedToolRow,
            selectedValue: _calendar,
            segments: const [
              SegmentItem(value: false, label: '待办'),
              SegmentItem(value: true, label: '日历'),
            ],
            onValueChanged: (value) => setState(() => _calendar = value),
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(right: AppSpacing.pageMargin),
          child: widget.editable
              ? AppButton(
                  label: _calendar ? '新建日程' : '新建待办',
                  icon: AppIcons.add,
                  variant: AppButtonVariant.text,
                  size: AppButtonSize.small,
                  onPressed: _ready ? () => _open() : null,
                )
              : Text(
                  '只读',
                  style: context.textTheme.bodySmall?.copyWith(
                    color: context.tokenColors.textSecondary,
                  ),
                ),
        ),
      ],
    ),
  );

  Widget _dates() {
    final step = _threeDays ? 3 : 1;
    final previous = _shift(_day, -step);
    final next = _shift(_day, step);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
      child: Row(
        children: [
          AppButton.iconButton(
            iconData: AppIcons.chevronLeft,
            semanticLabel: _threeDays ? '前三日' : '前一天',
            onPressed: previous.year < 1900
                ? null
                : () => setState(() => _day = previous),
          ),
          Expanded(
            child: InkWell(
              key: const ValueKey('agenda.date'),
              onTap: _selectDay,
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  minHeight: PartnerTheme.sizeTouchTarget,
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Flexible(
                      child: Text(
                        _dateText(_day),
                        style: context.textTheme.titleSmall,
                      ),
                    ),
                    const SizedBox(width: AppSpacing.xs),
                    const Icon(AppIcons.chevronDown, size: AppIconSize.sm),
                  ],
                ),
              ),
            ),
          ),
          AppButton.iconButton(
            iconData: AppIcons.chevronRight,
            semanticLabel: _threeDays ? '后三日' : '后一天',
            onPressed: next.year > 2199
                ? null
                : () => setState(() => _day = next),
          ),
          AppButton(
            label: _threeDays ? '看单日' : '近三日',
            variant: AppButtonVariant.text,
            size: AppButtonSize.small,
            onPressed: () => setState(() => _threeDays = !_threeDays),
          ),
        ],
      ),
    );
  }

  Widget _body() {
    final snapshot = _snapshot;
    if (snapshot == null) {
      if (_error == null) return AppLoadingState(message: _progress);
      return Center(
        child: SingleChildScrollView(
          child: AppErrorState(
            title: _error!,
            description: '请确认电脑在线，并检查这台手机的访问权限。',
            retryLabel: '刷新',
            onRetry: _read,
          ),
        ),
      );
    }
    return Column(
      children: [
        _tabs(),
        if (_calendar) _dates(),
        if (_progress case final message?)
          Semantics(
            liveRegion: true,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
              child: Text(message, style: context.textTheme.bodyMedium),
            ),
          ),
        Expanded(
          child: _TaskList(
            snapshot: snapshot,
            day: _calendar ? _day : null,
            threeDays: _threeDays,
            folded: _folded,
            onFold: (id) => setState(() {
              if (!_folded.remove(id)) _folded.add(id);
            }),
            onOpen: _busy ? null : _open,
            onComplete: widget.editable && !_busy ? _complete : null,
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => PopScope<void>(
    canPop: !_completing,
    child: PrimaryPageScaffold(
      topBar: AppTopBar(
        title: '电脑上的安排',
        liftMenuSurface: true,
        centerTitleWhenPossible: true,
        leading: AppTopBarButton.back(
          context,
          onPressed: () {
            if (!_completing) widget.leave();
          },
        ),
        menuItems: [
          if (!_busy)
            AppOverflowMenuItem(
              icon: AppIcons.refresh,
              label: '刷新电脑上的安排',
              onTap: _read,
            ),
        ],
      ),
      contentPadding: PageInset.none,
      body: _body(),
    ),
  );
}
