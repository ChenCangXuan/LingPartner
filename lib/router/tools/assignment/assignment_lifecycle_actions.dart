/// 派活生命周期动作：停止、一键急停、验收/打回重做与归档（契约 `02` §2.13）。
library;

import 'dart:async';

import '../../../core/logging/app_logger.dart';
import '../../../data/db/databases.dart';
import '../../../data/db/host_session_mirror_store.dart';
import '../../../data/db/worker_assignment_store.dart';
import '../../../remote/host_link.dart';
import '../../../worker/assignment_service.dart';
import '../../../worker/delivery_selector.dart' show DeliveryReceiptResolver;
import '../../../worker/execution_port.dart';
import '../../../worker/lifecycle_ops.dart';
import '../../../worker/local/agent_types.dart' as agent;
import '../../../worker/models/workpad_proof_models.dart';
import '../../../worker/phone/phone_worker_assembly.dart';
import '../../../worker/report_tool.dart';
import '../../../worker/work_legacy_linkage.dart';
import '../domain_ports.dart';
import 'assignment_host_resolver.dart';

part 'assignment_archive.dart';

/// 派活停止、验收与归档动作协作者。
class AssignmentLifecycleActions {
  AssignmentLifecycleActions({
    required this.store,
    required this.sessions,
    required this.clock,
    required this.mirrorStoreOf,
    required this.personaKeyOf,
    required this.sendAssignmentRequest,
    this.abortSignals,
    this.execution,
    this.localExecutorAliveOf,
    this.onLinkedTaskApproved,
    this.onCancelOverdueTimers,
    this.legacyWorkLinkage,
  });

  final WorkerAssignmentStore store;
  final WorkerSessionPort sessions;
  final DateTime Function() clock;
  final HostSessionMirrorStore Function() mirrorStoreOf;
  final String Function() personaKeyOf;
  final Future<DomainRecord> Function({
    required String assignmentId,
    required String text,
    required String intent,
    String? requestId,
  })
  sendAssignmentRequest;
  final Map<String, agent.AbortSignal>? abortSignals;
  final ExecutionPort? execution;
  final bool Function(String assignmentId)? localExecutorAliveOf;
  final Future<bool> Function(String taskId, String assignmentId)?
  onLinkedTaskApproved;
  final void Function()? onCancelOverdueTimers;
  final LegacyWorkLinkage? legacyWorkLinkage;

  ExecutionPort get _execution =>
      execution ??
      (sessions is ExecutionPort
          ? sessions as ExecutionPort
          : const UnverifiedExecutionPort());

  // ---------------------------------------------------------------------------
  // stop_assignment（§2.13.1 六步）
  // ---------------------------------------------------------------------------

