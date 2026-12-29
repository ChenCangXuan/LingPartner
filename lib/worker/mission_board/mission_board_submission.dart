part of 'mission_board_actions.dart';

final class MissionSubmissionNotStarted implements Exception {
  const MissionSubmissionNotStarted();
}

final class _BoardSendUnknown implements Exception {
  const _BoardSendUnknown();
}

const Set<String> _promptRejectionCodes = <String>{
  'gateway/not-found',
  'gateway/bad-request',
  'gateway/arguments-invalid',
  'gateway/input-invalid',
  'session/not-found',
  'subagent/not-found',
};

const Set<int> _preDispatchHttpRejections = <int>{401, 403, 404, 415};

bool _explicitPromptRejection(Object error) {
  if (error is MissionSubmissionNotStarted) return true;
  if (error is DshCarrierRefusedException) return true;
  if (error is DshRemoteException) {
    return _promptRejectionCodes.contains(error.code);
  }
  if (error is DshHttpException) {
    return _preDispatchHttpRejections.contains(error.statusCode);
  }
  return false;
}

int _fastTrackSeq = 0;
final Map<(String, String, String, String), Future<void>> _retryTails =
    <(String, String, String, String), Future<void>>{};

String _newRemoteUserRequestId() {
  _fastTrackSeq++;
  final int ts = DateTime.now().microsecondsSinceEpoch;
  final int rand = math.Random().nextInt(0xFFFFFF);
  return 'dshp:remote-user:$ts-${_fastTrackSeq.toRadixString(16)}-${rand.toRadixString(16)}';
}

Future<T> _serializeRetry<T>(
  (String, String, String, String) key,
  Future<T> Function() action,
) async {
  final previous = _retryTails[key];
  final gate = Completer<void>();
  final current = gate.future;
  _retryTails[key] = current;
  try {
    if (previous != null) await previous;
    return await action();
  } finally {
    gate.complete();
    if (identical(_retryTails[key], current)) {
      _retryTails.remove(key);
    }
  }
}

extension _MissionBoardSubmission on MissionBoardActions {
  Future<String?> _unresolvedOriginal(
    PartnerDatabase db, {
    required String persona,
    required String? host,
    required String? assignment,
    required String session,
    required bool includeDeliveries,
  }) async {
    if (includeDeliveries && assignment != null && assignment.isNotEmpty) {
      final deliveries =
          await (db.select(db.workerDeliveries)..where(
                (t) =>
                    t.assignmentId.equals(assignment) &
                    t.outcome.equals(DeliveryOutcome.acceptUncertain.wire),
              ))
              .get();
      if (deliveries.isNotEmpty) return deliveries.first.requestId;
    }
    final ledger = await (db.select(
      db.writeLedgerPartner,
    )..where((t) => t.status.equals('pending'))).get();
    const prefix = 'assignment-followup:v1:';
    final expectedHost = (host ?? '').trim();
    for (final entry in ledger) {
      if (!entry.operationId.startsWith(prefix)) continue;
      Object? raw;
      try {
        raw = jsonDecode(entry.recordIdsJson);
      } catch (_) {
        continue;
      }
      if (raw is! List || raw.length < 4) continue;
      if (raw[0] != persona) continue;
      final rowAssignment = raw[2];
      final sameTarget = assignment != null && assignment.isNotEmpty
          ? rowAssignment == assignment
          : (rowAssignment == '' || rowAssignment == null) && raw[3] == session;
      if (!sameTarget) continue;
      if (assignment == null || assignment.isEmpty) {
        final pendingHost = raw[1] is String ? (raw[1] as String).trim() : '';
        if (pendingHost.isNotEmpty &&
            expectedHost.isNotEmpty &&
            pendingHost != expectedHost) {
          continue;
        }
      }
      return entry.operationId.substring(prefix.length);
    }
    return null;
  }

