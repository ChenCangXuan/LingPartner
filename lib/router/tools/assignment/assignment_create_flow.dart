/// 派活建账、本地/远程分发与异步触发流程（契约 `02` §2.3、§2.4.1、§2.4.2、§2.7）。
library;

import 'dart:async';

import '../../../core/logging/app_logger.dart';
import '../../../data/db/databases.dart';
import '../../../data/db/host_session_mirror_store.dart';
import '../../../data/db/worker_assignment_store.dart';
import '../../../remote/host_link.dart';
import '../../../services/file_library/chat_attachment_service.dart';
import '../../../services/file_library/material_intake.dart';
import '../../../worker/assignment_service.dart';
import '../../../worker/assignment_work_binding.dart'
    show AssignmentWorkBindingResult;
import '../../../worker/delivery_selector.dart';
import '../../../worker/local/agent_types.dart' as agent;
import '../../../worker/model_selection_port.dart';
import '../../../worker/phone/phone_worker_assembly.dart';
import '../../../worker/report_tool.dart';
import '../../../worker/workspace_resolver.dart';
import '../../input_ref.dart';
import '../../model_request.dart' show ModelContentPart;
import '../assignment_tools.dart'
    show
        currentAssignmentCommitCancellation,
        currentAssignmentInputAmbiguous,
        currentSubmittedWorkspaceFiles,
        inAssignmentTurn;
import '../domain_ports.dart';
import 'assignment_host_resolver.dart';

part 'assignment_first_delivery.dart';
part 'assignment_local_binding.dart';

/// 指定模型前置核验的结果。
///
/// [refusal] 非空 = 建账前拒派（这张表本身就是 `create_assignment` 的返回体）；
/// 为空 = 放行。[effectiveModel] 有值表示反查命中了精确 id，请求就发它。
class ModelPrecheck {
  const ModelPrecheck({this.refusal, this.effectiveModel, this.choice});

  final ModelSelectionChoice? choice;

  final Map<String, Object?>? refusal;
  final String? effectiveModel;
}

/// 目录中明确不存在或有歧义时建账前拒绝。临时不可读可先建账，
/// 发送前仍须取得指定模型与渠道的成功回执。
Future<ModelPrecheck> precheckRequestedModel(
  ModelSelectionResolver resolver,
  String model,
) async {
  final String wanted = model.trim();
  if (wanted.isEmpty) return const ModelPrecheck();

  final ModelResolveResult resolved;
  try {
    resolved = await resolver.resolveDetailed(wanted);
  } catch (_) {
    // 解析抛错不是「模型不存在」的证据：放行。
    return const ModelPrecheck();
  }
  if (resolved.isResolved) {
    final choice = resolved.choice!;
    return ModelPrecheck(
      effectiveModel: wanted == choice.toString() ? wanted : choice.model,
      choice: choice,
    );
  }

  final bool isAmbiguous = resolved.status == ModelResolveStatus.ambiguous;
  // 目录读不到（catalogUnavailable）/ 目录为空（catalogEmpty 落在 notFound 上）：
  // 两种都拿不到存在性证据，放行。
  if (!isAmbiguous &&
      (resolved.status != ModelResolveStatus.notFound ||
          resolved.catalogEmpty)) {
    return const ModelPrecheck();
  }

  return ModelPrecheck(
    refusal: <String, Object?>{
      'outcome': isAmbiguous ? 'model_ambiguous' : 'model_not_found',
      'requestedModel': wanted,
      'candidates': resolved.candidates,
      'message': isAmbiguous
          ? '电脑端存在多个匹配「$wanted」的模型，请改用精确模型 ID 重新派发。'
          : '电脑端当前模型目录中不存在「$wanted」，请先调用 list_worker_models 核对最新模型后再派发。',
      'hint': '可从 candidates 中选择精确模型 ID，或调用 list_worker_models 查看完整可用列表。',
    },
  );
}

/// 派活创建与异步执行流程协作者。
class AssignmentCreateFlow {
  AssignmentCreateFlow({
    required this.store,
    required this.service,
    required this.clock,
    required this.hostResolver,
    required this.personaKeyOf,
    required this.modelNotPinnedCode,
    this.trustedDispatcherSessionId,
    this.onLocalTerminalReport,
    this.modelResolverProvider,
    this.onAssignmentCreated,
  });

