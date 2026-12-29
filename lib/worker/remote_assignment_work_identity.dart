import 'dart:async';

import '../core/work/work_account_scope.dart';
import '../remote/remote_session_port.dart';
import 'assignment_work_binding.dart';

/// Authenticated identity adapter for the assignment-to-work bridge.
///
/// The durable source (`account`, `device`, `service`) uses the real storage
/// scope and survives ordinary reconnects. Each connection carries a separate
/// process-local authorization generation so an old grant can never become
/// valid again merely because its replacement reused the same numeric values.
final class RemoteAssignmentWorkIdentity
    implements
        ResolvingAssignmentWorkIdentityPort,
        AwaitingAssignmentWorkIdentityPort,
        ConnectionScopedAssignmentWorkIdentityPort,
        PersistedAssignmentWorkIdentityPort,
        ProvenRosterScopePort {
  RemoteAssignmentWorkIdentity(this._port);

  final RemoteSessionPort? Function() _port;
  _RemoteConnectionSnapshot? _observed;
  _RemoteConnectionSnapshot? _verifiedOn;
  _RemoteConnectionSnapshot? _lastVerifiedOn;
  VerifiedWorkSource? _verifiedSource;
  VerifiedWorkSource? _lastVerified;
  _ProvenConnection? _provenConnection;
  bool _loading = false;
  Completer<void>? _done;
  int _authorizationGeneration = 0;

  /// A fresh authorization epoch for every observed connection boundary.
  ///
  /// It changes on port/client replacement, disconnect/reconnect, storage
  /// scope or target host changes, and transport generation recycling.
  @override
  int get authorizationGeneration {
    _syncConnection();
    return _authorizationGeneration;
  }

  /// The roster storage scope proven for the current authenticated connection.
  ///
  /// Only a live, verified connection answers, so this waits for the current
  /// connection's own verification instead of reusing a previous one. A
  /// disconnect, a replaced port or an unverified account returns null so
  /// callers keep existing data untouched instead of falling back to an
  /// unproven scope.
  @override
  Future<ProvenAccountLink?> provenLinkFor(String persona) async {
    final String wanted = persona.trim();
    if (wanted.isEmpty) return null;
    await resolve();
    _syncConnection();
    final observed = _observed;
    final connection = _provenConnection;
    if (observed == null ||
        !observed.connected ||
        connection == null ||
        !identical(_verifiedOn, observed)) {
      return null;
    }
    return connection.linkFor(wanted);
  }

  @override
  VerifiedWorkSource? get lastVerified {
    final port = _port();
    if (port == null || port.isStorageScopeTemporary) return null;
    _syncConnection();
    final observed = _observed;
    if (observed == null) return null;
    if (identical(_verifiedOn, observed)) return _verifiedSource;
    if (observed.connected) return null;
    final previous = _lastVerifiedOn;
    if (previous == null ||
        _lastVerified == null ||
        !identical(previous.port, observed.port) ||
        !identical(previous.client, observed.client) ||
        previous.storageScope != observed.storageScope ||
        previous.hostId != observed.hostId ||
        previous.server != observed.server ||
        previous.portGeneration != observed.portGeneration) {
      return null;
    }
    return _lastVerified;
  }

  @override
  VerifiedWorkSource? current() {
    _syncConnection();
    final observed = _observed;
    if (observed == null ||
        !observed.connected ||
        _verifiedSource == null ||
        !identical(_verifiedOn, observed)) {
      return null;
    }
    return _verifiedSource;
  }

  /// Resolves the current authenticated source without reusing a previous
  /// connection. The first call may wait briefly for cold-start account
  /// loading; failures remain retryable.
  @override
  Future<AssignmentWorkIdentityResolution> resolve({
    Duration timeout = const Duration(seconds: 3),
  }) async {
    final port = _port();
    _syncConnection();
    final observed = _observed;
    if (port == null ||
        observed == null ||
        !observed.live ||
        !identical(observed.port, port)) {
      return _resolution(
        identity: null,
        status: 'unavailable',
        retryable: false,
      );
    }
    final generation = _authorizationGeneration;
    if (_verifiedSource != null) {
      return _resolution(identity: _verifiedSource, status: 'ready');
    }
    if (!_loading) {
      _startLoad(port, observed, generation);
    }
    final done = _done;
    if (_loading && done != null) {
      await done.future.timeout(timeout, onTimeout: () {});
    }
    _syncConnection();
    if (!identical(_port(), port) ||
        _authorizationGeneration != generation ||
        !identical(_observed, observed)) {
      return _resolution(identity: null, status: 'stale', retryable: true);
    }
    if (_verifiedSource != null) {
      return _resolution(identity: _verifiedSource, status: 'ready');
    }
    return _resolution(
      identity: null,
      status: _loading ? 'pending' : 'unverified',
      retryable: true,
    );
  }

  /// Continues waiting on the in-flight verification started by [resolve].
  ///
  /// It never starts a second request for the same connection and never turns
  /// a missing identity into a synthetic success.
  @override
  Future<AssignmentWorkIdentityResolution> awaitResolution() async {
    _syncConnection();
    final observed = _observed;
    final port = _port();
    if (port == null ||
        observed == null ||
        !observed.live ||
        !identical(observed.port, port)) {
      return _resolution(
        identity: null,
        status: 'unavailable',
        retryable: false,
      );
    }
    final generation = _authorizationGeneration;
    if (_verifiedSource != null) {
      return _resolution(identity: _verifiedSource, status: 'ready');
    }
    final done = _loading ? _done : null;
    if (done != null) await done.future;
    _syncConnection();
    if (!identical(_port(), port) ||
        !identical(_observed, observed) ||
        _authorizationGeneration != generation) {
      return _resolution(identity: null, status: 'stale', retryable: true);
    }
    if (_verifiedSource != null) {
      return _resolution(identity: _verifiedSource, status: 'ready');
    }
    return _resolution(identity: null, status: 'unverified', retryable: true);
  }

  void _startLoad(
    RemoteSessionPort port,
    _RemoteConnectionSnapshot observed,
    int generation,
  ) {
    final done = Completer<void>();
    _loading = true;
    _done = done;
    port
        .currentUser()
        .then((user) {
          _syncConnection();
          if (_authorizationGeneration != generation ||
              !identical(_observed, observed) ||
              !identical(_port(), port)) {
            return;
          }
          final account = user?.account.trim() ?? '';
          final host = observed.hostId;
          final service = observed.storageScope;
          if (user == null ||
              account.isEmpty ||
              host.isEmpty ||
              service.isEmpty ||
              user.serverUrl != port.account.serverUrl) {
            _markFailed();
            return;
          }
          final connection = _ProvenConnection(
            serverUrl: user.serverUrl,
            provider: user.provider,
            account: account,
            installation: user.deviceId.trim(),
            host: host,
            service: service,
          );
          if (connection.linkFor('probe') == null) {
            _markFailed();
            return;
          }
          final verified = (account: account, device: host, service: service);
          _verifiedSource = verified;
          _provenConnection = connection;
          _verifiedOn = observed;
          _lastVerified = verified;
          _lastVerifiedOn = observed;
          _loading = false;
        })
        .catchError((Object _) {
          if (_authorizationGeneration == generation) _markFailed();
        })
        .whenComplete(() {
          if (!done.isCompleted) done.complete();
        });
  }

  void _markFailed() {
    _verifiedSource = null;
    _provenConnection = null;
    _verifiedOn = null;
    _lastVerified = null;
    _lastVerifiedOn = null;
    _loading = false;
  }

  void _syncConnection() {
    final next = _RemoteConnectionSnapshot.of(_port());
    final previous = _observed;
    if (previous != null && previous.sameConnection(next)) return;
    _observed = next;
    _authorizationGeneration += 1;
    _verifiedSource = null;
    _provenConnection = null;
    _verifiedOn = null;
    _loading = false;
    _done = null;
  }

  AssignmentWorkIdentityResolution _resolution({
    required VerifiedWorkSource? identity,
    required String status,
    bool retryable = false,
  }) => AssignmentWorkIdentityResolution(
    identity: identity,
    status: status,
    generation: _authorizationGeneration,
    retryable: retryable,
  );
}

