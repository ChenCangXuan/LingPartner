/// 掌控看板直操控制动作：确认验收、打回重做、隐藏切换、级联停止与直接结项。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:drift/drift.dart' show BooleanExpressionOperators, Value;
import 'package:dsh_client/dsh_client.dart'
    show DshCarrierRefusedException, DshHttpException, DshRemoteException;

import '../../core/events/partner_domain_event_bus.dart';
import '../../core/logging/app_logger.dart';
import '../../data/db/databases.dart';
import '../../data/db/host_session_mirror_store.dart';
import '../../data/db/worker_assignment_store.dart';
import '../../remote/host_ask_bridge.dart' show HostAskEntry;
import '../../router/tools/domain_ports.dart' show AssignmentPort;
import '../../ui/partner/partner_context_anchor.dart' show PartnerContextAnchor;
import '../models/workpad_proof_models.dart';
import '../report_tool.dart' show ReportState;
import '../assignment_request_claim.dart';
import '../bound_action_dispatcher.dart';
import '../delivery_selector.dart'
    show DeliveryOutcome, DeliveryPlacement, DeliveryReceiptResolver;
import '../execution_port.dart';
import '../work_legacy_linkage.dart';
import 'mission_ack_sync.dart';
import 'mission_board_models.dart';

part 'mission_board_receipts.dart';
part 'mission_board_bound_review.dart';
part 'mission_board_submission.dart';
part 'mission_board_stop_actions.dart';

/// 看板直操动作执行协作者。
class MissionBoardActions {
  MissionBoardActions({
    required this.partnerDb,
    required this.taskDb,
    required this.clock,
    required this.assignmentStore,
    required this.mirrorStore,
    required this.resolveAssignmentPort,
    required this.remotePromptSender,
    this.fastTrackPromptSender,
    this.bindPromptSource,
    required this.remoteSessionCanceler,
    required this.activePersonaKey,
    required this.completeLinkedTask,
    required this.recordActionReceipt,
    this.execution,
    this.ackCoordinator,
    this.legacyWorkLinkage,
    this.pendingAsksProvider,
    this.boundDispatcher,
  });

  final PartnerDatabase? partnerDb;
  final TaskDatabase? taskDb;
  final DateTime Function() clock;
  final WorkerAssignmentStore? assignmentStore;
  final HostSessionMirrorStore? mirrorStore;
  final AssignmentPort? Function()? resolveAssignmentPort;
  final Future<void> Function(String sessionId, String text)?
  remotePromptSender;
  final Future<void> Function(
    String sessionId,
    String text, {
    required String requestId,
  })?
  fastTrackPromptSender;
  final bool Function() Function(String? host)? bindPromptSource;
  final Future<void> Function(String sessionId)? remoteSessionCanceler;
  final String Function() activePersonaKey;
  final Future<bool> Function(
    TaskDatabase taskDb,
    String taskId, {
    required String sourceId,
    DateTime? at,
  })
  completeLinkedTask;
  final Future<bool> Function({
    required String summary,
    PartnerContextAnchor? anchor,
    Map<String, Object?>? extraMeta,
  })
  recordActionReceipt;
  final MissionControlSyncCoordinator? ackCoordinator;
  final LegacyWorkLinkage? legacyWorkLinkage;
  final List<HostAskEntry> Function()? pendingAsksProvider;
  final ExecutionPort? execution;
  final BoundActionDispatcher? boundDispatcher;

  MissionControlSyncCoordinator get _acks =>
      ackCoordinator ?? MissionControlSyncCoordinator.shared;

  /// 确认验收通过：置 `approved`、若绑定 `linkedTaskId` 联动勾销清单任务、并写零 Token 回执。
  Future<MissionActionResult> approveMission(RootMissionItem item) =>
      _approveMission(item);

