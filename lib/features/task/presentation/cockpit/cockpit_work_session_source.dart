import 'package:flutter/material.dart';

import '../../../../app/worker_detail_page.dart';
import '../../../../core/work/work_types.dart';
import '../../../../data/db/worker_assignment_store.dart';
import '../../../../worker/assignment_work_binding.dart'
    show AssignmentWorkBindingRecovery;
import '../../../../worker/mission_board_aggregator.dart';
import '../../../../worker/work_query.dart';
import 'cockpit_status_and_fast_track.dart' show CockpitOpenFilePreviewCallback;
import 'cockpit_work_sessions.dart';

/// Read the same live, identity-verified assignment bindings as ownership.
/// An assignment title, workspace or shared lead is never a join key.
Future<List<WorkSessionEntry>?> loadBoundWorkSessions({
  required MissionBoardAggregator aggregator,
  required WorkKey key,
  required WorkDetailSnapshot detail,
  required WidgetBuilder? Function(String sessionId) decisionFor,
  CockpitOpenFilePreviewCallback? preview,
}) async {
  final binding = aggregator.workBinding;
  final source = binding?.identity?.current();
  if (binding == null || source == null) return null;
  final grant = await binding.runtimeFor(persona: key.scope.persona);
  if (grant == null || grant.runtime.scope != key.scope) return null;
  final query = grant.runtime.query;
  bool active() => query.authorized && binding.identity?.current() == source;
  final latest = await query.detail(key);
  if (!active() ||
      latest.state != WorkDetailState.available ||
      latest.detail?.recordVersion != detail.recordVersion ||
      latest.detail?.currentRev != detail.currentRev) {
    return null;
  }
  final store = WorkerAssignmentStore(db: binding.database);
  final entries = <WorkSessionEntry>[];
  final seen = <String>{};
  for (final pair in grant.assignments.entries) {
    if (pair.value != key) continue;
    final row = await store.findById(pair.key);
    if (!active() ||
        row == null ||
        row.personaKey != key.scope.persona ||
        row.kind != 'remote' ||
        row.hostId != source.device ||
        row.archivedAt != null ||
        row.sessionId.trim().isEmpty ||
        (row.handedOffToSessionId ?? '').isNotEmpty) {
      return null;
    }
    if (!seen.add(row.sessionId)) continue;
    final decision = decisionFor(row.sessionId);
    final report = workerReportStateLabel(
      row.latestReportState,
      dispatchFailureCode: row.dispatchFailureCode,
    );
    final title = row.title.trim();
    final protected =
        title.isEmpty ||
        RegExp(r'[/\\]|\b(?:tsk_|rec_|plan-|m\d{4})').hasMatch(title);
    entries.add(
      WorkSessionEntry(
        workKey: key,
        id: row.id,
        title: protected ? '执行会话 ${entries.length + 1}' : title,
        executor: '电脑',
        status: decision != null
            ? '等我决定'
            : report == '未知'
            ? '暂无进度报告'
            : report,
        authorized: active,
        decision: decision,
        builder: (_) => WorkerDetailPage(
          assignmentId: row.id,
          store: store,
          aggregator: aggregator,
          onOpenFilePreview: preview,
        ),
      ),
    );
  }
  return active() ? entries : null;
}
