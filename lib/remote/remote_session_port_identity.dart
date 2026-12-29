part of 'remote_session_port.dart';

/// Identity of the latest accepted host selection, independent of transport status.
/// The revision changes on acceptance, even when the old client still looks live.
typedef RemoteHostIdentity = ({
  int revision,
  bool pending,
  bool closed,
  bool allowLive,
  int? readyMuxGeneration,
  bool allowConfiguredFallback,
});

/// A synchronous snapshot for mutations and a separate notification for mounted UI.
extension RemoteSessionHostIdentity on RemoteSessionPort {
  RemoteHostIdentity get hostIdentity => _hostIdentity.snapshot;
  Stream<RemoteHostIdentity> get hostIdentityChanges => _hostIdentity.changes.stream;
}

const _hostIdentityChanged = HostLinkError(HostLinkErrorKind.notConfigured, '连接目标已变化');

class _InstalledHostIdentity {
  const _InstalledHostIdentity(this.client, this.stillOwned, this.sameConfiguredHost);

  final DshClient client;
  final bool Function() stillOwned;
  final bool sameConfiguredHost;

  // generation is non-null only for a real connected Mux after its ready event.
  int? get readyGeneration => stillOwned() ? client.mux.generation?.number : null;
}

class _HostIdentityGate {
  late final changes = StreamController<RemoteHostIdentity>.broadcast(
    onListen: _listenInstalledMux,
    onCancel: _cancelInstalledMux,
  );
  RemoteHostIdentity _selection = (
    revision: 0,
    pending: false,
    closed: false,
    allowLive: true,
    readyMuxGeneration: null,
    allowConfiguredFallback: true,
  );
  RemoteHostIdentity? _lastPublished;
  _InstalledHostIdentity? _installed;
  StreamSubscription<DshConnectionState>? _muxStates;
  StreamSubscription<MuxGeneration>? _muxGenerations;
  bool _everReady = false;
  bool _keepingConfiguredCandidate = false;

  RemoteHostIdentity get snapshot {
    final installed = _installed;
    if (installed == null || !installed.stillOwned()) return _selection;
    final generation = installed.readyGeneration;
    final proven = _everReady || generation != null;
    final terminal = switch (installed.client.mux.state) {
      DshConnectionState.unauthorized || DshConnectionState.closed => true,
      _ => false,
    };
    return (
      revision: _selection.revision,
      // An installed Mux in either terminal state needs an explicit connection action.
      // Do not turn the old configured host into a writable destination.
      pending: !proven && !terminal,
      closed: false,
      allowLive: generation != null,
      readyMuxGeneration: generation,
      allowConfiguredFallback: !terminal && proven && installed.sameConfiguredHost,
    );
  }

  bool get canKeepConfigured =>
      snapshot.allowConfiguredFallback || (snapshot.pending && _keepingConfiguredCandidate);

  int begin({required bool canKeepConfigured}) {
    final revision = _selection.revision + 1;
    _forgetInstalled();
    _keepingConfiguredCandidate = canKeepConfigured;
    _selection = (
      revision: revision,
      pending: true,
      closed: false,
      allowLive: false,
      readyMuxGeneration: null,
      allowConfiguredFallback: false,
    );
    _notify();
    return revision;
  }

  void observeInstalled(
    int revision,
    DshClient client, {
    required bool Function() stillOwned,
    required bool sameConfiguredHost,
  }) {
    if (_selection.revision != revision || !_selection.pending || !stillOwned()) return;
    _forgetInstalled();
    _installed = _InstalledHostIdentity(client, stillOwned, sameConfiguredHost);
    _listenInstalledMux();
    _notify();
  }

  void _listenInstalledMux() {
    final installed = _installed;
    if (!changes.hasListener || installed == null || _muxStates != null) return;
    void onMux(Object? _) {
      if (identical(_installed, installed) && installed.stillOwned()) _notify();
    }

    // An old port left by a page releases these listeners when its last reader
    // detaches. Only a ready generation of this still-installed client can notify.
    _muxStates = installed.client.mux.states.listen(onMux);
    _muxGenerations = installed.client.mux.generations.listen(onMux);
    _notify();
  }

  void settleUninstalled(int revision, {required bool allowConfiguredFallback}) {
    if (_selection.revision != revision || !_selection.pending || _installed != null) return;
    _selection = (
      revision: revision,
      pending: false,
      closed: false,
      allowLive: false,
      readyMuxGeneration: null,
      allowConfiguredFallback: allowConfiguredFallback,
    );
    _notify();
  }