  final WorkerAssignmentStore store;
  final AssignmentService service;
  final DateTime Function() clock;
  final AssignmentHostResolver hostResolver;
  final String Function() personaKeyOf;
  final String modelNotPinnedCode;

  /// 由应用入口绑定，不能由模型指定，也不跟随进程当前轮切换。
  final String? trustedDispatcherSessionId;
  final LocalReportWakeSink? onLocalTerminalReport;
  final ModelSelectionResolver? Function()? modelResolverProvider;
  final Future<AssignmentWorkBindingResult> Function({
    required String assignmentId,
    required InputRef inputRef,
    required String requestId,
  })?
  onAssignmentCreated;

  /// `create_assignment`（契约 `02` §2.7）。
  Future<DomainRecord> createAssignment({
    required String title,
    required String description,
    InputRef? inputRef,
    String? instructions,
    String? kind,
    String? model,
    String? effort,
    String? continuityKey,
    String? workspace,
    String? host,
    String? linkedTaskId,
    DateTime? now,
    int? maxRounds,
    String? noteId,
  }) async {
    final bool Function()? isCancelled = currentAssignmentCommitCancellation;
    final String effectiveKind = (kind ?? '').trim().isEmpty
        ? 'remote'
        : kind!.trim();
    final String personaKey = personaKeyOf();

    final initialClient = service.currentClient?.call();
    final submission = currentSubmittedWorkspaceFiles;
    final origin = AssignmentService.resolveDispatcherSessionId(
      trustedDispatcherSessionId,
      personaKey: personaKey,
    );
    final InputRef? trustedInputRef =
        inputRef != null &&
            inputRef.targetRefs.length <= 1 &&
            inputRef.persona == personaKey &&
            inputRef.scope == origin
        ? inputRef
        : null;
    final bool sourceAmbiguous =
        currentAssignmentInputAmbiguous ||
        (inputRef != null && trustedInputRef == null);
    if (submission != null &&
        submission.files.isNotEmpty &&
        submission.sessionId != origin) {
      return <String, Object?>{
        'outcome': 'dispatch_failed',
        'dispatchFailureCode': kDispatchFailureDeliveryFailed,
        'message': '本轮附件的来源与会话不符，未派发',
      };
    }
    // 异步前锁定本轮快照，包括空批次。后续不能再按对话查另一轮的附件。
    final requiredFiles = List<PendingWorkspaceFile>.unmodifiable(
      submission?.files ??
          (inAssignmentTurn
              ? const <PendingWorkspaceFile>[]
              : PendingWorkspaceAttachments.shared.peekForSession(origin)),
    );

    if (effectiveKind == 'local') {
      return _createLocal(
        requiredFiles: requiredFiles,
        title: title,
        description: description,
        instructions: instructions,
        model: model,
        effort: effort,
        continuityKey: continuityKey,
        workspace: workspace,
        host: host,
        linkedTaskId: linkedTaskId,
        maxRounds: maxRounds,
        noteId: noteId,
        isCancelled: isCancelled,
      );
    }

    // ---- 宿主解析（契约 `02` §2.4.1：三处必须同一台宿主）----
    final AssignmentHostResolution resolution = await hostResolver.resolveHost(
      personaKey: personaKey,
      workspace: workspace,
      host: host,
    );

    // 三处不一致 → 拒绝，不静默改选（契约 `02` §2.4.1 原文）。
    if (resolution.outcome == AssignmentHostOutcome.mismatch) {
      return <String, Object?>{
        'outcome': 'host_workspace_mismatch',
        'message': resolution.message,
        if (resolution.expectedHost != null)
          'expectedHost': resolution.expectedHost,
        if (resolution.requestedHost != null)
          'requestedHost': resolution.requestedHost,
      };
    }

    // 工作区说法匹配不上 / 匹配到多条 → 同步把候选清单交回去，让模型改说法。
    if (resolution.outcome == AssignmentHostOutcome.workspaceUnresolved ||
        resolution.outcome == AssignmentHostOutcome.workspaceAmbiguous) {
      return <String, Object?>{
        'outcome':
            resolution.outcome == AssignmentHostOutcome.workspaceAmbiguous
            ? 'workspace_ambiguous'
            : 'workspace_unresolved',
        'message': resolution.message,
        'workspace': resolution.input,
        'candidates': <Map<String, Object?>>[
          for (final WorkspaceCandidate candidate in resolution.candidates)
            candidate.toJson(),
        ],
      };
    }

    // ---- 宿主配套包三态核对（契约 `02` §2.4.1 阶段 1）----
    if (resolution.outcome == AssignmentHostOutcome.resolved) {
      final Map<String, Object?>? refused = await hostResolver
          .rejectIfHostKitNotReady();
      if (refused != null) {
        AppLogger.instance.w(
          '派活被宿主配套包拒绝 code=${refused['dispatchFailureCode'] ?? 'unknown'} '
          'state=${refused['hostKitState'] ?? 'unknown'} '
          'host=${resolution.targetHost ?? 'none'}',
          tag: 'Worker',
        );
        return refused;
      }
    }

    // ---- 远程指定模型前置核验（契约 `02` §2.4.4）：只有「读到了目录、确实没有」才拒派 ----
    bool stillCurrent() {
      final active = hostResolver.activeHostIdProvider?.call()?.trim();
      final target = resolution.targetHost;
      return personaKeyOf() == personaKey &&
          (service.currentClient == null ||
              initialClient != null &&
                  identical(initialClient, service.currentClient!())) &&
          (hostResolver.activeHostIdProvider == null ||
              (active ?? '') == (target ?? ''));
    }

    Future<ModelApplyOutcome> Function(String sessionId)? selectModel;
    String? effectiveModel = model;
    if (model != null &&
        model.trim().isNotEmpty &&
        resolution.outcome == AssignmentHostOutcome.resolved) {
      final ModelSelectionResolver? resolver = modelResolverProvider?.call();
      if (resolver != null) {
        final ModelPrecheck precheck = await precheckRequestedModel(
          resolver,
          model,
        );
        final Map<String, Object?>? refusal = precheck.refusal;
        if (refusal != null) return refusal;
        effectiveModel = precheck.effectiveModel ?? effectiveModel;
        final choice = precheck.choice;
        if (choice != null) {
          selectModel = (sessionId) => resolver.apply(
            sessionId: sessionId,
            modelId: model,
            expected: choice,
            effort: effort,
          );
        }
      }
    }

    final AssignmentOutcome outcome = await service.create(
      CreateAssignmentRequest(
        personaKey: personaKey,
        title: title,
        description: description,
        instructions: instructions,
        continuityKey: continuityKey,
        dispatcherSessionId: origin,
        isCancelledBeforeCommit: isCancelled,
        workspace: resolution.resolvedWorkspaceId ?? workspace,
        model: effectiveModel,
        effort: effort,
      ),
    );

    if (!outcome.succeeded) return outcome.toJson();

    final String assignmentId = outcome.assignmentId ?? '';

    // 落目标宿主（契约 `02` §2.4.1 的三处之一）。
    if (resolution.targetHost != null && assignmentId.isNotEmpty) {
      await store.setAssignmentHost(assignmentId, resolution.targetHost!);
    }
    final String? cleanLinkedTaskId = linkedTaskId?.trim();
    if (cleanLinkedTaskId != null &&
        cleanLinkedTaskId.isNotEmpty &&
        assignmentId.isNotEmpty) {
      await store.setLinkedTaskId(assignmentId, cleanLinkedTaskId);
    }

    // 无任何活跃连接（目标宿主不可达）：不建等待行、不排进队列等它上线，
    // 按阶段 5 的失败形态落 activity='error' + dispatch_failure_code='host-unreachable'。
    if (resolution.outcome == AssignmentHostOutcome.unreachable) {
      if (assignmentId.isNotEmpty) {
        await store.markDispatchFailed(
          assignmentId,
          kDispatchFailureHostUnreachable,
        );
        if (model != null) {
          await store.setModelOutcome(
            assignmentId,
            applied: false,
            effortApplied: effort == null ? null : false,
          );
        }
      }
      AppLogger.instance.w(
        '派活前置不可达 assignment=$assignmentId code=$kDispatchFailureHostUnreachable '
        'reason=${resolution.message.isEmpty ? 'unknown' : resolution.message}',
        tag: 'Worker',
      );
      return <String, Object?>{
        ...outcome.toJson(),
        'outcome': 'dispatch_failed',
        'activity': 'error',
        'kind': 'remote',
        'dispatchFailureCode': kDispatchFailureHostUnreachable,
        if (resolution.message.isNotEmpty) 'message': resolution.message,
        if (model != null) 'modelApplied': null,
        if (effort != null) 'effortApplied': null,
      };
    }

    // 兼容仍通过旧回调取件的端口，正式装配直接使用上面的提交快照。
    if (service.uploadFirstAttachments == null &&
        service.uploadSubmittedAttachments == null &&
        service.uploadPendingAttachments != null) {
      PendingWorkspaceAttachments.shared.bindForWorkerSession(
        workerSessionId: outcome.sessionId!,
        sourceSessionId: origin,
      );
    }
    final rid = service.firstRequestId(assignmentId);
    final registration = await _beginFirstDelivery(
      outcome: outcome,
      assignmentId: assignmentId,
      requestId: rid,
      trustedInputRef: trustedInputRef,
      sourceAmbiguous: sourceAmbiguous,
      instructions: instructions,
      requiredFiles: requiredFiles,
      stillCurrent: stillCurrent,
      selectModel: selectModel,
      effectiveModel: effectiveModel,
      effort: effort,
    );
    if (registration.response != null) return registration.response!;
    final workBinding = registration.binding;
    final launchError = await _launchFirstDelivery(
      outcome: outcome,
      assignmentId: assignmentId,
      requestId: rid,
      instructions: instructions,
      requiredFiles: requiredFiles,
      stillCurrent: stillCurrent,
      selectModel: selectModel,
      targetHost: resolution.targetHost,
      binding: workBinding,
    );
    if (launchError != null) return launchError;
    return <String, Object?>{
      ...outcome.toJson(),
      'kind': 'remote',
      if (effectiveModel != null) 'modelApplied': null,
      if (effort != null) 'effortApplied': null,
      'requestId': rid,
      if (workBinding != null) 'workBinding': workBinding.toJson(),
      if (requiredFiles.isNotEmpty)
        'pendingAttachments': <String>[
          for (final PendingWorkspaceFile f in requiredFiles) f.name,
        ],
    };
  }

