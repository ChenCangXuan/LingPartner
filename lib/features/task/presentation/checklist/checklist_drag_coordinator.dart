/// 清单分组树视图的拖拽协调器：负责行几何采集、指针手势跟踪、边缘换组与提交落库。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../business/task_repository.dart'
    show ChecklistPlacementResult;
import '../../../../core/logging/app_logger.dart';
import '../../../../core/partner/companion_profile.dart';
import '../../../../core/providers/repository_providers.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../data/database/task_database.dart';
import '../../../../data/repositories/tasks_repository_adapter.dart'
    show TasksRepository;
import '../../../../widgets/common/app_toast.dart';
import '../../../../widgets/common/selection_mode_controller_legacy.dart';
import '../../domain/task_organization.dart';
import '../../task_undo_provider.dart';
import '../drag/task_drag_controller.dart';
import '../drag/task_drag_solver.dart';
import '../organization/checklist_drawer.dart' show ChecklistSelection;
import '../organization/checklist_providers.dart';
import '../task_board_view_model.dart';
import '../task_sheet/panels/task_parent_move_panels.dart'
    show runSavedTaskMoveTarget;
import 'checklist_landing.dart';
import 'checklist_projection.dart';
import 'checklist_read_row.dart' show ChecklistOutlineGeometry;

part 'checklist_drop_actions.dart';
part 'checklist_cross_group.dart';
part 'checklist_dock.dart';

/// 清单分组树拖拽协调器。
class ChecklistDragCoordinator {
  ChecklistDragCoordinator({
    required this.onDragChanged,
    required this.onStateChanged,
  }) {
    drag.resolveTarget = _preview;
    drag.addListener(onDragChanged);
  }

  final VoidCallback onDragChanged;
  final VoidCallback onStateChanged;

  final TaskDragController drag = TaskDragController();
  final Map<int, GlobalKey> dragRowKeys = <int, GlobalKey>{};
  final GlobalKey dragLayerKey = GlobalKey();
  final GlobalKey dragContentKey = GlobalKey();
  final GlobalKey dragGroupsKey = GlobalKey();

  Map<String, List<TaskDisplayNode>> _visibleByBucket =
      const <String, List<TaskDisplayNode>>{};
  List<String> _visibleBucketOrder = const <String>[];
  bool _rootOverview = false;

  bool _pressWasSelectionMode = false;
  bool _pressWasSelected = false;
  bool _hasPressSnapshot = false;
  int? _activePointer;
  String? _sourceList;
  String? _sourcePersona;
  TasksRepository? _sourceRepo;
  int? _expectedGroup;
  int? _armedEdgeGroup;
  int? _edgeHoverGroup;
  Map<int, int> _versions = const {};
  bool _saving = false;

  Timer? _dockTimer;
  int? _hoverRow;
  Offset? _hoverOrigin;
  int? _dockedRow;
  final scroll = ScrollController();
  final crossScroll = ScrollController();
  final crossViewport = GlobalKey();
  final crossGroupsViewport = GlobalKey();
  final crossCancel = GlobalKey();
  final _crossGroups = <int, GlobalKey>{};
  final _crossZones = <ChecklistCrossZone, GlobalKey>{};
  final _crossExpanded = <int>{};
  int? crossGroup;
  int? _crossWaiting;
  int? _crossSpring;
  Offset? _crossEnteredAt;
  Timer? _crossDwell;
  Timer? _crossExpand;
  Timer? _crossAutoScroll;
  ChecklistCrossDrop? _releasedCross;
  double _crossOriginOffset = 0;
  ChecklistCrossResult? crossResult;
  Set<int> settled = const {};
  Timer? _settle;
  bool _disposed = false;
  Rect? get dragHoverGroupRect => _groupSegmentRects[landing.groupId];
  ChecklistPress? press;
  ChecklistLanding landing = ChecklistLanding.idle;
  Object? _scope;
  Timer? _expandTimer;
  int? _expanding;
  final expanded = <int>{};
  Timer? _scrollTimer;
  Offset? _lastPoint;

