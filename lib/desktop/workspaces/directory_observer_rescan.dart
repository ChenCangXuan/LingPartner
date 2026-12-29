part of 'directory_observer.dart';

extension _DirectoryObserverRescanOps on WorkspaceDirectoryObserver {
  String _failureDetail(Object error, String fallback) {
    if (error is WorkspaceBoundaryException) {
      return 'boundary:${error.reason}';
    }
    if (error is WorkspaceRootUnavailableException) return error.reason;
    return fallback;
  }

  void _reconcileScan(
    _RootRuntime runtime,
    WorkspaceScanResult scan, {
    required DateTime observedAt,
    required DateTime scanStartedAt,
    required bool initializing,
    DateTime? baselineCutoff,
    required bool acrossGap,
    required List<String> gapIds,
  }) {
    final List<String> effectiveGapIds = List<String>.of(gapIds);
    for (final String rejected in scan.rejectedPaths) {
      final String safe = normalizeWorkspaceRelativePath(rejected);
      if (safe.isNotEmpty) runtime.blockedPaths.add(safe);
    }
    final bool complete = _scanComplete(scan);
    if (!complete) {
      WorkspaceObservationGap? existing;
      for (final WorkspaceObservationGap gap in runtime.gaps.values) {
        if (gap.kind == WorkspaceGapKind.scanIncomplete && gap.isOpen) {
          existing = gap;
          break;
        }
      }
      final WorkspaceObservationGap gap =
          existing ??
          WorkspaceObservationGap(
            id: _nextId('scan'),
            rootId: runtime.grant.rootId,
            kind: WorkspaceGapKind.scanIncomplete,
            startedAt: scanStartedAt,
            endedAt: observedAt,
            detail: scan.truncated ? 'truncated' : 'unreadable',
          );
      runtime.gaps[gap.id] = gap;
      if (!effectiveGapIds.contains(gap.id)) effectiveGapIds.add(gap.id);
    }

    final Set<String> seen = <String>{};
    final List<WorkspaceScannedEntry> entries =
        List<WorkspaceScannedEntry>.of(scan.entries)..sort(
          (WorkspaceScannedEntry a, WorkspaceScannedEntry b) =>
              a.relativePath.compareTo(b.relativePath),
        );
    for (final WorkspaceScannedEntry entry in entries) {
      final String path = normalizeWorkspaceRelativePath(entry.relativePath);
      if (path.isEmpty || isTransientWorkspaceFile(path)) continue;
      seen.add(path);
      runtime.blockedPaths.remove(path);
      final String? existingMaterial = runtime.pathToMaterial[path];
      if (existingMaterial != null) {
        final WorkspaceObservedFile? previous =
            runtime.filesByMaterial[existingMaterial];
        final WorkspaceVersionStamp version = workspaceVersionFromEntry(
          materialId: existingMaterial,
          entry: entry,
        );
        final WorkspaceObservedFile next = WorkspaceObservedFile(
          materialId: existingMaterial,
          rootId: runtime.grant.rootId,
          relativePath: path,
          version: version,
        );
        runtime.filesByMaterial[existingMaterial] = next;
        if (previous == null || previous.version.sameVersionAs(version)) {
          continue;
        }
        if (!initializing &&
            baselineCutoff != null &&
            !entry.modifiedAt.toUtc().isAfter(baselineCutoff.toUtc())) {
          continue;
        }
        _addFact(
          runtime,
          change: WorkspaceChangeKind.modified,
          file: next,
          occurredAt: _notAfter(entry.modifiedAt, observedAt),
          observedAt: observedAt,
          timeConfidence: acrossGap
              ? WorkspaceTimeConfidence.withinGap
              : WorkspaceTimeConfidence.exact,
          countsAsNewWork: true,
          previousVersionId: previous.version.versionId,
          acrossGap: acrossGap,
          gapIds: effectiveGapIds,
        );
      } else {
        _applyStableEntry(
          runtime,
          path,
          entry,
          observedAt: observedAt,
          acrossGap: acrossGap,
          gapIds: effectiveGapIds,
          initializing: initializing,
          baselineCutoff: baselineCutoff,
        );
      }
    }

    if (!initializing && baselineCutoff == null && complete) {
      final List<String> missing = runtime.pathToMaterial.keys
          .where((String path) => !seen.contains(path))
          .toList(growable: false);
      for (final String path in missing) {
        final String? materialId = runtime.pathToMaterial.remove(path);
        if (materialId != null) {
          _emitDeleted(
            runtime,
            materialId,
            path,
            observedAt,
            acrossGap: acrossGap,
            gapIds: effectiveGapIds,
          );
        }
      }
    }
  }

