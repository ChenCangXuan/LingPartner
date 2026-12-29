import 'dart:async';

import 'package:flutter/widgets.dart';

import '../present/presence_coordinator.dart';
import 'runtime/app_runtime_container.dart';

/// Dialogs, sheets and menus must stay clickable through their exit animation.
/// Each navigator owns a separate claim. App pause and user hiding still apply.
final class PopupPresenceObserver extends NavigatorObserver {
  final _runtime = AppRuntimeContainer.instance;
  final _showing = <PopupRoute<dynamic>>{};
  PresenceCoordinator? _presence;
  AppLifecycleListener? _lifecycle;
  bool _disposed = false;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _track(route);

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) =>
      _track(newRoute);

  void _track(Route<dynamic>? route) {
    if (_disposed || route is! PopupRoute<dynamic> || !_showing.add(route)) {
      return;
    }
    if (_showing.length == 1) {
      _lifecycle = AppLifecycleListener(onStateChange: (_) => _sync());
      _runtime.presenceCoordinatorNotifier.addListener(_sync);
      _sync();
    }
    unawaited(
      route.completed.then<void>((_) {
        if (_showing.remove(route) && _showing.isEmpty) _release();
      }),
    );
  }

  void _sync() {
    final current = _runtime.presenceCoordinator;
    if (!identical(_presence, current)) {
      _presence?.relinquishDetailSeat(this);
      _presence = current;
    }
    final state = WidgetsBinding.instance.lifecycleState;
    final visible =
        state != AppLifecycleState.paused &&
        state != AppLifecycleState.detached &&
        state != AppLifecycleState.hidden;
    unawaited(_presence?.setDetailSeatVisible(this, visible));
  }

  void _release() {
    if (_lifecycle == null) return;
    _lifecycle?.dispose();
    _lifecycle = null;
    _runtime.presenceCoordinatorNotifier.removeListener(_sync);
    unawaited(_presence?.setDetailSeatVisible(this, false));
    _presence = null;
  }

  void dispose() {
    _disposed = true;
    _showing.clear();
    _release();
  }
}
