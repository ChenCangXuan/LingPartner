part of 'control_cockpit_controller.dart';

extension CockpitMissionEndActions on ControlCockpitController {
  Future<void> completeMission(RootMissionItem item) async {
    if (_disposed || _busyMissionIds.contains(item.id)) return;
    _busyMissionIds.add(item.id);
    _safeNotify();
    try {
      final MissionBoardAggregator? agg = effectiveAggregator;
      if (agg != null) {
        final MissionActionResult res = await agg.markMissionCompleted(item);
        if (_disposed) return;
        if (res.ok) {
          onShowToast(
            res.linkedTaskUpdated ? '已标记完成，关联待办已自动勾销' : '已标记完成',
            ToastType.success,
          );
          await refreshAll();
        } else {
          onShowToast(res.message ?? '标记完成未成功，请稍后再试', ToastType.warning);
        }
      } else {
        _snapshot = removeCockpitRunningLocal(_snapshot, item.id);
        _safeNotify();
        if (_disposed) return;
        final bool hasLinked =
            item.linkedTaskId != null && item.linkedTaskId!.trim().isNotEmpty;
        onShowToast(hasLinked ? '已标记完成，关联待办已自动勾销' : '已标记完成', ToastType.success);
      }
    } finally {
      if (!_disposed) {
        _busyMissionIds.remove(item.id);
        _safeNotify();
      }
    }
  }

  Future<void> stopMission(RootMissionItem item) async {
    if (_disposed || _busyMissionIds.contains(item.id)) return;
    _busyMissionIds.add(item.id);
    _safeNotify();
    try {
      final MissionBoardAggregator? agg = effectiveAggregator;
      if (agg != null) {
        final MissionActionResult res = await agg.stopMission(item);
        if (_disposed) return;
        if (res.ok) {
          onShowToast('已停止该事项', ToastType.info);
          await refreshAll();
        } else {
          onShowToast(res.message ?? '停止操作未成功，请确认连接状态', ToastType.warning);
        }
      } else {
        _snapshot = removeCockpitRunningLocal(_snapshot, item.id);
        _safeNotify();
        if (_disposed) return;
        onShowToast('已停止该事项', ToastType.info);
      }
    } finally {
      if (!_disposed) {
        _busyMissionIds.remove(item.id);
        _safeNotify();
      }
    }
  }
}
