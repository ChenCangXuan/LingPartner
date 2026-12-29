part of 'assignment_lifecycle_actions.dart';

extension _AssignmentArchive on AssignmentLifecycleActions {
  Future<DomainRecord> _archiveAssignment(String assignmentId) async {
    final WorkerAssignmentRow? row = await store.findById(assignmentId);
    if (row == null) return <String, Object?>{'outcome': 'not-found'};

    // 第 1 步：幂等。
    if (row.archivedAt != null) {
      return <String, Object?>{'outcome': 'already-archived'};
    }

    // 第 3 步：前置拒绝（三者任一即拒）。
    final bool neverDispatchedZombie =
        row.kind == 'remote' &&
        row.stopState == 'stopped' &&
        row.hostId == null &&
        row.dispatchFailureCode == kDispatchFailureHostUnreachable;
    final LifecycleSubject subject = LifecycleSubject(
      workerId: row.id,
      activity: row.activity,
      stopState: row.stopState,
      hasPendingDeliveryAcceptance: neverDispatchedZombie
          ? false
          : (await store.deliveriesOf(assignmentId))
                .any((WorkerDeliveryRow d) => d.outcome == 'accept-uncertain'),
      archivedAt: row.archivedAt == null
          ? null
          : DateTime.tryParse(row.archivedAt!),
    );
    final String? violation = ArchiveSequence.preconditionViolation(subject);
    if (violation != null) {
      return <String, Object?>{
        'outcome': 'rejected',
        'reason': violation,
        'message': '还在跑，先等它落定或先 stop',
      };
    }

    if (neverDispatchedZombie) {
      await store.commitArchived(assignmentId);
      AppLogger.instance.i(
        '归档工作线（前置未建会话，本地直接归档） assignment=$assignmentId session=${row.sessionId}',
        tag: 'Worker',
      );
      return <String, Object?>{
        'outcome': 'archived',
        'archiveMode': 'never-dispatched',
      };
    }

    // 第 2 步：能力检查 + 第 5 步：调 DSH 归档。
    try {
      final bool archived = await sessions.archive(row.sessionId);
      if (!archived) {
        return <String, Object?>{
          'outcome': 'rejected',
          'reason': 'dsh_session_still_active',
        };
      }
    } catch (error) {
      final String? hostCode = hostErrorCodeOf(error);
      if (hostCode == 'session/not-found' || hostCode == 'subagent/not-found') {
        await store.commitArchived(assignmentId);
        AppLogger.instance.i(
          '归档工作线（电脑端会话已不存在，本地归档） assignment=$assignmentId session=${row.sessionId}',
          tag: 'Worker',
        );
        return <String, Object?>{
          'outcome': 'archived',
          'archiveMode': 'remote-not-found',
        };
      }
      AppLogger.instance.w(
        '归档工作线失败 assignment=$assignmentId session=${row.sessionId} '
        '${AppLogger.summarizeError(error, code: hostCode ?? assignmentErrorKindOf(error))}',
        tag: 'Worker',
      );
      return <String, Object?>{
        'outcome': 'unavailable',
        'message': 'DSH 归档能力不可用',
        'kind': error.runtimeType.toString(),
      };
    }

    // 第 6 步：DSH 成功后写本地终态。
    await store.commitArchived(assignmentId);
    return <String, Object?>{'outcome': 'archived'};
  }
}