final class _RemoteConnectionSnapshot {
  const _RemoteConnectionSnapshot({
    required this.port,
    required this.client,
    required this.connected,
    required this.storageScope,
    required this.hostId,
    required this.server,
    required this.portGeneration,
  });

  final RemoteSessionPort? port;
  final Object? client;
  final bool connected;
  final String storageScope;
  final String hostId;
  final String server;
  final int portGeneration;

  bool get live =>
      port != null &&
      connected &&
      client != null &&
      storageScope.isNotEmpty &&
      hostId.isNotEmpty;

  bool sameConnection(_RemoteConnectionSnapshot other) =>
      identical(port, other.port) &&
      identical(client, other.client) &&
      connected == other.connected &&
      storageScope == other.storageScope &&
      hostId == other.hostId &&
      server == other.server &&
      portGeneration == other.portGeneration;

  static _RemoteConnectionSnapshot of(RemoteSessionPort? port) {
    if (port == null) {
      return const _RemoteConnectionSnapshot(
        port: null,
        client: null,
        connected: false,
        storageScope: '',
        hostId: '',
        server: '',
        portGeneration: -1,
      );
    }
    final client = port.client;
    return _RemoteConnectionSnapshot(
      port: port,
      client: client,
      connected:
          port.isHostConnected &&
          client != null &&
          !port.isStorageScopeTemporary,
      storageScope: port.storageScope,
      hostId: port.activeHostId?.trim() ?? '',
      server: port.account.serverUrl.toString(),
      portGeneration: port.generation,
    );
  }
}

/// What one verified connection proves, before a companion is chosen.
///
/// A connection is verified once. Each companion then needs its own link, and
/// a link is only ever produced for a named companion.
final class _ProvenConnection {
  const _ProvenConnection({
    required this.serverUrl,
    required this.provider,
    required this.account,
    required this.installation,
    required this.host,
    required this.service,
  });

  final Uri serverUrl;
  final String? provider;
  final String account;
  final String installation;
  final String host;
  final String service;

  ProvenAccountLink? linkFor(String persona) => ProvenAccountLink.prove(
    serverUrl: serverUrl,
    provider: provider,
    account: account,
    installation: installation,
    persona: persona,
    host: host,
    service: service,
  );
}
