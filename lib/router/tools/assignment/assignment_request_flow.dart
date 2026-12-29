/// 派活消息投递、终态原地重开/回滚与目标判活流程（契约 `02` §2.8）。
library;

import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:uuid/uuid.dart';

import '../../../core/logging/app_logger.dart';
import '../../../data/db/databases.dart';
import '../../../data/db/worker_assignment_store.dart';
import '../../../remote/host_link.dart';
import '../../../services/file_library/chat_attachment_service.dart'
    show PendingWorkspaceFile;
import '../../../worker/bound_action_dispatcher.dart';
import '../../../worker/assignment_service.dart';
import '../../../worker/assignment_request_claim.dart';
import '../../../worker/delivery_selector.dart';
import '../../../worker/dsh_session_port.dart';
import '../../../worker/report_tool.dart';
import '../assignment_tools.dart'
    show
        SubmittedWorkspaceFiles,
        currentAssignmentCommitCancellation,
        currentSubmittedWorkspaceFiles;
import '../domain_ports.dart';
import 'assignment_create_flow.dart';
import 'assignment_host_resolver.dart';
import 'assignment_not_found.dart';

part 'assignment_request_intent.dart';
part 'assignment_request_materials.dart';
part 'assignment_request_receipt.dart';
part 'assignment_request_bound.dart';

/// `send_assignment_request` 执行协作者。
class AssignmentRequestFlow {
  AssignmentRequestFlow({
    required this.store,
    required this.service,
    required this.sessions,
    required this.clock,
    required this.isRemoteAvailableOf,
    required this.createFlow,
    required this.rpcPrefix,
    required this.personaKeyOf,
    this.sessionRunningProbe,
    this.localExecutorAliveOf,
    this.queuePendingInstruction,
    this.boundDispatcher,
    this.nativeSourceOf,
  });

  final WorkerAssignmentStore store;
  final AssignmentService service;
  final WorkerSessionPort sessions;
  final DateTime Function() clock;
  final bool Function() isRemoteAvailableOf;
  final AssignmentCreateFlow createFlow;
  final String rpcPrefix;

  /// 当前人格键：拒投候选只在本人格内找（跨人格等于泄露他人工作线存在性）。
  final String Function() personaKeyOf;

  final bool? Function(String sessionId)? sessionRunningProbe;

  /// 本机工作线的**进程内判活**口：这个 `assignmentId` 此刻有没有执行器在跑。
  ///
  /// 生产由 `PhoneWorkerRuntime.current?.hasExecutor` 注入；为空时按「没在跑」
  /// 处理——本机线没有宿主会话可问，查不到就只能是没在跑，不能默认「也许在跑」
  /// 然后回一条「已排进下一轮」（裁定「判活看进程内登记」）。
  final bool Function(String assignmentId)? localExecutorAliveOf;

  /// 记下没投出去的消息（生产由 `PhoneWorkerRuntime.queuePendingInstruction`
  /// 注入；为空即只记投递行、不暂存正文——那是测试或降级装配，不算静默丢消息，
  /// 因为投递行已如实写了 `not-delivered`）。
  final void Function(String assignmentId, String text)?
  queuePendingInstruction;

  /// 统一发送器：装配后所有发送点共用它登记唯一动作与回执。
  final BoundActionDispatcher? boundDispatcher;

  /// 原生手开等无工作线来源的发送身份（由宿主装配注入）。
  final String Function()? nativeSourceOf;