  /// 发送前登记。返回成功只表示收到提交回执，不能据此判断已经开工。
  Future<MissionActionResult> sendFastTrackInstruction(
    RootMissionItem item,
    String instruction, {
    bool isRetry = false,
  }) async {
    final String clean = instruction.trim();
    if (clean.isEmpty) {
      return const MissionActionResult(
        ok: false,
        outcome: 'bad_argument',
        message: '请先填写修改意见或下一步指令',
      );
    }

    const unavailable = MissionActionResult(
      ok: false,
      outcome: 'unsupported',
      message: '没有可用的发送方式，原指令未发送',
    );
    const uncertain = MissionActionResult(
      ok: false,
      outcome: 'accept-uncertain',
      message: '未确认指令送达，请保留原文，核对后再继续',
    );
    final persona = activePersonaKey();
    final validRemote = bindPromptSource?.call(item.hostId);
    final assignmentId = item.assignmentId?.trim() ?? '';
    final hasAssignment = assignmentId.isNotEmpty;
    final rawRoot = item.canonicalTargetSessionId ?? item.rootSessionId;
    Future<MissionActionResult> deliver() async {
      if (persona != activePersonaKey()) return unavailable;
      final canonicalRootId =
          (rawRoot != null && rawRoot.trim().isNotEmpty && mirrorStore != null)
          ? await mirrorStore!.resolveCanonicalLatestRoot(rawRoot.trim())
          : rawRoot?.trim();
      if (persona != activePersonaKey()) return unavailable;
      if (isRetry) {
        final db = partnerDb;
        if (db == null) {
          return const MissionActionResult(
            ok: false,
            outcome: 'accept-uncertain',
            message: '无法核对原请求，未再次发送',
          );
        }
        final unresolved = await _unresolvedOriginal(
          db,
          persona: persona,
          host: item.hostId,
          assignment: hasAssignment ? assignmentId : null,
          session: canonicalRootId ?? rawRoot?.trim() ?? '',
          includeDeliveries: true,
        );
        if (unresolved != null) {
          return const MissionActionResult(
            ok: false,
            outcome: 'accept-uncertain',
            message: '原请求尚未确认，请先核对原请求，未再次发送',
          );
        }
        if (hasAssignment && assignmentStore != null) {
          final live = await assignmentStore!.findById(assignmentId);
          if (live == null || live.personaKey != persona) return unavailable;
          if (live.reviewState != item.reviewState.wireValue ||
              live.reopenCount != item.reopenCount ||
              live.dispatchFailureCode != item.dispatchFailureCode) {
            return const MissionActionResult(
              ok: false,
              outcome: 'stale_mission',
              message: '任务已有新变化，请先查看最新状态，未再次发送',
            );
          }
        }
        if (persona != activePersonaKey()) return unavailable;
      }
      var requestId = _newRemoteUserRequestId();
      final remote =
          fastTrackPromptSender != null || remotePromptSender != null;
      if (hasAssignment &&
          (!item.isRemote ||
              !remote ||
              canonicalRootId == null ||
              canonicalRootId.isEmpty)) {
        final port = resolveAssignmentPort?.call();
        if (port == null) return unavailable;
        final res = await port.reviewAssignment(
          assignmentId: assignmentId,
          decision: 'rework',
          feedback: clean,
        );
        final outcome = (res['outcome'] as String?) ?? '';
        final nested = res['delivery'];
        if (outcome != 'rework_requested') {
          return MissionActionResult(
            ok: false,
            outcome: outcome.isEmpty ? 'rework_failed' : outcome,
            message: res['message'] as String?,
          );
        }
        if (nested is! Map<String, Object?> ||
            !DeliveryReceiptResolver.accepted(nested) ||
            activePersonaKey() != persona) {
          return uncertain;
        }
        requestId = (nested['requestId'] as String?) ?? requestId;
      } else {
        if (!item.isRemote ||
            !remote ||
            canonicalRootId == null ||
            canonicalRootId.isEmpty ||
            rawRoot == null) {
          return unavailable;
        }
        final failure = await _submitRemote(
          session: canonicalRootId,
          origin: rawRoot,
          persona: persona,
          host: item.hostId,
          assignment: hasAssignment ? assignmentId : null,
          requestId: requestId,
          text: clean,
          validRemote: validRemote,
          isRetry: isRetry,
        );
        if (failure != null) return failure;
      }
      if (!hasAssignment && canonicalRootId == null) {
        return unavailable;
      }

      return _applyAckAction(
        item,
        action: isRetry ? MissionAckAction.retry : MissionAckAction.followup,
        outcome: 'rework_requested',
        resolvedRootId: canonicalRootId,
        message: canonicalRootId,
        receiptSummary: isRetry
            ? '我在看板上重试了「${item.title}」'
            : '我在看板上给「${item.title}」发了后续指令：$clean',
        extraMeta: <String, Object?>{
          'missionAction': isRetry ? 'retry' : 'followup',
          'missionId': item.id,
          'requestId': requestId,
          'canonicalSessionId': ?canonicalRootId,
        },
      );
    }

    if (!isRetry) return deliver();
    return _serializeRetry((
      persona,
      item.hostId?.trim() ?? '',
      assignmentId,
      rawRoot?.trim() ?? '',
    ), deliver);
  }

