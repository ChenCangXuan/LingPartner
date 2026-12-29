import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/widgets.dart';

/// 跟随手机网络与前台生命周期。只在变化后预热，系统通知连发时合并处理。
final class PartnerNetworkLifecycle with WidgetsBindingObserver {
  PartnerNetworkLifecycle(this.onRefresh);
  final Future<void> Function({required bool changed, required bool wifi})
  onRefresh;
  StreamSubscription<List<ConnectivityResult>>? _subscription;
  Timer? _settle;
  Set<ConnectivityResult>? _last;
  bool _foreground = true;
  bool _changed = false;
  bool _running = false;
  bool _again = false;
  bool _disposed = false;
  bool get cellular =>
      _last?.length == 1 && _last!.contains(ConnectivityResult.mobile);
  bool get wifi =>
      _last?.any(
        (v) => v == ConnectivityResult.wifi || v == ConnectivityResult.ethernet,
      ) ??
      false;

  void start() {
    WidgetsBinding.instance.addObserver(this);
    final network = Connectivity();
    _subscription = network.onConnectivityChanged.listen(
      _network,
      onError: (Object _) {},
    );
    unawaited(
      network
          .checkConnectivity()
          .then((v) {
            if (_last == null) _network(v);
          })
          .catchError((Object _) {
            if (_last == null) schedule();
          }),
    );
    schedule();
  }

  void _network(List<ConnectivityResult> snapshot) {
    if (_disposed) return;
    final next = snapshot.where((v) => v != ConnectivityResult.none).toSet();
    final last = _last;
    if (last != null && next.length == last.length && next.containsAll(last)) {
      return;
    }
    _last = next;
    _changed |= last != null;
    schedule();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (_foreground) schedule();
  }

  void schedule() {
    if (_disposed) return;
    _settle?.cancel();
    _settle = Timer(Duration(milliseconds: _changed ? 240 : 32), _refresh);
  }

  Future<void> _refresh() async {
    if (_disposed || !_foreground || (_last?.isEmpty ?? false)) return;
    if (_running) {
      _again = true;
      return;
    }
    _running = true;
    final changed = _changed;
    _changed = false;
    try {
      await onRefresh(changed: changed, wifi: wifi);
    } on Object {
      // 预取失败不能影响当前页面，下次真实进入仍会核验和刷新。
    } finally {
      _running = false;
      if (_again) {
        _again = false;
        schedule();
      }
    }
  }

  void dispose() {
    _disposed = true;
    _settle?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_subscription?.cancel());
  }
}
