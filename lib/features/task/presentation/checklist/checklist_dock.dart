part of 'checklist_drag_coordinator.dart';

/// 整支任务拖动时，先按行识别落点，再根据横移或停留决定层级。
extension _ChecklistDock on ChecklistDragCoordinator {
  double _horizontal(Offset p) => p.dx - (drag.downPosition?.dx ?? p.dx);

  void _clearDock() {
    _dockTimer?.cancel();
    _dockTimer = null;
    _hoverRow = null;
    _hoverOrigin = null;
    _dockedRow = null;
  }

  // 指尖在行中停稳才进入。滑过、停在间隙、自滚和跨组均不累计时间。
  int? _dockCandidate(List<TaskRowGeometry> rows, Offset p) {
    final area = _bounds(dragContentKey);
    if (area == null ||
        !area.contains(p) ||
        crossGroup != null ||
        _atEdge(p, area) ||
        _scrollDirection(p, area) != 0 ||
        _horizontal(p).abs() >= ChecklistGeometry.indentGesture) {
      return null;
    }
    final row = rows
        .where((r) => ChecklistGeometry.inBody(r.rect, p))
        .firstOrNull;
    if (row == null || press?.movingTree.contains(row.taskId) != false) {
      return null;
    }
    return row.taskId;
  }

  void _watchDock(Offset p, VoidCallback refresh) {
    final id = _dockCandidate(drag.state.rows, p);
    if (id == _hoverRow &&
        (id == null ||
            _dockedRow == id ||
            (p - _hoverOrigin!).distance <= TaskDragController.dragThreshold)) {
      return;
    }
    _clearDock();
    if (id == null) return;
    _hoverRow = id;
    _hoverOrigin = p;
    _dockTimer = Timer(ChecklistGeometry.dockDelay, () {
      if (_disposed || !drag.state.isDragging || _hoverRow != id) return;
      _dockedRow = id;
      refresh();
    });
  }

  Rect? _bounds(GlobalKey key) {
    final box = key.currentContext?.findRenderObject() as RenderBox?;
    return box != null && box.attached && box.hasSize
        ? box.localToGlobal(Offset.zero) & box.size
        : null;
  }

  ChecklistLanding _resolve(List<TaskRowGeometry> rows, Offset p) {
    if (crossGroup != null) return _crossLanding(p);
    final witness = press;
    final viewport = _bounds(dragContentKey);
    if (witness == null || viewport == null) return ChecklistLanding.changed;
    if (_inside(dragGroupsKey, p)) {
      final gid = _groupUnder(p);
      if (gid == null) return ChecklistLanding.cancel;
      return ChecklistLanding('停留查看分组', groupId: gid);
    }
    if (!viewport.contains(p) || _atEdge(p, viewport)) {
      return ChecklistLanding.cancel;
    }
    if (_scrollDirection(p, viewport) != 0) return ChecklistLanding.scrolling;
    return witness.atRow(
      rows,
      p,
      viewport,
      horizontal: _horizontal(p),
      dockedRow: _dockedRow,
    );
  }
}
