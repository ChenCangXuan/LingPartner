part of 'mission_board_aggregator.dart';

extension _MissionBoardLegacyLoader on MissionBoardAggregator {
  Future<MissionBoardSnapshot> _loadLegacySnapshot({
    required String? personaKey,
    required bool includeArchived,
    required Set<String> hiddenAssignments,
    bool localOnly = false,
  }) async {
    final WorkerAssignmentStore? assignmentStore = _assignmentStore;
    final HostSessionMirrorStore? mirrorStore = _mirrorStore;
    if (assignmentStore == null || mirrorStore == null) {
      return aggregate(
        assignments: const <WorkerAssignmentRow>[],
        mirrors: const <HostSessionMirrorRow>[],
        reports: const <HostSessionReportRow>[],
        pendingAsks: _pendingAsksProvider(),
        sessionMetrics:
            _runtimeMetricsProvider?.call() ??
            const <String, SessionRuntimeMetric>{},
        now: _clock(),
      );
    }
    final hiddenSessions = <String>{};
    if (hiddenAssignments.isNotEmpty || localOnly) {
      for (final row in await assignmentStore.listAll(includeArchived: true)) {
        if (!localOnly && !hiddenAssignments.contains(row.id)) {
          continue;
        }
        if (localOnly && row.kind == 'local') continue;
        final sessionId = row.sessionId.trim();
        if (sessionId.isNotEmpty) hiddenSessions.add(sessionId);
        final handedOff = row.handedOffToSessionId?.trim();
        if (handedOff != null && handedOff.isNotEmpty) {
          hiddenSessions.add(handedOff);
        }
      }
    }
    final allAssignments = personaKey == null
        ? await assignmentStore.listAll(includeArchived: includeArchived)
        : await assignmentStore.listForPersona(
            personaKey,
            includeArchived: includeArchived,
          );
    final assignments = allAssignments
        .where(
          (row) =>
              (!localOnly || row.kind == 'local') &&
              !hiddenAssignments.contains(row.id),
        )
        .toList();
    final mirrors = (await mirrorStore.listMirrors()).where((row) {
      if (hiddenSessions.contains(row.sessionId) ||
          hiddenSessions.contains(row.rootSessionId) ||
          hiddenSessions.contains(row.dispatchedParentId) ||
          hiddenSessions.contains(row.handedOffToSessionId)) {
        return false;
      }
      final summary = row.subagentSummaryJson;
      return summary == null ||
          summary.isEmpty ||
          parseSubagentsJson(summary).ids
              .every((id) => !hiddenSessions.contains(id));
    }).toList();
    final reports = (await mirrorStore.listReports()).where((row) {
      return !hiddenSessions.contains(row.sessionId) &&
          !hiddenSessions.contains(row.rootSessionId) &&
          !hiddenSessions.contains(row.parentSessionId) &&
          (row.assignmentId == null ||
              !hiddenAssignments.contains(row.assignmentId));
    }).toList();
    final Map<String, List<WorkerAskRow>> openWorkerAsks =
        <String, List<WorkerAskRow>>{};
    for (final WorkerAssignmentRow row in assignments) {
      final List<WorkerAskRow> asks = await assignmentStore.openAsks(row.id);
      if (asks.isNotEmpty) {
        openWorkerAsks[row.id] = asks;
      }
    }
    return aggregate(
      assignments: assignments,
      mirrors: mirrors,
      reports: reports,
      pendingAsks: _pendingAsksProvider()
          .where((ask) => !hiddenSessions.contains(ask.request.sessionId))
          .toList(),
      openWorkerAsksByAssignment: openWorkerAsks,
      sessionMetrics:
          _runtimeMetricsProvider?.call() ??
          const <String, SessionRuntimeMetric>{},
      now: _clock(),
    );
  }
}
