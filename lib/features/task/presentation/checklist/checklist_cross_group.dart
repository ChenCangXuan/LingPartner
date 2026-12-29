part of 'checklist_drag_coordinator.dart';

typedef ChecklistCrossZone = (ChecklistAim, int?);

class ChecklistCrossDrop {
  const ChecklistCrossDrop(this.group, this.origin, this.offset);
  final int group;
  final int? origin;
  final double offset;
}

class ChecklistCrossResult {
  const ChecklistCrossResult(this.label, this.undo);
  final String label;
  final Future<void> Function() undo;
}

extension ChecklistCrossNavigation on ChecklistDragCoordinator {
  GlobalKey crossGroupKey(int id) =>
      _crossGroups.putIfAbsent(id, GlobalKey.new);

  GlobalKey crossZoneKey(ChecklistAim aim, int? row) =>
      _crossZones.putIfAbsent((aim, row), GlobalKey.new);

  bool crossOpen(int id) => _crossExpanded.contains(id);

  List<Task> crossChildren(int? parent) {
    final witness = press;
    final group = crossGroup;
    if (witness == null || group == null || witness.roots.isEmpty) return [];
    final list = witness.roots.first.listId;
    return (witness.children[parent] ?? const <Task>[])
        .where(
          (row) =>
              row.listId == list &&
              (parent != null || row.listGroupId == group) &&
              row.status != 'completed' &&
              row.status != 'dropped' &&
              !witness.movingTree.contains(row.id) &&
              witness.lineage(row.id)?.last.listGroupId == group,
        )
        .toList()
      ..sort(TaskOrganization.compareSiblings);
  }

  void dismissCrossResult() {
    if (crossResult == null) return;
    crossResult = null;
    onStateChanged();
  }

  int? _navigationGroup(Offset point) {
    if (crossGroup == null) return _groupUnder(point);
    final strip = _bounds(crossGroupsViewport);
    if (strip == null || !strip.contains(point)) return null;
    for (final e in _crossGroups.entries) {
      if (_inside(e.value, point)) return e.key;
    }
    return null;
  }

  double _crossDirection(Offset point) {
    final viewport = _bounds(crossViewport);
    if (!crossScroll.hasClients ||
        viewport == null ||
        !viewport.contains(point)) {
      return 0;
    }
    final pos = crossScroll.position;
    final edge = viewport.height < 120 ? viewport.height / 7 : AppSpacing.lg;
    if (point.dy < viewport.top + edge && pos.pixels > pos.minScrollExtent) {
      return -1;
    }
    if (point.dy > viewport.bottom - edge && pos.pixels < pos.maxScrollExtent) {
      return 1;
    }
    return 0;
  }

  ChecklistLanding _crossLanding(Offset point) {
    final witness = press;
    final group = crossGroup;
    if (witness == null || group == null) return ChecklistLanding.changed;
    if (_inside(crossCancel, point)) {
      return ChecklistLanding.cancel;
    }
    if (_inside(crossGroupsViewport, point)) {
      return const ChecklistLanding('仅查看分组，继续拖到任务或插入线');
    }
    if (_crossEnteredAt != null) {
      return const ChecklistLanding('继续拖到目标位置，停在原处不移动');
    }
    final independent = _crossZones[(ChecklistAim.group, null)];
    if (independent != null && _inside(independent, point)) {
      final rect = _bounds(independent)!;
      return witness.destination(
        ChecklistAim.group,
        groupId: group,
        acrossGroup: true,
        y: rect.center.dy,
        left: rect.left,
        right: rect.right,
      );
    }
    final viewport = _bounds(crossViewport);
    if (viewport == null || !viewport.contains(point)) {
      return ChecklistLanding.cancel;
    }
    if (_crossDirection(point) != 0) {
      return const ChecklistLanding('拖回列表内的落点再松手');
    }
    for (final entry in _crossZones.entries) {
      if (!_inside(entry.value, point)) continue;
      final rect = _bounds(entry.value)!;
      return witness.destination(
        entry.key.$1,
        rowId: entry.key.$2,
        groupId: group,
        acrossGroup: true,
        y: rect.center.dy,
        left: rect.left,
        right: rect.right,
      );
    }
    return const ChecklistLanding('停在任务上展开，拖到插入线落下');
  }

