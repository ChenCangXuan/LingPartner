import 'package:drift/drift.dart';

import '../../core/work/work_types.dart';
import '../../data/db/databases.dart';
import '../work_runtime.dart';
import '../../data/db/work_links.dart';
import '../../remote/host_ask_bridge.dart' show HostAskEntry;
import '../work_query.dart';
import 'mission_board_models.dart';

enum VerifiedWorkViewState { ready, noBindings, unverified, revoked }

final class VerifiedWorkViewResolution {
  const VerifiedWorkViewResolution({
    required this.state,
    this.grant,
    this.source,
    this.hiddenAssignments = const <String>{},
  });

  const VerifiedWorkViewResolution.noBindings(
    this.source, {
    this.hiddenAssignments = const <String>{},
  }) : state = VerifiedWorkViewState.noBindings,
       grant = null;

  const VerifiedWorkViewResolution.unverified({
    this.hiddenAssignments = const <String>{},
  }) : state = VerifiedWorkViewState.unverified,
       grant = null,
       source = null;

  const VerifiedWorkViewResolution.revoked({
    this.hiddenAssignments = const <String>{},
  }) : state = VerifiedWorkViewState.revoked,
       grant = null,
       source = null;

  final VerifiedWorkViewState state;
  final VerifiedWorkView? grant;
  final SourceKey? source;
  final Set<String> hiddenAssignments;
}

/// Caller-owned, immutable grant for one verified connection. Replace this
/// instance on logout, revocation or any change of readable fields.
final class VerifiedWorkView {
  VerifiedWorkView(
    this.scope,
    this.source, {
    required Set<String> sessions,
    required Set<String> assignments,
    required Map<WorkKey, WorkLabels> labels,
    this.canRead,
    this.stillAuthorized,
    Iterable<HostAskEntry> pendingAsks = const [],
  }) : sessions = Set.unmodifiable(sessions),
       assignments = Set.unmodifiable(assignments),
       labels = Map.unmodifiable(labels),
       pendingAsks = List.unmodifiable(pendingAsks);
  final WorkScope scope;
  final SourceKey source;
  final Set<String> sessions, assignments;
  final Map<WorkKey, WorkLabels> labels;
  final List<HostAskEntry> pendingAsks;
  final bool Function(WorkKey)? canRead;
  final bool Function()? stillAuthorized;
}

WorkQuery buildVerifiedWorkQuery({
  required PartnerDatabase database,
  required VerifiedWorkView grant,
  required bool Function() active,
  DateTime Function()? clock,
}) => WorkRuntime.reader(
  database,
  grant.scope,
  active,
  (key) => grant.canRead?.call(key) == false ? null : grant.labels[key],
  clock: clock,
).query;

Future<MissionBoardSnapshot> attachVerifiedWork({
  required PartnerDatabase database,
  required VerifiedWorkView grant,
  required VerifiedWorkView? Function() current,
  required MissionBoardSnapshot legacy,
  required List<WorkerAssignmentRow> assignments,
  required DateTime now,
  WorkQuery? workQuery,
  bool includeWork = true,
}) async {
  final source = grant.source;
  final scope = grant.scope;
  bool active() =>
      identical(grant, current()) && (grant.stillAuthorized?.call() ?? true);
  final query = includeWork
      ? (workQuery ??
            buildVerifiedWorkQuery(
              database: database,
              grant: grant,
              active: active,
            ))
      : null;
  final snapshot = query == null ? null : await query.snapshot(now: now);
  final rows =
      await (database.select(database.workSessionLinks)..where(
            (r) =>
                r.accountKey.equals(scope.account) &
                r.personaKey.equals(scope.persona) &
                r.provider.equals(source.provider) &
                r.sourceAccount.equals(source.account) &
                r.device.equals(source.device) &
                r.service.equals(source.service),
          ))
          .get();
  if (!active()) return MissionBoardSnapshot.empty;
  final claimedSessions = <String>{};
  for (final row in rows) {
    if (!grant.sessions.contains(row.nativeSession) ||
        row.firstTurn != 0 ||
        row.endTurn != null ||
        !row.originRef.startsWith('assignment/')) {
      continue;
    }
    final id = row.originRef.substring('assignment/'.length);
    if (!grant.assignments.contains(id)) continue;
    // Covered sessions must not reappear as a second unmanaged card.
    claimedSessions.add(row.nativeSession);
  }
  List<RootMissionItem> remaining(List<RootMissionItem> items) =>
      List.unmodifiable(
        items.where((item) {
          if (item.assignmentId != null) {
            return !grant.assignments.contains(item.assignmentId);
          }
          return !claimedSessions.contains(item.rootSessionId) &&
              !claimedSessions.contains(item.canonicalTargetSessionId);
        }),
      );
  return MissionBoardSnapshot(
    work: includeWork && grant.labels.isNotEmpty ? snapshot : null,
    stillAuthorized: active,
    needsYouAsks: legacy.needsYouAsks,
    pendingReviewMissions: remaining(legacy.pendingReviewMissions),
    runningMissions: remaining(legacy.runningMissions),
    archivedOrDoneMissions: remaining(legacy.archivedOrDoneMissions),
    mutedMissions: remaining(legacy.mutedMissions),
  );
}
