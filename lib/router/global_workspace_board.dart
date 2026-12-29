/// 全局工作区与活跃任务动态看板（§5.1）：注入 `<partner_senses>` 动态区，永不进 `PersonaSnapshot`。
///
/// 融合「静态工作区总览（宿主动静摘要）」与「动态活跃/待验收/卡住任务」，
/// 总预算硬顶 2,400 字（静态总览与活跃任务协同切分），让伙伴每轮一眼掌握全局进展。
library;

import '../data/db/databases.dart';
import '../worker/mission_board/mission_ack_sync.dart';
import '../worker/models/workpad_proof_models.dart' show MissionReviewState;
import '../worker/report_tool.dart' show ReportState;
import '../worker/stopped_unreported_tracker.dart';

/// 动态全局看板硬字符上限（§5.1）。
const int kGlobalWorkspaceBoardMaxChars = 2400;

/// 静态工作区总览默认分配上限（留足空间给活跃任务）。
const int kGlobalWorkspaceStaticBudgetChars = 1200;

/// 看板标题行。
const String kGlobalWorkspaceBoardHeader = '[全局工作区与活跃任务看板]';

/// 一条进入看板的动态任务条目（活跃中 / 待验收 / 卡住需拍板）。
class GlobalBoardMissionItem {
  const GlobalBoardMissionItem({
    required this.title,
    required this.statusLabel,
    this.workspaceLabel = '',
    this.summary = '',
    this.updatedAt = '',
  });

  final String title;
  final String statusLabel;
  final String workspaceLabel;
  final String summary;
  final String updatedAt;
}

/// 组装 `[全局工作区与活跃任务看板]` 文本；两端均为空时返回空串，绝不超 [maxChars]。
String buildGlobalWorkspaceBoardText({
  required String workspaceOverview,
  required List<GlobalBoardMissionItem> activeMissions,
  int maxChars = kGlobalWorkspaceBoardMaxChars,
}) {
  if (maxChars <= kGlobalWorkspaceBoardHeader.length) return '';
  final String staticClean = workspaceOverview.trim();
  final List<String> missionLines = <String>[
    for (final GlobalBoardMissionItem m in activeMissions)
      if (m.title.trim().isNotEmpty) _formatMissionLine(m),
  ];
  if (staticClean.isEmpty && missionLines.isEmpty) return '';

  final List<String> sections = <String>[kGlobalWorkspaceBoardHeader];
  int used = kGlobalWorkspaceBoardHeader.length;

  // 若无动态任务，静态总览可用满余量；否则为其预留静态份额，优先保障动态活跃任务完整呈现。
  final int staticCap = missionLines.isEmpty
      ? (maxChars - used - 1)
      : (kGlobalWorkspaceStaticBudgetChars < (maxChars - used - 1)
            ? kGlobalWorkspaceStaticBudgetChars
            : (maxChars - used - 1));

  if (staticClean.isNotEmpty && staticCap > 16) {
    final String fittedStatic = _clipByLines(staticClean, staticCap);
    if (fittedStatic.isNotEmpty) {
      sections.add(fittedStatic);
      used += 1 + fittedStatic.length;
    }
  }

  if (missionLines.isNotEmpty) {
    const String activeHeader = '当前活跃与待关注任务：';
    if (used + 1 + activeHeader.length <= maxChars) {
      final List<String> picked = <String>[activeHeader];
      int blockLen = activeHeader.length;
      final int remaining = maxChars - used - 1;
      bool truncated = false;
      for (final String line in missionLines) {
        final int cost = 1 + line.length;
        if (blockLen + cost > remaining) {
          truncated = true;
          break;
        }
        picked.add(line);
        blockLen += cost;
      }
      if (truncated && blockLen + 2 <= remaining) {
        picked.add('…');
      }
      if (picked.length > 1) {
        final String missionBlock = picked.join('\n');
        sections.add(missionBlock);
      }
    }
  }

  if (sections.length <= 1) return '';
  final String out = sections.join('\n');
  if (out.length <= maxChars) return out;
  return '${out.substring(0, maxChars - 1)}…';
}