  void _beginOverflowRescan(
    _RootRuntime runtime,
    int generation,
    String detail,
  ) {
    if (!_isCurrent(runtime, generation) || runtime.busy) {
      if (_isCurrent(runtime, generation)) {
        runtime.queuedSignals.add(WorkspaceWatchOverflow(detail: detail));
      }
      return;
    }
    final DateTime now = _nowUtc();
    final WorkspaceObservationGap gap = WorkspaceObservationGap(
      id: _nextId('gap'),
      rootId: runtime.grant.rootId,
      kind: WorkspaceGapKind.overflow,
      startedAt: now,
      detail: detail,
    );
    runtime.gaps[gap.id] = gap;
    runtime.busy = true;
    runtime.status = WorkspaceObservationStatus.scanning;
    runtime.settleTimer?.cancel();
    runtime.settleTimer = null;
    _emit();
    unawaited(_finishOverflowRescan(runtime, generation, gap.id));
  }

  Future<void> _finishOverflowRescan(
    _RootRuntime runtime,
    int generation,
    String gapId,
  ) async {
    final DateTime scanStarted = _nowUtc();
    WorkspaceScanResult scan;
    try {
      scan = await _backend.scan(runtime.grant);
    } on Object catch (error) {
      if (_isCurrent(runtime, generation)) {
        _markDisconnected(
          runtime,
          generation,
          _failureDetail(error, 'overflow_rescan_unavailable'),
          alreadyBusy: true,
        );
      }
      return;
    }
    if (!_isCurrent(runtime, generation)) return;
    final DateTime observedAt = _nowUtc();
    _reconcileScan(
      runtime,
      scan,
      observedAt: observedAt,
      scanStartedAt: scanStarted,
      initializing: false,
      acrossGap: true,
      gapIds: <String>[gapId],
    );
    if (_scanComplete(scan)) {
      _closeGaps(
        runtime,
        <String>{
          gapId,
          ...runtime.gaps.values
              .where(
                (WorkspaceObservationGap gap) =>
                    gap.kind == WorkspaceGapKind.scanIncomplete && gap.isOpen,
              )
              .map((WorkspaceObservationGap gap) => gap.id),
        }.toList(growable: false),
        observedAt,
      );
      runtime.lastScanCompletedAt = observedAt;
      runtime.observedThrough = observedAt;
    }
    runtime.status = WorkspaceObservationStatus.active;
    runtime.busy = false;
    _emit();
    _drainQueued(runtime, generation);
    _emit();
  }

  void _markDisconnected(
    _RootRuntime runtime,
    int generation,
    String detail, {
    required bool alreadyBusy,
  }) {
    if (!_isCurrent(runtime, generation)) return;
    if (runtime.status != WorkspaceObservationStatus.disconnected) {
      final bool hasOpenDisconnected = runtime.gaps.values.any(
        (WorkspaceObservationGap gap) =>
            gap.kind == WorkspaceGapKind.disconnected && gap.isOpen,
      );
      if (!hasOpenDisconnected) {
        final DateTime now = _nowUtc();
        final WorkspaceObservationGap gap = WorkspaceObservationGap(
          id: _nextId('gap'),
          rootId: runtime.grant.rootId,
          kind: WorkspaceGapKind.disconnected,
          startedAt: now,
          detail: detail,
        );
        runtime.gaps[gap.id] = gap;
      }
    }
    runtime.status = WorkspaceObservationStatus.disconnected;
    runtime.settleTimer?.cancel();
    runtime.settleTimer = null;
    runtime.pendingPaths.clear();
    runtime.pendingMoves.clear();
    final int nextGeneration = ++_generation;
    runtime.generation = nextGeneration;
    final StreamSubscription<WorkspaceWatchSignal>? oldSub = runtime.watchSub;
    runtime.watchSub = null;
    if (oldSub != null) unawaited(oldSub.cancel());
    if (!alreadyBusy) runtime.busy = true;
    runtime.reconnectTimer?.cancel();
    runtime.reconnectTimer = _timerFactory(reconnectDelay, () {
      if (_isCurrent(runtime, nextGeneration)) {
        runtime.reconnectTimer = null;
        unawaited(reconnect(runtime.grant.rootId));
      }
    });
    _emit();
  }