  /// 派一条手机 Worker 的活（契约 `02` §2.3、§2.4.1 末段）。
  Future<DomainRecord> _createLocal({
    required List<PendingWorkspaceFile> requiredFiles,
    required String title,
    required String description,
    String? instructions,
    String? model,
    String? effort,
    String? continuityKey,
    String? workspace,
    String? host,
    String? linkedTaskId,
    int? maxRounds,
    String? noteId,
    bool Function()? isCancelled,
  }) async {
    if ((host ?? '').trim().isNotEmpty) {
      return <String, Object?>{
        'outcome': 'bad_argument',
        'message': 'kind=local 不接受 host：手机 Worker 就在本机跑',
      };
    }
    if ((workspace ?? '').trim().isNotEmpty) {
      return <String, Object?>{
        'outcome': 'bad_argument',
        'message': 'kind=local 不接受 workspace：手机 Worker 在本机进程内运行，无工作区概念',
      };
    }

    final AssignmentOutcome outcome = await service.create(
      CreateAssignmentRequest(
        personaKey: personaKeyOf(),
        title: title,
        description: description,
        instructions: instructions,
        continuityKey: continuityKey,
        dispatcherSessionId: trustedDispatcherSessionId,
        isCancelledBeforeCommit: isCancelled,
        isLocal: true,
      ),
    );
    if (!outcome.succeeded) return outcome.toJson();

    final String assignmentId = outcome.assignmentId ?? '';
    final WorkerAssignmentRow? row = assignmentId.isEmpty
        ? null
        : await store.findById(assignmentId);

    // continuity 命中了一条已有的远程行：不翻转它的 kind，也不投递。
    if (outcome.outcome == 'reused' && row != null && row.kind != 'local') {
      return <String, Object?>{
        ...outcome.toJson(),
        'kind': row.kind,
        'kindMismatch': true,
        'message': 'continuity_key 命中的工作线不是手机 Worker，未改变其类型、未投递',
      };
    }

    if (assignmentId.isNotEmpty) {
      await store.setKind(assignmentId, 'local');
      final String? cleanLinkedTaskId = linkedTaskId?.trim();
      if (cleanLinkedTaskId != null && cleanLinkedTaskId.isNotEmpty) {
        await store.setLinkedTaskId(assignmentId, cleanLinkedTaskId);
      }
    }

    // 与远程同一条纪律：不 await，派完立刻返回（RW-7 判据本体）。
    // ignore: discarded_futures
    runLocalLater(
      outcome: outcome,
      title: title,
      description: description,
      instructions: instructions,
      model: model,
      effort: effort,
      maxRounds: maxRounds,
      materialNoteRecordId: noteId,
      submittedFollowupFiles: requiredFiles,
    );

    final bool requested = model != null;
    final bool pinned =
        requested &&
        model.trim().isNotEmpty &&
        await hostResolver.probeModelPin(model.trim());
    final bool requestedEffort = effort != null;
    final bool effortPinned =
        requestedEffort &&
        effort.trim().isNotEmpty &&
        await hostResolver.probeEffortPin(model, effort.trim());

    return <String, Object?>{
      ...outcome.toJson(),
      'kind': 'local',
      if (requested) 'modelApplied': pinned,
      if (requested && !pinned) 'modelApplyBlocked': modelNotPinnedCode,
      if (requestedEffort) 'effortApplied': effortPinned,
      'requestedModel': ?model,
      'requestedEffort': ?effort,
    };
  }

