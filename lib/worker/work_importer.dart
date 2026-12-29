import '../core/work/work_types.dart';
import '../data/db/databases.dart';
import '../data/db/work_links.dart';
import 'mission_board/mission_board_metrics.dart' show parseSubagentsJson;

/// Only an explicitly resolved assignment is eligible. Names, folders, old
/// checklist links and the worker's completion claim never prove ownership.
final class WorkImporter {
  const WorkImporter(this._links, this._verifiedSource);
  final WorkLinks _links;
  final SourceKey _verifiedSource;

  Future<int> attach(
    SourceKey source,
    Map<String, WorkKey> resolved, {
    required List<WorkerAssignmentRow> assignments,
    required List<HostSessionMirrorRow> mirrors,
    required Set<(String, String)> verifiedHandoffs,
  }) async {
    // A legacy mirror has no provider account or service column. Only trust
    // transitions confirmed by the currently authenticated source.
    if (source != _verifiedSource ||
        source.provider != 'dsh' ||
        source.device.trim().isEmpty) {
      return 0;
    }
    final scoped = mirrors.where((row) => row.hostId == source.device).toList();
    final blocked = <String>{};
    final seen = <String>{};
    for (final row in scoped) {
      if (!seen.add(row.sessionId) ||
          row.isSubagent != 0 ||
          row.hierarchyDepth > 0 ||
          (row.dispatchedParentId?.isNotEmpty ?? false) ||
          (row.rootSessionId?.isNotEmpty == true &&
              row.rootSessionId != row.sessionId)) {
        blocked.add(row.sessionId);
      }
      final summary = row.subagentSummaryJson;
      if (summary != null && summary.isNotEmpty) {
        blocked.addAll(parseSubagentsJson(summary).ids);
      }
    }
    final visible = seen.difference(blocked);
    final adjacent = <String, Set<String>>{};
    final successors = <String, Set<String>>{};
    void edge(String id, String? next) {
      if (next == null ||
          next.isEmpty ||
          !verifiedHandoffs.contains((id, next)) ||
          !visible.contains(id) ||
          blocked.contains(next)) {
        return;
      }
      (successors[id] ??= {}).add(next);
      (adjacent[id] ??= {}).add(next);
      (adjacent[next] ??= {}).add(id);
    }

    for (final m in scoped) {
      edge(m.sessionId, m.handedOffToSessionId);
    }
    final occupants = <String, List<WorkerAssignmentRow>>{};
    for (final a in assignments) {
      if (a.hostId?.isNotEmpty == true && a.hostId != source.device) continue;
      (occupants[a.sessionId] ??= []).add(a);
      // migrateSessionOnHandoff writes the new id into both fields.
      if (a.hostId == source.device && a.sessionId != a.handedOffToSessionId) {
        edge(a.sessionId, a.handedOffToSessionId);
      }
    }
    final links = <WorkLink>[];
    final visited = <String>{};
    for (final row in assignments) {
      final target = resolved[row.id];
      if (target == null ||
          target.scope != _links.scope ||
          !visible.contains(row.sessionId) ||
          row.kind != 'remote' ||
          row.hostId != source.device ||
          row.personaKey != _links.scope.persona ||
          visited.contains(row.sessionId)) {
        continue;
      }
      // Traverse the whole component before deciding. A bounded UI lookup
      // could miss a conflicting assignment at the far end of a long chain.
      final members = <String>{row.sessionId};
      final queue = [row.sessionId];
      for (var i = 0; i < queue.length; i++) {
        for (final id in adjacent[queue[i]] ?? const <String>{}) {
          if (members.add(id)) queue.add(id);
        }
      }
      visited.addAll(members);
      if (members.any(
            (id) => !visible.contains(id) || (successors[id]?.length ?? 0) > 1,
          ) ||
          members.where((id) => !successors.containsKey(id)).length != 1) {
        continue;
      }
      final owners = members
          .expand((id) => occupants[id] ?? const <WorkerAssignmentRow>[])
          .toList();
      if (owners.any(
        (a) =>
            a.hostId != source.device ||
            a.personaKey != _links.scope.persona ||
            a.kind != 'remote' ||
            resolved[a.id] != target,
      )) {
        continue;
      }
      for (final assignment in owners) {
        for (final id in members) {
          links.add(WorkLink(target, source, id, 'assignment/${assignment.id}'));
        }
      }
    }
    return _links.attach(links);
  }
}