String _formatMissionLine(GlobalBoardMissionItem m) {
  final String title = _oneLine(m.title);
  final String status = _oneLine(m.statusLabel);
  final String ws = _oneLine(m.workspaceLabel);
  final String summary = _clipInline(_oneLine(m.summary), 90);
  final List<String> headParts = <String>[
    if (status.isNotEmpty) '[$status]',
    title,
    if (ws.isNotEmpty) '（$ws）',
  ];
  final String head = headParts.join(' ');
  if (summary.isEmpty) return '- $head';
  return '- $head：$summary';
}

String _oneLine(String raw) => raw.replaceAll(RegExp(r'[\r\n\t]+'), ' ').trim();

String _clipInline(String text, int maxChars) {
  if (text.length <= maxChars) return text;
  if (maxChars <= 1) return '…';
  return '${text.substring(0, maxChars - 1)}…';
}

String _clipByLines(String raw, int maxChars) {
  if (raw.length <= maxChars) return raw;
  final List<String> lines = raw.split('\n');
  final List<String> kept = <String>[];
  int used = 0;
  for (final String line in lines) {
    final int cost = kept.isEmpty ? line.length : 1 + line.length;
    if (used + cost > maxChars) {
      if (kept.isEmpty && maxChars > 1) {
        kept.add('${line.substring(0, maxChars - 1)}…');
      } else if (used + 2 <= maxChars) {
        kept.add('…');
      }
      break;
    }
    kept.add(line);
    used += cost;
  }
  return kept.join('\n');
}

/// 进程级全局看板读取注册表（解耦 `lib/router/` 与 `lib/worker/`/`lib/data/`）。
abstract final class GlobalWorkspaceBoardRegistry {
  static Future<String> Function(String personaKey)? _asyncReader;

  /// 注册异步看板读取器（装配层在 `RouterAssembler.assemble` 注入）。
  static void setAsyncReader(
    Future<String> Function(String personaKey)? reader,
  ) {
    _asyncReader = reader;
  }

  /// 读取某伙伴当前轮动态全局看板文本；未注册或异常时返回空串，绝不阻断对话。
  static Future<String> readAsyncFor(String personaKey) async {
    final Future<String> Function(String personaKey)? reader = _asyncReader;
    if (reader == null) return '';
    try {
      final String text = (await reader(personaKey)).trim();
      if (text.length <= kGlobalWorkspaceBoardMaxChars) return text;
      return '${text.substring(0, kGlobalWorkspaceBoardMaxChars - 1)}…';
    } on Object {
      return '';
    }
  }

  /// 仅供测试重置。
  static void reset() {
    _asyncReader = null;
  }
}