  void close() {
    _forgetInstalled();
    _selection = (
      revision: _selection.revision + 1,
      pending: false,
      closed: true,
      allowLive: false,
      readyMuxGeneration: null,
      allowConfiguredFallback: false,
    );
    _notify();
    unawaited(changes.close());
  }

  void _forgetInstalled() {
    _installed = null;
    _everReady = false;
    _cancelInstalledMux();
  }

  void _cancelInstalledMux() {
    unawaited(_muxStates?.cancel());
    unawaited(_muxGenerations?.cancel());
    _muxStates = null;
    _muxGenerations = null;
  }

  void _notify() {
    final value = snapshot;
    if (value.readyMuxGeneration != null) _everReady = true;
    if (_lastPublished == value) return;
    _lastPublished = value;
    changes.add(value);
  }
}

class _HostIdentityIntent {
  _HostIdentityIntent(this.port, this.attempt, HostRef target)
    : expectedClient = port._client,
      configuredHost = port.settings.hostId?.trim(),
      canKeepConfigured =
          port._hostIdentity.canKeepConfigured &&
          (target.kind == HostKind.local || target.id == port.settings.hostId?.trim()) &&
          (port._connectedHostId == null || port._connectedHostId == port.settings.hostId?.trim()) {
    // Default selection can reserve an attempt and never dispatch. Only entry into the
    // actual core starts a fence; cleanup belongs to the fence revision, not that counter.
    if (attempt != port._connectingAttempt) throw _hostIdentityChanged;
    revision = port._hostIdentity.begin(canKeepConfigured: canKeepConfigured);
  }

  final RemoteSessionPort port;
  final int attempt;
  final String? configuredHost;
  final bool canKeepConfigured;
  late final int revision;
  DshClient? expectedClient;
  RemoteHost? resolvedHost;
  bool hasAccountScope = false;
  bool _keepConfigured = false;

  bool get isCurrent =>
      !port._closed &&
      port._connectingAttempt == attempt &&
      port._hostIdentity.snapshot.revision == revision &&
      identical(port._client, expectedClient);

  void requireCurrent() {
    if (!isCurrent) throw _hostIdentityChanged;
  }

  void installed(DshClient client) {
    requireCurrent();
    final host = resolvedHost;
    if (host == null || host.id != port._connectedHostId) return;
    port._hostIdentity.observeInstalled(
      revision,
      client,
      stillOwned: () =>
          !port._closed && identical(port._client, client) && port._connectedHostId == host.id,
      sameConfiguredHost: hasAccountScope && host.id == configuredHost,
    );
  }

  void failed(RemoteConnectException error, HostLinkError mapped) {
    final host = resolvedHost;
    _keepConfigured =
        canKeepConfigured &&
        hasAccountScope &&
        host != null &&
        host.id == configuredHost &&
        host.trust == RemoteHostTrust.pinned &&
        (mapped.kind == HostLinkErrorKind.hostOffline || error.code == 'CLIENT_CLOSED');
  }

  void finish() {
    // An abandoned default preflight may invalidate attempt without installing a new fence.
    // Clear only this fence in that case, without turning stale config into a writable target.
    port._hostIdentity.settleUninstalled(
      revision,
      allowConfiguredFallback: isCurrent && _keepConfigured,
    );
  }
}

extension _HostIdentityRetirement on RemoteSessionPort {
  /// Retire the original client, never the client a newer host selection installed.
  Future<void> _retireHostIdentity(_HostIdentityIntent intent, DshClient previous) async {
    await _carrierSessionSub?.cancel();
    intent.requireCurrent();
    _carrierSessionSub = null;
    await _recycleBeforeReconnect();
    intent.requireCurrent();
    sessionDirectory.attachClient(null);
    sessionDirectory.reset();
    _client = null;
    intent.expectedClient = null;
    _connectedHostId = null;
    _connectedHostName = null;
    _storageScope = RemoteSessionPort._temporaryScope();
    _storageScopeTemporary = true;
    if (_resolvePeerCache != null) _cache = null;
    _partnerCapabilities = PartnerCapabilities.legacy;
    try {
      await previous.close();
    } on Object catch (_) {
      // A close error never restores the retired identity.
    }
  }
}
