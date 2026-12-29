/// 派活查询族与记录视图转换（契约 `02` §2.2.3、§2.4.6）。
library;

import 'dart:async';

import '../../../core/logging/app_logger.dart';
import '../../../data/db/databases.dart';
import '../../../data/db/host_session_mirror_store.dart';
import '../../../data/db/worker_assignment_store.dart';
import '../../../worker/models/workpad_proof_models.dart';
import '../domain_ports.dart';

/// `list_assignments` 与 `inspect_assignment` 查询协作者。
class AssignmentQueryService {
  AssignmentQueryService({
    required this.store,
    required this.clock,
    required this.mirrorStoreOf,
    required this.personaKeyOf,
    required this.staleThresholdOf,
  });

  final WorkerAssignmentStore store;
  final DateTime Function() clock;
  final HostSessionMirrorStore Function() mirrorStoreOf;
  final String Function() personaKeyOf;
  final Duration Function() staleThresholdOf;

  /// 按当前人格列出派活记录，并计算 stale 提示（契约 `02` §2.4.6）。
  Future<List<DomainRecord>> listAssignments({
    String? activity,
    bool includeArchived = false,
    DateTime? now,
  }) async {
    final List<WorkerAssignmentRow> rows = await store.listForPersona(
      personaKeyOf(),
      includeArchived: includeArchived,
    );
    // stale 的判定基准时刻（契约 `02` §2.4.6）：用调用方给的 now，没有就用钟。
    final DateTime reference = now ?? clock();
    final List<DomainRecord> out = <DomainRecord>[];
    for (final WorkerAssignmentRow row in rows) {
      if (activity != null && row.activity != activity) continue;
      out.add(toRecord(row, reference));
    }
    return out;
  }

  /// 查询单条派活详情：折叠子会话、未决提问、最近 4 条投递与来源会话血缘。
  Future<DomainRecord?> inspectAssignment(String assignmentId) async {
    final WorkerAssignmentRow? row = await store.findById(assignmentId);
    if (row == null) return null;
    final List<WorkerAskRow> asks = await store.openAsks(assignmentId);
    final List<WorkerDeliveryRow> deliveries = await store.deliveriesOf(
      assignmentId,
    );
    final HostSessionMirrorStore mirrorStore = mirrorStoreOf();
    final List<String> childLookupRoots = <String>[
      if (row.sessionId.trim().isNotEmpty) row.sessionId.trim(),
      if (row.handedOffToSessionId != null &&
          row.handedOffToSessionId!.trim().isNotEmpty &&
          row.handedOffToSessionId!.trim() != row.sessionId.trim())
        row.handedOffToSessionId!.trim(),
    ];
    final List<HostSessionMirrorRow> allChildren = <HostSessionMirrorRow>[];
    if (childLookupRoots.isNotEmpty) {
      final Map<String, List<HostSessionMirrorRow>> byRoot = await mirrorStore
          .childrenByRootIds(childLookupRoots);
      final Map<String, HostSessionMirrorRow> dedup =
          <String, HostSessionMirrorRow>{};
      for (final List<HostSessionMirrorRow> list in byRoot.values) {
        for (final HostSessionMirrorRow child in list) {
          dedup.putIfAbsent(child.sessionId, () => child);
        }
      }
      allChildren.addAll(dedup.values);
    }
    return <String, Object?>{
      ...toRecord(row),
      'children': <Map<String, Object?>>[
        for (final HostSessionMirrorRow c in allChildren.take(8))
          <String, Object?>{
            'sessionId': c.sessionId,
            'title': c.title,
            'activity': c.activity,
            'lastStopReason': c.lastStopReason,
            'parentSessionId': c.dispatchedParentId,
          },
      ],
      'totalChildCount': allChildren.length,
      'openAsks': <Object?>[
        for (final WorkerAskRow a in asks)
          <String, Object?>{'id': a.id, 'summary': a.summary},
      ],
      // include_recent_events 的等价物：最近 4 条投递（§2.2.3 的 4 条上限）。
      'recentDeliveries': <Object?>[
        for (final WorkerDeliveryRow d in deliveries.take(4))
          <String, Object?>{
            'requestId': d.requestId,
            'delivery': d.deliveryMode,
            'outcome': d.outcome,
          },
      ],
      'originSession': await _loadOriginSession(
        row.originSessionId,
        assignmentId,
      ),
    };
  }