  Future<DomainRecord> stopAssignment(String assignmentId) async {
    final WorkerAssignmentRow? row = await store.findById(assignmentId);
    if (row == null) {
      return <String, Object?>{'outcome': 'not-found'};
    }

    final List<WorkerDeliveryRow> deliveries = await store.deliveriesOf(
      assignmentId,
    );
    final bool uncertainDelivery = deliveries.any(
      (WorkerDeliveryRow d) => d.outcome == 'accept-uncertain',
    );

    // 第 1 步：幂等短路。投递结果未知时不得把旧 stopped 当作取消完成。
    if (row.stopState == 'stopped') {
      if (!uncertainDelivery) {
        return <String, Object?>{'outcome': 'already-stopped'};
      }
      return <String, Object?>{
        'outcome': 'uncertain',
        'needsRepair': true,
        'message': '此前有指令结果未知，不能确认已经取消；不得重发',
      };
    }

    // 第 2 步：打副作用标记（任何外部动作之前）。
    for (final WorkerDeliveryRow d in deliveries) {
      await store.markSideEffectStarted(
        assignmentId: assignmentId,
        requestId: d.requestId,
      );
    }

    // 第 3 步：事务关准入（必须是最早的持久化动作）。
    final bool closed = await store.closeAdmission(assignmentId);
    final WorkerAssignmentRow current =
        await store.findById(assignmentId) ?? row;
    if (!closed) {
      if (current.stopState == 'stopped') {
        return <String, Object?>{'outcome': 'already-stopped'};
      }
      if (current.stopState != 'requested') {
        return <String, Object?>{
          'outcome': 'not-running',
          if (current.stopState != 'running') 'stopState': current.stopState,
        };
      }
    }

    // 本地工作线没有 DSH 会话可取消：走「本地中止 + 置停」而不是 wire 六步。
    if (current.kind == 'local') {
      final Map<String, agent.AbortSignal>? signals =
          abortSignals ?? PhoneWorkerRuntime.current?.abortSignals;
      final agent.AbortSignal? signal = signals?[assignmentId];
      signal?.abort();
      final bool stillRegistered =
          localExecutorAliveOf?.call(assignmentId) ??
          PhoneWorkerRuntime.current?.hasExecutor(assignmentId) ??
          false;
      if (stillRegistered) {
        await store.markStopUncertain(assignmentId);
        return <String, Object?>{
          'outcome': 'uncertain',
          'needsRepair': true,
          'message': signal == null
              ? '本机执行器仍在运行，无法确认已经停下'
              : '已请求本机执行器中止，等待退出后再确认停下',
        };
      }
      final bool committedLocal = await store.commitStopped(assignmentId);
      if (committedLocal) {
        await _cancelOverdueTimersIfNoWorking();
      }
      return <String, Object?>{
        'outcome': committedLocal ? 'stopped' : 'cas-failed',
        'stopMode': signal != null ? 'local-aborted' : 'local-state-only',
        if (!committedLocal) 'message': 'CAS 未命中（状态已被别处改动）',
      };
    }

    final String rawHandoff = current.handedOffToSessionId?.trim() ?? '';
    final bool hasSeparateHandoff =
        rawHandoff.isNotEmpty && rawHandoff != current.sessionId;
    final bool handoffOwnershipUnknown =
        hasSeparateHandoff && !await store.ownsHandoffSession(current);
    final String? verifiedHandoffShell =
        hasSeparateHandoff && !handoffOwnershipUnknown ? rawHandoff : null;

    // 前置不可达留下的僵尸工作线从未在电脑端建过会话：直接落 stopped 清理。
    if (current.hostId == null &&
        current.dispatchFailureCode == kDispatchFailureHostUnreachable) {
      if (uncertainDelivery) {
        await store.markStopUncertain(assignmentId);
        return <String, Object?>{
          'outcome': 'uncertain',
          'needsRepair': true,
          'message': '派发回执未知，不能当作已停；不得重发',
        };
      }
      if (handoffOwnershipUnknown) {
        await store.markStopUncertain(assignmentId);
        return <String, Object?>{
          'outcome': 'uncertain',
          'needsRepair': true,
          'message': '交接目标归属无法验证，保留待核；不得取消或当作已停',
        };
      }
      final bool committedLocal = await store.commitStopped(assignmentId);
      AppLogger.instance.i(
        '停止工作线（前置未建会话，直接收口） assignment=$assignmentId '
        'session=${current.sessionId} committed=$committedLocal',
        tag: 'Worker',
      );
      return <String, Object?>{
        'outcome': committedLocal ? 'stopped' : 'cas-failed',
        'stopMode': 'never-dispatched',
        if (!committedLocal) 'message': 'CAS 未命中（状态已被别处改动）',
      };
    }

    // 第 4 步（级联停止）：先并发取消换壳链名下全部活跃派发子会话，再取消根会话，
    // 防止看护器把子会话终止当作异常回报二次唤醒已停下的根会话。
    final HostSessionMirrorStore mirrorStore = mirrorStoreOf();
    final List<String> rootKeys = <String>[
      current.sessionId,
      ?verifiedHandoffShell,
    ];
    final List<HostSessionMirrorRow> dispatchedChildren =
        <HostSessionMirrorRow>[];
    if (!handoffOwnershipUnknown) {
      try {
        final Map<String, List<HostSessionMirrorRow>> byRoot = await mirrorStore
            .childrenByRootIds(rootKeys);
        final Map<String, HostSessionMirrorRow> dedup =
            <String, HostSessionMirrorRow>{};
        for (final List<HostSessionMirrorRow> list in byRoot.values) {
          for (final HostSessionMirrorRow child in list) {
            dedup.putIfAbsent(child.sessionId, () => child);
          }
        }
        dispatchedChildren.addAll(dedup.values);
      } catch (_) {
        // 镜像查询失败不阻断根会话停止。
      }
    }
    final List<HostSessionMirrorRow> activeChildren = dispatchedChildren
        .where((HostSessionMirrorRow c) => c.activity == 'working')
        .toList(growable: false);
    if (activeChildren.isNotEmpty) {
      await Future.wait(<Future<void>>[
        for (final HostSessionMirrorRow child in activeChildren)
          (() async {
            try {
              await sessions.cancel(child.sessionId);
            } catch (error) {
              AppLogger.instance.w(
                '级联停止子会话异常 assignment=$assignmentId child=${child.sessionId} '
                'kind=${assignmentErrorKindOf(error)}',
                tag: 'Worker',
              );
            }
          })(),
      ]);
    }

    // 取消根会话（保留 pending inbox）。wire 用 sessionId。
    //
    // 只取消已核实归属的换壳目标。交接字段撞上别的工作线或查不清归属时，
    // 不把目标及其后代纳入取消，并保留整条停止待核。
    final List<String> shells = <String>[
      current.sessionId,
      ?verifiedHandoffShell,
    ];
    bool remoteSessionGone = false;
    bool everyShellGone = true;
    for (final String shell in shells) {
      try {
        await sessions.cancel(shell);
        everyShellGone = false;
      } catch (error) {
        final String? hostCode = hostErrorCodeOf(error);
        if (hostCode == 'session/not-found' ||
            hostCode == 'subagent/not-found') {
          remoteSessionGone = true;
        } else {
          everyShellGone = false;
          AppLogger.instance.w(
            '停止工作线 cancel 异常 assignment=$assignmentId session=$shell '
            'kind=${assignmentErrorKindOf(error)}',
            tag: 'Worker',
          );
        }
      }
      // 取消失败不算「已停」——非 not-found 继续走到第 5 步的判定。
    }

    // 只有链上每个壳都确认不存在，才能凭「会话已不在」直接收口。
    if (remoteSessionGone && everyShellGone) {
      if (handoffOwnershipUnknown) {
        await store.markStopUncertain(assignmentId);
        return <String, Object?>{
          'outcome': 'uncertain',
          'needsRepair': true,
          'message': '旧壳不存在，但交接目标归属无法验证，保留待核；不得当作已停',
        };
      }
      if (uncertainDelivery) {
        await store.markStopUncertain(assignmentId);
        return <String, Object?>{
          'outcome': 'uncertain',
          'needsRepair': true,
          'message': '会话不存在但原指令回执未知，保留待核，不得重发',
        };
      }
      final bool committedGone = await store.commitStopped(assignmentId);
      AppLogger.instance.i(
        '停止工作线（电脑端会话已不存在，直接收口） assignment=$assignmentId '
        'session=${current.sessionId} committed=$committedGone',
        tag: 'Worker',
      );
      return <String, Object?>{
        'outcome': committedGone ? 'stopped' : 'cas-failed',
        'stopMode': 'remote-not-found',
        if (!committedGone) 'message': 'CAS 未命中（状态已被别处改动）',
      };
    }

    // 第 5 步：等 run 落定（有界）。超时是不确定，不是成功。链上每个壳都要静默。
    bool settled = true;
    for (final String shell in shells) {
      if (await sessions.awaitIdle(
        shell,
        timeout: const Duration(seconds: 30),
      )) {
        continue;
      }
      settled = false;
      break;
    }
    if (!settled) {
      await store.markStopUncertain(assignmentId);
      AppLogger.instance.w(
        '停止工作线未等到静默 assignment=$assignmentId shells=${shells.join(",")} '
        'outcome=uncertain',
        tag: 'Worker',
      );
      return <String, Object?>{
        'outcome': 'uncertain',
        'needsRepair': true,
        'message': '等不到静默：不确定是否已停，已落 needs-repair（不得当成功）',
      };
    }

    final ActionKey action = ActionKey(
      assignmentId: current.id,
      sessionId: current.sessionId,
      handoffSessionId: verifiedHandoffShell,
      requestIds: <String>[
        for (final WorkerDeliveryRow delivery in deliveries) delivery.requestId,
      ],
      hasUncertainDelivery: uncertainDelivery,
    );
    LookupResult truth;
    try {
      truth = await _execution.lookup(action);
    } catch (_) {
      truth = const LookupResult.indeterminate('execution-lookup-failed');
    }
    if (!handoffOwnershipUnknown &&
        truth.verdict == LookupVerdict.stillActive &&
        truth.verifiedActiveChildSessionIds.isNotEmpty) {
      for (final String childId in truth.verifiedActiveChildSessionIds) {
        try {
          await sessions.cancel(childId);
        } catch (_) {}
      }
      try {
        truth = await _execution.lookup(action);
      } catch (_) {
        truth = const LookupResult.indeterminate('execution-lookup-failed');
      }
    }
    if (!truth.provenStopped) {
      await store.markStopUncertain(assignmentId);
      AppLogger.instance.w(
        '停止工作线待核 assignment=$assignmentId session=${current.sessionId} '
        'verdict=${truth.verdict.name} reason=${truth.reason}',
        tag: 'Worker',
      );
      return <String, Object?>{
        'outcome': 'uncertain',
        'needsRepair': true,
        'lookup': truth.toJson(),
        'message': truth.verdict == LookupVerdict.stillActive
            ? '原生回合、队列、工具或子会话仍在运行，尚未停下'
            : '无法证明原生执行已经停下，保留待核；不得重发或重开',
      };
    }

    if (handoffOwnershipUnknown) {
      await store.markStopUncertain(assignmentId);
      AppLogger.instance.w(
        '停止工作线待核 assignment=$assignmentId session=${current.sessionId} '
        'reason=handoff-ownership-unverified',
        tag: 'Worker',
      );
      return <String, Object?>{
        'outcome': 'uncertain',
        'needsRepair': true,
        'message': '交接目标归属无法验证，未取消目标及其后代，保留待核；不得当作已停',
      };
    }

    // 原指令回执未知时，即便原生此刻空闲也不能宣告「已经取消」：那条指令
    // 可能早已外发并生效。核对端口是否自觉按未知处理不由这里保证，所以
    // 这一条必须由停止路径自己守住。
    if (uncertainDelivery) {
      await store.markStopUncertain(assignmentId);
      AppLogger.instance.w(
        '停止工作线待核 assignment=$assignmentId session=${current.sessionId} '
        'reason=delivery-uncertain',
        tag: 'Worker',
      );
      return <String, Object?>{
        'outcome': 'uncertain',
        'needsRepair': true,
        'message': '原指令结果未知，不能确认已经取消；保留待核，不得重发',
      };
    }

    // 第 6 步：CAS 置终态 + 同事务清 key 与 ask。
    final bool committed = await store.commitStopped(assignmentId);
    if (committed) {
      for (final HostSessionMirrorRow child in dispatchedChildren) {
        if (child.activity == 'working' ||
            child.lastStopReason != 'human_abort') {
          try {
            await mirrorStore.markBoardStopped(child.sessionId, at: clock());
          } catch (_) {}
        }
      }
      await _cancelOverdueTimersIfNoWorking();
    }
    AppLogger.instance.i(
      '停止工作线完成 assignment=$assignmentId session=${current.sessionId} '
      'committed=$committed',
      tag: 'Worker',
    );
    return <String, Object?>{
      'outcome': committed ? 'stopped' : 'cas-failed',
      if (!committed) 'message': 'CAS 未命中（状态已被别处改动）',
    };
  }