  /// 兼容旧调用点：等价委托至 [sendFastTrackInstruction]。
  Future<MissionActionResult> reworkMission(
    RootMissionItem item,
    String feedback,
  ) => sendFastTrackInstruction(item, feedback);

  /// 出错卡「我知道了」：推进水位线忽略当前报错、清理旧提醒并下板。
  Future<MissionActionResult> acknowledgeFailedMission(RootMissionItem item) =>
      _applyAckAction(
        item,
        action: MissionAckAction.dismissError,
        outcome: 'error_dismissed',
        receiptSummary: '我在看板上确认知晓了「${item.title}」的出错状态',
        extraMeta: <String, Object?>{
          'missionAction': 'dismiss_error',
          'missionId': item.id,
        },
      );

  /// 只提交一条重试请求；是否已经开工由后续工作状态确认。
  Future<MissionActionResult> retryFailedMission(RootMissionItem item) =>
      sendFastTrackInstruction(item, '请针对刚才的报错排查原因并继续重试完成当前任务。', isRetry: true);

  /// 单卡已读（左滑 / 展开详情时推进水位线）。
  Future<bool> markMissionRead(
    RootMissionItem item, {
    MissionAckOrigin origin = MissionAckOrigin.cockpit,
  }) async {
    final MissionAckApplyResult res = await _acks.applyAck(
      MissionAck(
        rootSessionId: _ackRootKeyOf(item),
        uptoReportSeq: item.latestReportSeq,
        action: MissionAckAction.read,
        origin: origin,
        at: clock(),
        assignmentId: item.assignmentId,
        missionTitle: item.title,
      ),
    );
    return res.applied;
  }

  /// 段尾「全部已读」：批量推进当前可见事项的水位线。
  Future<int> markAllRead(
    List<RootMissionItem> items, {
    MissionAckOrigin origin = MissionAckOrigin.cockpit,
  }) async {
    int count = 0;
    for (final RootMissionItem item in items) {
      if (await markMissionRead(item, origin: origin)) count++;
    }
    return count;
  }

  /// 切换单条根事项是否在掌控主看板隐藏（`muted_on_board`）。
  Future<bool> setMutedOnBoard(RootMissionItem item, bool muted) async {
    final String? assignmentId = item.assignmentId;
    if (assignmentId != null &&
        assignmentId.isNotEmpty &&
        assignmentStore != null) {
      return assignmentStore!.setMutedOnBoard(assignmentId, muted);
    }
    final String? rootSessionId = item.rootSessionId;
    if (rootSessionId != null &&
        rootSessionId.isNotEmpty &&
        mirrorStore != null) {
      return mirrorStore!.setReportMutedOnBoard(
        rootSessionId,
        muted,
        personaKey: activePersonaKey(),
      );
    }
    return false;
  }

  Future<MissionActionResult> stopMission(RootMissionItem item) =>
      _stopMissionScoped(item);

  /// 在掌控看板上直接标记事项已完成并结项下板。
  Future<MissionActionResult> markMissionCompleted(RootMissionItem item) =>
      _markMissionCompleted(item);
}
