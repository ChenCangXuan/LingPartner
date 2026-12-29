part of '../remote_sessions_drawer.dart';

typedef _DrawerRead = ({
  RemoteDrawerSource source,
  int target,
  int request,
  RemoteDrawerSnapshot snapshot,
  bool notifyPage,
});

extension _RemoteDrawerReads on _RemoteSessionsDrawerState {
  RemoteDrawerSource? get _source => remoteDrawerSource(widget.gateway);

  RemoteDrawerSnapshot get _snapshot {
    final source = _source;
    return source != null && source == _boundSource
        ? _accepted ?? RemoteDrawerSnapshot.empty
        : RemoteDrawerSnapshot.empty;
  }

  void _observeLink() {
    unawaited(_linkSubscription?.cancel());
    final gateway = widget.gateway;
    try {
      _linkSubscription = gateway.linkStates.listen((_) {
        if (!mounted || !identical(gateway, widget.gateway)) return;
        final bool changed = _syncSource();
        _change(() {});
        if (!_isOpen) return;
        if (changed) unawaited(_load());
        unawaited(_refreshNetwork());
      });
    } on Object {
      // Earlier injected presentation fixtures need not expose a link stream.
      _linkSubscription = null;
    }
  }

  bool _syncSource() {
    final next = _source;
    if (next == _boundSource && identical(widget.gateway, _boundGateway)) {
      return false;
    }
    _boundGateway = widget.gateway;
    _boundSource = next;
    _invalidateRowActions();
    _directorySeq++;
    _networkSeq++;
    _viewRevision++;
    _accepted = null;
    _networkPath = null;
    _refreshFailed = false;
    _foregroundRead = null;
    _pendingRead = null;
    _handoffRowKeys.clear();
    _layout.cancelDrag();
    return true;
  }

  void _invalidateRowActions() {
    _targetRevision++;
    _renameTitles = RemoteDrawerRenameTitles(_applyConfirmedTitles);
    scheduleMicrotask(() {
      if (mounted) _targetChanges.value = _targetRevision;
    });
  }

  void _applyConfirmedTitles() {
    final source = _boundSource;
    if (!mounted || source == null || source != _source) return;
    final latest = _pendingRead?.snapshot ?? _accepted;
    if (latest == null) return;
    _applyDirectory((
      source: source,
      target: _targetRevision,
      request: _directorySeq,
      snapshot: _renameTitles.reconcile(latest),
      notifyPage: true,
    ));
  }

  bool _sameTarget(RemoteDrawerSource source, int target) =>
      mounted && target == _targetRevision && source == _source;

  void _retryDirectory() {
    if (_foregroundRead != null || _source == null) return;
    unawaited(_load(force: true));
  }

  Future<void> _refreshNetwork() async {
    final source = _source;
    if (source == null) return;
    final int target = _targetRevision;
    final int request = ++_networkSeq;
    try {
      final RemoteNetworkStatus? status = await source.gateway.inspectNetwork();
      if (!_sameTarget(source, target) || request != _networkSeq) return;
      final String? path =
          status?.path?.name ?? _verifiedGatewayPath(source.gateway);
      if (path != _networkPath) {
        _change(() => _networkPath = path);
      }
    } on Object {
      if (!_sameTarget(source, target) || request != _networkSeq) return;
      final String? path = _verifiedGatewayPath(source.gateway);
      if (path != _networkPath) _change(() => _networkPath = path);
    }
  }

  String? _verifiedGatewayPath(RemoteWorkbenchGateway gateway) {
    try {
      final String path = gateway.transportPath;
      return path.isEmpty ? null : path;
    } on Object {
      // Older presentation fixtures do not expose the richer gateway getter.
      return null;
    }
  }