  /// `send_assignment_request`（契约 `02` §2.8）。
  Future<DomainRecord> sendAssignmentRequest({
    required String assignmentId,
    required String text,
    required String intent,
    String? requestId,
  }) async {
    final RequestIntent? parsed = parseAssignmentIntent(intent);
    if (parsed == null) {
      return <String, Object?>{'outcome': 'bad-intent', 'retryable': false};
    }

    final materials = _FollowupMaterials(this);
    // 既支持工作线 id（`wa-...`），也支持通过工作线 sessionId 反查，或直接传
    // 电脑端已有会话的 sessionId（`list_all_sessions` 查出的会话，无工作线行）。
    final WorkerAssignmentRow? row =
        await store.findById(assignmentId) ??
        await store.findBySessionId(assignmentId);
    final bool directSession = row == null;
    final String effectiveAssignmentId = row?.id ?? assignmentId;
    final String targetSessionId = row?.sessionId ?? assignmentId;

    // wire 上的请求 id 必须锁定为 dshp:partner:<assignmentId>: 前缀：供宿主
    // concurrency_guard 识别伙伴追问，彻底杜绝外部裸 requestId 逃逸。
    final String requiredPrefix = '$rpcPrefix$effectiveAssignmentId:';
    final String? trimmedIncoming = requestId?.trim();
    final String rid =
        (trimmedIncoming != null &&
            trimmedIncoming.startsWith(requiredPrefix) &&
            trimmedIncoming.length > requiredPrefix.length)
        ? trimmedIncoming
        : '$requiredPrefix${const Uuid().v4()}';
    if (trimmedIncoming != null &&
        trimmedIncoming.startsWith(rpcPrefix) &&
        trimmedIncoming != rid) {
      return materials.changed(trimmedIncoming);
    }
    final BoundActionDispatcher? dispatcher = boundDispatcher;

    // 工作线编号未命中即拒绝，绝不当会话编号直投（裁定 2026-12-12）。
    // 判据与回执构造在 `assignment_not_found.dart`（含「为什么只认 wa- 前缀」）。
    if (directSession && looksLikeWorklineId(assignmentId)) {
      AppLogger.instance.w(
        '派活消息拒投（工作线编号未命中账本） wanted=${assignmentId.trim()} req=$rid',
        tag: 'Worker',
      );
      return buildAssignmentNotFoundRecord(
        store: store,
        personaKey: personaKeyOf(),
        wanted: assignmentId.trim(),
        requestId: rid,
      );
    }

    // 前置不可达留下的僵尸工作线从未在电脑端建过会话：直接明确拒绝并指路清理重派，
    // 不再向不存在的 sessionId 盲投并吐出误导性的 accept-uncertain。
    if (row != null &&
        row.kind == 'remote' &&
        row.hostId == null &&
        row.dispatchFailureCode == kDispatchFailureHostUnreachable) {
      AppLogger.instance.w(
        '派活消息拒投（前置未建会话） assignment=$effectiveAssignmentId '
        'session=$targetSessionId req=$rid code=${row.dispatchFailureCode}',
        tag: 'Worker',
      );
      return <String, Object?>{
        'outcome': 'session-not-found',
        'retryable': false,
        'dispatchFailureCode': row.dispatchFailureCode,
        'sessionId': targetSessionId,
        'message': '该工作线此前因电脑端未连接从未在电脑上建起会话；请先调用 stop_assignment 清理它，再重新 create_assignment 派活',
        'requestId': rid,
      };
    }

    if (row?.kind != 'local' && !isRemoteAvailableOf()) {
      AppLogger.instance.w(
        '直发电脑会话拒投（未连宿主） session=$targetSessionId req=$rid',
        tag: 'Worker',
      );
      return <String, Object?>{
        'outcome': 'host-unreachable',
        'retryable': false,
        if (directSession) 'directSession': true,
        'sessionId': targetSessionId,
        'message': '电脑端未连接，无法向该会话投递消息',
        'requestId': rid,
      };
    }

    if (row != null) {
      final List<WorkerDeliveryRow> prior = await store.deliveriesOf(row.id);
      final bool hasUncertain = prior.any(
        (WorkerDeliveryRow d) =>
            d.outcome == DeliveryOutcome.acceptUncertain.wire,
      );
      if (hasUncertain) {
        // 同号重投仍要认出「这条已经发过」：否则重发会先占掉请求号再返回
        // 未确认，调用方分不清是重复还是新指令。
        final bool sameRequest = prior.any(
          (WorkerDeliveryRow d) => d.requestId == rid,
        );
        return <String, Object?>{
          'outcome': 'delivery-uncertain',
          'retryable': false,
          if (sameRequest) 'duplicate': true,
          'sessionId': targetSessionId,
          'requestId': rid,
          'message': '此前有一条指令结果未知，先核对原请求，不能重发、重开或另发新指令。',
        };
      }
    }

    // 终态原地重开判定：对 completed / failed / stopped 的既有工作线发消息时
    // 自动原地重开续办并递增 reopenCount，同时清空 latestReportState 让新终态可落账。
    final bool isTerminalRow =
        row != null &&
        (row.stopState == 'stopped' ||
            row.activity != 'working' ||
            (ReportState.tryParse(row.latestReportState)?.isTerminal ?? false));

    if (!materials.allows(row)) {
      return materials.files.isEmpty
          ? materials.changed(rid)
          : materials.refused(rid);
    }
    final send = _Submission(
      this,
      row,
      materials,
      targetSessionId,
      rid,
      parsed,
    );
    final refused = await send.reserve();
    if (refused != null) return refused;
    if (row != null && row.kind == 'local') {
      // 本机线**没有注入通道**：既打不进正在跑的 turn，也没有宿主会话可接
      // `session/prompt`。所以除了「终态原地重开」这一条（它真的会把消息当首轮
      // 指令跑起来），其余一律如实报「未投出」，不返回 `queued-next-turn`，
      // 也不交给 `DeliverySelector` 走 `startNewTurn`（契约 `02` §2.8、§2.10.4）。
      if (isTerminalRow) {
        if (!await send.prepare(DeliveryMode.queue, reopen: true)) {
          await send.withoutPrompt();
          return materials.changed(rid);
        }
        final nextReopenCount = row.reopenCount + 1;
        final started = Completer<bool>();
        unawaited(
          createFlow
              .runLocalLater(
                canStart: send.maySend,
                onExecutorRegistered: () => started.complete(true),
                outcome: AssignmentOutcome(
                  outcome: 'reused',
                  assignmentId: row.id,
                  sessionId: row.sessionId,
                  title: row.title,
                  description: row.description,
                  activity: 'working',
                  modelRequested: row.modelRequested,
                  effortRequested: row.effortRequested,
                ),
                title: row.title,
                description: row.description,
                instructions: text,
                model: row.modelRequested,
                effort: row.effortRequested,
                submittedFollowupFiles: materials.files,
              )
              .whenComplete(() {
                if (!started.isCompleted) started.complete(false);
              }),
        );
        if (!await started.future) {
          await send.finish(
            DeliveryOutcome.notDelivered,
            reason: 'not-started',
          );
          await send.withoutPrompt();
          return materials.changed(rid);
        }
        if (!await send.finish(DeliveryOutcome.startedNewTurn) ||
            !send.current) {
          return send.unknown;
        }
        AppLogger.instance.i(
          '本地工作线原地重开续办 assignment=$effectiveAssignmentId '
          'reopenCount=$nextReopenCount req=$rid',
          tag: 'Worker',
        );
        return <String, Object?>{
          'outcome': DeliveryOutcome.startedNewTurn.wire,
          'delivery': DeliveryMode.queue.wire,
          'targetRunning': false,
          'verified': true,
          'livenessSource': 'runtime',
          'reopened': true,
          'reopenCount': nextReopenCount,
          'kind': 'local',
          'sessionId': targetSessionId,
          'requestId': rid,
        };
      }
      // 判活看**进程内登记**（裁定「判活看进程内登记」）：登记在表里就是本进程
      // 正在跑它，进程被杀后必然为空。`livenessSource` 如实写 `runtime`——
      // 这个结论来自进程内登记，不是库里的 `activity`。
      final bool alive =
          localExecutorAliveOf?.call(effectiveAssignmentId) ?? false;
      if (!await send.prepare(
            DeliveryMode.queue,
            reopen: false,
            localPending: true,
          ) ||
          !send.current) {
        return materials.changed(rid);
      }
      // 旧暂存只支持正文，带附件的指令不能在下次重开时被当作纯文字执行。
      if (materials.files.isEmpty) {
        queuePendingInstruction?.call(effectiveAssignmentId, text);
      }
      AppLogger.instance.i(
        '本机工作线未投出 assignment=$effectiveAssignmentId req=$rid '
        'alive=$alive',
        tag: 'Worker',
      );
      final String notDeliveredReason = alive
          ? '本机工作线正在跑，但它没有接收中途消息的通道'
          : '本机工作线当前没有在跑的执行器（进程被杀或已停下）';
      return <String, Object?>{
        'outcome': DeliveryOutcome.notDelivered.wire,
        'delivery': DeliveryMode.queue.wire,
        'targetRunning': alive,
        // 本机线没有宿主会话，也就没有可读的投影：落点未由投影核实。
        'verified': false,
        'livenessSource': 'runtime',
        'kind': 'local',
        'sessionId': targetSessionId,
        'requestId': rid,
        'note': '没投出去：$notDeliveredReason',
        'message': alive
            ? '这条消息没有投出去：本机工作线正在跑，但它没有接收中途消息的通道；'
                  '等它这一轮结束、工作线重开后重新发送'
            : '这条消息没有投出去：本机工作线当前没有在跑的执行器（进程被杀或已停下）；'
                  '重开这条工作线后重新发送',
      };
    }

    final uploaded = await materials.upload(targetSessionId, row);
    if (uploaded == null) {
      await send.withoutPrompt();
      return materials.allows(row)
          ? materials.refused(rid)
          : materials.changed(rid);
    }
    if (!materials.allows(row)) {
      await send.withoutPrompt();
      return materials.changed(rid);
    }
    // 判活只决定请求方式，不能替代发送后的实际回执。
    final ({bool running, String source}) liveness = isTerminalRow
        ? (running: false, source: 'reopen')
        : await _resolveRunning(targetSessionId, row);
    final DeliveryDecision decision = DeliverySelector.select(
      intent: parsed,
      targetRunning: liveness.running,
    );
    final bool reopened = isTerminalRow;
    final int? reopenCount = row == null || !reopened ? null : row.reopenCount + 1;
    final String effectiveText = uploaded.isEmpty
        ? text
        : FirstMessageComposer.withUploadedAttachments(
            instructions: text,
            uploaded: uploaded,
          );
    if (dispatcher != null) {
      return _sendBound(
        dispatcher: dispatcher,
        send: send,
        materials: materials,
        row: row,
        uploaded: uploaded,
        decision: decision,
        liveness: liveness,
        parsed: parsed,
        isTerminalRow: isTerminalRow,
        reopened: reopened,
        reopenCount: reopenCount,
        targetSessionId: targetSessionId,
        effectiveAssignmentId: effectiveAssignmentId,
        rid: rid,
        directSession: directSession,
        effectiveText: effectiveText,
      );
    }
    // 回执口径：发送后读一次投影，按「这条消息实际落在哪」分档，不按意图、
    // 也不按判活推断（见 [_verifyPlacement]）。
    final Stopwatch sw = Stopwatch()..start();
    if (!await send.prepare(decision.mode, reopen: isTerminalRow)) {
      await send.withoutPrompt();
      return materials.changed(rid);
    }
    try {
      if (!await send.maySend() || !send.current) {
        await send.finish(
          DeliveryOutcome.notDelivered,
          reason: 'source-changed',
        );
        return materials.changed(rid);
      }
      await sessions.prompt(
        targetSessionId,
        effectiveText,
        requestId: rid,
        mode: decision.mode,
      );
      if (!await send.maySend() || !send.current) return send.unknown;
      final DeliveryReceipt receipt = await _verifyPlacement(
        sessionId: targetSessionId,
        requestId: rid,
        intent: parsed,
        decision: decision,
      );
      sw.stop();
      final bool finished = await send.finish(
        receipt.outcome,
        degraded: receipt.degraded,
      );
      if (finished &&
          send.current &&
          row != null &&
          receipt.outcome == DeliveryOutcome.acceptUncertain) {
        await store.freezeForStopVerification(effectiveAssignmentId);
      }
      if (!send.current || !finished || !send.current) {
        return send.unknown;
      }
      AppLogger.instance.i(
        '派活消息回执 assignment=$effectiveAssignmentId session=$targetSessionId '
        'direct=$directSession reopened=$reopened intent=${parsed.wire} '
        'mode=${decision.mode.wire} outcome=${receipt.outcome.wire} '
        'verified=${receipt.verified} degraded=${receipt.degraded} '
        'live=${liveness.source} req=$rid ms=${sw.elapsedMilliseconds}',
        tag: 'Worker',
      );
      return <String, Object?>{
        ...receipt.toJson(),
        'livenessSource': liveness.source,
        if (reopened) 'reopened': true,
        'reopenCount': ?reopenCount,
        if (directSession) 'directSession': true,
        if (uploaded.isNotEmpty)
          'uploadedAttachments': <Map<String, Object?>>[
            for (final ({String name, String path, int bytes}) u in uploaded)
              <String, Object?>{
                'name': u.name,
                'path': u.path,
                'bytes': u.bytes,
              },
          ],
        'sessionId': targetSessionId,
        'requestId': rid,
      };
    } catch (error) {
      sw.stop();
      final String kind = assignmentErrorKindOf(error);
      final String? hostCode = hostErrorCodeOf(error);
      final bool sessionNotFound =
          hostCode == 'session/not-found' || hostCode == 'subagent/not-found';
      if (!send.current) return send.unknown;
      AppLogger.instance.w(
        '派活消息投递失败 assignment=$effectiveAssignmentId session=$targetSessionId '
        'direct=$directSession intent=${parsed.wire} mode=${decision.mode.wire} '
        'req=$rid ms=${sw.elapsedMilliseconds} kind=$kind '
        'hostCode=${hostCode ?? 'unknown'} '
        'mapped=${sessionNotFound ? 'session-not-found' : 'accept-uncertain'}',
        tag: 'Worker',
      );
      if (sessionNotFound) {
        if (!await send.finish(DeliveryOutcome.notDelivered, reason: kind)) {
          return send.unknown;
        }
        return <String, Object?>{
          'outcome': 'session-not-found',
          'retryable': false,
          'hostCode': hostCode,
          'sessionId': targetSessionId,
          if (directSession) 'directSession': true,
          'message': directSession ? '电脑端找不到该会话，请先用 list_all_sessions 确认会话 id' : '电脑端不存在该工作线对应的会话（可能此前未送达或已被删除），请先调用 stop_assignment 清理再重新 create_assignment',
          'requestId': rid,
        };
      }
      await send.finish(DeliveryOutcome.acceptUncertain, reason: kind);
      if (row != null) {
        await store.freezeForStopVerification(effectiveAssignmentId);
      }
      return <String, Object?>{
        'outcome': 'accept-uncertain',
        'retryable': false,
        'hostCode': ?hostCode,
        'errorType': error.runtimeType.toString(),
        if (reopened) 'reopened': true,
        'reopenCount': ?reopenCount,
        if (directSession) 'directSession': true,
        'sessionId': targetSessionId,
        'message': '消息可能已送达也可能没有；不得自动重投',
        'requestId': rid,
      };
    }
  }

