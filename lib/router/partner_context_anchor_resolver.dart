/// 界面事项引用锚点（[PartnerContextAnchor]）的实时结构化上下文解析器。
///
/// 在用户附带 `@[Quote]` 事项引用发送消息时，由 [PartnerConversationRunner] 实时拉取
/// 目标仓储中的最新事实（权限审批、写链提案、派活根事项、待办任务、笔记记录、自动化规则），
/// 拼装为 `[用户当前引用的界面事项上下文]` 块注入本轮用户侧输入；不改写系统提示词以保持
/// KV-Cache 前缀字节稳定。目标离线、已删除或已归档时自动优雅回落至 `fallbackSnapshot`。
library;

import '../core/logging/app_logger.dart';
import '../data/db/databases.dart';
import '../data/db/host_session_mirror_store.dart';
import '../data/db/routine_store.dart';
import '../data/db/worker_assignment_store.dart';
import '../data/partner_data_layer.dart';
import '../ui/partner/partner_context_anchor.dart';
import '../worker/models/workpad_proof_models.dart';
import '../writechain/proposal_store.dart';
import 'tools/host_question_ports.dart';

/// 实时拉取引用事项的完整结构化上下文。
class PartnerContextAnchorResolver {
  PartnerContextAnchorResolver({
    this.layer,
    this.hostQuestionPort,
    this.customResolver,
  });

  final PartnerDataLayer? layer;
  final HostQuestionPort? hostQuestionPort;

  /// 测试或特殊场景可注入的自定义解析器（返回细节文本；返回 null 时回落默认分支）。
  final Future<String?> Function(PartnerContextAnchor anchor)? customResolver;

  /// 将 [anchor] 解析为带标题头的 `[用户当前引用的界面事项上下文]` 文本块。
  Future<String> resolve(PartnerContextAnchor anchor) async {
    String? liveDetail;
    try {
      final Future<String?> Function(PartnerContextAnchor)? override =
          customResolver;
      if (override != null) {
        liveDetail = await override(anchor);
      } else {
        liveDetail = await _resolveFromStores(anchor);
      }
    } catch (error) {
      AppLogger.instance.w(
        '事项引用上下文读取失败 kind=${anchor.kind.wireValue} '
        'type=${error.runtimeType}',
        tag: LogTag.router,
      );
    }
    return formatBlock(anchor, liveDetail: liveDetail);
  }

  /// 未注入数据层时的纯回退格式化入口。
  static String formatFallback(PartnerContextAnchor anchor) =>
      formatBlock(anchor);

  /// 组装标准注入块（目标事实优先，缺失时优雅回落 `subtitle` / `fallbackSnapshot`）。
  static String formatBlock(
    PartnerContextAnchor anchor, {
    String? liveDetail,
  }) {
    final StringBuffer sb = StringBuffer()
      ..writeln('[他正指着屏幕上这段内容问你]')
      ..writeln('类型：${anchor.badgeLabel}（${anchor.kind.wireValue}）')
      ..writeln('标题：${anchor.title}')
      ..writeln('标识：${anchor.targetId}');
    final String? sub = anchor.subtitle?.trim();
    if (sub != null && sub.isNotEmpty) {
      sb.writeln('当前摘要：$sub');
    }
    final String? cleanLive = liveDetail?.trim();
    if (cleanLive != null && cleanLive.isNotEmpty) {
      sb.writeln('最新详情：');
      sb.writeln(cleanLive);
    } else {
      final String? fallback = anchor.fallbackSnapshot?.trim();
      if (fallback != null && fallback.isNotEmpty) {
        sb.writeln('缓存快照（实时数据暂不可达，仅供参考）：');
        sb.writeln(fallback);
      }
    }
    return sb.toString().trimRight();
  }

  Future<String?> _resolveFromStores(PartnerContextAnchor anchor) async {
    return switch (anchor.kind) {
      PartnerContextAnchorKind.hostAsk => _resolveHostAsk(anchor.targetId),
      PartnerContextAnchorKind.proposal => _resolveProposal(anchor.targetId),
      PartnerContextAnchorKind.mission => _resolveMission(anchor.targetId),
      PartnerContextAnchorKind.task => _resolveTask(anchor.targetId),
      PartnerContextAnchorKind.record => _resolveRecord(anchor.targetId),
      PartnerContextAnchorKind.automationRule =>
        _resolveAutomationRule(anchor.targetId),
    };
  }