  void _crossRefresh(
    BuildContext context,
    WidgetRef ref,
    bool Function() alive,
  ) {
    final point = _lastPoint;
    final pointer = _activePointer;
    if (_disposed ||
        !alive() ||
        !context.mounted ||
        point == null ||
        pointer == null ||
        !drag.state.isDragging) {
      return;
    }
    if (!_stillDraggable(ref)) {
      cancelActiveDrag();
      return;
    }
    drag.onPointerMove(
      point,
      pointer: pointer,
      rows: drag.state.rows,
      contentLeft: dragContentLeft,
      contentRight: dragContentRight(context),
    );
    _watchCross(point, context, ref, alive);
  }

  void _enterCrossPreview(
    int group,
    BuildContext context,
    WidgetRef ref,
    bool Function() alive,
  ) {
    final witness = press;
    if (witness == null ||
        witness.roots.isEmpty ||
        witness.groups[group]?.listId != witness.roots.first.listId) {
      return;
    }
    _clearDock();
    _expandTimer?.cancel();
    _scrollTimer?.cancel();
    _scrollTimer = null;
    _crossExpand?.cancel();
    _crossSpring = null;
    crossGroup = group;
    _crossEnteredAt = _lastPoint;
    _crossExpanded.clear();
    _crossZones.clear();
    if (crossScroll.hasClients) crossScroll.jumpTo(0);
    landing = const ChecklistLanding('继续拖到任务，可逐层展开');
    onStateChanged();
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _crossRefresh(context, ref, alive),
    );
  }

  void _watchCross(
    Offset point,
    BuildContext context,
    WidgetRef ref,
    bool Function() alive,
  ) {
    final witness = press;
    final candidate = _navigationGroup(point);
    final current = crossGroup ?? _expectedGroup;
    final group = candidate == current ? null : candidate;
    final valid =
        group != null &&
        witness != null &&
        witness.roots.isNotEmpty &&
        witness.groups[group]?.listId == witness.roots.first.listId;
    if (_crossWaiting != (valid ? group : null)) {
      _crossDwell?.cancel();
      _crossWaiting = valid ? group : null;
      if (valid) {
        final next = group;
        _crossDwell = Timer(const Duration(milliseconds: 430), () {
          if (_disposed ||
              !alive() ||
              !context.mounted ||
              !drag.state.isDragging ||
              !_stillDraggable(ref) ||
              _crossWaiting != next ||
              _lastPoint == null ||
              _navigationGroup(_lastPoint!) != next) {
            return;
          }
          _enterCrossPreview(next, context, ref, alive);
        });
      }
    }
    if (crossGroup == null) return;
    final row =
        landing.aim == ChecklistAim.inside &&
            landing.target?.parentTaskId == landing.rowId &&
            !_crossExpanded.contains(landing.rowId) &&
            crossChildren(landing.rowId).isNotEmpty
        ? landing.rowId
        : null;
    if (_crossSpring != row) {
      _crossExpand?.cancel();
      _crossSpring = row;
      if (row != null) {
        _crossExpand = Timer(const Duration(milliseconds: 510), () {
          if (_disposed ||
              !alive() ||
              !context.mounted ||
              !drag.state.isDragging ||
              !_stillDraggable(ref) ||
              _crossSpring != row ||
              landing.aim != ChecklistAim.inside ||
              landing.rowId != row) {
            return;
          }
          _crossExpanded.add(row);
          onStateChanged();
          WidgetsBinding.instance.addPostFrameCallback(
            (_) => _crossRefresh(context, ref, alive),
          );
        });
      }
    }
    if (_crossDirection(point) == 0) {
      _crossAutoScroll?.cancel();
      _crossAutoScroll = null;
      return;
    }
    _crossAutoScroll ??= Timer.periodic(const Duration(milliseconds: 32), (
      timer,
    ) {
      final p = _lastPoint;
      if (_disposed ||
          !alive() ||
          crossGroup == null ||
          p == null ||
          !drag.state.isDragging ||
          !crossScroll.hasClients ||
          _crossDirection(p) == 0) {
        timer.cancel();
        _crossAutoScroll = null;
        return;
      }
      final pos = crossScroll.position;
      crossScroll.jumpTo(
        (pos.pixels + _crossDirection(p) * AppSpacing.sm)
            .clamp(pos.minScrollExtent, pos.maxScrollExtent)
            .toDouble(),
      );
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _crossRefresh(context, ref, alive),
      );
    });
  }

  void _clearCrossPreview() {
    _crossDwell?.cancel();
    _crossDwell = null;
    _crossExpand?.cancel();
    _crossExpand = null;
    _crossAutoScroll?.cancel();
    _crossAutoScroll = null;
    _crossWaiting = null;
    _crossSpring = null;
    _crossExpanded.clear();
    _crossZones.clear();
    _crossGroups.clear();
    crossGroup = null;
    _crossEnteredAt = null;
  }

  void _showCrossDestination(
    BuildContext context,
    WidgetRef ref,
    ChecklistCrossDrop cross,
    ChecklistPress witness,
    TaskDropTarget target,
    int primary,
    Future<bool> Function() undo,
    bool Function() sameScope,
  ) {
    final vm = ref.read(taskBoardViewModelProvider.notifier);
    final revealed = <int>[];
    for (final row
        in witness.lineage(target.parentTaskId ?? -1) ?? const <Task>[]) {
      if (ref
          .read(taskBoardViewModelProvider)
          .collapsedNodeIds
          .contains(row.id)) {
        revealed.add(row.id);
        vm.toggleNodeCollapsed(row.id);
      }
    }
    final originAllLevels = ref.read(checklistAllLevelsProvider);
    ref.read(checklistAllLevelsProvider.notifier).showAll(true);
    ref.read(activeGroupProvider.notifier).select(cross.group);
    var undoing = false;
    crossResult = ChecklistCrossResult(
      witness.title(witness.all[primary]!),
      () async {
        if (_disposed || undoing) return;
        undoing = true;
        final wasViewing =
            sameScope() && ref.read(activeGroupProvider) == cross.group;
        final restored = await undo();
        if (_disposed || !context.mounted) return;
        dismissCrossResult();
        if (!restored) {
          AppToast.show(
            context,
            type: ToastType.warning,
            message: '任务或操作顺序已变化，没有撤销。',
          );
          return;
        }
        if (!wasViewing ||
            !sameScope() ||
            ref.read(activeGroupProvider) != cross.group) {
          return;
        }
        for (final id in revealed) {
          if (!ref
              .read(taskBoardViewModelProvider)
              .collapsedNodeIds
              .contains(id)) {
            vm.toggleNodeCollapsed(id);
          }
        }
        ref.read(checklistAllLevelsProvider.notifier).showAll(originAllLevels);
        ref.read(activeGroupProvider.notifier).select(cross.origin);
        _crossFollow(
          context,
          ref,
          cross.origin,
          sameScope,
          offset: cross.offset,
        );
      },
    );
    onStateChanged();
    _crossFollow(context, ref, cross.group, sameScope, taskId: primary);
  }

  void _crossFollow(
    BuildContext context,
    WidgetRef ref,
    int? group,
    bool Function() sameScope, {
    int? taskId,
    double? offset,
    int tries = 24,
  }) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_disposed ||
          !context.mounted ||
          !sameScope() ||
          ref.read(activeGroupProvider) != group ||
          tries <= 0) {
        return;
      }
      final scope = ref.read(checklistProjectionProvider).value;
      if (scroll.hasClients &&
          scope != null &&
          (taskId == null || scope.visible.containsKey(taskId))) {
        if (offset != null) {
          scroll.jumpTo(
            offset
                .clamp(
                  scroll.position.minScrollExtent,
                  scroll.position.maxScrollExtent,
                )
                .toDouble(),
          );
          return;
        }
        final target = dragRowKeys[taskId]?.currentContext;
        if (target != null &&
            target.mounted &&
            target.findRenderObject()?.attached == true) {
          Scrollable.ensureVisible(target, alignment: .55);
          return;
        }
        final pos = scroll.position;
        final next = (pos.pixels + pos.viewportDimension * .8)
            .clamp(pos.minScrollExtent, pos.maxScrollExtent)
            .toDouble();
        if (next != pos.pixels) scroll.jumpTo(next);
      }
      _crossFollow(
        context,
        ref,
        group,
        sameScope,
        taskId: taskId,
        offset: offset,
        tries: tries - 1,
      );
      WidgetsBinding.instance.scheduleFrame();
    });
  }
}
