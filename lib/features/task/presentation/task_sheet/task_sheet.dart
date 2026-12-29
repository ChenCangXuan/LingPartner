import 'dart:async';

import 'package:drift/drift.dart' as drift;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../app/runtime/app_runtime_container.dart';
import '../../../../app/runtime/home_shell_drafts.dart'
    show openFullConversationWithHandoff;
import '../../../../app/schedule_art_session.dart';
import '../../../../business/tasks/schedule_art_preferences.dart';
import '../../../../compat/symnex_names.dart';
import '../../../../core/domain/task/recurrence.dart';
import '../../../../core/domain/task/task_overdue.dart';
import '../../../../core/providers/repository_providers.dart';
import '../../../../core/partner/companion_profile.dart';
import '../../../../core/settings/logical_day_settings_provider.dart';
import '../../../../core/logging/app_logger.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../data/database/task_database.dart';
import '../../../../data/repositories/tasks_repository_adapter.dart';
import '../../../../widgets/common/app_bottom_sheet.dart';
import '../../../../widgets/common/app_button.dart';
import '../../../../widgets/common/app_center_dialog.dart';
import '../../../../widgets/common/app_dialog_actions.dart';
import '../../../../widgets/common/app_toast.dart';
import '../../../../widgets/common/schedule_art.dart';
import '../../../../widgets/common/toast_inbox_drawer.dart';
import '../../domain/task_organization.dart';
import '../../domain/task_time_compat.dart';
import '../../task_undo_provider.dart';
import '../focus/focus_controller.dart';
import '../focus/focus_review_sheet.dart';
import '../widgets/recurrence_editor.dart';
import './panels/task_date_panel.dart';
import './panels/task_art_panel.dart';
import './panels/task_more_panel.dart';
import './panels/task_parent_move_panels.dart';
import './task_sheet_action_bar.dart';
import '../checklist/checklist_remove.dart';
import './task_sheet_actions.dart';
import './task_sheet_draft_controller.dart';
import './task_sheet_handoff.dart';
import './task_sheet_scaffold.dart';
import './task_sheet_sections.dart';

export './task_sheet_draft_controller.dart'
    show activeTaskListProvider, taskGroupNamesProvider, taskListNamesProvider;

part 'task_sheet_editing_state.dart';
part 'task_sheet_detail_state.dart';

/// 任务底部弹窗：新增/查看/编辑一体。
/// 半屏（标题+正文+胶囊+图标行）↔ 全屏笔记式（元信息行+大标题+正文主体+图标行）。
///
/// 入口：
/// - [showTaskSheet]：查看/编辑既有任务。
/// - [showNewTaskSheet]：newMode 草稿。
/// [focusPanel]：打开后自动展开的二级面板；支持 `'schedule'`。
Future<void> showTaskSheet(
  BuildContext context,
  WidgetRef? ref,
  int taskId, {
  String? focusPanel,
  ScheduleArtSession? scheduleArtSession,
}) {
  final TasksRepository repo = ref == null
      ? ProviderScope.containerOf(
          context,
          listen: false,
        ).read<TasksRepository>(tasksRepositoryProvider)
      : ref.read(tasksRepositoryProvider);
  final _TaskSheetScope scope = (
    owner: CompanionProfileStore.activePersonaKey,
    repo: repo,
  );
  return AppBottomSheet.showEditor<void>(
    context,
    routeSettings: const RouteSettings(name: _taskDetailRoute),
    builder: (_) => _TaskSheetHost(
      scope: scope,
      taskId: taskId,
      focusPanel: focusPanel,
      scheduleArtSession: scheduleArtSession,
      topInset: MediaQuery.viewPaddingOf(context).top,
    ),
  );
}

Future<void> showNewTaskSheet(
  BuildContext context,
  WidgetRef ref, {
  DateTime? initialDate,
  String? initialTime,
  int? initialListId,
  int? initialGroupId,
}) {
  final scope = (
    owner: CompanionProfileStore.activePersonaKey,
    repo: ref.read(tasksRepositoryProvider),
  );
  return AppBottomSheet.showEditor<void>(
    context,
    builder: (_) => _TaskSheetHost(
      scope: scope,
      newMode: true,
      initialDate: initialDate,
      initialTime: initialTime,
      initialListId: initialListId,
      initialGroupId: initialGroupId,
      topInset: MediaQuery.viewPaddingOf(context).top,
    ),
  );
}

const _taskDetailRoute = 'task_sheet_detail';

// 详情进度包含已完成步骤。交办与父级选择仍只读未完成任务。
final _taskSheetChildren = StreamProvider.autoDispose
    .family<List<Task>, (TasksRepository, int)>((_, source) {
      final db = source.$1.db;
      return (db.select(db.tasks)
            ..where((row) => row.parentTaskId.equals(source.$2))
            ..where((row) => row.deletedAt.isNull()))
          .watch();
    });

