/// 宿主会话镜像、全会话观察、审批防抖与空闲核查共用的事务仓储。
library;

import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart';

import '../../core/events/partner_domain_event_bus.dart';
import '../../worker/models/workpad_proof_models.dart';
import '../../worker/report_tool.dart';
import 'databases.dart';

/// 宿主会话镜像与只读派活查询仓储。
class HostSessionMirrorStore {
  HostSessionMirrorStore({
    required this.db,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final PartnerDatabase db;
  final DateTime Function() _clock;

  String _iso(DateTime at) => at.toIso8601String();

  /// `last_stop_reason` 的闭集（契约 `09` §9.1.2 扩列，含看板手动停止、结项与停下未汇报）。
  static const Set<String> stopReasons = <String>{
    'completed',
    'error',
    'human_abort',
    'human_completed',
    'waiting_children',
    'waiting_subagents',
    'continuity_retrying',
    'stopped_unreported',
    'idle',
  };

  /// 按会话 id 查工作线行；没有则 null。
  Future<WorkerAssignmentRow?> rowOf(String sessionId) {
    return (db.select(db.workerAssignments)
          ..where((t) => t.sessionId.equals(sessionId))
          ..limit(1))
        .getSingleOrNull();
  }

  /// 旧记录可由同一会话的镜像补证，互相矛盾或归属未知的记录不可修改。
  Future<bool> ownsSession(String id, String host) async {
    if (host.trim().isEmpty) return false;
    final mirror = await mirrorOf(id);
    if (mirror != null && mirror.hostId != host) return false;
    final row = await rowOf(id);
    return row == null || (row.hostId ?? mirror?.hostId) == host;
  }

  /// 换壳时同时保护交接两端；旧调用仍可沿用既有归属。
  Future<void> markHandedOff(
    String sessionId, {
    required String handedOffToSessionId,
    String? hostId,
  }) => db.transaction(() async {
    final oldId = sessionId.trim(), newId = handedOffToSessionId.trim();
    if (oldId.isEmpty || newId.isEmpty || oldId == newId) return;
    if (hostId != null && (!await ownsSession(oldId, hostId) ||
        !await ownsSession(newId, hostId))) {
      return;
    }
    await upsertMirror(
      sessionId: oldId, hostId: hostId, handedOffToSessionId: newId,
      touchObservedIfUnchanged: false,
    );
    await (db.update(db.workerAssignments)..where((t) => t.sessionId.equals(oldId)))
        .write(WorkerAssignmentsCompanion(
          handedOffToSessionId: Value<String?>(newId),
          updatedAt: Value<String>(_iso(_clock())),
        ));
  });

  /// 宿主会话镜像全量（`list_all_sessions` 统一视图用，只读）。
  Future<List<HostSessionMirrorRow>> listMirrors() async {
    return db.select(db.hostSessionMirror).get();
  }

  /// 该会话的宿主镜像行；没有则 null。
  Future<HostSessionMirrorRow?> mirrorOf(String sessionId) {
    return (db.select(db.hostSessionMirror)
          ..where((t) => t.sessionId.equals(sessionId))
          ..limit(1))
        .getSingleOrNull();
  }

  /// 批量按会话 id 读取宿主镜像行（消除列表 N+1 查库）。
  Future<Map<String, HostSessionMirrorRow>> mirrorsByIds(
    Iterable<String> sessionIds, {
    String? hostId,
  }) async {
    if (hostId != null && hostId.trim().isEmpty) return const {};
    final List<String> unique = <String>{
      for (final String raw in sessionIds)
        if (raw.trim().isNotEmpty) raw.trim(),
    }.toList(growable: false);
    if (unique.isEmpty) return const <String, HostSessionMirrorRow>{};
    final Map<String, HostSessionMirrorRow> out =
        <String, HostSessionMirrorRow>{};
    const int chunkSize = 400;
    for (int i = 0; i < unique.length; i += chunkSize) {
      final int end =
          i + chunkSize > unique.length ? unique.length : i + chunkSize;
      final List<String> chunk = unique.sublist(i, end);
      final List<HostSessionMirrorRow> rows = await (db.select(
        db.hostSessionMirror,
      )..where((t) => hostId == null
          ? t.sessionId.isIn(chunk)
          : t.sessionId.isIn(chunk) & t.hostId.equals(hostId))).get();
      for (final HostSessionMirrorRow row in rows) {
        out[row.sessionId] = row;
      }
    }
    return out;
  }

  /// 按会话 ID 批量移除宿主镜像行（仅供调试态 UI Atlas 无痕还原使用）。
  Future<int> deleteMirrorsByIds(Iterable<String> sessionIds) async {
    final List<String> ids = <String>{
      for (final String raw in sessionIds)
        if (raw.trim().isNotEmpty) raw.trim(),
    }.toList(growable: false);
    if (ids.isEmpty) return 0;
    return (db.delete(
      db.hostSessionMirror,
    )..where((t) => t.sessionId.isIn(ids))).go();
  }

  /// 批量按会话 id 读取工作线行（消除 `list_all_sessions` N+1 查库）。
  Future<Map<String, WorkerAssignmentRow>> rowsBySessionIds(
    Iterable<String> sessionIds,
  ) async {
    final List<String> unique = <String>{
      for (final String raw in sessionIds)
        if (raw.trim().isNotEmpty) raw.trim(),
    }.toList(growable: false);
    if (unique.isEmpty) return const <String, WorkerAssignmentRow>{};
    final Map<String, WorkerAssignmentRow> out =
        <String, WorkerAssignmentRow>{};
    const int chunkSize = 400;
    for (int i = 0; i < unique.length; i += chunkSize) {
      final int end =
          i + chunkSize > unique.length ? unique.length : i + chunkSize;
      final List<String> chunk = unique.sublist(i, end);
      final List<WorkerAssignmentRow> rows = await (db.select(
        db.workerAssignments,
      )..where((t) => t.sessionId.isIn(chunk))).get();
      for (final WorkerAssignmentRow row in rows) {
        out[row.sessionId] = row;
      }
    }
    return out;
  }

  /// 沿换壳交接链（`handed_off_to_session_id`）解析最新活跃根会话（最多 [maxHops] 跳防环）。
  Future<String> resolveCanonicalLatestRoot(
    String sessionId, {
    int maxHops = 8,
  }) async {
    final String start = sessionId.trim();
    if (start.isEmpty) return '';
    String current = start;
    final Set<String> visited = <String>{current};
    for (int hop = 0; hop < maxHops; hop++) {
      final HostSessionMirrorRow? mirror = await mirrorOf(current);
      String? next = mirror?.handedOffToSessionId?.trim();
      if (next == null || next.isEmpty) {
        final WorkerAssignmentRow? assignment = await rowOf(current);
        next = assignment?.handedOffToSessionId?.trim();
      }
      if (next == null || next.isEmpty || visited.contains(next)) break;
      visited.add(next);
      current = next;
    }
    return current;
  }

  /// 读取全库换壳交接前向映射（`oldSessionId -> newSessionId`），合并镜像表与工作线表。
  Future<Map<String, String>> handoffForwardMap({String? hostId}) async {
    if (hostId != null && hostId.trim().isEmpty) return const {};
    final Map<String, String> forward = <String, String>{};
    void merge(String id, String? target) {
      final String from = id.trim(), to = (target ?? '').trim();
      if (from.isNotEmpty && to.isNotEmpty && from != to) forward[from] = to;
    }
    final assignments = db.select(db.workerAssignments);
    final mirrors = db.select(db.hostSessionMirror);
    assignments.where((t) => t.handedOffToSessionId.isNotNull() &
        (hostId == null ? const Constant(true) : t.hostId.equals(hostId)));
    mirrors.where((t) => t.handedOffToSessionId.isNotNull() &
        (hostId == null ? const Constant(true) : t.hostId.equals(hostId)));
    for (final row in await assignments.get()) {
      merge(row.sessionId, row.handedOffToSessionId);
    }
    for (final row in await mirrors.get()) {
      merge(row.sessionId, row.handedOffToSessionId);
    }
    return Map<String, String>.unmodifiable(forward);
  }

  /// 批量按根会话 id 聚合其名下全部派发子会话（含同换壳链前代根派出的子会话）。
  ///
  /// 返回值以请求中的规范根 id 为键；单组按运行中优先、最近观测倒序排列，不把根会话本身或其换壳前代误计入子任务列表。
  Future<Map<String, List<HostSessionMirrorRow>>> childrenByRootIds(
    Iterable<String> rootIds,
  ) async {
    final Set<String> requestedRoots = <String>{
      for (final String raw in rootIds)
        if (raw.trim().isNotEmpty) raw.trim(),
    };
    if (requestedRoots.isEmpty) {
      return const <String, List<HostSessionMirrorRow>>{};
    }

    // 读取所有含换壳指向的镜像/工作线行，把指向 requestedRoots（或其前代）的整条换壳链归拢。
    final Map<String, String> handoffNext = await handoffForwardMap();

    String followHandoff(String id) {
      String cur = id;
      final Set<String> seen = <String>{cur};
      for (int i = 0; i < 8; i++) {
        final String? next = handoffNext[cur];
        if (next == null || seen.contains(next)) break;
        seen.add(next);
        cur = next;
      }
      return cur;
    }

    // 映射：任意历史壳或当前根 id -> 调用方请求的归属键。
    final Map<String, String> aliasToRequestedRoot = <String, String>{
      for (final String r in requestedRoots) r: r,
    };
    final Map<String, String> canonicalByRequested = <String, String>{
      for (final String r in requestedRoots) r: followHandoff(r),
    };
    final Map<String, String> requestedByCanonical = <String, String>{};
    for (final MapEntry<String, String> e in canonicalByRequested.entries) {
      requestedByCanonical.putIfAbsent(e.value, () => e.key);
      aliasToRequestedRoot.putIfAbsent(e.value, () => e.key);
    }
    for (final String from in handoffNext.keys) {
      final String latest = followHandoff(from);
      final String? owner =
          requestedRoots.contains(latest) ? latest : requestedByCanonical[latest];
      if (owner != null) {
        aliasToRequestedRoot[from] = owner;
      }
    }

    final List<String> expandedRoots = aliasToRequestedRoot.keys.toList(
      growable: false,
    );
    final Map<String, Map<String, HostSessionMirrorRow>> grouped =
        <String, Map<String, HostSessionMirrorRow>>{};
    const int chunkSize = 400;
    for (int i = 0; i < expandedRoots.length; i += chunkSize) {
      final int end = i + chunkSize > expandedRoots.length
          ? expandedRoots.length
          : i + chunkSize;
      final List<String> chunk = expandedRoots.sublist(i, end);
      final List<HostSessionMirrorRow> rows = await (db.select(
        db.hostSessionMirror,
      )..where(
            (t) => t.rootSessionId.isIn(chunk) | t.dispatchedParentId.isIn(chunk),
          ))
          .get();
      for (final HostSessionMirrorRow row in rows) {
        final String sid = row.sessionId.trim();
        if (sid.isEmpty) continue;
        final String? parent = row.dispatchedParentId?.trim();
        final String? root = row.rootSessionId?.trim();
        final String? targetRoot =
            (parent != null && parent.isNotEmpty ? aliasToRequestedRoot[parent] : null) ??
            (root != null && root.isNotEmpty ? aliasToRequestedRoot[root] : null);
        if (targetRoot == null) continue;
        // 根本身及同条换壳链上的前/后代壳不算子任务。
        if (sid == targetRoot || aliasToRequestedRoot[sid] == targetRoot) {
          continue;
        }
        grouped
            .putIfAbsent(targetRoot, () => <String, HostSessionMirrorRow>{})
            .putIfAbsent(sid, () => row);
      }
    }

    final Map<String, List<HostSessionMirrorRow>> out =
        <String, List<HostSessionMirrorRow>>{};
    for (final MapEntry<String, Map<String, HostSessionMirrorRow>> entry
        in grouped.entries) {
      final List<HostSessionMirrorRow> list = entry.value.values.toList()
        ..sort((HostSessionMirrorRow a, HostSessionMirrorRow b) {
          final bool aw = a.activity == 'working';
          final bool bw = b.activity == 'working';
          if (aw != bw) return aw ? -1 : 1;
          final int byObs = b.observedAt.compareTo(a.observedAt);
          if (byObs != 0) return byObs;
          return a.sessionId.compareTo(b.sessionId);
        });
      out[entry.key] = List<HostSessionMirrorRow>.unmodifiable(list);
    }
    return out;
  }

  /// 把一批写入包在同一个 SQLite 事务里（减少周期同步的盘落次）。
  Future<T> runInTransaction<T>(Future<T> Function() action) =>
      db.transaction(action);

  /// 写入或更新一条宿主会话镜像（`host_session_mirror`）。
  ///
  /// 同一主键不能更换归属（包括空与已知之间）：在同一事务中判定并写入。
  /// 不传 [hostId] 的旧调用沿用原归属；其他未传字段保持原值。
  /// [isSubagent] 是三态：null 保持旧值、true 写 1、false 写 0，未知不得压成「不是」。
  Future<void> upsertMirror({
    required String sessionId,
    String? hostId,
    String? title,
    String? workspaceId,
    String? dispatchedParentId,
    String? activity,
    int? lastSeenSeq,
    String? rootSessionId,
    int? hierarchyDepth,
    String? subagentSummaryJson,
    String? lastStopReason,
    String? lastIdleAt,
    String? handedOffToSessionId,
    bool? isSubagent,
    bool touchObservedIfUnchanged = true,
  }) => db.transaction(() async {
    if (lastStopReason != null && !stopReasons.contains(lastStopReason)) {
      throw ArgumentError.value(
        lastStopReason,
        'lastStopReason',
        '不在闭集内：${stopReasons.join(' / ')}',
      );
    }

    final HostSessionMirrorRow? existing = await mirrorOf(sessionId);
    if (existing != null && hostId != null && hostId != existing.hostId) return;
    final String observedAt = _iso(_clock());

    if (existing == null) {
      await db.into(db.hostSessionMirror).insert(
        HostSessionMirrorCompanion.insert(
          sessionId: sessionId,
          hostId: hostId ?? '',
          title: title ?? '',
          workspaceId: workspaceId ?? '',
          dispatchedParentId: Value<String?>(dispatchedParentId),
          activity: activity ?? '',
          lastSeenSeq: lastSeenSeq ?? 0,
          observedAt: observedAt,
          rootSessionId: Value<String?>(rootSessionId),
          hierarchyDepth: Value<int>(hierarchyDepth ?? 0),
          subagentSummaryJson: Value<String?>(subagentSummaryJson),
          lastStopReason: Value<String?>(lastStopReason),
          lastIdleAt: Value<String?>(lastIdleAt),
          handedOffToSessionId: Value<String?>(handedOffToSessionId),
          isSubagent: Value<int>(isSubagent == true ? 1 : 0),
        ),
      );
      return;
    }

    if (!touchObservedIfUnchanged) {
      final bool unchanged = (title == null || title == existing.title) &&
          (workspaceId == null || workspaceId == existing.workspaceId) &&
          (dispatchedParentId == null ||
              dispatchedParentId == existing.dispatchedParentId) &&
          (activity == null || activity == existing.activity) &&
          (lastSeenSeq == null || lastSeenSeq == existing.lastSeenSeq) &&
          (rootSessionId == null || rootSessionId == existing.rootSessionId) &&
          (hierarchyDepth == null ||
              hierarchyDepth == existing.hierarchyDepth) &&
          (subagentSummaryJson == null ||
              subagentSummaryJson == existing.subagentSummaryJson) &&
          (lastStopReason == null ||
              lastStopReason == existing.lastStopReason) &&
          (lastIdleAt == null || lastIdleAt == existing.lastIdleAt) &&
          (handedOffToSessionId == null ||
              handedOffToSessionId == existing.handedOffToSessionId) &&
          (isSubagent == null || isSubagent == (existing.isSubagent == 1));
      if (unchanged) return;
    }

    await (db.update(db.hostSessionMirror)..where(
          (t) => t.sessionId.equals(sessionId),
        ))
        .write(
          HostSessionMirrorCompanion(
            title: title == null
                ? const Value<String>.absent()
                : Value<String>(title),
            workspaceId: workspaceId == null
                ? const Value<String>.absent()
                : Value<String>(workspaceId),
            dispatchedParentId: dispatchedParentId == null
                ? const Value<String?>.absent()
                : Value<String?>(dispatchedParentId),
            activity: activity == null
                ? const Value<String>.absent()
                : Value<String>(activity),
            lastSeenSeq: lastSeenSeq == null
                ? const Value<int>.absent()
                : Value<int>(lastSeenSeq),
            observedAt: Value<String>(observedAt),
            rootSessionId: rootSessionId == null
                ? const Value<String?>.absent()
                : Value<String?>(rootSessionId),
            hierarchyDepth: hierarchyDepth == null
                ? const Value<int>.absent()
                : Value<int>(hierarchyDepth),
            subagentSummaryJson: subagentSummaryJson == null
                ? const Value<String?>.absent()
                : Value<String?>(subagentSummaryJson),
            lastStopReason: lastStopReason == null
                ? const Value<String?>.absent()
                : Value<String?>(lastStopReason),
            lastIdleAt: lastIdleAt == null
                ? const Value<String?>.absent()
                : Value<String?>(lastIdleAt),
            handedOffToSessionId: handedOffToSessionId == null
                ? const Value<String?>.absent()
                : Value<String?>(handedOffToSessionId),
            isSubagent: isSubagent == null
                ? const Value<int>.absent()
                : Value<int>(isSubagent ? 1 : 0),
          ),
        );
  });

  /// 看板直操「停止」的显式领域状态写入口（W4A）：
  /// 安全更新 `activity = 'idle'`、`last_stop_reason = 'human_abort'` 与 `last_idle_at`，
  /// 保留既有 `workspace_id` / `dispatched_parent_id` / `root_session_id` / `hierarchy_depth`，
  /// 并广播域事件让掌控看板即时刷新，维护 `upsertMirror` 唯一写入方架构边界。
  Future<void> markBoardStopped(
    String sessionId, {
    String? title,
    DateTime? at,
  }) => _markBoardTerminal(
    sessionId,
    stopReason: 'human_abort',
    title: title,
    at: at,
  );

  /// 看板直操「已完成」结项下板的显式领域状态写入口（W4A）：
  /// 安全更新 `activity = 'idle'`、`last_stop_reason = 'human_completed'` 与 `last_idle_at`，
  /// 保留既有血缘与工作区字段，并广播域事件即时刷新掌控看板。
  Future<void> markBoardCompleted(String sessionId, {String? title, DateTime? at}) =>
      _markBoardTerminal(sessionId, stopReason: 'human_completed', title: title, at: at);

  /// 看板快车道续跑/重试后将本地镜像翻回 `working`，避免状态短时滞后。
  Future<void> markBoardWorking(String sessionId, {String? title}) =>
      upsertMirror(sessionId: sessionId, title: title, activity: 'working', touchObservedIfUnchanged: false);

  Future<void> _markBoardTerminal(
    String sessionId, {
    required String stopReason,
    String? title,
    DateTime? at,
  }) async {
    final String sid = sessionId.trim();
    if (sid.isEmpty) return;
    final DateTime now = at ?? _clock();
    final String nowIso = _iso(now);
    final HostSessionMirrorRow? existing = await mirrorOf(sid);
    final String? effectiveTitle =
        (existing == null || existing.title.trim().isEmpty) &&
                title != null &&
                title.trim().isNotEmpty
            ? title.trim()
            : null;
    await upsertMirror(
      sessionId: sid,
      title: effectiveTitle,
      activity: 'idle',
      lastStopReason: stopReason,
      lastIdleAt: nowIso,
    );
    PartnerDomainEventBus.shared.emit(
      WorklineUpdatedEvent(
        assignmentId: sid,
        activity: 'idle',
        stopState: 'stopped',
        occurredAt: now,
      ),
    );
    PartnerDomainEventBus.shared.emit(
      HostSessionStateEvent(
        sessionId: sid,
        running: false,
        stopReason: stopReason,
        occurredAt: now,
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 宿主会话报告总账（`host_session_reports` v31 列读写）
  // ---------------------------------------------------------------------------

  /// 将计划列表与活目标板快照编码进 `plan_json`（无目标板时与旧版数组/null 形状逐字节兼容）。
  static String encodePlanAndWorkpadJson({
    List<ReportPlanItem>? plan,
    WorkpadSnapshot? workpad,
  }) {
    final bool hasWorkpad = workpad != null && workpad.isNotEmpty;
    if (!hasWorkpad) {
      if (plan == null) return 'null';
      return jsonEncode(<Object?>[
        for (final ReportPlanItem item in plan) item.toJson(),
      ]);
    }
    return jsonEncode(<String, Object?>{
      if (plan != null)
        'plan': <Object?>[
          for (final ReportPlanItem item in plan) item.toJson(),
        ],
      'workpad': workpad.toJson(),
    });
  }

  /// 容错解码 `plan_json` 中的计划列表（兼容旧版数组形态与新版 `{plan, workpad}` 封包）。
  static List<ReportPlanItem> decodePlanJson(String? raw) {
    if (raw == null || raw.trim().isEmpty || raw.trim() == 'null') {
      return const <ReportPlanItem>[];
    }
    try {
      final Object? decoded = jsonDecode(raw);
      final Object? rawList = decoded is Map ? decoded['plan'] : decoded;
      if (rawList is! List) return const <ReportPlanItem>[];
      final List<ReportPlanItem> items = <ReportPlanItem>[];
      for (final Object? entry in rawList) {
        final ReportPlanItem? item = ReportPlanItem.tryParse(entry);
        if (item != null) items.add(item);
      }
      return List<ReportPlanItem>.unmodifiable(items);
    } on FormatException {
      return const <ReportPlanItem>[];
    }
  }

  /// 容错解码 `plan_json` 中内嵌的活目标板快照；旧版数组/null 返回 [WorkpadSnapshot.empty]。
  static WorkpadSnapshot decodeWorkpadJson(String? raw) {
    if (raw == null || raw.trim().isEmpty || raw.trim() == 'null') {
      return WorkpadSnapshot.empty;
    }
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! Map) return WorkpadSnapshot.empty;
      return WorkpadSnapshot.tryFromJson(decoded['workpad']) ??
          WorkpadSnapshot.empty;
    } on FormatException {
      return WorkpadSnapshot.empty;
    }
  }

  /// 容错解码 `host_session_reports.proof_json`。
  static List<ProofItem> decodeProofJson(String? raw) =>
      ProofItem.decodeListJson(raw);

  /// 容错解码 `host_session_reports.review_state`。
  static MissionReviewState decodeReviewState(String? raw) =>
      MissionReviewState.tryParse(raw) ?? MissionReviewState.none;

  /// 按条件列出宿主会话报告行（按 `seq` 降序、`reported_at` 降序）。
  Future<List<HostSessionReportRow>> listReports({
    String? sessionId,
    String? personaKey,
  }) async {
    final SimpleSelectStatement<$HostSessionReportsTable, HostSessionReportRow>
        query = db.select(db.hostSessionReports);
    if (sessionId != null && personaKey != null) {
      query.where(
        (t) => t.sessionId.equals(sessionId) & t.personaKey.equals(personaKey),
      );
    } else if (sessionId != null) {
      query.where((t) => t.sessionId.equals(sessionId));
    } else if (personaKey != null) {
      query.where((t) => t.personaKey.equals(personaKey));
    }
    query.orderBy(<OrderClauseGenerator<$HostSessionReportsTable>>[
      ($HostSessionReportsTable t) => OrderingTerm.desc(t.seq),
      ($HostSessionReportsTable t) => OrderingTerm.desc(t.reportedAt),
    ]);
    return query.get();
  }

  /// 取单个会话最新一条宿主报告（优先 `seq` 最大、同序取 `reported_at` 最新）。
  Future<HostSessionReportRow?> latestReportForSession(String sessionId) async {
    final List<HostSessionReportRow> rows = await (db.select(
      db.hostSessionReports,
    )
          ..where((t) => t.sessionId.equals(sessionId))
          ..orderBy(<OrderClauseGenerator<$HostSessionReportsTable>>[
            ($HostSessionReportsTable t) => OrderingTerm.desc(t.seq),
            ($HostSessionReportsTable t) => OrderingTerm.desc(t.reportedAt),
          ])
          ..limit(1))
        .get();
    return rows.isEmpty ? null : rows.first;
  }

  /// 按会话聚合每条宿主会话的最新一条报告行（供 `MissionBoardAggregator` 一次性读全表）。
  Future<Map<String, HostSessionReportRow>> latestReportsBySession() async {
    final List<HostSessionReportRow> rows = await listReports();
    final Map<String, HostSessionReportRow> out =
        <String, HostSessionReportRow>{};
    for (final HostSessionReportRow row in rows) {
      out.putIfAbsent(row.sessionId, () => row);
    }
    return out;
  }

  /// 写入一条宿主会话报告行（幂等键为 `callId`，已存在时忽略，保留首次 `ingestedAt`）。
  Future<void> insertReport({
    required String callId,
    required String sessionId,
    required String personaKey,
    required String state,
    required String summary,
    required int seq,
    required String reportedAt,
    String? rootSessionId,
    String? parentSessionId,
    int hierarchyDepth = 0,
    String? assignmentId,
    bool expectsReply = false,
    String? planJson,
    String? nextText,
    String? blocker,
    List<ProofItem> proof = const <ProofItem>[],
    bool needsReview = false,
    MissionReviewState reviewState = MissionReviewState.none,
    bool mutedOnBoard = false,
    String? linkedTaskId,
    String? ingestedAt,
  }) async {
    await db.into(db.hostSessionReports).insert(
          HostSessionReportsCompanion.insert(
            callId: callId,
            sessionId: sessionId,
            rootSessionId: Value<String?>(rootSessionId),
            parentSessionId: Value<String?>(parentSessionId),
            hierarchyDepth: Value<int>(hierarchyDepth),
            personaKey: personaKey,
            assignmentId: Value<String?>(assignmentId),
            state: state,
            summary: summary,
            summaryHash: reportSummaryHash(state, summary),
            expectsReply: Value<int>(expectsReply ? 1 : 0),
            planJson: Value<String?>(planJson),
            nextText: Value<String?>(nextText),
            blocker: Value<String?>(blocker),
            seq: seq,
            reportedAt: reportedAt,
            ingestedAt: ingestedAt ?? _iso(_clock()),
            proofJson: Value<String>(ProofItem.encodeListJson(proof)),
            needsReview: Value<int>(needsReview ? 1 : 0),
            reviewState: Value<String>(reviewState.wireValue),
            mutedOnBoard: Value<int>(mutedOnBoard ? 1 : 0),
            linkedTaskId: Value<String?>(linkedTaskId),
          ),
          mode: InsertMode.insertOrIgnore,
        );
  }

  /// 更新宿主会话报告的看板状态列（`review_state` / `muted_on_board` / `linked_task_id` / `proof_json` / `needs_review`）。
  ///
  /// 若该会话尚无任何报告行（例如仅凭运行时长或阻塞提问自动上板的桌面自开会话），
  /// 自动落一条 `seq=0` 的轻量看板元数据锚行以持久化隐藏/验收态。
  Future<bool> updateSessionReportBoardState({
    required String sessionId,
    MissionReviewState? reviewState,
    bool? mutedOnBoard,
    String? linkedTaskId,
    bool clearLinkedTaskId = false,
    List<ProofItem>? incomingProof,
    bool? needsReview,
    String personaKey = '',
  }) async {
    final HostSessionReportRow? latest = await latestReportForSession(
      sessionId,
    );
    if (latest == null) {
      final HostSessionMirrorRow? mirror = await mirrorOf(sessionId);
      final String nowIso = _iso(_clock());
      await insertReport(
        callId: 'board-meta:$sessionId',
        sessionId: sessionId,
        rootSessionId: mirror?.rootSessionId ?? sessionId,
        parentSessionId: mirror?.dispatchedParentId,
        hierarchyDepth: mirror?.hierarchyDepth ?? 0,
        personaKey: personaKey,
        state: mirror?.activity == 'working' ? 'progress' : 'completed',
        summary: '',
        seq: 0,
        reportedAt: nowIso,
        ingestedAt: nowIso,
        proof: incomingProof ?? const <ProofItem>[],
        needsReview: needsReview ?? false,
        reviewState: reviewState ?? MissionReviewState.none,
        mutedOnBoard: mutedOnBoard ?? false,
        linkedTaskId: clearLinkedTaskId ? null : linkedTaskId,
      );
      PartnerDomainEventBus.shared.emit(
        WorklineUpdatedEvent(
          assignmentId: sessionId,
          activity: mirror?.activity == 'working' ? 'working' : 'idle',
          occurredAt: _clock(),
        ),
      );
      return true;
    }

    final List<ProofItem>? mergedProof = incomingProof == null
        ? null
        : (incomingProof.isEmpty
            ? const <ProofItem>[]
            : ProofItem.mergeProofItems(
                ProofItem.decodeListJson(latest.proofJson),
                incomingProof,
              ));

    final int updated = await (db.update(
      db.hostSessionReports,
    )..where((t) => t.callId.equals(latest.callId))).write(
      HostSessionReportsCompanion(
        reviewState: reviewState != null
            ? Value<String>(reviewState.wireValue)
            : const Value<String>.absent(),
        mutedOnBoard: mutedOnBoard != null
            ? Value<int>(mutedOnBoard ? 1 : 0)
            : const Value<int>.absent(),
        linkedTaskId: clearLinkedTaskId
            ? const Value<String?>(null)
            : (linkedTaskId != null
                ? Value<String?>(linkedTaskId)
                : const Value<String?>.absent()),
        proofJson: mergedProof != null
            ? Value<String>(ProofItem.encodeListJson(mergedProof))
            : const Value<String>.absent(),
        needsReview: needsReview != null
            ? Value<int>(needsReview ? 1 : 0)
            : const Value<int>.absent(),
      ),
    );
    if (updated > 0) {
      PartnerDomainEventBus.shared.emit(
        WorklineUpdatedEvent(
          assignmentId: sessionId,
          activity: latest.state == 'progress' ? 'working' : 'idle',
          occurredAt: _clock(),
        ),
      );
    }
    return updated > 0;
  }

  /// 更新宿主会话报告的验收态（便捷入口）。
  Future<bool> setReportReviewState(
    String sessionId,
    MissionReviewState state, {
    String personaKey = '',
  }) => updateSessionReportBoardState(
    sessionId: sessionId,
    reviewState: state,
    personaKey: personaKey,
  );

  /// 设置宿主会话在掌控看板上的隐藏标记（`muted_on_board`）。
  Future<bool> setReportMutedOnBoard(
    String sessionId,
    bool muted, {
    String personaKey = '',
  }) => updateSessionReportBoardState(
    sessionId: sessionId,
    mutedOnBoard: muted,
    personaKey: personaKey,
  );

  /// 设置宿主会话关联的清单任务 ID（供确认完成后自动勾销）。
  Future<bool> setReportLinkedTaskId(
    String sessionId,
    String? taskId, {
    String personaKey = '',
  }) => updateSessionReportBoardState(
    sessionId: sessionId,
    linkedTaskId: taskId,
    clearLinkedTaskId: taskId == null || taskId.trim().isEmpty,
    personaKey: personaKey,
  );
}
