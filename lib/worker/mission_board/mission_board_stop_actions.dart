part of 'mission_board_actions.dart';

extension _MissionBoardStopActions on MissionBoardActions {
  Future<MissionActionResult> _stopMissionScoped(RootMissionItem item) async {
    final String? assignmentId = item.assignmentId;
    final String? rootSessionId = item.rootSessionId;
    final DateTime now = clock();
    String? canonicalRootId = rootSessionId?.trim();
    List<HostSessionMirrorRow> familyChildren = const <HostSessionMirrorRow>[];
    if (canonicalRootId != null &&
        canonicalRootId.isNotEmpty &&
        mirrorStore != null) {
      canonicalRootId = await mirrorStore!.resolveCanonicalLatestRoot(
        canonicalRootId,
      );
      final Set<String> rootKeys = <String>{
        if (rootSessionId != null && rootSessionId.trim().isNotEmpty)
          rootSessionId.trim(),
        canonicalRootId,
      };
      final Map<String, List<HostSessionMirrorRow>> byRoot = await mirrorStore!
          .childrenByRootIds(rootKeys);
      final Map<String, HostSessionMirrorRow> dedup =
          <String, HostSessionMirrorRow>{};
      for (final List<HostSessionMirrorRow> list in byRoot.values) {
        for (final HostSessionMirrorRow child in list) {
          dedup.putIfAbsent(child.sessionId, () => child);
        }
      }
      familyChildren = dedup.values.toList(growable: false);
    }

    Future<void> cancelActiveChildrenFirst() async {
      final Future<void> Function(String sessionId)? canceler =
          remoteSessionCanceler;
      if (canceler == null || familyChildren.isEmpty) return;
      final List<HostSessionMirrorRow> activeChildren = familyChildren
          .where((HostSessionMirrorRow child) => child.activity == 'working')
          .toList(growable: false);
      if (activeChildren.isEmpty) return;
      await Future.wait(<Future<void>>[
        for (final HostSessionMirrorRow child in activeChildren)
          (() async {
            try {
              await canceler(child.sessionId);
            } catch (error) {
              AppLogger.instance.w(
                '级联停止子会话失败 child=${child.sessionId} type=${error.runtimeType}',
                tag: LogTag.worker,
              );
            }
          })(),
      ]);
    }

    Future<void> markChildrenStopped() async {
      if (mirrorStore == null || familyChildren.isEmpty) return;
      for (final HostSessionMirrorRow child in familyChildren) {
        if (child.activity == 'working' ||
            child.lastStopReason != 'human_abort') {
          await mirrorStore!.markBoardStopped(child.sessionId, at: now);
        }
      }
    }

    final List<String> stoppedRoots = <String>[];
    if (assignmentId != null && assignmentId.isNotEmpty) {
      final AssignmentPort? port = resolveAssignmentPort?.call();
      if (port != null) {
        final Map<String, Object?> res = await port.stopAssignment(
          assignmentId,
        );
        final String outcome = (res['outcome'] as String?) ?? '';
        final bool ok = outcome == 'stopped' || outcome == 'already-stopped';
        if (!ok) {
          return MissionActionResult(
            ok: false,
            outcome: outcome.isEmpty ? 'stop_failed' : outcome,
            message: res['message'] as String?,
          );
        }
        final WorkerAssignmentStore? store = assignmentStore;
        if (store != null) {
          try {
            final WorkerAssignmentRow? row = await store.findById(assignmentId);
            if (row != null) {
              stoppedRoots.add(row.sessionId);
              final String rawHandoff = row.handedOffToSessionId?.trim() ?? '';
              if (rawHandoff.isNotEmpty &&
                  rawHandoff != row.sessionId &&
                  await store.ownsHandoffSession(row)) {
                stoppedRoots.add(rawHandoff);
              }
            }
          } catch (_) {
            // 归属读不清时不改镜像，不能让未核验会话显示成已停。
          }
        }
      } else {
        final WorkerAssignmentStore? store = assignmentStore;
        final Future<void> Function(String sessionId)? canceler =
            remoteSessionCanceler;
        if (store == null) {
          return const MissionActionResult(
            ok: false,
            outcome: 'unsupported',
            message: '缺少可用的任务存储句柄',
          );
        }
        await store.closeAdmission(assignmentId);
        final WorkerAssignmentRow? current = await store.findById(assignmentId);
        if (current == null) {
          return const MissionActionResult(
            ok: false,
            outcome: 'not-found',
            message: '派活记录已不存在',
          );
        }
        final String rawHandoff = current.handedOffToSessionId?.trim() ?? '';
        final bool hasSeparateHandoff =
            rawHandoff.isNotEmpty && rawHandoff != current.sessionId;
        final bool handoffUnknown =
            hasSeparateHandoff && !await store.ownsHandoffSession(current);
        if (handoffUnknown) {
          await store.markStopUncertain(assignmentId);
          return const MissionActionResult(
            ok: false,
            outcome: 'uncertain',
            message: '交接目标归属无法验证，未取消目标及其后代，保留待核',
          );
        }
        if (canceler == null) {
          await store.markStopUncertain(assignmentId);
          return const MissionActionResult(
            ok: false,
            outcome: 'stop_failed',
            message: '当前连接无法发送停止指令，保留待核',
          );
        }
        final String? verifiedHandoff = hasSeparateHandoff ? rawHandoff : null;
        final List<String> shells = <String>[
          current.sessionId,
          ?verifiedHandoff,
        ];
        for (final String shell in shells) {
          try {
            await canceler(shell);
          } catch (error) {
            AppLogger.instance.w(
              '停止电脑端会话失败 session=$shell type=${error.runtimeType}',
              tag: LogTag.worker,
            );
            await store.markStopUncertain(assignmentId);
            return const MissionActionResult(
              ok: false,
              outcome: 'stop_failed',
              message: '停止指令未能送达电脑端，保留待核',
            );
          }
        }
        final List<WorkerDeliveryRow> deliveries = await store.deliveriesOf(
          assignmentId,
        );
        final LookupResult truth = await lookupStopScope(
          execution,
          ActionKey(
            assignmentId: assignmentId,
            sessionId: current.sessionId,
            handoffSessionId: verifiedHandoff,
            requestIds: <String>[
              for (final WorkerDeliveryRow delivery in deliveries)
                delivery.requestId,
            ],
            hasUncertainDelivery: deliveries.any(
              (WorkerDeliveryRow delivery) =>
                  delivery.outcome == 'accept-uncertain',
            ),
          ),
        );
        if (!truth.provenStopped) {
          await store.markStopUncertain(assignmentId);
          return MissionActionResult(
            ok: false,
            outcome: truth.verdict == LookupVerdict.stillActive
                ? 'still_active'
                : 'uncertain',
            message: '原生执行尚未确认停下，保留待核',
          );
        }
        await store.commitStopped(assignmentId);
        stoppedRoots.add(current.sessionId);
        if (verifiedHandoff != null) stoppedRoots.add(verifiedHandoff);
      }
      if (mirrorStore != null) {
        for (final String rootId in stoppedRoots.toSet()) {
          await mirrorStore!.markBoardStopped(
            rootId,
            title: item.title,
            at: now,
          );
        }
      }
      PartnerDomainEventBus.shared.emit(
        WorklineUpdatedEvent(
          assignmentId: assignmentId,
          activity: 'idle',
          stopState: 'stopped',
          occurredAt: now,
        ),
      );
    } else if (canonicalRootId != null && canonicalRootId.isNotEmpty) {
      await cancelActiveChildrenFirst();
      if (remoteSessionCanceler == null) {
        return const MissionActionResult(
          ok: false,
          outcome: 'stop_failed',
          message: '当前连接无法发送停止指令',
        );
      }
      try {
        await remoteSessionCanceler!(canonicalRootId);
      } catch (error) {
        AppLogger.instance.w(
          '停止电脑端会话失败 session=$canonicalRootId type=${error.runtimeType}',
          tag: LogTag.worker,
        );
        return const MissionActionResult(
          ok: false,
          outcome: 'stop_failed',
          message: '停止指令未能送达电脑端，请确认连接状态',
        );
      }
      final ActionKey action = ActionKey(sessionId: canonicalRootId);
      LookupResult truth = await lookupStopScope(execution, action);
      final List<String> boundChildren = <String>[
        for (final String id in truth.verifiedActiveChildSessionIds.toSet())
          if (id.trim().isNotEmpty &&
              id.trim() != canonicalRootId &&
              id.trim() != rootSessionId?.trim())
            id.trim(),
      ];
      if (!truth.provenStopped &&
          truth.verdict == LookupVerdict.stillActive &&
          boundChildren.isNotEmpty) {
        for (final String childId in boundChildren) {
          try {
            await remoteSessionCanceler!(childId);
          } catch (error) {
            AppLogger.instance.w(
              '级联停止已绑定子会话失败 session=$childId type=${error.runtimeType}',
              tag: LogTag.worker,
            );
          }
        }
        truth = await lookupStopScope(execution, action);
      }
      if (!truth.provenStopped) {
        return MissionActionResult(
          ok: false,
          outcome: truth.verdict == LookupVerdict.stillActive
              ? 'still_active'
              : 'uncertain',
          message: truth.verdict == LookupVerdict.stillActive
              ? '电脑端回合、队列、工具或子会话仍在运行'
              : '无法确认电脑端已经停下，保留待核',
        );
      }
      if (mirrorStore != null) {
        await mirrorStore!.markBoardStopped(
          canonicalRootId,
          title: item.title,
          at: now,
        );
        if (rootSessionId != null &&
            rootSessionId.trim().isNotEmpty &&
            rootSessionId.trim() != canonicalRootId) {
          await mirrorStore!.markBoardStopped(
            rootSessionId.trim(),
            title: item.title,
            at: now,
          );
        }
        await markChildrenStopped();
      }
    } else {
      return const MissionActionResult(
        ok: false,
        outcome: 'unsupported',
        message: '缺少可停止的任务标识',
      );
    }

    return _applyAckAction(
      item,
      action: MissionAckAction.stop,
      outcome: 'stopped',
      resolvedRootId: canonicalRootId,
      receiptSummary: '我在看板上停止了「${item.title}」',
      extraMeta: <String, Object?>{
        'missionAction': 'stop',
        'missionId': item.id,
      },
    );
  }
}
