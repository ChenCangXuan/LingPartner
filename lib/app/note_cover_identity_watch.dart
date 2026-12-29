import 'dart:async';

import 'package:flutter/widgets.dart';

import '../core/partner/companion_profile.dart';
import '../core/storage/note_cover_epoch.dart';
import '../remote/host_link.dart';
import '../remote/remote_session_port.dart';
import 'runtime/app_runtime_container.dart';

/// 观察会改变题画封面归属的运行时身份：伙伴、资料层、恢复代次与账号端口。
///
/// 同一端口内的账号变化不会替换端口实例，因此还必须订阅当前端口的
/// `stateChanges`；任何变化先让调用方隐藏旧图，再按新身份重读。
final class NoteCoverIdentityWatch with WidgetsBindingObserver {
  NoteCoverIdentityWatch({required this.onChanged})
    : _persona = activeCompanionNotifier.value.activePersonaKey;

  final void Function() onChanged;

  String _persona;
  RemoteSessionPort? _port;
  StreamSubscription<HostLinkState>? _linkSubscription;
  bool _started = false;
  bool _disposed = false;

  void start() {
    if (_started || _disposed) return;
    _started = true;
    WidgetsBinding.instance.addObserver(this);
    activeCompanionNotifier.addListener(_onCompanionChanged);
    noteCoverEpochRevision.addListener(_onEpochChanged);
    final AppRuntimeContainer runtime = AppRuntimeContainer.instance;
    runtime.partnerDataLayerNotifier.addListener(_onDataLayerChanged);
    runtime.remoteSessionPortNotifier.addListener(_onPortChanged);
    runtime.remoteAccountRevision.addListener(_onRemoteAccountChanged);
    _bindPort();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    if (_started) {
      WidgetsBinding.instance.removeObserver(this);
      activeCompanionNotifier.removeListener(_onCompanionChanged);
      noteCoverEpochRevision.removeListener(_onEpochChanged);
      final AppRuntimeContainer runtime = AppRuntimeContainer.instance;
      runtime.partnerDataLayerNotifier.removeListener(_onDataLayerChanged);
      runtime.remoteSessionPortNotifier.removeListener(_onPortChanged);
      runtime.remoteAccountRevision.removeListener(_onRemoteAccountChanged);
    }
    unawaited(_linkSubscription?.cancel());
    _linkSubscription = null;
    _port = null;
  }

  void _onCompanionChanged() {
    if (_disposed) return;
    final String next = activeCompanionNotifier.value.activePersonaKey;
    if (next == _persona) return;
    _persona = next;
    onChanged();
  }

  void _onDataLayerChanged() {
    if (!_disposed) onChanged();
  }

  void _onEpochChanged() {
    if (!_disposed) onChanged();
  }

  void _onRemoteAccountChanged() {
    if (!_disposed) onChanged();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_disposed && state == AppLifecycleState.resumed) onChanged();
  }

  void _onPortChanged() {
    if (_disposed) return;
    _bindPort();
    onChanged();
  }

  void _bindPort() {
    final RemoteSessionPort? next =
        AppRuntimeContainer.instance.remoteSessionPort;
    if (identical(next, _port)) return;
    unawaited(_linkSubscription?.cancel());
    _linkSubscription = null;
    _port = next;
    if (next == null) return;
    try {
      _linkSubscription = next.stateChanges.listen(
        (HostLinkState _) {
          if (!_disposed && identical(next, _port)) onChanged();
        },
        onError: (Object _) {
          if (!_disposed && identical(next, _port)) onChanged();
        },
        onDone: () {
          if (!_disposed && identical(next, _port)) onChanged();
        },
      );
    } on Object {
      _linkSubscription = null;
    }
  }
}