  void capturePressWitnesses(WidgetRef ref, int pointer) {
    _activePointer = pointer;
    _capture(ref, drag.pendingIds);
  }

  void _capture(WidgetRef ref, Set<int> ids) {
    _releasedCross = null;
    _crossOriginOffset = scroll.hasClients ? scroll.offset : 0;
    _sourceList = ref.read(activeChecklistProvider);
    _sourcePersona = CompanionProfileStore.activePersonaKey;
    _sourceRepo = ref.read(tasksRepositoryProvider);
    _expectedGroup = ref.read(activeGroupProvider);
    final projection = ref.read(checklistProjectionProvider).value;
    _scope = projection?.dragScope;
    if (projection == null || !projection.dragEligible) {
      cancelActiveDrag();
      return;
    }
    final all = projection.all;
    _versions = {
      for (final entry in all.entries) entry.key: entry.value.version,
    };
    press = ChecklistPress(
      all: all,
      rowInset: (depth) {
        final context = dragLayerKey.currentContext;
        return context == null
            ? ChecklistGeometry.indent(depth)
            : ChecklistOutlineGeometry.rowInset(context, depth);
      },
      order: projection.visible.keys.toList(),
      selection: ids,
      buckets: projection.dates,
      groups: {
        for (final g
            in ref.read(activeListGroupsProvider).value ??
                const <TaskListGroup>[])
          g.id: g,
      },
    );
  }

  Offset? get dragPoint => _lastPoint ?? drag.downPosition;

  double _scrollDirection(Offset p, Rect area) {
    if (!scroll.hasClients || !area.contains(p) || _atEdge(p, area)) return 0;
    final pos = scroll.position;
    final band = (area.height / 7).clamp(0.0, AppSpacing.lg);
    if (p.dy < area.top + band && pos.pixels > pos.minScrollExtent) return -1;
    if (p.dy > area.bottom - band && pos.pixels < pos.maxScrollExtent) return 1;
    return 0;
  }

  bool _atEdge(Offset p, Rect viewport) =>
      p.dx < viewport.left + TaskDragController.edgeBandWidth ||
      p.dx >= viewport.right - TaskDragController.edgeBandWidth;

  TaskDropTarget? _preview(List<TaskRowGeometry> rows, Offset p) {
    _lastPoint = p;
    landing = _resolve(rows, p);
    return landing.target;
  }

  void _dropTimers() {
    _clearDock();
    _clearCrossPreview();
    _expandTimer?.cancel();
    _expandTimer = null;
    _scrollTimer?.cancel();
    _scrollTimer = null;
    _expanding = null;
    expanded.clear();
    _lastPoint = null;
    _armedEdgeGroup = null;
    _edgeHoverGroup = null;
    _dragHoverGroupId = null;
    landing = ChecklistLanding.idle;
  }