  Future<String?> _resolveHostAsk(String askId) async {
    final HostQuestionPort? port =
        hostQuestionPort ?? HostQuestionPorts.current;
    if (port != null) {
      final HostAskPendingView? pending = await port.pending(askId);
      if (pending != null) {
        final StringBuffer sb = StringBuffer()
          ..writeln('提问类型：${pending.kind}')
          ..writeln('关联会话：${pending.sessionId}')
          ..writeln('内容摘要：${pending.summary}');
        if (pending.toolName != null && pending.toolName!.trim().isNotEmpty) {
          sb.writeln('涉及操作：${pending.toolName}');
        }
        if (pending.questionTexts.isNotEmpty) {
          sb.writeln('具体问题：${pending.questionTexts.join('；')}');
        }
        return sb.toString().trim();
      }
    }
    final PartnerDataLayer? data = layer;
    if (data == null) return null;
    final WorkerAskRow? askRow = await (data.partnerDatabase.select(
      data.partnerDatabase.workerAsks,
    )..where((t) => t.id.equals(askId))).getSingleOrNull();
    if (askRow == null) return null;
    final String stateLabel = askRow.resolvedAt == null
        ? '待处理'
        : '已处理（${askRow.resolution ?? '完成'}）';
    return '关联任务：${askRow.assignmentId}\n状态：$stateLabel\n问题：${askRow.summary}';
  }

  Future<String?> _resolveProposal(String planId) async {
    final PartnerDataLayer? data = layer;
    if (data == null) return null;
    final PlanRow? plan = await (data.partnerDatabase.select(
      data.partnerDatabase.plans,
    )..where((t) => t.id.equals(planId))).getSingleOrNull();
    if (plan == null) return null;
    final ProposalStore store = ProposalStore(db: data.partnerDatabase);
    final List<PlanStepV2Row> steps = await store.stepsOf(planId);
    final StringBuffer sb = StringBuffer()
      ..writeln('提案状态：${plan.status}')
      ..writeln('包含步骤：${steps.length} 步');
    for (final PlanStepV2Row step in steps.take(5)) {
      sb.writeln('- [${step.domain}/${step.operation}] 状态=${step.status}');
    }
    return sb.toString().trim();
  }

  Future<String?> _resolveMission(String targetId) async {
    final PartnerDataLayer? data = layer;
    if (data == null) return null;
    final String cleanId = _stripMissionTargetPrefix(targetId);
    if (cleanId.isEmpty) return null;
    final WorkerAssignmentStore store = WorkerAssignmentStore(
      db: data.partnerDatabase,
    );
    final WorkerAssignmentRow? row =
        await store.findById(cleanId) ?? await store.findBySessionId(cleanId);
    if (row == null) {
      return _resolveUnmanagedHostSession(data.partnerDatabase, cleanId);
    }
    final WorkpadSnapshot workpad =
        WorkpadSnapshot.fromJsonStringOrEmpty(row.workpadJson);
    final List<ProofItem> proofs = ProofItem.decodeListJson(row.proofJson);
    final StringBuffer sb = StringBuffer()
      ..writeln('执行端：${row.kind == 'local' ? '手机本机' : '电脑远程'}')
      ..writeln('运行态：${row.activity} / 停止态：${row.stopState}')
      ..writeln('验收态：${row.reviewState}（重开次数：${row.reopenCount}）')
      ..writeln('任务说明：${row.description}');
    if (row.latestReportSummary != null &&
        row.latestReportSummary!.trim().isNotEmpty) {
      sb.writeln(
        '最新汇报（${row.latestReportState ?? 'progress'}）：'
        '${row.latestReportSummary!.trim()}',
      );
    }
    if (workpad.hasMeaningfulObjective) {
      sb.writeln('总目标：${workpad.objective}');
    }
    if (workpad.constraints.isNotEmpty) {
      sb.writeln('硬约束：${workpad.constraints.join('；')}');
    }
    if (workpad.decisions.isNotEmpty) {
      sb.writeln('已拍板决策：${workpad.decisions.join('；')}');
    }
    if (proofs.isNotEmpty) {
      sb.writeln('成果凭证（${proofs.length} 项）：');
      for (final ProofItem item in proofs.take(6)) {
        sb.writeln('- ${item.label}：${item.value}');
      }
    }
    final HostSessionMirrorStore mirrorStore = HostSessionMirrorStore(
      db: data.partnerDatabase,
    );
    await _appendChildrenSummary(
      sb,
      mirrorStore,
      <String>[
        if (row.sessionId.trim().isNotEmpty) row.sessionId.trim(),
        if (row.handedOffToSessionId != null &&
            row.handedOffToSessionId!.trim().isNotEmpty &&
            row.handedOffToSessionId!.trim() != row.sessionId.trim())
          row.handedOffToSessionId!.trim(),
      ],
    );
    return sb.toString().trim();
  }