  /// 进程内执行一条本地工作线，把报告写回同一张表，并唤醒上层收件箱。
  ///
  /// 失败按 §2.4.2 的链路态处理：落 `delivery-failed`，不进 outcome 闭集。
  Future<void> runLocalLater({
    required AssignmentOutcome outcome,
    required String title,
    required String description,
    String? instructions,
    String? model,
    String? effort,
    int? maxRounds,
    required List<PendingWorkspaceFile> submittedFollowupFiles,
    String? materialNoteRecordId,
    int? materialNoteVersion,
    Future<bool> Function()? canStart,
    void Function()? onExecutorRegistered,
  }) async {
    final String assignmentId = outcome.assignmentId ?? '';
    final String sessionId = outcome.sessionId ?? '';
    if (assignmentId.isEmpty || sessionId.isEmpty) return;
    try {
      final localFiles = submittedFollowupFiles;
      final List<ModelContentPart> localAttachmentParts =
          await _collectLocalAttachmentParts(localFiles);
      if (canStart != null && !await canStart()) return;
      // 这一批附件交给资料工具：模型只按序号指定，工具从绑定里取字节。
      // **绑在派活处**（不是工具里按会话猜）：附件批次与目标笔记都是壳侧事实。
      await bindMaterialBatch(
        assignmentId: assignmentId,
        files: localFiles,
        noteRecordId: materialNoteRecordId,
        noteVersion: materialNoteVersion,
      );
      final PhoneWorkerRuntime runtime = await PhoneWorkerRuntime.ensure(
        stepSink: store,
      );
      if (canStart != null && !await canStart()) return;
      // 重开时把积压的「没投出去」的消息拼进首轮（裁定「本机投递必须如实」）。
      // 拼在 `instructions` 之前而不是之后：这些是用户后发的追加要求，先说要做什么
      // 再补要求，模型不会把追加要求当成原任务的替代。
      final List<String> pending = runtime.takePendingInstructions(
        assignmentId,
      );
      final String? mergedInstructions = pending.isEmpty
          ? instructions
          : <String?>[instructions, ...pending]
                .whereType<String>()
                .map((String part) => part.trim())
                .where((String part) => part.isNotEmpty)
                .join('\n\n');
      // 整轮执行跑在「这条任务」的 zone 里：资料工具据此拿到本批附件与目标笔记。
      final agent.Report report = await runWithLocalAssignment(
        assignmentId,
        () {
          final Future<agent.Report> running = runtime.run(
            agent.AssignmentRequest(
              assignmentId: assignmentId,
              sessionId: sessionId,
              title: title,
              description: description,
              instructions: mergedInstructions,
              personaKey: personaKeyOf(),
              // 调用方没给就留 null：执行侧按自己的默认 12 跑，这里不替它补。
              maxRounds: maxRounds,
              userContentParts: localAttachmentParts,
            ),
            modelId: model,
            effort: effort,
          );
          if (onExecutorRegistered != null) {
            if (runtime.hasExecutor(assignmentId)) {
              onExecutorRegistered();
            } else {
              scheduleMicrotask(() {
                if (runtime.hasExecutor(assignmentId)) onExecutorRegistered();
              });
            }
          }
          return running;
        },
      );
      final ReportWriteResult written = await store.recordReport(
        assignmentId: assignmentId,
        report: report.toWorkerReport(),
        reportSessionId: sessionId,
      );
      // 落账失败不静默（裁定「报告落账失败不静默」）：两种情况必须分开——
      // 行没了（对账已收走或用户删了）只能记日志，此时 `markDispatchFailed`
      // 的 CAS 同样命中不了，补写只会制造一条幽灵记录；终态被拒（已经报过）
      // 说明这条线在别处已经收口，得补一次唤醒，否则上层永远等不到它。
      if (!written.persisted) {
        AppLogger.instance.w(
          '本地工作线报告未落账 assignment=$assignmentId err=${written.error}',
          tag: 'Worker',
        );
        if (written.error != 'assignment_not_found' &&
            report.state.wakesRouter) {
          onLocalTerminalReport?.call(
            assignmentId: assignmentId,
            sessionId: sessionId,
            title: title,
            state: report.state,
            summary: report.summary.trim(),
            at: clock(),
          );
        }
        return;
      }
      // 只有真的落进账里才谈得上「跑完了」：落账失败时置 idle 会让看板显示
      // 「闲着没事」，而账上其实还停在 working。
      await store.setActivity(assignmentId, 'idle');
      await persistLocalReportRow(
        assignmentId: assignmentId,
        sessionId: sessionId,
        report: report,
      );
      if (report.state.wakesRouter) {
        onLocalTerminalReport?.call(
          assignmentId: assignmentId,
          sessionId: sessionId,
          title: title,
          state: report.state,
          summary: report.summary.trim(),
          at: clock(),
        );
      }
    } catch (error) {
      await store.markDispatchFailed(
        assignmentId,
        kDispatchFailureDeliveryFailed,
      );
      onLocalTerminalReport?.call(
        assignmentId: assignmentId,
        sessionId: sessionId,
        title: title,
        state: ReportState.failed,
        summary: '执行未正常完成（${error.runtimeType}）',
        at: clock(),
      );
      AppLogger.instance.w(
        '本地工作线执行失败 assignment=$assignmentId kind=${error.runtimeType}',
        tag: 'Worker',
      );
    } finally {
      // **必清**：不清的话，上一次派活的截图会在下一次派活里继续可见。
      BoundMaterialAttachments.shared.release(assignmentId);
    }
  }

  /// 以调用点选中的一批附件构造手机 Worker 原本支持的图片与文件提示。
  Future<List<ModelContentPart>> _collectLocalAttachmentParts(
    List<PendingWorkspaceFile> pending,
  ) async {
    if (pending.isEmpty) return const <ModelContentPart>[];
    final List<ModelContentPart> parts = <ModelContentPart>[];
    for (final PendingWorkspaceFile file in pending) {
      try {
        parts.add(
          await ChatAttachmentService.buildPendingWorkspaceFilePart(file),
        );
      } on FormatException {
        throw const DispatchPrerequisiteFailure('attachment-unreadable');
      }
    }
    return parts;
  }
}
