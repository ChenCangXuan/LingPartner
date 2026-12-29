part of 'mission_board_aggregator.dart';

extension _MissionBoardGrantLoader on MissionBoardAggregator {
  Future<MissionBoardSnapshot> _loadResolvedGrant(
    VerifiedWorkView grant, {
    required String? personaKey,
    required bool includeArchived,
    required VerifiedWorkView? Function() current,
    required bool includeWork,
  }) {
    final db = partnerDb;
    if (db == null ||
        (personaKey != null && personaKey != grant.scope.persona) ||
        grant.scope.account.trim().isEmpty ||
        grant.scope.persona.trim().isEmpty ||
        grant.source.provider != 'dsh' ||
        grant.source.device.trim().isEmpty ||
        grant.source.account.trim().isEmpty ||
        grant.source.service.trim().isEmpty ||
        (grant.stillAuthorized?.call() ?? true) == false) {
      _lastWorkQuery = null;
      return Future<MissionBoardSnapshot>.value(MissionBoardSnapshot.empty);
    }
    return db.transaction(() async {
      final source = grant.source;
      bool allowed(String? id) =>
          id == null || id.isEmpty || grant.sessions.contains(id);

      final persona = grant.scope.persona;
      final allAssignments = await _assignmentStore!.listForPersona(
        persona,
        includeArchived: includeArchived,
      );
      final owned = allAssignments
          .where(
            (r) =>
                r.hostId == source.device &&
                grant.assignments.contains(r.id) &&
                allowed(r.handedOffToSessionId) &&
                grant.sessions.contains(r.sessionId),
          )
          .toList();
      final legacyAssignments = allAssignments
          .where((r) => r.kind == 'local' || grant.assignments.contains(r.id))
          .toList();
      final localSessions = {
        for (final row in legacyAssignments)
          if (row.kind == 'local') row.sessionId,
      };
      final localAssignments = {
        for (final row in legacyAssignments)
          if (row.kind == 'local') row.id,
      };
      bool allowedLegacy(String? id) =>
          allowed(id) || (id != null && localSessions.contains(id));
      bool visibleMirror(HostSessionMirrorRow row) {
        final local =
            localSessions.contains(row.sessionId) &&
            (row.hostId.isEmpty || row.hostId == source.device);
        if (!local &&
            (row.hostId != source.device ||
                !grant.sessions.contains(row.sessionId))) {
          return false;
        }
        if (!allowedLegacy(row.handedOffToSessionId) ||
            !allowedLegacy(row.rootSessionId) ||
            !allowedLegacy(row.dispatchedParentId)) {
          return false;
        }
        final summary = row.subagentSummaryJson;
        return summary == null ||
            summary.isEmpty ||
            parseSubagentsJson(summary).ids.every(allowedLegacy);
      }

      final visible = (await _mirrorStore!.listMirrors())
          .where(visibleMirror)
          .toList();
      final confirmed = {for (final row in visible) row.sessionId};
      final reports = (await _mirrorStore.listReports())
          .where(
            (r) =>
                r.personaKey == persona &&
                confirmed.contains(r.sessionId) &&
                allowedLegacy(r.rootSessionId) &&
                allowedLegacy(r.parentSessionId) &&
                (r.assignmentId == null ||
                    grant.assignments.contains(r.assignmentId) ||
                    localAssignments.contains(r.assignmentId)),
          )
          .toList();
      final asks = <String, List<WorkerAskRow>>{};
      final ids = legacyAssignments.map((r) => r.id).toList();
      for (var start = 0; start < ids.length; start += 400) {
        final batch = ids.skip(start).take(400);
        final rows =
            await (db.select(db.workerAsks)
                  ..where((r) => r.assignmentId.isIn(batch))
                  ..where((r) => r.resolvedAt.isNull()))
                .get();
        for (final row in rows) {
          (asks[row.assignmentId] ??= []).add(row);
        }
      }
      if (!identical(current(), grant) ||
          (grant.stillAuthorized?.call() ?? true) == false) {
        return MissionBoardSnapshot.empty;
      }
      final now = _clock();
      final legacyAsks = _pendingAsksProvider()
          .where(
            (a) => legacyAssignments.any(
              (r) => r.sessionId == a.request.sessionId,
            ),
          )
          .toList();
      final pendingAsks = dedupPendingAsks(<HostAskEntry>[
        ...grant.pendingAsks.where((a) => allowedLegacy(a.request.sessionId)),
        ...legacyAsks,
      ]);
      final legacy = aggregate(
        assignments: legacyAssignments,
        mirrors: visible,
        reports: reports,
        pendingAsks: pendingAsks,
        openWorkerAsksByAssignment: asks,
        sessionMetrics: _runtimeMetricsProvider?.call() ?? const {},
        now: now,
      );
      final workQuery = buildVerifiedWorkQuery(
        clock: _clock,
        database: db,
        grant: grant,
        active: () =>
            identical(current(), grant) &&
            (grant.stillAuthorized?.call() ?? true),
      );
      _lastWorkQuery = workQuery;
      return attachVerifiedWork(
        database: db,
        grant: grant,
        current: current,
        legacy: legacy,
        assignments: owned,
        now: now,
        workQuery: workQuery,
        includeWork: includeWork,
      );
    });
  }
}
