/// 流代次是控制器私有的。通知中心跨页面共享，必须用独立、全局唯一的所有权。
part of 'remote_workbench_controller.dart';

class _RemoteViewingMark {
  static int nextOwner = 0;
  int? owner;
  int? pending;
  ChatTranscript? source;
  bool hasBody = false;
  bool routeCovered = false;
  bool drawerOpen = false;
  bool paused = false;

  void release() {
    pending = null;
    final old = owner;
    owner = null;
    if (old != null) {
      PartnerNotificationCenter.instance.endForegroundViewing(viewEpoch: old);
    }
  }

  void clear() {
    release();
    source = null;
    hasBody = false;
  }
}

extension RemoteWorkbenchViewingMarkOps on RemoteWorkbenchController {
  void setRouteCovered(bool covered) {
    _view.routeCovered = covered;
    _syncViewing();
  }

  void setDrawerOpen(bool open) {
    _view.drawerOpen = open;
    _syncViewing();
  }

  /// 只认这次打开完成换入的新转录；数据到达 != 已经绘出。
  void onRowsBuilt(ChatTranscript source, bool hasBody) {
    if (!identical(source, _view.source) || _view.hasBody == hasBody) return;
    _view.hasBody = hasBody;
    _syncViewing();
  }

  bool get _canSeeBody =>
      !_disposed &&
      _gateway?.isConnected == true &&
      !_view.paused &&
      !_view.drawerOpen &&
      !_view.routeCovered &&
      _view.hasBody &&
      identical(_view.source, _transcript);

  int get _viewGeneration =>
      (portProvider == null ? AppRuntimeContainer.instance.remoteSessionPort : portProvider!())
          ?.generation ??
      -1;

  void _syncViewing() {
    if (!_canSeeBody) {
      _view.release();
      return;
    }
    if (_view.owner != null || _view.pending != null) return;
    final String? sid = _activeSessionId;
    final String? host = _gateway?.activeHostId;
    if (sid == null || sid.isEmpty || host == null || host.isEmpty) return;
    final generation = _viewGeneration;
    final token = ++_RemoteViewingMark.nextOwner;
    _view.pending = token;
    // 缓存 / 首条实时消息 / 重新回到最上层，只在状态跃迁后申请一次。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_view.pending != token) return;
      _view.pending = null;
      if (!_canSeeBody ||
          _activeSessionId != sid ||
          _gateway?.activeHostId != host ||
          _viewGeneration != generation) {
        return;
      }
      _view.owner = token;
      PartnerNotificationCenter.instance
        ..beginForegroundViewing(
          hostId: host,
          sessionId: sid,
          generation: generation,
          viewEpoch: token,
        )
        ..markForegroundBodyRendered(viewEpoch: token);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }
}