  /// `promote_queued_message`（§2.8.5）：把一条已排在 `next-turn` 的消息提升为插队。
  ///
  /// ## 回执 outcome 闭集
  /// - `promoted`：已发 `session/updateQueue{kind:'steer'}`，**一律带 `verified`**——
  ///   提升后再读一次投影，只有确认已到 `next-step`（或已被当前步取走）才算核实过；
  /// - `nothing-queued`：队列里没有可提升的条目（没指定目标且 `next-turn` 为空）；
  /// - `steer-unavailable`：轮次已结束或条目已被取走，宿主不接受提升；
  /// - `not-found`：宿主收件箱里找不到这条消息；
  /// - `host-unreachable`：没连电脑端 / 读不到会话状态。
  ///
  /// **不承诺「模型已读到」**：只承诺「已从排队挪到插队队列」。宿主 pre-step 拒绝
  /// （路由/沙箱拦截）时已 `claim` 的消息可能不落地，壳侧无法感知（§2.8.5 例外 6）。
  Future<DomainRecord> promoteQueuedMessage({
    required String assignmentId,
    String? requestId,
    String? itemId,
  }) async {
    final WorkerAssignmentRow? row =
        await store.findById(assignmentId) ??
        await store.findBySessionId(assignmentId);
    final String targetSessionId = row?.sessionId ?? assignmentId;

    // 本机工作线没有宿主会话，也就没有宿主侧队列可提升（§2.8.5 例外 5）。
    if (row != null && row.kind == 'local') {
      return <String, Object?>{
        'outcome': 'nothing-queued',
        'kind': 'local',
        'sessionId': targetSessionId,
        'message': '本机工作线没有宿主会话，消息不在宿主队列里，没有可提升的条目',
      };
    }
    if (!isRemoteAvailableOf()) {
      return <String, Object?>{
        'outcome': 'host-unreachable',
        'retryable': true,
        'sessionId': targetSessionId,
        'message': '电脑端未连接，无法提升排队消息',
      };
    }

    final String? wantedRequest = requestId?.trim();
    final String? wantedItem = itemId?.trim();
    final bool hasRequest = wantedRequest != null && wantedRequest.isNotEmpty;
    final bool hasItem = wantedItem != null && wantedItem.isNotEmpty;
    final bool explicitTarget = hasRequest || hasItem;

    // 只给了 requestId 时先核实它现在落在哪：已经在插队队列 / 已被取走的，
    // 不必再发一次提升请求（那只会换回一个宿主错误码）。
    if (hasRequest && !hasItem) {
      final DeliveryPlacement before = await _placementOf(
        targetSessionId,
        wantedRequest,
      );
      if (before == DeliveryPlacement.nextStep ||
          before == DeliveryPlacement.claimed) {
        return <String, Object?>{
          'outcome': 'steer-unavailable',
          'sessionId': targetSessionId,
          'requestId': wantedRequest,
          'message': '这条已经不在排队里了（已插进当前这轮或已被取走），无需再提升',
        };
      }
      if (before == DeliveryPlacement.absent) {
        return <String, Object?>{
          'outcome': 'not-found',
          'sessionId': targetSessionId,
          'requestId': wantedRequest,
          'message': '宿主收件箱里找不到这条消息',
        };
      }
      if (before == DeliveryPlacement.unknown) {
        return <String, Object?>{
          'outcome': 'host-unreachable',
          'retryable': true,
          'sessionId': targetSessionId,
          'message': '读不到电脑端会话状态，无法确认这条消息还在不在排队',
        };
      }
    }

    final PromotionAttempt attempt;
    try {
      attempt = await sessions.promoteQueued(
        targetSessionId,
        itemId: hasItem ? wantedItem : null,
        requestId: hasRequest ? wantedRequest : null,
      );
    } catch (error) {
      final String? hostCode = hostErrorCodeOf(error);
      AppLogger.instance.w(
        '提升排队消息失败 session=$targetSessionId '
        'kind=${assignmentErrorKindOf(error)} hostCode=${hostCode ?? 'unknown'}',
        tag: 'Worker',
      );
      if (hostCode == 'session/queue-item-not-found') {
        return <String, Object?>{
          'outcome': 'not-found',
          'sessionId': targetSessionId,
          'hostCode': hostCode,
          'message': '宿主收件箱里找不到这条消息（可能已被取走）',
        };
      }
      if (hostCode == 'session/steer-unavailable') {
        return <String, Object?>{
          'outcome': 'steer-unavailable',
          'sessionId': targetSessionId,
          'hostCode': hostCode,
          'message': '轮次已结束或这条已被取走，宿主不接受提升',
        };
      }
      return <String, Object?>{
        'outcome': 'host-unreachable',
        'retryable': true,
        'hostCode': ?hostCode,
        'sessionId': targetSessionId,
        'message': '提升请求没送到电脑端',
      };
    }

    if (!attempt.queued) {
      return <String, Object?>{
        'outcome': explicitTarget ? 'steer-unavailable' : 'nothing-queued',
        'sessionId': targetSessionId,
        'message': explicitTarget
            ? '这条已不在排队里（已被取走或轮次已结束），无法提升'
            : '队列里没有可提升的排队消息',
      };
    }

    // 提升后回读投影核实：只有确认已到 next-step（或已被当前步取走）才算数。
    final String? verifyId =
        attempt.requestId ?? (hasRequest ? wantedRequest : null);
    bool verified = false;
    if (verifyId != null && verifyId.isNotEmpty) {
      final DeliveryPlacement after = await _placementOf(
        targetSessionId,
        verifyId,
      );
      if (after == DeliveryPlacement.nextTurn ||
          after == DeliveryPlacement.absent) {
        return <String, Object?>{
          'outcome': 'steer-unavailable',
          'sessionId': targetSessionId,
          'requestId': verifyId,
          'message': '宿主接受了提升请求，但这条仍在排队（轮次可能已结束），没能插进去',
        };
      }
      verified =
          after == DeliveryPlacement.nextStep ||
          after == DeliveryPlacement.claimed;
    }

    AppLogger.instance.i(
      '排队消息已提升 session=$targetSessionId verified=$verified '
      'req=${verifyId ?? 'unknown'}',
      tag: 'Worker',
    );
    return <String, Object?>{
      'outcome': 'promoted',
      'verified': verified,
      'sessionId': targetSessionId,
      'requestId': ?verifyId,
      'note': verified ? '这条已经从排队提升为插队，下一次工具调用后生效' : '提升请求发出去了，但没法确认是否已经插进去',
    };
  }

}
