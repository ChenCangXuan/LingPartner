part of 'remote_workbench_controller.dart';

extension _WorkbenchDirectoryRead on RemoteWorkbenchController {
  Future<void> _refreshDrawerAndNetwork({bool selectInitial = false}) async {
    final RemoteDrawerSource? source = currentDrawerSource;
    if (source == null) return;
    final gw = source.gateway;
    final int revision = _peerRevision;
    final int request = ++_drawerRequest;
    final int published = _drawerPublished;
    bool current() =>
        !_disposed &&
        revision == _peerRevision &&
        request == _drawerRequest &&
        source == currentDrawerSource;
    _bannerError = null;
    _notify();
    try {
      final RemoteDrawerSnapshot snapshot = await gw.loadDrawerSnapshot();
      if (!current()) return;
      final RemoteNetworkStatus? net = await gw.inspectNetwork().catchError(
        (Object _) => null,
      );
      if (!current()) return;
      if (published == _drawerPublished) {
        _drawer = snapshot;
        _drawerOwner = source;
      }
      final bool live =
          gw.isConnected && gw.linkState == HostLinkState.connected;
      _networkStatus = live ? net : null;
      _transportPath = live ? net?.path?.name ?? gw.transportPath : '';
      _notify();
      if (!_composingNewSession &&
          (selectInitial || _activeSessionId == null)) {
        final String? wanted = _mayOpenInitial
            ? initialSessionId?.trim()
            : null;
        _mayOpenInitial = false;
        if (wanted != null && wanted.isNotEmpty) {
          unawaited(openSession(wanted));
        } else {
          final latest = drawer;
          for (final SessionSummary item in latest.sessions) {
            if (!latest.archivedSessionIds.contains(item.sessionId)) {
              unawaited(openSession(item.sessionId));
              break;
            }
          }
        }
      }
    } on Object catch (error) {
      if (!current() || published != _drawerPublished) return;
      if (remoteDrawerAuthorizationLost(error)) {
        _drawer = RemoteDrawerSnapshot.empty;
        _drawerOwner = null;
        _drawerReadout = null;
        _drawerReadoutOwner = null;
      }
      _bannerError = '读取电脑会话列表失败，点这里重试';
      _notify();
    }
  }
}
