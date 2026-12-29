import 'dart:async';

import 'package:dsh_remote/dsh_remote.dart'
    show RemoteConnectionPhase, RemoteDshClient, RemoteHostSession;
import 'package:flutter/foundation.dart';

import '../../remote/host_link.dart';
import '../../remote/host_ref.dart';
import '../../remote/relay_models.dart';
import '../../remote/remote_host_settings_prefs.dart';
import '../../remote/remote_session_port.dart';

/// Immutable witness for the current transport, not a cached “connected” flag.
class RemoteNetworkDetailsLink {
  const RemoteNetworkDetailsLink({
    required this.owner,
    required this.hostId,
    required this.client,
    required this.session,
    required this.generation,
    required this.phase,
    required this.connected,
  });

  factory RemoteNetworkDetailsLink.fromPort(RemoteSessionPort port) {
    final client = port.client;
    return RemoteNetworkDetailsLink(
      owner: port,
      hostId: port.activeHostId,
      client: client,
      session: client?.remoteCarrier?.session,
      generation: port.generation,
      phase: port.state,
      connected: port.isHostConnected && client != null,
    );
  }

  // The account emits only for its current active carrier and includes its
  // host. Unlike the page's enum-only stream this can attest reconnect results.
  static Stream<({HostLinkState phase, String hostId})> transitions(
    RemoteSessionPort port,
  ) => port.account.connectionStates.map(
    (event) => (
      hostId: event.hostId,
      phase: switch (event.phase) {
        RemoteConnectionPhase.connecting => HostLinkState.connecting,
        RemoteConnectionPhase.connected => HostLinkState.connected,
        RemoteConnectionPhase.reconnecting => HostLinkState.reconnecting,
        RemoteConnectionPhase.failed => HostLinkState.failed,
        RemoteConnectionPhase.closed => HostLinkState.idle,
      },
    ),
  );

  final Object owner;
  final String? hostId;
  final Object? client;
  final Object? session;
  final int? generation;
  final HostLinkState phase;
  final bool connected;

  bool get live =>
      phase == HostLinkState.connected &&
      connected &&
      client != null &&
      (hostId?.isNotEmpty ?? false);

  /// Use only the data plane of the session mounted on this live mux. The
  /// port's diagnostic recorder can still hold the previous connection path.
  String get currentPath {
    final liveSession = session;
    if (!live || liveSession is! RemoteHostSession || liveSession.isClosed) {
      return '';
    }
    final diagnostics = liveSession.networkDiagnostics;
    return diagnostics?.transportMode?.name ?? '';
  }

  bool samePeer(RemoteNetworkDetailsLink other) =>
      identical(owner, other.owner) && hostId == other.hostId;

  bool sameTransport(RemoteNetworkDetailsLink other) =>
      samePeer(other) &&
      identical(client, other.client) &&
      identical(session, other.session) &&
      generation == other.generation;

  bool sameState(RemoteNetworkDetailsLink other) =>
      sameTransport(other) &&
      phase == other.phase &&
      connected == other.connected;
}

/// Capabilities come from the real owner. The raw probe may outlive a dialog;
/// [isCurrent] is additionally required for commands and page/UI mutations.
class RemoteNetworkDetailsSource {
  RemoteNetworkDetailsSource({
    required this.owner,
    required this.probe,
    required this.states,
    required this.isCurrent,
    this.ownerChanges,
    this.confirmations,
    this.read,
    this.reconnect,
    this.onRead,
  }) : _openingPreferences =
           owner is RemoteSessionPort &&
               reconnect != null &&
               probe().hostId == null
           ? RemoteDefaultHostPreferences.capture()
                 .then<RemoteDefaultHostPreferences?>(
                   (prefs) => prefs,
                   onError: (Object _) => null,
                 )
           : null;

  final Future<RemoteDefaultHostPreferences?>? _openingPreferences;
  final Object owner;
  final RemoteNetworkDetailsLink Function() probe;
  final Stream<HostLinkState> states;
  final Stream<({HostLinkState phase, String hostId})>? confirmations;
  final bool Function() isCurrent;
  final Listenable? ownerChanges;
  final Future<RemoteNetworkStatus?> Function()? read;

  /// False means it could positively tell that no command was issued.
  /// A returned true means only dispatched, not connected.
  final Future<bool> Function(RemoteNetworkReconnectRequest request)? reconnect;
  final ValueChanged<RemoteNetworkStatus>? onRead;
}

/// Only this attempt can nominate a default; passive transport events never
/// nominate a host. Check again immediately before each transport action.
class RemoteNetworkReconnectRequest {
  RemoteNetworkReconnectRequest._(
    this._turn,
    this._current,
    this._invocationCurrent,
    this._openingPreferences,
  );

