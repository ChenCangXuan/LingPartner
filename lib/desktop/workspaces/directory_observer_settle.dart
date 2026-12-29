part of 'directory_observer.dart';

extension _DirectoryObserverSettleOps on WorkspaceDirectoryObserver {
  void _handleSignal(
    _RootRuntime runtime,
    int generation,
    WorkspaceWatchSignal signal,
  ) {
    if (!_isCurrent(runtime, generation)) return;
    if (signal is WorkspaceWatchDisconnected) {
      _markDisconnected(runtime, generation, signal.detail, alreadyBusy: false);
      return;
    }
    if (signal is WorkspaceWatchReconnected) {
      unawaited(reconnect(runtime.grant.rootId));
      return;
    }
    if (signal is WorkspaceWatchOverflow) {
      _beginOverflowRescan(runtime, generation, signal.detail);
      return;
    }
    if (signal is WorkspaceWatchChanged) {
      if (signal.isDirectory) {
        _beginOverflowRescan(runtime, generation, 'directory_changed');
        return;
      }
      final String path = normalizeWorkspaceRelativePath(signal.relativePath);
      if (path.isEmpty) {
        _recordBoundarySignal(runtime, signal.relativePath);
        return;
      }
      if (isTransientWorkspaceFile(path)) return;
      runtime.pendingPaths.add(path);
      _scheduleSettle(runtime, generation);
      _emit();
      return;
    }
    if (signal is WorkspaceWatchMoved) {
      if (signal.isDirectory) {
        _beginOverflowRescan(runtime, generation, 'directory_moved');
        return;
      }
      final String from = normalizeWorkspaceRelativePath(
        signal.fromRelativePath,
      );
      final String to = normalizeWorkspaceRelativePath(signal.toRelativePath);
      if (from.isEmpty || to.isEmpty) {
        _beginOverflowRescan(runtime, generation, 'move_outside_root');
        return;
      }
      final bool fromTransient = isTransientWorkspaceFile(from);
      final bool toTransient = isTransientWorkspaceFile(to);
      if (toTransient) {
        if (!fromTransient) runtime.pendingPaths.add(from);
      } else if (fromTransient) {
        runtime.pendingPaths.remove(to);
        runtime.pendingPaths.add(to);
      } else {
        runtime.pendingMoves.removeWhere(
          (WorkspaceWatchMoved move) =>
              move.fromRelativePath == from || move.toRelativePath == to,
        );
        runtime.pendingMoves.add(
          WorkspaceWatchMoved(fromRelativePath: from, toRelativePath: to),
        );
        runtime.pendingPaths.remove(from);
        runtime.pendingPaths.remove(to);
      }
      _scheduleSettle(runtime, generation);
      _emit();
    }
  }

  void _recordBoundarySignal(_RootRuntime runtime, String rawPath) {
    final String name = workspacePathBasename(rawPath);
    if (name.isNotEmpty) runtime.blockedPaths.add(name);
    _emit();
  }

  void _scheduleSettle(_RootRuntime runtime, int generation) {
    runtime.lastEventAt = _nowUtc();
    runtime.settleTimer?.cancel();
    runtime.settleTimer = _timerFactory(stabilityWindow, () {
      if (!_isCurrent(runtime, generation)) return;
      unawaited(_runSettle(runtime, generation));
    });
  }

  Future<void> _runSettle(_RootRuntime runtime, int generation) async {
    if (!_isCurrent(runtime, generation) || runtime.busy) return;
    runtime.busy = true;
    runtime.settleTimer = null;
    try {
      await _flushPending(runtime, generation);
    } finally {
      if (_isCurrent(runtime, generation)) {
        runtime.busy = false;
        if (runtime.pendingPaths.isNotEmpty ||
            runtime.pendingMoves.isNotEmpty) {
          _scheduleSettle(runtime, generation);
        }
        _drainQueued(runtime, generation);
        _emit();
      }
    }
  }