  /// Explicit reads own the busy affordance. Silent reads keep the existing
  /// refresh cadence without replacing a foreground attempt (or its error).
  Future<void> _load({
    bool silent = false,
    bool force = false,
    bool pollTitles = false,
  }) async {
    if (!mounted) return;
    if (_syncSource()) _change(() {});
    final source = _boundSource;
    if (source == null || (silent && _foregroundRead != null)) return;
    final int target = _targetRevision;
    final int request = ++_directorySeq;
    final epoch = _renameTitles.epoch;
    bool current() => _sameTarget(source, target) && request == _directorySeq;
    bool canApply() => current() && epoch == _renameTitles.epoch;
    if (!silent) _change(() => _foregroundRead = request);
    final gateway = source.gateway;
    try {
      if (_showArchived) {
        try {
          await gateway.loadArchivedSessions();
        } on Object catch (error) {
          if (remoteDrawerAuthorizationLost(error)) rethrow;
          // Existing directory still works when archived enrichment fails.
        }
        if (!current()) return;
      }
      final RemoteDrawerSnapshot raw =
          await (force && gateway is RemoteDrawerRefreshGateway
              ? (gateway as RemoteDrawerRefreshGateway).refreshDrawerSnapshot()
              : gateway.loadDrawerSnapshot());
      if (!canApply()) return;
      final snapshot = _renameTitles.reconcile(
        raw,
        pollWhileOpen: pollTitles ? () => _sameTarget(source, target) && _isOpen : null,
      );
      _applyDirectory((
        source: source,
        target: target,
        request: request,
        snapshot: snapshot,
        notifyPage: true,
      ));

      if (current() && _foregroundRead == request) {
        _change(() => _foregroundRead = null);
      }
      Map<String, int> stored;
      DateTime? seenAt;
      try {
        stored = await _watermarks.readAll();
        if (!current()) return;
        seenAt = await _watermarks.readSeenAt(source.hostId);
      } on Object {
        // A local read failure can't make a successful directory load fail.
        return;
      }
      if (!canApply() ||
          (!_layout.overview && !identical(_accepted, snapshot))) {
        return;
      }
      final seen = <String, int>{
        for (final row in snapshot.sessions)
          if (stored['${source.hostId}/${row.sessionId}'] case final int seq)
            row.sessionId: seq,
      };
      if (seen.isEmpty) return;
      final next = snapshot.copyWith(
        lastSeenSeqBySession: <String, int>{
          ...snapshot.lastSeenSeqBySession,
          ...seen,
        },
        lastSeenAtBySession: <String, DateTime>{
          ...snapshot.lastSeenAtBySession,
          if (seenAt != null)
            for (final String id in seen.keys) id: seenAt,
        },
      );
      _applyDirectory((
        source: source,
        target: target,
        request: request,
        snapshot: next,
        notifyPage: _pendingRead != null,
      ));
    } on Object catch (error) {
      if (!current()) return;
      final bool revoked = remoteDrawerAuthorizationLost(error);
      if (silent && !revoked) return;
      if (revoked) {
        _invalidateRowActions();
        _foregroundRead = null;
        _pendingRead = null;
        _layout.cancelDrag();
        _networkSeq++;
        _viewRevision++;
      }
      _change(() {
        if (revoked) {
          _accepted = null;
          _networkPath = null;
        }
        _refreshFailed = true;
      });
      if (revoked) widget.onSnapshotLoaded?.call(RemoteDrawerSnapshot.empty);
    } finally {
      if (current() && _foregroundRead == request) {
        _change(() => _foregroundRead = null);
      }
    }
  }

  void _applyDirectory(_DrawerRead read) {
    if (!_sameTarget(read.source, read.target) ||
        read.request != _directorySeq) {
      return;
    }
    if (_layout.overview) {
      // Freeze data, not just geometry. Every completion retains its own
      // source and request through the post-frame handoff, including watermarks.
      _pendingRead = read;
      return;
    }
    _pendingRead = null;
    _change(() {
      _accepted = read.snapshot;
      _refreshFailed = false;
      _viewRevision++;
    });
    _layout.sync(read.snapshot, hostId: read.source.hostId);
    if (read.notifyPage) widget.onSnapshotLoaded?.call(read.snapshot);
  }

  void _schedulePendingDirectory() {
    final pending = _pendingRead;
    if (pending == null) return;
    _pendingRead = null;
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _applyDirectory(pending),
    );
  }

  bool _containsPaintedSession(RemoteSessionSummary row) =>
      _snapshot.sessions.any((item) => item.sessionId == row.sessionId);

  void _selectPaintedSession(
    RemoteSessionSummary row,
    int view,
    RemoteDrawerSource? source,
  ) {
    if (source == null ||
        source != _source ||
        source != _boundSource ||
        view != _viewRevision ||
        !_containsPaintedSession(row)) {
      return;
    }
    unawaited(_markSeen(row, source));
    widget.onSelectSession(row.sessionId);
  }

  Future<void> _markSeen(
    RemoteSessionSummary row,
    RemoteDrawerSource source,
  ) async {
    final int target = _targetRevision;
    final RemoteDrawerSnapshot base = _snapshot;
    final int? latest = row.latestSeq;
    if (latest == null || !_sameTarget(source, target)) return;
    try {
      await _watermarks.write('${source.hostId}/${row.sessionId}', latest);
    } on Object {
      return;
    }
    if (!_sameTarget(source, target) || !identical(base, _accepted)) return;
    _change(() {
      _accepted = base.copyWith(
        lastSeenSeqBySession: <String, int>{
          ...base.lastSeenSeqBySession,
          row.sessionId: latest,
        },
        lastSeenAtBySession: <String, DateTime>{
          ...base.lastSeenAtBySession,
          row.sessionId: DateTime.now(),
        },
      );
      _viewRevision++;
    });
  }

  Future<void> _markAllVisibleRead() async {
    final source = _source;
    if (source == null) return;
    final int target = _targetRevision;
    final RemoteDrawerSnapshot base = _snapshot;
    final Map<String, int> nextSeen = <String, int>{
      ...base.lastSeenSeqBySession,
    };
    final Map<String, DateTime> nextSeenAt = <String, DateTime>{
      ...base.lastSeenAtBySession,
    };
    final DateTime now = DateTime.now();
    for (final row in base.entries) {
      if (!_sameTarget(source, target) || !identical(base, _accepted)) return;
      final int? latest = row.latestSeq;
      if (latest == null || latest <= (nextSeen[row.sessionId] ?? -1)) continue;
      try {
        await _watermarks.write('${source.hostId}/${row.sessionId}', latest);
        nextSeen[row.sessionId] = latest;
        nextSeenAt[row.sessionId] = now;
      } on Object {
        // Ignore one failed watermark, not the remaining same-host rows.
      }
    }
    if (!_sameTarget(source, target) || !identical(base, _accepted)) return;
    _change(() {
      _accepted = base.copyWith(
        lastSeenSeqBySession: nextSeen,
        lastSeenAtBySession: nextSeenAt,
      );
      _viewRevision++;
    });
  }
}
