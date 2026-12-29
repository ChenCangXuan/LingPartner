part of 'assignment_request_flow.dart';

/// The same reservation guards local continuations, direct sessions and
/// assignment-backed prompts. No transaction stays open during network I/O.
final class _Submission {
  _Submission(
    this.flow,
    this.original,
    this.materials,
    this.session,
    this.rid,
    this.intent,
  ) : ticket = AssignmentRequestClaim(
        flow.store.db,
        requestId: rid,
        persona: materials.persona,
        session: session,
        host: original?.kind == 'local' ? null : materials.host,
        assignment: original?.id,
        origin: materials.submission?.sessionId,
      );

  final AssignmentRequestFlow flow;
  final WorkerAssignmentRow? original;
  final _FollowupMaterials materials;
  final String session, rid;
  final RequestIntent intent;
  final AssignmentRequestClaim ticket;
  WorkerAssignmentRow? _opened;
  int _deliveryCount = 0;
  WorkerAssignmentStore get store => flow.store;

  bool get current => materials.allows(original);

  DomainRecord get unknown => {
    'outcome': DeliveryOutcome.acceptUncertain.wire,
    'requestId': rid,
    'retryable': false,
    'verified': false,
    'message': '尚未确认对方收到，请先核对原请求，避免重复发送。',
  };

  Future<bool> _unchanged() async {
    final row = original;
    final live = row == null
        ? await store.findBySessionId(session)
        : await store.findById(row.id);
    return current &&
        live == row &&
        live?.archivedAt == null &&
        live?.stopState != 'requested';
  }

  Future<DomainRecord?> reserve() async {
    try {
      return await store.db.transaction<DomainRecord?>(() async {
        if (!await ticket.reserve(flow.clock())) {
          return {...unknown, 'duplicate': true};
        }
        if (!await _unchanged()) {
          await ticket.resolve(delivered: false);
          return materials.changed(rid);
        }
        if (!current) throw const UnconfirmedSubmission();
        return null;
      });
    } catch (_) {
      return {...unknown, 'message': '无法核实原请求，未再次发送。'};
    }
  }

  /// Attachments must already be confirmed. A failed upload leaves only the
  /// reservation, never a prompt delivery or a reopened assignment.
  Future<bool> prepare(
    DeliveryMode mode, {
    required bool reopen,
    bool localPending = false,
  }) async {
    try {
      return await store.db.transaction(() async {
        if (!await _unchanged()) return false;
        final row = original;
        if (row != null) {
          await store.recordDelivery(
            id: 'dl-$rid',
            assignmentId: row.id,
            requestId: rid,
            intent: intent.wire,
            deliveryMode: mode.wire,
            degraded: false,
            outcome: localPending
                ? DeliveryOutcome.notDelivered.wire
                : DeliveryOutcome.acceptUncertain.wire,
            sideEffectStartedAt: localPending ? null : flow.clock(),
          );
          if (reopen) {
            await flow._reopenRowInPlace(row);
            _opened = await store.findById(row.id);
            _deliveryCount = (await store.deliveriesOf(row.id)).length;
          }
        }
        if (localPending) await ticket.resolve(delivered: false);
        if (!current) throw const UnconfirmedSubmission();
        return true;
      });
    } catch (_) {
      return false;
    }
  }

  Future<void> withoutPrompt() async {
    try {
      await ticket.resolve(delivered: false);
    } catch (_) {
      // The original reservation remains non-retryable.
    }
  }

  Future<bool> _sameOwner() async {
    final row = original;
    if (row == null) return await store.findBySessionId(session) == null;
    final live = await store.findById(row.id);
    return live != null &&
        live.sessionId == session &&
        live.hostId == row.hostId &&
        live.personaKey == row.personaKey &&
        live.createdAt == row.createdAt &&
        live.archivedAt == null &&
        live.kind == row.kind &&
        live.stopState == 'running' &&
        live.reopenCount == (_opened ?? row).reopenCount;
  }

