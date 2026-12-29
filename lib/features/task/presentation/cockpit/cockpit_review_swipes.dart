part of 'control_cockpit_controller.dart';

/// 看板的短暂撤销窗口与到期已读，不管理任务业务态。
extension CockpitReviewSwipes on ControlCockpitController {
  /// 同一任务换轮、被改派或变更关联待办时，不能沿用上一轮的手势。
  bool _sameReview(RootMissionItem? old, RootMissionItem item) =>
      old != null &&
      old.id == item.id &&
      old.rootSessionId == item.rootSessionId &&
      old.assignmentId == item.assignmentId &&
      old.hostId == item.hostId &&
      old.canonicalTargetSessionId == item.canonicalTargetSessionId &&
      old.linkedTaskId == item.linkedTaskId &&
      old.latestReportSeq == item.latestReportSeq &&
      old.lastActivityAt == item.lastActivityAt &&
      old.latestReportState == item.latestReportState &&
      old.reopenCount == item.reopenCount &&
      old.reviewState == item.reviewState &&
      old.activity == item.activity &&
      old.dispatchFailureCode == item.dispatchFailureCode &&
      old.isStoppedUnreported == item.isStoppedUnreported &&
      old.title == item.title &&
      old.summary == item.summary;

  List<RootMissionItem> get visibleReviews =>
      _snapshot.pendingReviewMissions
          .where((item) => !_sameReview(_swipes[item.id], item))
          .toList(growable: false);

  int get swipedCount => _swipes.length;
  int get swipedFailures =>
      _swipes.values.where((item) => item.isFailed).length;
  bool get committingSwipes => _committing;

  // 连续左滑共用一次撤销窗口。到时只把卡片标为已读；审批、验收、清单和
  // 外发始终由卡片上的明确动作提交。
  bool stageReviewSwipe(RootMissionItem item) {
    if (_disposed ||
        _committing ||
        isMissionBusy(item.id) ||
        !visibleReviews.any((current) => _sameReview(current, item))) {
      return false;
    }
    final owner = effectiveAggregator;
    final persona = owner?.activePersonaKey;
    if (_swipePersona != persona) _swipes.clear();
    _swipePersona = persona;
    _swipes[item.id] = item;
    _swipeTimer?.cancel();
    _swipeTimer = Timer(
      const Duration(seconds: 3),
      () => unawaited(_commitSwipes(owner, persona)),
    );
    _safeNotify();
    return true;
  }

  void undoSwipes() {
    if (_disposed || _committing) return;
    _swipeTimer?.cancel();
    _swipes.clear();
    _safeNotify();
  }

  Future<void> _commitSwipes(
    MissionBoardAggregator? owner,
    String? persona,
  ) async {
    if (_disposed || _swipes.isEmpty) return;
    _committing = true;
    _safeNotify();
    try {
      for (final item in _swipes.values.toList()) {
        if (_disposed) return;
        if (owner == null) {
          onShowToast('当前没有可核对的展示状态，未提交操作', ToastType.info);
          return;
        }
        final fresh = await owner.loadSnapshot();
        if (_disposed) return;
        if (!identical(effectiveAggregator, owner) ||
            owner.activePersonaKey != persona ||
            !_swipes.containsKey(item.id)) {
          onShowToast('看板已切换，没有提交剩余操作', ToastType.info);
          return;
        }
        if (!fresh.pendingReviewMissions.any((m) => _sameReview(m, item))) {
          onShowToast('汇报已更新，未对新内容执行操作', ToastType.info);
          continue;
        }
        await owner.markMissionRead(item);
      }
    } catch (_) {
      if (!_disposed) onShowToast('暂时无法核对任务，请稍后重试', ToastType.warning);
    } finally {
      _swipes.clear();
      _committing = false;
      if (!_disposed) {
        _safeNotify();
        await refreshAll();
      }
    }
  }
}