typedef _TaskSheetScope = ({String owner, TasksRepository repo});
const _scopeLostLabel = '已切换任务空间，草稿仍在';
final _taskSheetRow = StreamProvider.autoDispose
    .family<Task?, (TasksRepository, int)>(
      (_, source) => source.$1.watchById(source.$2),
    );

class _TaskSheetHost extends ConsumerStatefulWidget {
  final _TaskSheetScope scope;
  final int? taskId;
  final bool newMode;
  final DateTime? initialDate;
  final String? initialTime;
  final int? initialListId;
  final int? initialGroupId;
  final String? focusPanel;
  final ScheduleArtSession? scheduleArtSession;
  final double topInset;

  const _TaskSheetHost({
    required this.scope,
    this.taskId,
    this.newMode = false,
    this.initialDate,
    this.initialTime,
    this.initialListId,
    this.initialGroupId,
    this.focusPanel,
    this.scheduleArtSession,
    this.topInset = 0,
  });

  @override
  ConsumerState<_TaskSheetHost> createState() => _TaskSheetHostState();
}

class _TaskSheetHostState extends ConsumerState<_TaskSheetHost> {
  Task? _lastLive;
  bool _scopeInvalidated = false;

  @override
  void initState() {
    super.initState();
    activeCompanionNotifier.addListener(_personaChanged);
  }

  void _personaChanged() {
    if (!_scopeInvalidated &&
        CompanionProfileStore.activePersonaKey != widget.scope.owner) {
      setState(() => _scopeInvalidated = true);
    }
  }

  @override
  void dispose() {
    activeCompanionNotifier.removeListener(_personaChanged);
    super.dispose();
  }

  bool _scopeIsCurrent() {
    if (!mounted) return false;
    final current = ref.read(tasksRepositoryProvider);
    return !_scopeInvalidated &&
        CompanionProfileStore.activePersonaKey == widget.scope.owner &&
        identical(current, widget.scope.repo);
  }

  @override
  Widget build(BuildContext context) {
    final currentRepo = ref.watch(tasksRepositoryProvider);
    ref.listen(tasksRepositoryProvider, (_, next) {
      if (!_scopeInvalidated && !identical(next, widget.scope.repo)) {
        setState(() => _scopeInvalidated = true);
      }
    });
    final sameScope =
        !_scopeInvalidated &&
        identical(currentRepo, widget.scope.repo) &&
        CompanionProfileStore.activePersonaKey == widget.scope.owner;
    if (widget.newMode) {
      return _TaskSheet(
        scope: widget.scope,
        scopeIsCurrent: _scopeIsCurrent,
        unavailable: sameScope ? null : _scopeLostLabel,
        newMode: true,
        initialDate: widget.initialDate,
        initialTime: widget.initialTime,
        initialListId: widget.initialListId,
        initialGroupId: widget.initialGroupId,
        scheduleArtSession: widget.scheduleArtSession,
        topInset: widget.topInset,
      );
    }
    final current = sameScope
        ? ref.watch(_taskSheetRow((widget.scope.repo, widget.taskId!)))
        : null;
    final live = current?.value;
    final bool exists = live != null && live.deletedAt == null;
    if (exists) _lastLive = live;
    final String? unavailable = !sameScope
        ? _scopeLostLabel
        : exists
        ? null
        : current?.hasError == true
        ? '暂时无法读取这项任务'
        : current?.isLoading == true
        ? '正在读取任务'
        : '这项任务已被删除';
    final last = _lastLive;
    if (last == null) {
      return Padding(
        padding: const EdgeInsets.all(AppSpacing.lg),
        child: Text(unavailable ?? '正在读取任务'),
      );
    }
    // A deletion/error changes the view, not the owning editor state. The
    // local draft survives until the person explicitly copies or discards it.
    return _TaskSheet(
      key: ValueKey(last.id),
      scope: widget.scope,
      scopeIsCurrent: _scopeIsCurrent,
      task: last,
      unavailable: unavailable,
      focusPanel: widget.focusPanel,
      scheduleArtSession: widget.scheduleArtSession,
      topInset: widget.topInset,
    );
  }
}

enum _DraftDecision { save, discard, keep, copy }

class _TaskSheet extends ConsumerStatefulWidget {
  final _TaskSheetScope scope;
  final bool Function() scopeIsCurrent;
  final Task? task;
  final String? unavailable;
  final bool newMode;
  final DateTime? initialDate;
  final String? initialTime;
  final int? initialListId;
  final int? initialGroupId;
  final String? focusPanel;
  final ScheduleArtSession? scheduleArtSession;
  final double topInset;

  const _TaskSheet({
    super.key,
    required this.scope,
    required this.scopeIsCurrent,
    this.task,
    this.unavailable,
    this.newMode = false,
    this.initialDate,
    this.initialTime,
    this.initialListId,
    this.initialGroupId,
    this.focusPanel,
    this.scheduleArtSession,
    this.topInset = 0,
  });

  @override
  ConsumerState<_TaskSheet> createState() => _TaskSheetState();
}