  Future<bool> maySend() async => await _sameOwner() && current;

  /// Only update an existing submission. A deleted row can never be recreated
  /// by a late reply, even if a new session now has the same display name.
  Future<bool> finish(
    DeliveryOutcome outcome, {
    bool degraded = false,
    String? reason,
    bool resolveClaim = true,
  }) async {
    final refused = outcome == DeliveryOutcome.notDelivered;
    try {
      return await store.db.transaction(() async {
        final ownCurrent = refused
            ? await _sameOwner() && current
            : await maySend();
        if (!ownCurrent) return false;
        final row = original;
        if (row != null) {
          final expected = refused
              ? <String>[
                  DeliveryOutcome.acceptUncertain.wire,
                  DeliveryOutcome.notDelivered.wire,
                ]
              : <String>[DeliveryOutcome.acceptUncertain.wire];
          final written =
              await (store.db.update(store.db.workerDeliveries)
                    ..where((d) => d.id.equals('dl-$rid'))
                    ..where((d) => d.assignmentId.equals(row.id))
                    ..where((d) => d.requestId.equals(rid))
                    ..where((d) => d.outcome.isIn(expected)))
                  .write(
                    WorkerDeliveriesCompanion(
                      outcome: Value(outcome.wire),
                      degraded: Value(degraded),
                      errorKind: Value(reason),
                    ),
                  );
          if (written != 1) throw const UnconfirmedSubmission();
          if (refused && _opened != null) await _rollback(row);
        }
        if (resolveClaim && outcome != DeliveryOutcome.acceptUncertain) {
          await ticket.resolve(delivered: !refused);
        }
        if (!refused && !current) throw const UnconfirmedSubmission();
        return true;
      });
    } catch (_) {
      return false;
    }
  }

  Future<void> _rollback(WorkerAssignmentRow row) async {
    // Even a second request made at the same clock tick must prevent rollback.
    if (await store.findById(row.id) != _opened ||
        (await store.deliveriesOf(row.id)).length != _deliveryCount) {
      return;
    }
    await (store.db.update(
      store.db.workerAssignments,
    )..where((t) => t.id.equals(row.id))).write(
      WorkerAssignmentsCompanion(
        activity: Value(row.activity),
        stopState: Value(row.stopState),
        latestReportState: Value(row.latestReportState),
        dispatchFailureCode: Value(row.dispatchFailureCode),
        reopenCount: Value(row.reopenCount),
      ),
    );
    await store.setActivity(row.id, row.activity);
  }
}

extension _RequestReceipt on AssignmentRequestFlow {
  /// 发送后读一次会话投影，按**真实落点**出回执（§2.8.4）。
  ///
  /// 读不到投影时保留未确认状态，不允许再次发送。
  /// 核实失败本身**不是投递失败**——消息已经发出去了，把回执改成「没投出」才是撒谎。
  Future<DeliveryReceipt> _verifyPlacement({
    required String sessionId,
    required String requestId,
    required RequestIntent intent,
    required DeliveryDecision decision,
  }) async {
    final DeliveryPlacement placement = await _placementOf(
      sessionId,
      requestId,
    );
    return DeliveryReceiptResolver.resolve(
      intent: intent,
      delivery: decision.mode,
      targetRunning: decision.targetRunning,
      placement: placement,
    );
  }

  /// 读一次落点；读不到（未连宿主 / RPC 异常 / 会话不存在）一律按 `unknown`。
  Future<DeliveryPlacement> _placementOf(
    String sessionId,
    String requestId,
  ) async {
    try {
      final PlacementInspection inspection = await sessions.inspectPlacement(
        sessionId,
        requestId,
      );
      return inspection.placement;
    } catch (error) {
      AppLogger.instance.w(
        '派活落点核实失败 session=$sessionId kind=${assignmentErrorKindOf(error)}',
        tag: 'Worker',
      );
      return DeliveryPlacement.unknown;
    }
  }
}