/// 从 `worker_assignments`、`host_session_mirror` 与 `host_session_reports`
/// 实时组装 2,400 字动态全局看板，并按 `MissionControlSyncCoordinator` 水位线与
/// 已收起错误记录保持与掌控板实时一致。
Future<String> buildGlobalWorkspaceBoardFromDb({
  required PartnerDatabase db,
  required String personaKey,
  required String workspaceOverview,
  int maxChars = kGlobalWorkspaceBoardMaxChars,
  MissionControlSyncCoordinator? ackCoordinator,
}) async {
  final MissionControlSyncCoordinator acks =
      ackCoordinator ?? MissionControlSyncCoordinator.shared;
  final List<GlobalBoardMissionItem> missions = <GlobalBoardMissionItem>[];
  final Set<String> seenSessionIds = <String>{};
  try {
    final List<HostSessionMirrorRow> mirrors =
        await db.select(db.hostSessionMirror).get();
    final Map<String, HostSessionMirrorRow> mirrorById =
        <String, HostSessionMirrorRow>{
          for (final HostSessionMirrorRow m in mirrors) m.sessionId: m,
        };
    final List<HostSessionReportRow> reports =
        await db.select(db.hostSessionReports).get();
    final Map<String, HostSessionReportRow> latestReportBySession =
        <String, HostSessionReportRow>{};
    for (final HostSessionReportRow rep in reports) {
      final HostSessionReportRow? existing =
          latestReportBySession[rep.sessionId];
      if (existing == null || rep.seq > existing.seq) {
        latestReportBySession[rep.sessionId] = rep;
      }
    }

    final List<WorkerAssignmentRow> assignments =
        await db.select(db.workerAssignments).get();
    final List<({WorkerAssignmentRow row, String status, String summary})>
    activeRows = <({WorkerAssignmentRow row, String status, String summary})>[];
    for (final WorkerAssignmentRow r in assignments) {
      if (r.archivedAt != null) continue;
      if (r.personaKey != personaKey) continue;
      final String sid = r.sessionId.trim();
      final HostSessionMirrorRow? mirror =
          sid.isEmpty ? null : mirrorById[sid];
      final HostSessionReportRow? latestRep =
          sid.isEmpty ? null : latestReportBySession[sid];
      final String ackKey = sid.isNotEmpty ? sid : 'assignment:${r.id}';
      final int latestSeq = latestRep?.seq ?? (r.reopenCount + 1);
      final MissionAck? latestAck = acks.latestAckOf(ackKey);
      final DateTime? reportTime = r.latestReportAt != null
          ? DateTime.tryParse(r.latestReportAt!)
          : null;
      final bool reportNewerThanAck =
          latestRep == null &&
          latestAck != null &&
          reportTime != null &&
          reportTime.isAfter(latestAck.at);
      final String? state = r.latestReportState ?? latestRep?.state;
      final bool isFailed =
          r.dispatchFailureCode != null ||
          r.activity == 'error' ||
          state == ReportState.failed.wire;
      final bool isPendingReview =
          r.reviewState == MissionReviewState.pendingReview.wireValue ||
          state == ReportState.completed.wire &&
              r.reviewState != MissionReviewState.approved.wireValue;
      final StoppedUnreportedRecord? stoppedRec =
          sid.isEmpty ? null : StoppedUnreportedRegistry.shared.lookup(sid);
      final bool isStoppedUnreported =
          !isFailed &&
          r.activity != 'working' &&
          r.reviewState != MissionReviewState.approved.wireValue &&
          state != ReportState.completed.wire &&
          (mirror?.lastStopReason ==
                  StoppedUnreportedTracker.kStopReasonStoppedUnreported ||
              stoppedRec != null);
      final bool stoppedNewerThanAck =
          latestRep == null &&
          latestAck != null &&
          stoppedRec != null &&
          stoppedRec.convergedAt.isAfter(latestAck.at);

      if (isFailed) {
        if (!reportNewerThanAck && acks.isErrorDismissed(ackKey, latestSeq)) {
          continue;
        }
      } else if (isPendingReview) {
        if (!reportNewerThanAck && acks.isRead(ackKey, latestSeq)) continue;
      } else if (isStoppedUnreported) {
        if (!stoppedNewerThanAck && acks.isRead(ackKey, latestSeq)) continue;
      } else {
        if (r.stopState == 'stopped') continue;
        final bool isActive =
            r.activity == 'working' ||
            state == ReportState.waitingHuman.wire ||
            state == ReportState.blocked.wire ||
            state == ReportState.progress.wire;
        if (!isActive) continue;
      }

      final String status;
      if (state == ReportState.waitingHuman.wire) {
        status = '待拍板';
      } else if (state == ReportState.blocked.wire) {
        status = '已卡住';
      } else if (isFailed) {
        status = '异常待处理';
      } else if (isStoppedUnreported) {
        status = '已停下，未汇报';
      } else if (isPendingReview) {
        status = '新交付';
      } else if (r.activity == 'working' || state == ReportState.progress.wire) {
        status = '进行中';
      } else {
        status = '待跟进';
      }

      final String summary = (r.plainSummary ??
              r.latestReportSummary ??
              stoppedRec?.lastReplyExcerpt ??
              latestRep?.summary ??
              '')
          .trim();
      activeRows.add((row: r, status: status, summary: summary));
    }

    activeRows.sort((a, b) => b.row.updatedAt.compareTo(a.row.updatedAt));
    for (final entry in activeRows.take(12)) {
      if (entry.row.sessionId.trim().isNotEmpty) {
        seenSessionIds.add(entry.row.sessionId.trim());
      }
      missions.add(
        GlobalBoardMissionItem(
          title: entry.row.title,
          statusLabel: entry.status,
          workspaceLabel:
              entry.row.workspaceId == 'default' ? '' : entry.row.workspaceId,
          summary: entry.summary,
          updatedAt: entry.row.updatedAt,
        ),
      );
    }

    final List<({HostSessionMirrorRow mirror, String status, String summary})>
    activeMirrors =
        <({HostSessionMirrorRow mirror, String status, String summary})>[];
    for (final HostSessionMirrorRow m in mirrors) {
      if (seenSessionIds.contains(m.sessionId)) continue;
      if (m.hierarchyDepth > 0) continue;
      final HostSessionReportRow? latestRep =
          latestReportBySession[m.sessionId];
      final int latestSeq = latestRep?.seq ?? 1;
      final StoppedUnreportedRecord? stoppedRec =
          StoppedUnreportedRegistry.shared.lookup(m.sessionId);
      final bool isError =
          m.activity == 'error' ||
          m.lastStopReason == 'error' ||
          latestRep?.state == ReportState.failed.wire;
      final bool isStoppedUnreported =
          !isError &&
          m.activity != 'working' &&
          (m.lastStopReason ==
                  StoppedUnreportedTracker.kStopReasonStoppedUnreported ||
              stoppedRec != null);
      final bool isPendingReview =
          !isError &&
          !isStoppedUnreported &&
          latestRep?.reviewState == MissionReviewState.pendingReview.wireValue;
      final bool isWaitingHuman =
          latestRep?.state == ReportState.waitingHuman.wire;
      final bool isBlocked = latestRep?.state == ReportState.blocked.wire;
      final bool isRunning =
          m.activity == 'working' ||
          m.lastStopReason == 'waiting_children' ||
          m.lastStopReason == 'waiting_subagents';

      if (isError) {
        if (acks.isErrorDismissed(m.sessionId, latestSeq)) continue;
      } else if (isStoppedUnreported || isPendingReview) {
        if (acks.isRead(m.sessionId, latestSeq)) continue;
      } else if (!isRunning && !isWaitingHuman && !isBlocked) {
        continue;
      }

      final String status;
      if (isWaitingHuman) {
        status = '待拍板';
      } else if (isBlocked) {
        status = '已卡住';
      } else if (isError) {
        status = '电脑端异常';
      } else if (isStoppedUnreported) {
        status = '已停下，未汇报';
      } else if (isPendingReview) {
        status = '新交付';
      } else if (m.activity == 'working') {
        status = '电脑端运行中';
      } else if (m.lastStopReason == 'waiting_children' ||
          m.lastStopReason == 'waiting_subagents') {
        status = '等待子会话';
      } else {
        status = '活跃';
      }

      final String summary = (stoppedRec?.lastReplyExcerpt ??
              latestRep?.summary ??
              '')
          .trim();
      activeMirrors.add((mirror: m, status: status, summary: summary));
    }

    activeMirrors.sort(
      (a, b) => b.mirror.observedAt.compareTo(a.mirror.observedAt),
    );
    for (final entry in activeMirrors.take(8)) {
      final HostSessionMirrorRow m = entry.mirror;
      final String title = m.title.trim().isEmpty ? m.sessionId : m.title.trim();
      missions.add(
        GlobalBoardMissionItem(
          title: title,
          statusLabel: entry.status,
          workspaceLabel: m.workspaceId,
          summary: entry.summary,
          updatedAt: m.observedAt,
        ),
      );
    }
  } on Object {
    // 读库异常不阻断对话，退回静态工作区总览。
  }
  return buildGlobalWorkspaceBoardText(
    workspaceOverview: workspaceOverview,
    activeMissions: missions,
    maxChars: maxChars,
  );
}