  Future<Map<String, Object?>?> _loadOriginSession(
    String? originSessionId,
    String assignmentId,
  ) async {
    if (originSessionId == null || originSessionId.trim().isEmpty) {
      return null;
    }
    try {
      final PartnerSessionRow? sessionRow = await (store.db.select(
        store.db.partnerSessions,
      )..where((tbl) => tbl.id.equals(originSessionId))).getSingleOrNull();
      final HostSessionMirrorRow? mirror = await mirrorStoreOf().mirrorOf(
        originSessionId,
      );
      if (sessionRow == null) {
        if (mirror == null) return null;
        return <String, Object?>{
          'id': originSessionId,
          'title': mirror.title,
          'engineSessionId': null,
          'archivedAt': null,
          'dispatchedParentId': mirror.dispatchedParentId,
          'fromMirror': true,
        };
      }
      return <String, Object?>{
        'id': sessionRow.id,
        'title': sessionRow.title,
        'engineSessionId': sessionRow.engineSessionId,
        'archivedAt': sessionRow.archivedAt,
        // 镜像缺失时如实给 null：不知道不等于没有父会话。
        'dispatchedParentId': mirror?.dispatchedParentId,
      };
    } catch (error) {
      AppLogger.instance.w(
        'inspectAssignment originSession lookup failed: '
        'assignmentId=$assignmentId type=${error.runtimeType}',
      );
      return null;
    }
  }

  /// 一行工作线的对外记录。
  ///
  /// [reference] 给定时算 stale（契约 `02` §2.4.6）：`working` 且
  /// `updated_at` 早于阈值 → 返回 `stale: true`。
  Map<String, Object?> toRecord(
    WorkerAssignmentRow row, [
    DateTime? reference,
  ]) {
    final Map<String, Object?> record = <String, Object?>{
      'id': row.id,
      'sessionId': row.sessionId,
      'title': row.title,
      'description': row.description,
      'activity': row.activity,
      'kind': row.kind,
      'stopState': row.stopState,
      'latestReportState': row.latestReportState,
      'latestReportSummary': row.latestReportSummary,
      'latestReportAt': row.latestReportAt,
      'continuityKey': row.continuityKey,
      'archivedAt': row.archivedAt,
      'handedOffToSessionId': row.handedOffToSessionId,
      'hostId': row.hostId,
      'dispatchFailureCode': row.dispatchFailureCode,
      'modelRequested': row.modelRequested,
      'modelApplied': row.modelApplied == null ? null : row.modelApplied == 1,
      'effortRequested': row.effortRequested,
      'effortApplied':
          row.effortApplied == null ? null : row.effortApplied == 1,
      'reviewState': row.reviewState,
      'reopenCount': row.reopenCount,
      'linkedTaskId': row.linkedTaskId,
      'workpad': WorkpadSnapshot.fromJsonStringOrEmpty(
        row.workpadJson,
      ).toJson(),
      'proof': <Map<String, Object?>>[
        for (final ProofItem item in ProofItem.decodeListJson(row.proofJson))
          item.toJson(),
      ],
      'updatedAt': row.updatedAt,
      'createdAt': row.createdAt,
    };
    if (reference != null && _isStale(row, reference)) {
      record['stale'] = true;
    }
    return record;
  }

  /// stale 判定（契约 `02` §2.4.6；不改 activity、不释放 continuity_key）。
  bool _isStale(WorkerAssignmentRow row, DateTime reference) {
    if (row.activity != 'working') return false;
    final DateTime? updated = DateTime.tryParse(row.updatedAt);
    if (updated == null) return false;
    return reference.difference(updated) > staleThresholdOf();
  }
}