  Future<void> _flushPending(_RootRuntime runtime, int generation) async {
    final List<WorkspaceWatchMoved> moves = List<WorkspaceWatchMoved>.of(
      runtime.pendingMoves,
    );
    final Set<String> paths = Set<String>.of(runtime.pendingPaths);
    runtime.pendingMoves.clear();
    runtime.pendingPaths.clear();
    runtime.flushingPaths
      ..addAll(paths)
      ..addAll(moves.map((WorkspaceWatchMoved move) => move.toRelativePath));
    _emit();

    final Set<String> completedPaths = <String>{};
    final List<WorkspaceWatchMoved> deferredMoves = <WorkspaceWatchMoved>[];
    for (final WorkspaceWatchMoved move in moves) {
      if (!_isCurrent(runtime, generation)) return;
      final WorkspaceFileProbe probe;
      try {
        probe = await _backend.probe(runtime.grant, move.toRelativePath);
      } on WorkspaceBoundaryException catch (error) {
        _markDisconnected(
          runtime,
          generation,
          'boundary:${error.reason}',
          alreadyBusy: true,
        );
        return;
      } on WorkspaceRootUnavailableException catch (error) {
        _markDisconnected(runtime, generation, error.reason, alreadyBusy: true);
        return;
      }
      if (!_isCurrent(runtime, generation)) return;
      if (probe.status == WorkspaceFileProbeStatus.unavailable) {
        _markDisconnected(
          runtime,
          generation,
          probe.reason ?? 'probe_unavailable',
          alreadyBusy: true,
        );
        return;
      }
      if (probe.status == WorkspaceFileProbeStatus.blocked) {
        runtime.blockedPaths.add(move.toRelativePath);
        completedPaths
          ..add(move.fromRelativePath)
          ..add(move.toRelativePath);
        continue;
      }
      if (probe.status == WorkspaceFileProbeStatus.missing) {
        paths
          ..add(move.fromRelativePath)
          ..add(move.toRelativePath);
        continue;
      }
      final WorkspaceScannedEntry? entry = probe.entry;
      if (entry == null || !_stableAt(entry, _nowUtc())) {
        deferredMoves.add(move);
        continue;
      }

      final String? materialId = runtime.pathToMaterial[move.fromRelativePath];
      if (materialId == null) {
        paths.add(move.toRelativePath);
        continue;
      }
      final WorkspaceObservedFile? previous =
          runtime.filesByMaterial[materialId];
      if (previous == null) {
        paths.add(move.toRelativePath);
        continue;
      }
      final String? replacedMaterial =
          runtime.pathToMaterial[move.toRelativePath];
      if (replacedMaterial != null && replacedMaterial != materialId) {
        _emitDeleted(
          runtime,
          replacedMaterial,
          move.toRelativePath,
          _nowUtc(),
          acrossGap: false,
          gapIds: const <String>[],
        );
      }
      runtime.pathToMaterial.remove(move.fromRelativePath);
      runtime.pathToMaterial[move.toRelativePath] = materialId;
      runtime.blockedPaths
        ..remove(move.fromRelativePath)
        ..remove(move.toRelativePath);
      final WorkspaceVersionStamp version = workspaceVersionFromEntry(
        materialId: materialId,
        entry: entry,
      );
      final WorkspaceObservedFile nextFile = WorkspaceObservedFile(
        materialId: materialId,
        rootId: runtime.grant.rootId,
        relativePath: move.toRelativePath,
        version: version,
      );
      runtime.filesByMaterial[materialId] = nextFile;
      if (previous.version.sameVersionAs(version)) {
        _addFact(
          runtime,
          change: WorkspaceChangeKind.renamed,
          file: nextFile,
          occurredAt: _nowUtc(),
          observedAt: _nowUtc(),
          timeConfidence: WorkspaceTimeConfidence.observed,
          countsAsNewWork: false,
          previousVersionId: previous.version.versionId,
          previousRelativePath: move.fromRelativePath,
          acrossGap: false,
          gapIds: const <String>[],
        );
      } else {
        _addFact(
          runtime,
          change: WorkspaceChangeKind.modified,
          file: nextFile,
          occurredAt: _notAfter(entry.modifiedAt, _nowUtc()),
          observedAt: _nowUtc(),
          timeConfidence: WorkspaceTimeConfidence.exact,
          countsAsNewWork: true,
          previousVersionId: previous.version.versionId,
          previousRelativePath: move.fromRelativePath,
          acrossGap: false,
          gapIds: const <String>[],
        );
      }
      completedPaths
        ..add(move.fromRelativePath)
        ..add(move.toRelativePath);
    }

    final List<String> orderedPaths = paths.toList()..sort();
    for (final String path in orderedPaths) {
      if (!_isCurrent(runtime, generation)) return;
      if (completedPaths.contains(path)) continue;
      final String normalized = normalizeWorkspaceRelativePath(path);
      if (normalized.isEmpty || isTransientWorkspaceFile(normalized)) continue;
      final WorkspaceFileProbe probe;
      try {
        probe = await _backend.probe(runtime.grant, normalized);
      } on WorkspaceBoundaryException catch (error) {
        _markDisconnected(
          runtime,
          generation,
          'boundary:${error.reason}',
          alreadyBusy: true,
        );
        return;
      } on WorkspaceRootUnavailableException catch (error) {
        _markDisconnected(runtime, generation, error.reason, alreadyBusy: true);
        return;
      }
      if (!_isCurrent(runtime, generation)) return;
      if (probe.status == WorkspaceFileProbeStatus.unavailable) {
        _markDisconnected(
          runtime,
          generation,
          probe.reason ?? 'probe_unavailable',
          alreadyBusy: true,
        );
        return;
      }
      if (probe.status == WorkspaceFileProbeStatus.blocked) {
        runtime.blockedPaths.add(normalized);
        continue;
      }
      if (probe.status == WorkspaceFileProbeStatus.missing) {
        final String? materialId = runtime.pathToMaterial.remove(normalized);
        if (materialId != null) {
          runtime.blockedPaths.remove(normalized);
          _emitDeleted(
            runtime,
            materialId,
            normalized,
            _nowUtc(),
            acrossGap: false,
            gapIds: const <String>[],
          );
        }
        continue;
      }
      final WorkspaceScannedEntry? entry = probe.entry;
      if (entry == null) continue;
      if (!_stableAt(entry, _nowUtc())) {
        runtime.pendingPaths.add(normalized);
        continue;
      }
      runtime.blockedPaths.remove(normalized);
      _applyStableEntry(
        runtime,
        normalized,
        entry,
        observedAt: _nowUtc(),
        acrossGap: false,
        gapIds: const <String>[],
      );
    }

    runtime.flushingPaths.clear();
    if (deferredMoves.isNotEmpty) {
      runtime.pendingMoves.addAll(deferredMoves);
    }
  }