  /// 核实换壳后的实际目标。发送和写回之间不能跨账号、电脑或会话，
  /// 送达前出现的新报告也不能被这次操作消掉。
  Future<MissionActionResult?> _submitRemote({
    required String session,
    required String origin,
    required String persona,
    required String? host,
    required String? assignment,
    required String requestId,
    required String text,
    required bool Function()? validRemote,
    required bool isRetry,
  }) async {
    const unavailable = MissionActionResult(
      ok: false,
      outcome: 'unsupported',
      message: '目标或连接已经改变，未发送指令',
    );
    const uncertain = MissionActionResult(
      ok: false,
      outcome: 'accept-uncertain',
      message: '尚未确认提交结果，请保留原文并查看最新进度',
    );
    final db = partnerDb;
    final mirrors = mirrorStore;
    if (db == null || mirrors == null) return unavailable;
    final original = assignment == null
        ? null
        : await assignmentStore?.findById(assignment);
    if (assignment != null &&
        (original == null ||
            original.personaKey != persona ||
            original.kind != 'remote' ||
            original.archivedAt != null ||
            original.stopState == 'requested' ||
            await mirrors.resolveCanonicalLatestRoot(original.sessionId) !=
                session)) {
      return unavailable;
    }
    final mirror = await mirrors.mirrorOf(session);
    final report = await mirrors.latestReportForSession(session);
    if (report != null &&
        report.personaKey.isNotEmpty &&
        report.personaKey != persona) {
      return unavailable;
    }
    final hosts = {host, original?.hostId, mirror?.hostId}
        .whereType<String>()
        .map((value) => value.trim())
        .where((value) => value.isNotEmpty)
        .toSet();
    if (hosts.length > 1) return unavailable;
    final expectedHost = hosts.isEmpty ? null : hosts.single;
    final bound = bindPromptSource?.call(expectedHost);
    bool current() =>
        persona == activePersonaKey() &&
        (validRemote?.call() ?? true) &&
        (bound?.call() ?? true);
    // 运行活动和观测时间会随投递本身变化，只以稳定身份判断是否还是原会话。
    Future<bool> sameSession() async {
      final now = await mirrors.mirrorOf(session);
      if (mirror == null || now == null) return mirror == now;
      return now.hostId == mirror.hostId &&
          now.workspaceId == mirror.workspaceId &&
          now.rootSessionId == mirror.rootSessionId &&
          now.dispatchedParentId == mirror.dispatchedParentId &&
          now.isSubagent == mirror.isSubagent;
    }

    Future<bool> unchanged() async =>
        await mirrors.resolveCanonicalLatestRoot(origin) == session &&
        (original == null ||
            await assignmentStore!.findById(original.id) == original) &&
        await mirrors.latestReportForSession(session) == report &&
        await sameSession() &&
        current();
    if (!current()) return unavailable;
    final claim = AssignmentRequestClaim(
      db,
      requestId: requestId,
      persona: persona,
      host: expectedHost,
      assignment: assignment,
      session: session,
    );
    try {
      final blocked = await db.transaction<MissionActionResult?>(() async {
        final unresolved = await _unresolvedOriginal(
          db,
          persona: persona,
          host: expectedHost,
          assignment: assignment,
          session: session,
          includeDeliveries: isRetry,
        );
        if (unresolved != null) {
          return const MissionActionResult(
            ok: false,
            outcome: 'accept-uncertain',
            message: '原请求尚未确认，请先核对原请求，未再次发送',
          );
        }
        if (!await claim.reserve(clock())) {
          return const MissionActionResult(
            ok: false,
            outcome: 'duplicate',
            message: '这条请求已经提交过，请先核对最新进度，勿重复发送',
          );
        }
        return null;
      });
      if (blocked != null) return blocked;
      if (!await unchanged() || !current()) {
        try {
          await claim.resolve(delivered: false);
        } catch (_) {
          return uncertain;
        }
        return unavailable;
      }
      final BoundActionDispatcher dispatcher =
          boundDispatcher ?? BoundActionDispatcher(db);
      final SubmitResult bound = await dispatcher.submit(
        BoundAction(
          actionId: requestId,
          sessionId: session,
          text: text,
          mode: 'queue',
          source: 'mission-board',
          assignmentId: assignment,
          hostId: expectedHost,
          origin: origin,
        ),
        sender: (BoundAction action) async {
          if (!current()) throw const _BoardSendUnknown();
          if (fastTrackPromptSender != null) {
            try {
              await fastTrackPromptSender!(session, text, requestId: requestId);
            } on UnconfirmedSubmission {
              throw const _BoardSendUnknown();
            } catch (error) {
              if (!_explicitPromptRejection(error)) {
                throw const _BoardSendUnknown();
              }
              throw BoundActionRejectedException(error.runtimeType.toString());
            }
          } else {
            try {
              await remotePromptSender!(session, text);
            } catch (error) {
              if (!_explicitPromptRejection(error)) {
                throw const _BoardSendUnknown();
              }
              throw BoundActionRejectedException(error.runtimeType.toString());
            }
          }
          if (!current()) throw const _BoardSendUnknown();
          return DeliveryPlacement.claimed;
        },
        sourceOf: () => 'mission-board',
      );
      if (bound.status == SubmitResultStatus.unknown) return uncertain;
      if (bound.status == SubmitResultStatus.rejected) {
        final bool stillCurrent = current() && await unchanged();
        if (!await _resolveBoardClaim(claim, requestId, delivered: false)) {
          return uncertain;
        }
        if (!stillCurrent) return unavailable;
        return const MissionActionResult(
          ok: false,
          outcome: 'delivery_failed',
          message: '指令未能送达电脑端，请确认连接后再试',
        );
      }
      if (!current()) return uncertain;
      try {
        await db.transaction(() async {
          if (!await unchanged()) throw const UnconfirmedSubmission();
          final saved = original != null
              ? await assignmentStore!.setReviewState(
                  original.id,
                  MissionReviewState.reworkRequested,
                  incrementReopen: true,
                )
              : await mirrors.setReportReviewState(
                  session,
                  MissionReviewState.reworkRequested,
                  personaKey: persona,
                );
          if (!saved) throw const UnconfirmedSubmission();
          if (!await _resolveBoardClaim(claim, requestId, delivered: true)) {
            throw const UnconfirmedSubmission();
          }
          if (!current()) throw const UnconfirmedSubmission();
        });
      } on Object {
        await _restoreBoardLedgerPending(db, requestId);
        return uncertain;
      }
      return current() ? null : uncertain;
    } catch (_) {
      return uncertain;
    }
  }

  Future<bool> _resolveBoardClaim(
    AssignmentRequestClaim claim,
    String requestId, {
    required bool delivered,
  }) async {
    try {
      await claim.resolve(delivered: delivered);
      return true;
    } on UnconfirmedSubmission {
      final row =
          await (claim.db.select(claim.db.writeLedgerPartner)..where(
                (t) =>
                    t.operationId.equals('assignment-followup:v1:$requestId'),
              ))
              .getSingleOrNull();
      return row != null && row.status == (delivered ? 'committed' : 'failed');
    }
  }

  Future<void> _restoreBoardLedgerPending(
    PartnerDatabase db,
    String requestId,
  ) async {
    try {
      await db.customStatement(
        'UPDATE write_ledger_partner SET status = ? '
        'WHERE operation_id = ? AND status != ?',
        <Object?>['pending', 'assignment-followup:v1:$requestId', 'pending'],
      );
    } catch (_) {
      // 恢复不了就保留既定失败路径，不写第二条成功回执。
    }
  }
}