  Future<void> _runReconnectScan(_RootRuntime runtime, int generation) async {
    final List<String> gapIds = runtime.gaps.values
        .where((WorkspaceObservationGap gap) => gap.isOpen)
        .map((WorkspaceObservationGap gap) => gap.id)
        .toList(growable: false);
    final DateTime scanStarted = _nowUtc();
    WorkspaceScanResult scan;
    try {
      scan = await _backend.scan(runtime.grant);
    } on Object catch (error) {
      if (_isCurrent(runtime, generation)) {
        _markDisconnected(
          runtime,
          generation,
          _failureDetail(error, 'reconnect_scan_unavailable'),
          alreadyBusy: true,
        );
      }
      return;
    }
    if (!_isCurrent(runtime, generation)) return;
    final DateTime observedAt = _nowUtc();
    _reconcileScan(
      runtime,
      scan,
      observedAt: observedAt,
      scanStartedAt: scanStarted,
      initializing: false,
      acrossGap: gapIds.isNotEmpty,
      gapIds: gapIds,
    );
    if (_scanComplete(scan)) {
      _closeGaps(runtime, gapIds, observedAt);
      runtime.lastScanCompletedAt = observedAt;
      runtime.observedThrough = observedAt;
    } else if (gapIds.isNotEmpty) {
      _closeGapObservationOnly(runtime, gapIds, observedAt);
    }
    runtime.status = WorkspaceObservationStatus.active;
    runtime.busy = false;
    _emit();
    _drainQueued(runtime, generation);
    _emit();
  }

  Future<void> _runManualRescan(_RootRuntime runtime, int generation) async {
    final DateTime scanStarted = _nowUtc();
    WorkspaceScanResult scan;
    try {
      scan = await _backend.scan(runtime.grant);
    } on Object catch (error) {
      if (_isCurrent(runtime, generation)) {
        _markDisconnected(
          runtime,
          generation,
          _failureDetail(error, 'manual_rescan_unavailable'),
          alreadyBusy: true,
        );
      }
      return;
    }
    if (!_isCurrent(runtime, generation)) return;
    final DateTime observedAt = _nowUtc();
    _reconcileScan(
      runtime,
      scan,
      observedAt: observedAt,
      scanStartedAt: scanStarted,
      initializing: false,
      acrossGap: false,
      gapIds: const <String>[],
    );
    if (_scanComplete(scan)) {
      _closeGaps(
        runtime,
        runtime.gaps.values
            .where(
              (WorkspaceObservationGap gap) =>
                  gap.kind == WorkspaceGapKind.scanIncomplete && gap.isOpen,
            )
            .map((WorkspaceObservationGap gap) => gap.id)
            .toList(growable: false),
        observedAt,
      );
      runtime.lastScanCompletedAt = observedAt;
      runtime.observedThrough = observedAt;
    }
    runtime.status = WorkspaceObservationStatus.active;
    runtime.busy = false;
    _emit();
    _drainQueued(runtime, generation);
    _emit();
  }

  void _closeGaps(_RootRuntime runtime, List<String> ids, DateTime at) {
    for (final String id in ids) {
      final WorkspaceObservationGap? gap = runtime.gaps[id];
      if (gap == null || !gap.isOpen) continue;
      runtime.gaps[id] = gap.copyWith(
        endedAt: gap.endedAt ?? at,
        rescanCompletedAt: at,
      );
    }
  }