  final _ReconnectTurn _turn;
  final bool Function() _current;
  final bool Function() _invocationCurrent;
  final Future<RemoteDefaultHostPreferences?>? _openingPreferences;

  bool tryCarrier(bool Function() send) {
    final target = _turn.target;
    if (!_current() || target == null || target.isEmpty) return false;
    _turn.issued = true;
    final sent = send();
    if (!sent) _turn.issued = false;
    return sent;
  }

  Future<bool> connectPort(RemoteSessionPort port, {String? hostLabel}) async {
    if (!_current() || !identical(port, _turn.start.owner)) return false;
    final target = _turn.target;
    if (target == null || target.isEmpty) {
      final openingPreferences = _openingPreferences;
      if (openingPreferences == null) return false;
      await port.connectResolvedDefault(
        openingPreferences: openingPreferences,
        approve: (selected) {
          if (!_current() || selected.id.isEmpty) return false;
          _turn.target = selected.id;
          final name = selected.name.trim();
          _turn.targetLabel = name.isEmpty ? selected.id : name;
          return true;
        },
        stillRequested: _invocationCurrent,
        onDispatch: () => _turn.issued = true,
      );
    } else {
      _turn.issued = true;
      await port.connectHost(HostRef.relay(target, name: hostLabel));
    }
    return true;
  }

  Future<bool> connectKnown(Future<void> Function() send) async {
    final target = _turn.target;
    if (!_current() || target == null || target.isEmpty) return false;
    _turn.issued = true;
    await send();
    return true;
  }
}

/// Shared per port (including the two entry Web/Flutter hosts); stays alive
/// across dialog close/reopen without retaining any page as a state observer.
class RemoteNetworkReconnect extends ChangeNotifier {
  static final Expando<RemoteNetworkReconnect> _lanes =
      Expando<RemoteNetworkReconnect>('network details reconnect');

  static RemoteNetworkReconnect of(Object owner) =>
      _lanes[owner] ??= RemoteNetworkReconnect();

  _ReconnectTurn? _turn;
  String? _message;
  RemoteNetworkDetailsLink? _messageLink;

  // Instance, opening target and explicit command target are separate.
  RemoteNetworkDetailsLink? _failedLink;
  (RemoteNetworkDetailsLink, RemoteNetworkDetailsLink, String)? _adoption;

  bool _authorizedTarget(_ReconnectTurn turn, RemoteNetworkDetailsLink now) =>
      turn.issued &&
      turn.start.hostId == null &&
      turn.target != null &&
      identical(turn.start.owner, now.owner) &&
      turn.target == now.hostId;

  bool _owns(_ReconnectTurn turn, RemoteNetworkDetailsLink now) =>
      turn.start.samePeer(now) || _authorizedTarget(turn, now);

  bool mayAdopt(RemoteNetworkDetailsLink origin, RemoteNetworkDetailsLink now) {
    final turn = _turn;
    final adoption = _adoption;
    return (turn != null &&
            turn.start.sameTransport(origin) &&
            _authorizedTarget(turn, now)) ||
        (adoption != null &&
            adoption.$1.sameTransport(origin) &&
            adoption.$2.sameTransport(now));
  }

  String? confirmedTargetLabel(
    RemoteNetworkDetailsLink origin,
    RemoteNetworkDetailsLink now,
  ) {
    final adoption = _adoption;
    if (adoption != null &&
        adoption.$1.sameTransport(origin) &&
        adoption.$2.sameTransport(now)) {
      return adoption.$3;
    }
    return null;
  }

  bool definitivelyFailed(RemoteNetworkDetailsLink now) =>
      _failedLink?.sameState(now) == true;

  bool waiting(RemoteNetworkDetailsLink now) {
    final turn = _turn;
    return turn != null && _owns(turn, now);
  }

  bool submitting(RemoteNetworkDetailsLink now) {
    final turn = _turn;
    return turn != null && turn.submitting && _owns(turn, now);
  }

  String? feedback(RemoteNetworkDetailsLink now) =>
      _messageLink?.samePeer(now) == true ? _message : null;

  void _finish(
    _ReconnectTurn turn,
    RemoteNetworkDetailsLink now,
    String? note, {
    bool failed = false,
    bool confirmed = false,
  }) {
    if (!identical(_turn, turn)) return;
    _turn = null;
    _failedLink = failed ? now : null;
    final name = turn.targetLabel;
    _adoption = confirmed && name != null && _authorizedTarget(turn, now)
        ? (turn.start, now, name)
        : null;
    unawaited(turn.subscription?.cancel());
    _message = note;
    _messageLink = now;
    notifyListeners();
  }