  void _applyStableEntry(
    _RootRuntime runtime,
    String path,
    WorkspaceScannedEntry entry, {
    required DateTime observedAt,
    required bool acrossGap,
    required List<String> gapIds,
    bool initializing = false,
    DateTime? baselineCutoff,
  }) {
    final bool asBaseline =
        initializing ||
        (baselineCutoff != null &&
            !entry.modifiedAt.toUtc().isAfter(baselineCutoff.toUtc()));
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
      if (previous == null) return;
      if (previous.version.sameVersionAs(version)) return;
      if (asBaseline) {
        return;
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
        gapIds: gapIds,
      );
      return;
    }

    final String materialId = workspaceMaterialId(
      rootId: runtime.grant.rootId,
      relativePath: path,
      occurrence: _nextId('instance'),
    );
    final WorkspaceVersionStamp version = workspaceVersionFromEntry(
      materialId: materialId,
      entry: entry,
    );
    final WorkspaceObservedFile file = WorkspaceObservedFile(
      materialId: materialId,
      rootId: runtime.grant.rootId,
      relativePath: path,
      version: version,
    );
    runtime.pathToMaterial[path] = materialId;
    runtime.filesByMaterial[materialId] = file;
    if (asBaseline) {
      _addFact(
        runtime,
        change: WorkspaceChangeKind.baseline,
        file: file,
        occurredAt: _notAfter(entry.modifiedAt, observedAt),
        observedAt: observedAt,
        timeConfidence: WorkspaceTimeConfidence.exact,
        countsAsNewWork: false,
        baseline: true,
        acrossGap: false,
        gapIds: const <String>[],
      );
    } else {
      _addFact(
        runtime,
        change: WorkspaceChangeKind.created,
        file: file,
        occurredAt: _notAfter(entry.modifiedAt, observedAt),
        observedAt: observedAt,
        timeConfidence: acrossGap
            ? WorkspaceTimeConfidence.withinGap
            : WorkspaceTimeConfidence.exact,
        countsAsNewWork: true,
        acrossGap: acrossGap,
        gapIds: gapIds,
      );
    }
  }

  void _emitDeleted(
    _RootRuntime runtime,
    String materialId,
    String path,
    DateTime observedAt, {
    required bool acrossGap,
    required List<String> gapIds,
  }) {
    final WorkspaceObservedFile? previous = runtime.filesByMaterial.remove(
      materialId,
    );
    if (previous == null) return;
    _addFact(
      runtime,
      change: WorkspaceChangeKind.deleted,
      file: previous,
      occurredAt: observedAt,
      observedAt: observedAt,
      timeConfidence: acrossGap
          ? WorkspaceTimeConfidence.withinGap
          : WorkspaceTimeConfidence.observed,
      countsAsNewWork: false,
      previousVersionId: previous.version.versionId,
      acrossGap: acrossGap,
      gapIds: gapIds,
    );
  }

  void _addFact(
    _RootRuntime runtime, {
    required WorkspaceChangeKind change,
    required WorkspaceObservedFile file,
    required DateTime occurredAt,
    required DateTime observedAt,
    required WorkspaceTimeConfidence timeConfidence,
    required bool countsAsNewWork,
    String? previousVersionId,
    String? previousRelativePath,
    bool baseline = false,
    required bool acrossGap,
    required List<String> gapIds,
  }) {
    runtime.facts.add(
      WorkspaceObservationFact(
        factId: _nextId('fact'),
        rootId: runtime.grant.rootId,
        workspaceId: runtime.boundWorkspaceId,
        materialId: file.materialId,
        relativePath: file.relativePath,
        previousRelativePath: previousRelativePath,
        change: change,
        version: file.version,
        previousVersionId: previousVersionId,
        occurredAt: occurredAt.toUtc(),
        observedAt: observedAt.toUtc(),
        timeConfidence: timeConfidence,
        baseline: baseline,
        acrossGap: acrossGap,
        gapIds: List<String>.unmodifiable(gapIds),
        countsAsNewWork: countsAsNewWork,
      ),
    );
    _pruneFacts(runtime);
  }

  void _pruneFacts(_RootRuntime runtime) {
    final DateTime cutoff = _nowUtc().subtract(factRetention);
    runtime.facts.removeWhere((WorkspaceObservationFact fact) {
      return !_retainedFactIds.contains(fact.factId) &&
          fact.observedAt.isBefore(cutoff);
    });
    if (runtime.facts.length <= maxRetainedFacts) return;
    final List<WorkspaceObservationFact> pinned = runtime.facts
        .where(
          (WorkspaceObservationFact fact) =>
              _retainedFactIds.contains(fact.factId),
        )
        .toList(growable: false);
    final List<WorkspaceObservationFact> ordinary = runtime.facts
        .where(
          (WorkspaceObservationFact fact) =>
              !_retainedFactIds.contains(fact.factId),
        )
        .toList();
    ordinary.sort(
      (WorkspaceObservationFact a, WorkspaceObservationFact b) =>
          b.observedAt.compareTo(a.observedAt),
    );
    final int room = maxRetainedFacts - pinned.length;
    runtime.facts =
        <WorkspaceObservationFact>[
          ...pinned,
          ...ordinary.take(room < 0 ? 0 : room),
        ]..sort(
          (WorkspaceObservationFact a, WorkspaceObservationFact b) =>
              a.observedAt.compareTo(b.observedAt),
        );
  }

  bool _stableAt(WorkspaceScannedEntry entry, DateTime now) {
    return !entry.modifiedAt.toUtc().add(stabilityWindow).isAfter(now);
  }

  DateTime _notAfter(DateTime candidate, DateTime ceiling) {
    final DateTime value = candidate.toUtc();
    return value.isAfter(ceiling) ? ceiling : value;
  }
}