  void _closeGapObservationOnly(
    _RootRuntime runtime,
    List<String> ids,
    DateTime at,
  ) {
    for (final String id in ids) {
      final WorkspaceObservationGap? gap = runtime.gaps[id];
      if (gap == null || !gap.isOpen) continue;
      runtime.gaps[id] = gap.copyWith(endedAt: gap.endedAt ?? at);
    }
  }

  void _drainQueued(_RootRuntime runtime, int generation) {
    while (_isCurrent(runtime, generation) &&
        !runtime.busy &&
        runtime.queuedSignals.isNotEmpty) {
      final List<WorkspaceWatchSignal> pending = List<WorkspaceWatchSignal>.of(
        runtime.queuedSignals,
      );
      runtime.queuedSignals.clear();
      for (final WorkspaceWatchSignal signal in pending) {
        if (!_isCurrent(runtime, generation) || runtime.busy) {
          runtime.queuedSignals.add(signal);
          continue;
        }
        _handleSignal(runtime, generation, signal);
      }
    }
  }

  bool _scanComplete(WorkspaceScanResult scan) =>
      !scan.truncated && scan.unreadablePaths.isEmpty;

  WorkspaceObservationSnapshot _buildSnapshot() {
    final DateTime now = _nowUtc();
    final List<String> rootIds = _runtimes.keys.toList()..sort();
    final List<WorkspaceRootSnapshot> roots = <WorkspaceRootSnapshot>[];
    final List<WorkspaceObservationFact> facts = <WorkspaceObservationFact>[];
    final List<WorkspaceObservationGap> gaps = <WorkspaceObservationGap>[];
    final List<WorkspaceRootPermission> permissions =
        <WorkspaceRootPermission>[];
    for (final String rootId in rootIds) {
      final _RootRuntime runtime = _runtimes[rootId]!;
      final Set<String> saving = <String>{
        ...runtime.pendingPaths,
        ...runtime.flushingPaths,
        for (final WorkspaceWatchMoved move in runtime.pendingMoves)
          move.toRelativePath,
      };
      final List<String> savingPaths = saving.toList()..sort();
      final List<String> blocked = runtime.blockedPaths.toList()..sort();
      roots.add(
        WorkspaceRootSnapshot(
          coverage: WorkspaceRootCoverage(
            rootId: rootId,
            status: runtime.status,
            subscribedAt: runtime.subscribedAt,
            baselineCompletedAt: runtime.baselineCompletedAt,
            lastScanCompletedAt: runtime.lastScanCompletedAt,
            observedThrough: runtime.observedThrough,
            savingPaths: List<String>.unmodifiable(savingPaths),
            blockedPaths: List<String>.unmodifiable(blocked),
          ),
          files: List<WorkspaceObservedFile>.unmodifiable(
            runtime.filesByMaterial.values.toList()..sort(
              (WorkspaceObservedFile a, WorkspaceObservedFile b) =>
                  a.relativePath.compareTo(b.relativePath),
            ),
          ),
        ),
      );
      facts.addAll(runtime.facts);
      gaps.addAll(runtime.gaps.values);
      permissions.add(
        WorkspaceRootPermission(
          rootId: rootId,
          workspaceId: runtime.boundWorkspaceId,
          allowContentDigest: runtime.grant.allowContentDigest,
        ),
      );
    }
    gaps.sort(
      (WorkspaceObservationGap a, WorkspaceObservationGap b) =>
          a.startedAt.compareTo(b.startedAt),
    );
    return WorkspaceObservationSnapshot(
      at: now,
      roots: List<WorkspaceRootSnapshot>.unmodifiable(roots),
      facts: List<WorkspaceObservationFact>.unmodifiable(facts),
      gaps: List<WorkspaceObservationGap>.unmodifiable(gaps),
      permissions: List<WorkspaceRootPermission>.unmodifiable(permissions),
    );
  }
}