  void _state(_ReconnectTurn turn, HostLinkState event, {String? hostId}) {
    if (!identical(_turn, turn)) return;
    final now = turn.probe();
    final claimed = turn.target;
    if (!turn.issued || claimed == null) return;
    if (hostId != null &&
        (hostId.isEmpty ||
            claimed != hostId ||
            (now.hostId != null && now.hostId != hostId))) {
      return;
    }
    if (!_owns(turn, now)) {
      _finish(turn, now, null);
      return;
    }
    // Same port and target, from the subscription armed at dispatch. A
    // duplicate connected event without a new transport/progress is not ack.
    if (event == HostLinkState.connecting ||
        event == HostLinkState.reconnecting) {
      turn.sawProgress = true;
      notifyListeners();
      return;
    }
    if (event != now.phase) return;
    if (event == HostLinkState.connected) turn.sawConnected = true;
    if (event == HostLinkState.failed) {
      _finish(turn, now, '连接异常，可以重新连接。', failed: true);
    } else if (event == HostLinkState.connected &&
        now.live &&
        (!turn.start.live || !turn.start.sameTransport(now))) {
      _finish(turn, now, null, confirmed: true);
    }
  }

  Future<void> request(
    RemoteNetworkDetailsSource source,
    RemoteNetworkDetailsLink expected, {
    required bool Function() visible,
  }) async {
    final action = source.reconnect;
    if (action == null || !source.isCurrent()) return;
    final now = source.probe();
    if (!expected.sameState(now) ||
        (!definitivelyFailed(now) &&
            (now.phase == HostLinkState.connecting ||
                now.phase == HostLinkState.reconnecting))) {
      return;
    }
    final existing = _turn;
    if (existing != null) {
      if (_owns(existing, now)) return;
      _finish(existing, now, null);
    }
    final turn = _ReconnectTurn(now, source.probe);
    _turn = turn;
    _message = null;
    _messageLink = now;
    _failedLink = null;
    _adoption = null;
    final confirmations = source.confirmations;
    turn.subscription = confirmations == null
        ? source.states.listen(
            (phase) => _state(turn, phase),
            onDone: () => _finish(turn, now, null),
          )
        : confirmations.listen(
            (event) => _state(turn, event.phase, hostId: event.hostId),
            onDone: () => _finish(turn, now, null),
          );
    // Controls disable synchronously, before the actual command is issued.
    notifyListeners();
    try {
      bool invocationCurrent() =>
          identical(_turn, turn) && visible() && source.isCurrent();
      final dispatched = await action(
        RemoteNetworkReconnectRequest._(
          turn,
          () => invocationCurrent() && turn.start.sameState(source.probe()),
          invocationCurrent,
          source._openingPreferences,
        ),
      );
      if (!identical(_turn, turn)) return;
      final current = turn.probe();
      if (!_owns(turn, current)) {
        _finish(turn, current, null);
      } else if (turn.sawConnected &&
          current.live &&
          (!turn.start.live || !turn.start.sameTransport(current))) {
        // The independent event can precede installation of a newly resolved client.
        _finish(turn, current, null, confirmed: true);
      } else if (!dispatched && !turn.sawProgress) {
        _finish(turn, current, '未能发起重新连接。');
      } else {
        turn.submitting = false;
        _message = dispatched ? null : '未取得重连请求结果。';
        _messageLink = current;
        notifyListeners();
      }
    } on HostLinkError catch (failure) {
      if (!identical(_turn, turn)) return;
      final current = turn.probe();
      if (!_owns(turn, current) || !turn.start.sameTransport(current)) {
        // A replaced connection is not failed by this old future.
        _finish(turn, current, null);
      } else {
        final note = failure.code == 'DEFAULT_HOST_REQUIRED'
            ? '请先在配对页选定要连接的电脑。'
            : failure.kind == HostLinkErrorKind.notConfigured
            ? '没有可连接的配置，请在连接页核对。'
            : '连接未成功，可以重新连接。';
        _finish(turn, current, note, failed: true);
      }
    } on Object {
      if (!identical(_turn, turn)) return;
      final current = turn.probe();
      if (!_owns(turn, current)) {
        _finish(turn, current, null);
      } else if (!turn.issued) {
        _finish(turn, current, '未能发起重新连接。');
      } else {
        turn.submitting = false;
        _message = '未取得重连请求结果。';
        _messageLink = current;
        notifyListeners();
      }
    }
  }
}

class _ReconnectTurn {
  _ReconnectTurn(this.start, this.probe) : target = start.hostId;
  final RemoteNetworkDetailsLink start;
  final RemoteNetworkDetailsLink Function() probe;
  StreamSubscription<Object>? subscription;
  String? target;
  String? targetLabel;
  bool issued = false;
  bool sawProgress = false;
  bool sawConnected = false;
  bool submitting = true;
}
