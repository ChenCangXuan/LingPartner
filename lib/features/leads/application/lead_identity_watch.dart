import 'dart:async';

import '../../../app/runtime/app_runtime_container.dart';
import '../../../core/partner/companion_profile.dart';
import '../../../remote/host_link.dart';
import '../../../remote/remote_session_port.dart';

enum LeadIdentityChange { companion, port, link }

final class LeadIdentityWatch {
  LeadIdentityWatch({required this.onChanged, this.watchRemote = true})
    : _personaKey = activeCompanionNotifier.value.activePersonaKey;

  final void Function(LeadIdentityChange change) onChanged;
  final bool watchRemote;

  String _personaKey;
  RemoteSessionPort? _port;
  StreamSubscription<HostLinkState>? _linkSubscription;
  bool _disposed = false;

  void start() {
    activeCompanionNotifier.addListener(_onCompanionChanged);
    if (!watchRemote) return;
    AppRuntimeContainer.instance.remoteSessionPortNotifier.addListener(
      _onPortChanged,
    );
    _bindPort();
  }

  void dispose() {
    _disposed = true;
    activeCompanionNotifier.removeListener(_onCompanionChanged);
    AppRuntimeContainer.instance.remoteSessionPortNotifier.removeListener(
      _onPortChanged,
    );
    unawaited(_linkSubscription?.cancel());
    _linkSubscription = null;
  }

  void _onCompanionChanged() {
    final String next = activeCompanionNotifier.value.activePersonaKey;
    if (next == _personaKey) return;
    _personaKey = next;
    onChanged(LeadIdentityChange.companion);
  }

  void _onPortChanged() {
    _bindPort();
    onChanged(LeadIdentityChange.port);
  }

  void _bindPort() {
    final RemoteSessionPort? next = watchRemote
        ? AppRuntimeContainer.instance.remoteSessionPort
        : null;
    if (identical(next, _port)) return;
    unawaited(_linkSubscription?.cancel());
    _linkSubscription = null;
    _port = next;
    if (next == null) return;
    _linkSubscription = next.stateChanges.listen((HostLinkState _) {
      if (_disposed || !identical(next, _port)) return;
      onChanged(LeadIdentityChange.link);
    });
  }
}