  static String _stripMissionTargetPrefix(String raw) {
    final String trimmed = raw.trim();
    if (trimmed.startsWith('session:')) {
      return trimmed.substring('session:'.length).trim();
    }
    if (trimmed.startsWith('assignment:')) {
      return trimmed.substring('assignment:'.length).trim();
    }
    return trimmed;
  }

  Future<String?> _resolveUnmanagedHostSession(
    PartnerDatabase db,
    String sessionId,
  ) async {
    final HostSessionMirrorStore mirrorStore = HostSessionMirrorStore(db: db);
    final String canonicalId = await mirrorStore.resolveCanonicalLatestRoot(
      sessionId,
    );
    final String lookupId = canonicalId.isEmpty ? sessionId : canonicalId;
    final HostSessionMirrorRow? mirror =
        await mirrorStore.mirrorOf(lookupId) ??
        await mirrorStore.mirrorOf(sessionId);
    final List<HostSessionReportRow> reports = await mirrorStore.listReports(
      sessionId: lookupId,
    );
    final HostSessionReportRow? latestReport =
        reports.isNotEmpty
            ? reports.first
            : await mirrorStore.latestReportForSession(sessionId);
    if (mirror == null && latestReport == null) return null;
    final StringBuffer sb = StringBuffer();
    final String title = mirror?.title.trim() ?? '';
    if (title.isNotEmpty) {
      sb.writeln('会话标题：$title');
    }
    final String workspaceId = mirror?.workspaceId.trim() ?? '';
    if (workspaceId.isNotEmpty) {
      sb.writeln('工作区：$workspaceId');
    }
    if (mirror != null) {
      final String activity =
          mirror.activity.trim().isEmpty ? 'unknown' : mirror.activity.trim();
      final String stopReason = mirror.lastStopReason?.trim() ?? '';
      sb.writeln(
        stopReason.isEmpty ? '运行态：$activity' : '运行态：$activity / 停因：$stopReason',
      );
    }
    WorkpadSnapshot workpad = WorkpadSnapshot.empty;
    List<ProofItem> proofs = const <ProofItem>[];
    for (final HostSessionReportRow r in reports.reversed) {
      final WorkpadSnapshot decoded = HostSessionMirrorStore.decodeWorkpadJson(
        r.planJson,
      );
      if (decoded.isNotEmpty) {
        workpad = WorkpadSnapshot(
          objective: decoded.hasMeaningfulObjective
              ? decoded.objective
              : workpad.objective,
          constraints: decoded.constraints.isNotEmpty
              ? decoded.constraints
              : workpad.constraints,
          decisions: decoded.decisions.isNotEmpty
              ? decoded.decisions
              : workpad.decisions,
        );
      }
      final List<ProofItem> items = HostSessionMirrorStore.decodeProofJson(
        r.proofJson,
      );
      if (items.isNotEmpty) {
        proofs = ProofItem.mergeProofItems(proofs, items);
      }
    }
    if (workpad.hasMeaningfulObjective) {
      sb.writeln('总目标：${workpad.objective}');
    }
    if (workpad.constraints.isNotEmpty) {
      sb.writeln('硬约束：${workpad.constraints.join('；')}');
    }
    if (workpad.decisions.isNotEmpty) {
      sb.writeln('已拍板决策：${workpad.decisions.join('；')}');
    }
    if (proofs.isNotEmpty) {
      sb.writeln('成果凭证（${proofs.length} 项）：');
      for (final ProofItem item in proofs.take(6)) {
        sb.writeln('- ${item.label}：${item.value}');
      }
    }
    if (latestReport != null) {
      final String summary = latestReport.summary.trim();
      if (summary.isNotEmpty) {
        sb.writeln('最新汇报（${latestReport.state}）：$summary');
      } else {
        sb.writeln('最新汇报状态：${latestReport.state}');
      }
    }
    await _appendChildrenSummary(
      sb,
      mirrorStore,
      <String>[
        lookupId,
        if (sessionId != lookupId) sessionId,
      ],
    );
    sb.writeln(
      '电脑直接会话（非派发单），会话标识 $lookupId，如需细看对话与产出请调 read_session，勿调 inspect_assignment。',
    );
    return sb.toString().trim();
  }