  Future<void> _cancelOverdueTimersIfNoWorking() async {
    try {
      final bool anyWorking = await store.hasWorkingForPersona(personaKeyOf());
      if (!anyWorking) {
        onCancelOverdueTimers?.call();
      }
    } catch (_) {}
  }

  // ---------------------------------------------------------------------------
  // stop_all_assignments（一键急停全部在途本机与远程工作线 + 清空超时唤醒定时器）
  // ---------------------------------------------------------------------------

  Future<DomainRecord> stopAllAssignments({
    String? reason,
    bool includeLocal = true,
    bool includeRemote = true,
  }) async {
    final List<WorkerAssignmentRow> rows = await store.listForPersona(
      personaKeyOf(),
      includeArchived: false,
    );
    final List<String> stoppedIds = <String>[];
    final List<Map<String, Object?>> failed = <Map<String, Object?>>[];
    for (final WorkerAssignmentRow row in rows) {
      final bool isActive =
          row.stopState == 'running' ||
          row.stopState == 'requested' ||
          row.activity == 'working';
      if (!isActive) continue;
      if (row.kind == 'local' && !includeLocal) continue;
      if (row.kind != 'local' && !includeRemote) continue;
      final DomainRecord result = await stopAssignment(row.id);
      final String outcome = (result['outcome'] as String?) ?? '';
      if (outcome == 'stopped' || outcome == 'already-stopped') {
        stoppedIds.add(row.id);
      } else {
        failed.add(<String, Object?>{
          'assignmentId': row.id,
          'outcome': outcome,
        });
      }
    }
    // 急停后立即清空全部待触发的超时唤醒定时器，避免残留闹钟在停机后继续唤醒。
    onCancelOverdueTimers?.call();
    final String? cleanReason = reason?.trim();
    AppLogger.instance.i(
      '一键急停完成 stopped=${stoppedIds.length} failed=${failed.length} '
      'includeLocal=$includeLocal includeRemote=$includeRemote',
      tag: 'Worker',
    );
    return <String, Object?>{
      'outcome': failed.isEmpty ? 'stopped_all' : 'partial',
      'stoppedIds': stoppedIds,
      'failedIds': failed,
      'stoppedCount': stoppedIds.length,
      'failedCount': failed.length,
      'timersCleared': true,
      if (cleanReason != null && cleanReason.isNotEmpty) 'reason': cleanReason,
    };
  }