  void _watchEdgesAndFold(
    BuildContext context,
    WidgetRef ref,
    bool Function() alive,
  ) {
    final point = _lastPoint;
    if (point == null || !drag.state.isDragging) return;
    void refresh() {
      if (_disposed ||
          !alive() ||
          !context.mounted ||
          !drag.state.isDragging ||
          crossGroup != null ||
          _lastPoint == null) {
        return;
      }
      if (!_stillDraggable(ref)) {
        cancelActiveDrag();
        return;
      }
      final rows = organizedVisibleSnapshot(ref)?.geometries;
      if (rows == null) {
        cancelActiveDrag();
        return;
      }
      drag.onPointerMove(
        _lastPoint!,
        pointer: _activePointer!,
        rows: rows,
        contentLeft: dragContentLeft,
        contentRight: dragContentRight(context),
      );
      _watchEdgesAndFold(context, ref, alive);
    }

    _watchDock(point, refresh);
    // 在原行右移时，前一个同级的展开会把起点顶走。只展开手指直接停靠的行。
    final id =
        landing.aim == ChecklistAim.inside &&
            drag.state.rows.any(
              (r) => r.taskId == landing.rowId && r.rect.contains(point),
            )
        ? landing.rowId
        : null;
    if (id != _expanding) {
      _expandTimer?.cancel();
      _expanding = id;
      if (id != null &&
          (_rootOverview ||
              ref
                  .read(taskBoardViewModelProvider)
                  .collapsedNodeIds
                  .contains(id))) {
        _expandTimer = Timer(const Duration(milliseconds: 600), () {
          if (!alive() ||
              !context.mounted ||
              !drag.state.isDragging ||
              landing.rowId != id ||
              landing.aim != ChecklistAim.inside) {
            return;
          }
          expanded.add(id);
          onStateChanged();
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (expanded.contains(id) && landing.rowId == id) refresh();
          });
        });
      }
    }
    double direction(Offset p) {
      final area = _bounds(dragContentKey);
      return area == null ? 0 : _scrollDirection(p, area);
    }

    if (direction(point) == 0) {
      _scrollTimer?.cancel();
      _scrollTimer = null;
      return;
    }
    _scrollTimer ??= Timer.periodic(const Duration(milliseconds: 32), (timer) {
      if (!alive() ||
          !context.mounted ||
          _lastPoint == null ||
          !scroll.hasClients ||
          crossGroup != null ||
          !drag.state.isDragging) {
        timer.cancel();
        _scrollTimer = null;
        return;
      }
      final pos = scroll.position;
      final to = (pos.pixels + direction(_lastPoint!) * AppSpacing.sm)
          .clamp(pos.minScrollExtent, pos.maxScrollExtent)
          .toDouble();
      if (pos.pixels == to) {
        timer.cancel();
        _scrollTimer = null;
        return;
      }
      scroll.jumpTo(to);
      WidgetsBinding.instance.addPostFrameCallback((_) => refresh());
    });
  }

  bool _inside(GlobalKey key, Offset position) {
    final box = key.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.attached || !box.hasSize) return false;
    return (Offset.zero & box.size).contains(box.globalToLocal(position));
  }

  bool _stillDraggable(WidgetRef ref) {
    final current = ref.read(checklistProjectionProvider);
    return !current.isLoading &&
        !current.hasError &&
        current.value?.dragEligible == true &&
        current.value?.dragScope == _scope &&
        _sourcePersona == CompanionProfileStore.activePersonaKey &&
        identical(_sourceRepo, ref.read(tasksRepositoryProvider)) &&
        ref.read(activeChecklistProvider) == _sourceList &&
        ref.read(activeGroupProvider) == _expectedGroup;
  }

  void cancelActiveDrag() {
    final pointer = _activePointer;
    if (pointer == null) return;
    _activePointer = null;
    _dropTimers();
    press = null;
    _hasPressSnapshot = false;
    drag.onPointerCancel(pointer: pointer);
    _versions = const {};
  }

  Map<int, Rect> _groupSegmentRects = const <int, Rect>{};
  int? _dragHoverGroupId;

  bool get pressWasSelectionMode => _pressWasSelectionMode;
  int? get dragHoverGroupId => _dragHoverGroupId;

  void dispose() {
    drag.removeListener(onDragChanged);
    _dropTimers();
    _disposed = true;
    _settle?.cancel();
    crossScroll.dispose();
    scroll.dispose();
    drag.dispose();
  }

  GlobalKey rowKeyFor(int taskId) =>
      dragRowKeys.putIfAbsent(taskId, () => GlobalKey());

  void updateVisibleBuckets(
    Map<String, List<TaskDisplayNode>> byBucket,
    List<String> orderedKeys, {
    bool rootOverview = false,
  }) {
    _visibleByBucket = byBucket;
    _visibleBucketOrder = orderedKeys;
    _rootOverview = rootOverview;
  }

  void updateGroupSegmentRects(Map<int, Rect> rects) =>
      _groupSegmentRects = rects;

  Offset dragLayerOrigin() {
    final RenderBox? box =
        dragLayerKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.attached) return Offset.zero;
    return box.localToGlobal(Offset.zero);
  }

  // 浮签避开当前目标及手指。长按还未移动时，行几何尚未交给拖动控制器。
  Rect? get feedbackAvoid {
    if (crossGroup != null) {
      final zone = _crossZones[(landing.aim, landing.rowId)];
      return zone == null ? null : _bounds(zone);
    }
    if (landing.groupId != null) return dragHoverGroupRect;
    final id = landing.rowId ?? drag.state.primaryTaskId;
    final key = dragRowKeys[id];
    return key == null ? null : _bounds(key);
  }

  double get dragContentLeft => AppSpacing.pageMargin + AppSpacing.md;

  double dragContentRight(BuildContext context) =>
      MediaQuery.of(context).size.width - AppSpacing.pageMargin - AppSpacing.md;

  ({List<TaskRowGeometry> geometries, List<int> groupIds})?
  organizedVisibleSnapshot(WidgetRef ref) {
    if (_visibleBucketOrder.isEmpty) return null;
    final TaskBoardState viewState = ref.read(taskBoardViewModelProvider);
    final List<TaskRowGeometry> geometries = _collectRowGeometries(
      byBucket: _visibleByBucket,
      orderedBucketKeys: _visibleBucketOrder,
      collapsed: viewState.collapsedNodeIds.difference(expanded),
    );
    if (geometries.isEmpty) return null;
    final List<TaskListGroup> groups =
        ref.read(activeListGroupsProvider).value ?? const <TaskListGroup>[];
    return (
      geometries: geometries,
      groupIds: <int>[for (final TaskListGroup g in groups) g.id],
    );
  }

  void _collectVisibleNodes(
    List<TaskDisplayNode> nodes,
    Set<int> collapsed,
    List<TaskDisplayNode> out,
  ) {
    for (final TaskDisplayNode node in nodes) {
      out.add(node);
      if ((!_rootOverview && !collapsed.contains(node.task.id)) ||
          expanded.contains(node.task.id)) {
        _collectVisibleNodes(node.children, collapsed, out);
      }
    }
  }

  List<TaskRowGeometry> _collectRowGeometries({
    required Map<String, List<TaskDisplayNode>> byBucket,
    required List<String> orderedBucketKeys,
    required Set<int> collapsed,
  }) {
    final List<TaskDisplayNode> out = <TaskDisplayNode>[];
    for (final String key in orderedBucketKeys) {
      _collectVisibleNodes(
        byBucket[key] ?? const <TaskDisplayNode>[],
        collapsed,
        out,
      );
    }
    final List<TaskRowGeometry> geometries = <TaskRowGeometry>[];
    for (final TaskDisplayNode node in out) {
      final BuildContext? ctx = dragRowKeys[node.task.id]?.currentContext;
      final RenderBox? box = ctx?.findRenderObject() as RenderBox?;
      if (box == null || !box.attached) continue;
      final Offset offset = box.localToGlobal(Offset.zero);
      final rect = offset & box.size;
      final viewport =
          dragContentKey.currentContext?.findRenderObject() as RenderBox?;
      if (viewport != null && viewport.attached && viewport.hasSize) {
        final clipped = viewport.localToGlobal(Offset.zero) & viewport.size;
        if (!clipped.overlaps(rect)) continue;
      }
      geometries.add(
        TaskRowGeometry(
          taskId: node.task.id,
          depth: node.depth,
          parentTaskId: node.task.parentTaskId,
          rect: rect,
        ),
      );
    }
    return geometries;
  }

  void handleRowPointerDown(PointerDownEvent e, Task task, WidgetRef ref) {
    if (_saving) return;
    final SelectionModeState sel = ref.read(
      selectionModeProvider('task_board'),
    );
    final projection = ref.read(checklistProjectionProvider).value;
    if (projection?.dragEligible != true ||
        !projection!.visible.containsKey(task.id)) {
      return;
    }
    final bool accepted = drag.onPointerDown(
      e.position,
      pointer: e.pointer,
      taskId: task.id,
      title: task.title.isEmpty ? '未命名任务' : task.title,
      existingSelection: sel.selectedIds
          .where(projection.visible.containsKey)
          .toSet(),
      isSelectionMode: sel.isSelectionMode,
    );
    if (!accepted) return;
    capturePressWitnesses(ref, e.pointer);
    _pressWasSelectionMode = sel.isSelectionMode;
    _pressWasSelected =
        sel.isSelectionMode && sel.selectedIds.contains(task.id);
    _hasPressSnapshot = true;
  }

  void handleRowPointerMove(
    PointerMoveEvent e,
    BuildContext context,
    WidgetRef ref,
    bool Function() isMounted,
  ) {
    if (!drag.ownsPointer(e.pointer)) return;
    if (!_stillDraggable(ref)) {
      cancelActiveDrag();
      return;
    }
    if (drag.state.phase == TaskDragPhase.idle) {
      drag.onPointerMove(
        e.position,
        pointer: e.pointer,
        rows: const <TaskRowGeometry>[],
        contentLeft: dragContentLeft,
        contentRight: dragContentRight(context),
      );
      if (drag.movedBeforeHold) cancelActiveDrag();
      return;
    }
    final entered = _crossEnteredAt;
    if (entered != null && (e.position - entered).distance > AppSpacing.xs) {
      _crossEnteredAt = null;
    }
    final ({List<TaskRowGeometry> geometries, List<int> groupIds})? visible =
        organizedVisibleSnapshot(ref);
    if (visible == null) {
      cancelActiveDrag();
      return;
    }
    drag.onPointerMove(
      e.position,
      pointer: e.pointer,
      rows: visible.geometries,
      contentLeft: dragContentLeft,
      contentRight: dragContentRight(context),
      screenWidth: MediaQuery.sizeOf(context).width,
    );
    if (!drag.state.isDragging) return;
    _watchCross(e.position, context, ref, isMounted);
    if (crossGroup != null) return;
    _maybeSwitchGroupByEdge(
      e.position,
      visible.groupIds,
      context,
      ref,
      isMounted,
    );
    _watchEdgesAndFold(context, ref, isMounted);
  }

  void handleRowPointerUp(
    PointerUpEvent e,
    BuildContext context,
    WidgetRef ref,
    bool Function() isMounted,
  ) {
    final (release, targetGroup) = resolveDropAt(
      e.pointer,
      e.position,
      context,
      ref,
    );
    if (release.shouldEnterSelection) {
      final int taskId = release.enterSelectionTaskId!;
      final SelectionModeState sel = ref.read(
        selectionModeProvider('task_board'),
      );
      final bool untouched =
          _hasPressSnapshot &&
          _pressWasSelectionMode == sel.isSelectionMode &&
          _pressWasSelected == sel.selectedIds.contains(taskId);
      if (!untouched) return;
      final SelectionModeNotifier notifier = ref.read(
        selectionModeProvider('task_board').notifier,
      );
      if (sel.isSelectionMode) {
        notifier.toggleSelection(taskId);
      } else {
        notifier.enterSelectionMode(<int>[taskId]);
      }
      return;
    }
    if (release.shouldCommit) {
      commitDrag(release, context, ref, explicitGroup: targetGroup);
    }
  }

  /// A real pointer and the isolated test driver share final hit testing.
  /// An aggregate tab or toolbar gap is never a row drop target.
  (TaskDragRelease, int?) resolveDropAt(
    int pointer,
    Offset position,
    BuildContext context,
    WidgetRef ref,
  ) {
    if (!drag.ownsPointer(pointer)) return (const TaskDragRelease.none(), null);
    final moving = drag.state.isDragging;
    if (!moving &&
        (drag.downPosition == null ||
            (position - drag.downPosition!).distance >
                TaskDragController.dragThreshold)) {
      cancelActiveDrag();
      return (const TaskDragRelease.none(), null);
    }
    final showing = landing;
    final rows = organizedVisibleSnapshot(ref)?.geometries;
    final finalHit = moving && rows != null
        ? _resolve(rows, position)
        : ChecklistLanding.idle;
    if (!_stillDraggable(ref) ||
        (moving &&
            (!finalHit.valid || finalHit.identity != showing.identity))) {
      final stale =
          moving &&
          showing.valid &&
          finalHit.valid &&
          showing.identity != finalHit.identity;
      final returnToSource = crossGroup != null && _stillDraggable(ref);
      cancelActiveDrag();
      if (returnToSource && scroll.hasClients) {
        final pos = scroll.position;
        scroll.jumpTo(
          _crossOriginOffset
              .clamp(pos.minScrollExtent, pos.maxScrollExtent)
              .toDouble(),
        );
      }
      if (stale || finalHit.blocked) {
        AppToast.show(
          context,
          type: ToastType.warning,
          message: stale ? ChecklistLanding.changed.note : finalHit.note,
        );
      }
      return (const TaskDragRelease.none(), null);
    }
    final group = crossGroup;
    final crossed = group == null
        ? null
        : ChecklistCrossDrop(group, _expectedGroup, _crossOriginOffset);
    _activePointer = null;
    final release = drag.onPointerUp(pointer: pointer);
    _dropTimers();
    _releasedCross = release.shouldCommit ? crossed : null;
    if (!release.shouldCommit) {
      press = null;
      _versions = const {};
    }
    return (release, finalHit.groupId);
  }

  void handleRowPointerCancel(PointerCancelEvent e) {
    if (_activePointer == e.pointer) cancelActiveDrag();
  }

  int? _groupUnder(Offset position) {
    for (final MapEntry<int, Rect> entry in _groupSegmentRects.entries) {
      if (entry.value.contains(position)) return entry.key;
    }
    return null;
  }

  void _setGroupHover(int? groupId) {
    if (groupId == _dragHoverGroupId) return;
    _dragHoverGroupId = groupId;
    onStateChanged();
  }

  void trackGroupHover(Offset position) =>
      _setGroupHover(_groupUnder(position) ?? _edgeHoverGroup);

  void _maybeSwitchGroupByEdge(
    Offset position,
    List<int> groupIds,
    BuildContext context,
    WidgetRef ref,
    bool Function() isMounted,
  ) {
    final hovered = _inside(dragGroupsKey, position)
        ? _groupUnder(position)
        : null;
    final int? next = !_inside(dragContentKey, position) || hovered != null
        ? null
        : drag.resolveEdgeGroup(
            position: position,
            screenWidth: MediaQuery.sizeOf(context).width,
            groupIds: groupIds,
            activeGroupId: _expectedGroup,
          );
    if (next == _armedEdgeGroup) {
      _setGroupHover(hovered ?? _edgeHoverGroup);
      return;
    }
    drag.cancelEdgeDwell();
    _armedEdgeGroup = next;
    _edgeHoverGroup = null;
    _setGroupHover(hovered);
    if (next == null) return;
    drag.armEdgeDwell(() {
      if (!isMounted() ||
          !_stillDraggable(ref) ||
          !drag.state.isDragging ||
          _armedEdgeGroup != next) {
        return;
      }
      _edgeHoverGroup = next;
      _enterCrossPreview(next, context, ref, isMounted);
    });
  }
}