  Future<void> _appendChildrenSummary(
    StringBuffer sb,
    HostSessionMirrorStore mirrorStore,
    List<String> rootIds,
  ) async {
    if (rootIds.isEmpty) return;
    final Map<String, List<HostSessionMirrorRow>> byRoot =
        await mirrorStore.childrenByRootIds(rootIds);
    final Map<String, HostSessionMirrorRow> dedup =
        <String, HostSessionMirrorRow>{};
    for (final List<HostSessionMirrorRow> list in byRoot.values) {
      for (final HostSessionMirrorRow c in list) {
        dedup.putIfAbsent(c.sessionId, () => c);
      }
    }
    if (dedup.isEmpty) return;
    final List<HostSessionMirrorRow> children = dedup.values.toList();
    final int workingCount = children
        .where((HostSessionMirrorRow c) => c.activity == 'working')
        .length;
    sb.writeln('名下子任务（共 ${children.length} 个，进行中 $workingCount 个）：');
    for (final HostSessionMirrorRow c in children.take(8)) {
      final String childTitle =
          c.title.trim().isEmpty ? c.sessionId : c.title.trim();
      final String act = c.activity.trim().isEmpty ? 'idle' : c.activity.trim();
      final String stop = (c.lastStopReason ?? '').trim();
      final String status = stop.isEmpty ? act : '$act/$stop';
      sb.writeln('- 《$childTitle》（${c.sessionId}）状态=$status');
    }
    if (children.length > 8) {
      sb.writeln('- 另有 ${children.length - 8} 个子任务已折叠');
    }
  }

  Future<String?> _resolveTask(String taskId) async {
    final PartnerDataLayer? data = layer;
    if (data == null) return null;
    final int? numericId = int.tryParse(taskId.trim());
    if (numericId == null) return null;
    final TaskRow? row = await (data.taskDatabase.select(
      data.taskDatabase.tasks,
    )..where((t) => t.id.equals(numericId))).getSingleOrNull();
    if (row == null || row.deletedAt != null) return null;
    final StringBuffer sb = StringBuffer()
      ..writeln('任务状态：${row.status == 'completed' ? '已完成' : '待完成'}')
      ..writeln('优先级：${row.priority}');
    if (row.plannedStart != null) {
      sb.writeln('计划开始：${row.plannedStart!.toLocal().toIso8601String()}');
    }
    if (row.plannedEnd != null) {
      sb.writeln('计划截止：${row.plannedEnd!.toLocal().toIso8601String()}');
    }
    final String body = row.content.trim();
    if (body.isNotEmpty) {
      sb.writeln('备注：${body.length > 300 ? '${body.substring(0, 300)}…' : body}');
    }
    return sb.toString().trim();
  }

  Future<String?> _resolveRecord(String recordId) async {
    final PartnerDataLayer? data = layer;
    if (data == null) return null;
    final RecordV2Row? row = await (data.recordsDatabase.select(
      data.recordsDatabase.recordsV2,
    )..where((t) => t.id.equals(recordId))).getSingleOrNull();
    if (row != null && row.deletedAt == null) {
      final StringBuffer sb = StringBuffer()
        ..writeln('记录类型：${row.typeKey}${row.kind != null ? ' / ${row.kind}' : ''}');
      if (row.folderPath != null && row.folderPath!.trim().isNotEmpty) {
        sb.writeln('目录：${row.folderPath}');
      }
      final String content = row.content.trim();
      if (content.isNotEmpty) {
        sb.writeln(
          '正文摘录：${content.length > 400 ? '${content.substring(0, 400)}…' : content}',
        );
      }
      return sb.toString().trim();
    }
    final FileLibraryEntryV2Row? fileRow = await (data.recordsDatabase.select(
      data.recordsDatabase.fileLibraryEntriesV2,
    )..where((t) => t.id.equals(recordId))).getSingleOrNull();
    if (fileRow != null && fileRow.deletedAt == null) {
      final StringBuffer sb = StringBuffer()
        ..writeln('资料文件：${fileRow.title}（${fileRow.fileType}）')
        ..writeln('大小：${fileRow.originalFileSize} 字节');
      final String summary = fileRow.summary.trim().isNotEmpty
          ? fileRow.summary.trim()
          : fileRow.extractedText.trim();
      if (summary.isNotEmpty) {
        sb.writeln(
          '摘要：${summary.length > 300 ? '${summary.substring(0, 300)}…' : summary}',
        );
      }
      return sb.toString().trim();
    }
    return null;
  }

  Future<String?> _resolveAutomationRule(String ruleId) async {
    final PartnerDataLayer? data = layer;
    if (data == null) return null;
    final RoutineStore store = RoutineStore(database: data.partnerDatabase);
    final RoutineRow? routine = await (store.database.select(
      store.database.routines,
    )..where((t) => t.id.equals(ruleId))).getSingleOrNull();
    if (routine != null) {
      return '例行任务：${routine.title}\n'
          '启用状态：${routine.active == 1 ? '已开启' : '已停用'}\n'
          '频率说明：${routine.rrule}\n'
          '指令说明：${routine.prompt}';
    }
    return null;
  }
}