  // ---------------------------------------------------------------------------
  // review_assignment（验收通过 / 打回重做）
  // ---------------------------------------------------------------------------

  Future<DomainRecord> reviewAssignment({
    required String assignmentId,
    required String decision,
    String? feedback,
  }) async {
    final WorkerAssignmentRow? row =
        await store.findById(assignmentId) ??
        await store.findBySessionId(assignmentId);
    if (row == null) {
      return <String, Object?>{
        'outcome': 'not-found',
        'assignmentId': assignmentId,
      };
    }
    final String normalized = decision.trim().toLowerCase();
    if (normalized == 'approve') {
      final guarded = await legacyWorkLinkage?.closeIfBound(
        assignmentId: row.id,
        persona: personaKeyOf(),
      );
      if (guarded != null) {
        if (!guarded.ok) {
          return <String, Object?>{
            'outcome': guarded.outcome,
            'assignmentId': row.id,
            'sessionId': row.sessionId,
            'reviewState': row.reviewState,
            if (guarded.reason != null) 'reason': guarded.reason,
            if (guarded.message != null) 'message': guarded.message,
            'linkedTaskUpdated': guarded.linkedTaskUpdated,
          };
        }
        if (!guarded.reviewWritten) {
          return <String, Object?>{
            'outcome': 'review-write-failed',
            'assignmentId': row.id,
            'sessionId': row.sessionId,
            'reviewState': row.reviewState,
            'message': guarded.message ?? '派工记录验收状态写入失败，请重试',
            'linkedTaskUpdated': guarded.linkedTaskUpdated,
          };
        }
        await _cancelOverdueTimersIfNoWorking();
        return <String, Object?>{
          'outcome': 'approved',
          'assignmentId': row.id,
          'sessionId': row.sessionId,
          'reviewState': MissionReviewState.approved.wireValue,
          if (guarded.linkedTaskId != null)
            'linkedTaskId': guarded.linkedTaskId,
          'linkedTaskUpdated': guarded.linkedTaskUpdated,
        };
      }
      await store.setReviewState(row.id, MissionReviewState.approved);
      await _cancelOverdueTimersIfNoWorking();
      final String? linkedTaskId = row.linkedTaskId?.trim();
      bool linkedTaskUpdated = false;
      if (linkedTaskId != null &&
          linkedTaskId.isNotEmpty &&
          onLinkedTaskApproved != null) {
        try {
          linkedTaskUpdated = await onLinkedTaskApproved!(linkedTaskId, row.id);
        } catch (error) {
          AppLogger.instance.w(
            '验收通过联动关联任务失败 assignment=${row.id} task=$linkedTaskId '
            'type=${error.runtimeType}',
            tag: 'Worker',
          );
        }
      }
      return <String, Object?>{
        'outcome': 'approved',
        'assignmentId': row.id,
        'sessionId': row.sessionId,
        'reviewState': MissionReviewState.approved.wireValue,
        if (linkedTaskId != null && linkedTaskId.isNotEmpty)
          'linkedTaskId': linkedTaskId,
        'linkedTaskUpdated': linkedTaskUpdated,
      };
    }
    if (normalized == 'rework' || normalized == 'reject') {
      final String trimmedFeedback = (feedback ?? '').trim();
      if (trimmedFeedback.isEmpty) {
        return <String, Object?>{
          'outcome': 'bad_argument',
          'message': '打回重做必须附带修改意见 feedback',
        };
      }
      final bool isTerminalRow =
          row.stopState == 'stopped' ||
          row.activity != 'working' ||
          (ReportState.tryParse(row.latestReportState)?.isTerminal ?? false);
      final DomainRecord delivery = await sendAssignmentRequest(
        assignmentId: row.id,
        text: '【验收打回重做】\n$trimmedFeedback',
        intent: 'next_turn',
      );
      if (!DeliveryReceiptResolver.accepted(delivery)) {
        return <String, Object?>{
          'outcome': delivery['outcome'] ?? 'not-delivered',
          'assignmentId': row.id,
          'sessionId': row.sessionId,
          'reviewState': row.reviewState,
          'delivery': delivery,
          'retryable': false,
          'message': delivery['message'] ?? delivery['note'] ?? '尚未确认对方收到修改意见',
        };
      }
      // 回执不能抹掉在途中收到的新报告、撤回或其他验收结果。
      final refreshed = await store.db.transaction(() async {
        final live = await store.findById(row.id);
        if (live == null ||
            personaKeyOf() != row.personaKey ||
            live.personaKey != row.personaKey ||
            live.sessionId != row.sessionId ||
            live.hostId != row.hostId ||
            live.createdAt != row.createdAt ||
            live.archivedAt != null ||
            live.reviewState != row.reviewState ||
            live.latestReportState !=
                (isTerminalRow ? null : row.latestReportState) ||
            live.latestReportAt != row.latestReportAt ||
            live.stopState != 'running' ||
            live.reopenCount != row.reopenCount + (isTerminalRow ? 1 : 0)) {
          return null;
        }
        final saved = await store.setReviewState(
          row.id,
          MissionReviewState.reworkRequested,
          incrementReopen: !isTerminalRow,
        );
        return saved ? await store.findById(row.id) : null;
      });
      if (refreshed == null) {
        return <String, Object?>{
          'outcome': 'state-changed',
          'delivery': delivery,
          'retryable': false,
          'message': '任务已有新变化，请先查看最新进度，勿重复发送。',
        };
      }
      return <String, Object?>{
        'outcome': 'rework_requested',
        'assignmentId': row.id,
        'sessionId': row.sessionId,
        'reviewState': MissionReviewState.reworkRequested.wireValue,
        'reopenCount': refreshed.reopenCount,
        'delivery': delivery,
      };
    }
    return <String, Object?>{
      'outcome': 'bad_argument',
      'message': '未知验收决策：$decision（仅支持 approve | rework）',
    };
  }

  // ---------------------------------------------------------------------------
  // archive_assignment（§2.13.3 六步）
  // ---------------------------------------------------------------------------

  Future<DomainRecord> archiveAssignment(String assignmentId) =>
      _archiveAssignment(assignmentId);
}
