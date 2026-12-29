/// 远控会话抽屉快照、筛选条件、工作区偏好、斜杠指令与权限档位模型。
library;

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart' show immutable;

import 'remote_session_summary.dart';

/// 远程斜杠指令条目（`commands/list`）。
@immutable
class RemoteSlashCommand {
  const RemoteSlashCommand({required this.name, this.description});

  final String name;
  final String? description;
}

/// 权限档位选项摘要（`permissionPresets/catalog`）。
@immutable
class RemotePermissionOption {
  const RemotePermissionOption({
    required this.value,
    required this.name,
    this.description,
  });

  final String value;
  final String name;
  final String? description;
}

/// 权限档位目录快照。
@immutable
class RemotePermissionCatalog {
  const RemotePermissionCatalog({
    required this.options,
    required this.defaultPreset,
  });

  final List<RemotePermissionOption> options;
  final String defaultPreset;
}

/// 按换壳交接前向链（`old -> new`）把派发子会话血缘归并到最新可见父会话。
///
/// 规则（防环最多 16 跳）：
/// - 仅处理真实派发子会话（`parentSessionId` / `dispatched_parent_id`）：若原父节点 `R1`
///   已换壳交接给 `R2`，则自动转挂到链上最新未归档可见节点 `R2`；
/// - 上下文续跑的旧主会话本身保持独立，不再伪装成子会话虚增子任务数。
({Map<String, String> parentBySession, Map<String, String> parentTitleBySession})
resolveRemoteLineageWithHandoffs({
  required Iterable<SessionSummary> sessions,
  required Map<String, String> mirrorParentBySession,
  required Map<String, String> mirrorTitleBySession,
  required Map<String, String> handoffForward,
  Set<String> archivedSessionIds = const <String>{},
  Map<String, String> workspaceBySession = const <String, String>{},
}) {
  final List<SessionSummary> list = sessions.toList(growable: false);
  final Set<String> visibleIds = <String>{
    for (final SessionSummary s in list) s.sessionId,
  };
  final Set<String> liveVisibleIds = <String>{
    for (final SessionSummary s in list)
      if (!archivedSessionIds.contains(s.sessionId)) s.sessionId,
  };
  final Map<String, String> titleById = <String, String>{
    for (final MapEntry<String, String> e in mirrorTitleBySession.entries)
      if (e.value.trim().isNotEmpty) e.key: e.value.trim(),
    for (final SessionSummary s in list)
      if ((s.title ?? '').trim().isNotEmpty) s.sessionId: s.title!.trim(),
  };

  String resolveLatest(String startId) {
    final String start = startId.trim();
    if (start.isEmpty) return '';
    final List<String> chain = <String>[start];
    final Set<String> visited = <String>{start};
    String cur = start;
    for (int hop = 0; hop < 16; hop++) {
      final String? next = handoffForward[cur]?.trim();
      if (next == null || next.isEmpty || visited.contains(next)) break;
      visited.add(next);
      chain.add(next);
      cur = next;
    }
    for (int i = chain.length - 1; i >= 0; i--) {
      if (liveVisibleIds.contains(chain[i])) return chain[i];
    }
    for (int i = chain.length - 1; i >= 0; i--) {
      if (visibleIds.contains(chain[i])) return chain[i];
    }
    return chain.last;
  }

  final Map<String, String> parentBySession = <String, String>{};
  final Map<String, String> parentTitleBySession = <String, String>{};

  for (final SessionSummary s in list) {
    final String sid = s.sessionId;
    // 派发血缘：原父节点沿换壳链自动转挂到最新可见继任者。
    final String? nativeParent = s.parentSessionId?.trim();
    final String? mirrorParent = mirrorParentBySession[sid]?.trim();
    final String? rawParent =
        (nativeParent != null && nativeParent.isNotEmpty)
            ? nativeParent
            : (mirrorParent != null && mirrorParent.isNotEmpty
                  ? mirrorParent
                  : null);
    if (rawParent == null || rawParent == sid) continue;
    final String resolvedParent = resolveLatest(rawParent);
    final String effectiveParent =
        (resolvedParent.isNotEmpty && resolvedParent != sid)
            ? resolvedParent
            : rawParent;
    if (effectiveParent == sid) continue;
    parentBySession[sid] = effectiveParent;
    final String? knownTitle = titleById[effectiveParent] ?? titleById[rawParent];
    if (knownTitle != null && knownTitle.isNotEmpty) {
      parentTitleBySession[sid] = knownTitle;
    }
  }

  return (
    parentBySession: parentBySession,
    parentTitleBySession: parentTitleBySession,
  );
}

/// 一次会话增量下发的截断摘要。
@immutable
class RemoteDrawerTruncation {
  const RemoteDrawerTruncation({
    required this.delivered,
    this.totalMatched,
    this.truncated = false,
  });

  static const RemoteDrawerTruncation empty = RemoteDrawerTruncation(delivered: 0);

  final int delivered;
  final int? totalMatched;
  final bool truncated;

  RemoteDrawerTruncation copyWith({
    int? delivered,
    int? totalMatched,
    bool? truncated,
  }) {
    return RemoteDrawerTruncation(
      delivered: delivered ?? this.delivered,
      totalMatched: totalMatched ?? this.totalMatched,
      truncated: truncated ?? this.truncated,
    );
  }
}

/// 远控工作区与会话抽屉聚合快照。
@immutable
class RemoteDrawerSnapshot {
  const RemoteDrawerSnapshot({
    required this.sessions,
    required this.workspaces,
    required this.archivedSessionIds,
    required this.pinnedSessionIds,
    this.pendingBySession = const <String, int>{},
    this.lastSeenSeqBySession = const <String, int>{},
    this.lastSeenAtBySession = const <String, DateTime>{},
    this.parentBySession = const <String, String>{},
    this.parentTitleBySession = const <String, String>{},
    this.handoffForward = const <String, String>{},
    this.subagentSessionIds = const <String>{},
    this.readOnly = false,
    this.truncation = RemoteDrawerTruncation.empty,
  });

  static const RemoteDrawerSnapshot empty = RemoteDrawerSnapshot(
    sessions: <SessionSummary>[],
    workspaces: <Workspace>[],
    archivedSessionIds: <String>{},
    pinnedSessionIds: <String>{},
  );

  final List<SessionSummary> sessions;
  final List<Workspace> workspaces;
  final Set<String> archivedSessionIds;
  final Set<String> pinnedSessionIds;

  /// 每会话等拍板的审批/提问条数（来自 `DshMux.pendingRequests` 按会话归并）。
  final Map<String, int> pendingBySession;

  /// 每会话本机已读水位（事件序号）。
  final Map<String, int> lastSeenSeqBySession;

  /// 每会话本机已读时刻。
  final Map<String, DateTime> lastSeenAtBySession;

  /// 派发父子血缘映射（`childSessionId -> parentSessionId`，来自本地镜像合并）。
  final Map<String, String> parentBySession;

  /// 派发子会话对应的父会话标题（`childSessionId -> parentTitle`）。
  final Map<String, String> parentTitleBySession;

  /// 主控交接链前向映射（`oldSessionId -> newSessionId`，用于激活态绘制同区交接弧线）。
  final Map<String, String> handoffForward;

  /// 已知子代理会话标识集合（网关与本地镜像并集），供抽屉与切换器归组层二次守卫。
  final Set<String> subagentSessionIds;

  /// 连接不可写（离线缓存）时整表只读，会话行状态标记据此降级。
  final bool readOnly;

  /// 最近一次默认会话增量的截断摘要。
  final RemoteDrawerTruncation truncation;

  RemoteDrawerSnapshot copyWith({
    List<SessionSummary>? sessions,
    List<Workspace>? workspaces,
    Set<String>? archivedSessionIds,
    Set<String>? pinnedSessionIds,
    Map<String, int>? pendingBySession,
    Map<String, int>? lastSeenSeqBySession,
    Map<String, DateTime>? lastSeenAtBySession,
    Map<String, String>? parentBySession,
    Map<String, String>? parentTitleBySession,
    Map<String, String>? handoffForward,
    Set<String>? subagentSessionIds,
    bool? readOnly,
    RemoteDrawerTruncation? truncation,
  }) {
    return RemoteDrawerSnapshot(
      sessions: sessions ?? this.sessions,
      workspaces: workspaces ?? this.workspaces,
      archivedSessionIds: archivedSessionIds ?? this.archivedSessionIds,
      pinnedSessionIds: pinnedSessionIds ?? this.pinnedSessionIds,
      pendingBySession: pendingBySession ?? this.pendingBySession,
      lastSeenSeqBySession: lastSeenSeqBySession ?? this.lastSeenSeqBySession,
      lastSeenAtBySession: lastSeenAtBySession ?? this.lastSeenAtBySession,
      parentBySession: parentBySession ?? this.parentBySession,
      parentTitleBySession: parentTitleBySession ?? this.parentTitleBySession,
      handoffForward: handoffForward ?? this.handoffForward,
      subagentSessionIds: subagentSessionIds ?? this.subagentSessionIds,
      readOnly: readOnly ?? this.readOnly,
      truncation: truncation ?? this.truncation,
    );
  }

  /// 把上游会话行投影成抽屉行，并补齐工作区归属、父子血缘与本地水位。
  List<RemoteSessionSummary> get entries {
    final Map<String, String> workspaceBySession = <String, String>{
      for (final Workspace w in workspaces)
        for (final String sid in w.sessionIds) sid: w.workspaceId,
    };
    final Map<String, String> titleBySession = <String, String>{
      for (final SessionSummary s in sessions)
        if ((s.title ?? '').trim().isNotEmpty) s.sessionId: s.title!.trim(),
    };
    return <RemoteSessionSummary>[
      for (final SessionSummary s in sessions)
        (() {
          final String? rawNative = s.parentSessionId?.trim();
          final String? rawMerged =
              (rawNative != null && rawNative.isNotEmpty)
                  ? rawNative
                  : parentBySession[s.sessionId]?.trim();
          final String? parentId =
              (rawMerged != null &&
                      rawMerged.isNotEmpty &&
                      rawMerged != s.sessionId)
                  ? rawMerged
                  : null;
          final String? parentTitle = parentId == null
              ? null
              : (titleBySession[parentId] ??
                    parentTitleBySession[s.sessionId]);
          return RemoteSessionSummary.project(
            s,
            pinnedSessionIds: pinnedSessionIds,
            archivedSessionIds: archivedSessionIds,
            pendingBySession: pendingBySession,
            workspaceBySession: workspaceBySession,
            lastSeenSeqBySession: lastSeenSeqBySession,
            lastSeenAtBySession: lastSeenAtBySession,
            dispatchedParentId: parentId,
            parentTitle: parentTitle,
            readOnly: readOnly,
          );
        })(),
    ];
  }

  /// 工作区切换器数据：首项固定为「全部对话」，其后按会话数倒序。
  ///
  /// 条数与四筛选的「全部」同口径：**只数未归档的会话**。修前这里按
  /// `sessions.length` 数全部（含归档），于是抽屉顶部写「全部对话 666」而下面
  /// 筛选条写「全部 417」，同一屏两个「全部」对不上，用户看不出哪个是真的。
  List<RemoteWorkspacePreference> get workspacePreferences {
    int live(Iterable<String> ids) =>
        ids.where((String id) => !archivedSessionIds.contains(id)).length;
    final Map<String, int> counts = <String, int>{
      for (final Workspace w in workspaces) w.workspaceId: live(w.sessionIds),
    };
    final List<Workspace> sorted = <Workspace>[...workspaces]
      ..sort((Workspace a, Workspace b) {
        final int ca = counts[a.workspaceId] ?? 0;
        final int cb = counts[b.workspaceId] ?? 0;
        if (ca != cb) return cb.compareTo(ca);
        return a.title.compareTo(b.title);
      });
    return <RemoteWorkspacePreference>[
      RemoteWorkspacePreference(
        workspaceId: RemoteWorkspacePreference.all.workspaceId,
        title: RemoteWorkspacePreference.all.title,
        path: '',
        sessionCount: live(
          sessions.map((SessionSummary s) => s.sessionId),
        ),
        isAll: true,
      ),
      for (final Workspace w in sorted)
        RemoteWorkspacePreference(
          workspaceId: w.workspaceId,
          title: w.title,
          path: w.path,
          sessionCount: counts[w.workspaceId] ?? 0,
          isAll: false,
        ),
    ];
  }
}

/// 抽屉四筛选（互斥单选；「全部」= 三个条件全 false）。
///
/// 为什么互斥而不是多选：四个筛选是「我现在想看哪一类会话」的一选一问题，
/// 多选会让同一行同时属于两组、计数互相重叠，用户读不出「还剩多少条」。
/// 「有附件」「只读」是**条件标签**，与四筛选正交。
@immutable
class RemoteDrawerFilterSet {
  const RemoteDrawerFilterSet({
    this.running = false,
    this.pending = false,
    this.unread = false,
    this.hasAttachments = false,
    this.readOnly = false,
  });

  /// 全部（默认）。
  static const RemoteDrawerFilterSet all = RemoteDrawerFilterSet();

  final bool running;
  final bool pending;
  final bool unread;

  /// 条件标签：只看有附件的会话。
  final bool hasAttachments;

  /// 条件标签：只看只读（电脑端离线、暂不可发送）的会话。
  final bool readOnly;

  /// 当前选中的单选档位：0 全部 / 1 运行中 / 2 待确认 / 3 未读。
  int get primaryIndex => pending
      ? 2
      : running
      ? 1
      : unread
      ? 3
      : 0;

  /// 是否处于「全部」。
  bool get isAll => primaryIndex == 0 && !hasAttachments && !readOnly;

  RemoteDrawerFilterSet copyWith({
    bool? running,
    bool? pending,
    bool? unread,
    bool? hasAttachments,
    bool? readOnly,
  }) {
    return RemoteDrawerFilterSet(
      running: running ?? this.running,
      pending: pending ?? this.pending,
      unread: unread ?? this.unread,
      hasAttachments: hasAttachments ?? this.hasAttachments,
      readOnly: readOnly ?? this.readOnly,
    );
  }

  /// 切到某一单选档位（互斥：其余三个自动落 false）。
  RemoteDrawerFilterSet selectPrimary(int index) {
    return RemoteDrawerFilterSet(
      running: index == 1,
      pending: index == 2,
      unread: index == 3,
      hasAttachments: hasAttachments,
      readOnly: readOnly,
    );
  }

  /// 会话是否通过当前筛选。
  bool matches(RemoteSessionSummary s) {
    if (running && !s.running) return false;
    if (pending && s.pendingRequests <= 0) return false;
    if (unread && !s.hasUnread) return false;
    if (hasAttachments && !s.hasAttachments) return false;
    if (readOnly && !s.readOnly) return false;
    return true;
  }

  @override
  bool operator ==(Object other) {
    return other is RemoteDrawerFilterSet &&
        other.running == running &&
        other.pending == pending &&
        other.unread == unread &&
        other.hasAttachments == hasAttachments &&
        other.readOnly == readOnly;
  }

  @override
  int get hashCode =>
      Object.hash(running, pending, unread, hasAttachments, readOnly);
}

/// 抽屉工作区切换器的一项（含「全部对话」这一虚拟项）。
@immutable
class RemoteWorkspacePreference {
  const RemoteWorkspacePreference({
    required this.workspaceId,
    required this.title,
    required this.path,
    required this.sessionCount,
    required this.isAll,
  });

  /// 虚拟「全部对话」项。
  static const RemoteWorkspacePreference all = RemoteWorkspacePreference(
    workspaceId: '',
    title: '全部对话',
    path: '',
    sessionCount: 0,
    isAll: true,
  );

  final String workspaceId;
  final String title;
  final String path;
  final int sessionCount;
  final bool isAll;

  /// 切换器胶囊上显示的名字：标题为空时退回路径末段。
  String get displayTitle {
    if (isAll) return title;
    final String t = title.trim();
    if (t.isNotEmpty) return t;
    final String p = path.trim();
    if (p.isEmpty) return '未命名工作区';
    final List<String> parts = p.split(RegExp(r'[\\/]'));
    for (int i = parts.length - 1; i >= 0; i--) {
      if (parts[i].trim().isNotEmpty) return parts[i].trim();
    }
    return p;
  }
}

/// 搜索能力缺失：这台电脑没开搜索索引。
///
/// 页面据此降级为「只用已载入的本地会话」并如实说明；原始错误码只进诊断日志，
/// 不拼进用户可见文案（scripts/check_no_raw_exception.py）。
class RemoteSearchCapabilityMissingException implements Exception {
  const RemoteSearchCapabilityMissingException(this.code);

  /// 上游错误码（如 gateway/internal），仅用于诊断。
  final String code;

  @override
  String toString() => 'RemoteSearchCapabilityMissingException($code)';
}

/// 把 mux 里挂起的审批/提问按会话归并成条数。
///
/// 上游 `DshMux.pendingRequests` 是 `List<HostEvent>`，事件里带 sessionId，
/// 但没有「每会话待确认数」这种现成字段；抽屉的「待确认」筛选与状态标记都
/// 依赖这份归并结果。
Map<String, int> countPendingBySession(Iterable<HostEvent> pending) {
  final Map<String, int> out = <String, int>{};
  for (final HostEvent event in pending) {
    final String? sid = switch (event) {
      ApprovalRequestedEvent(:final ApprovalRequest request) => request.sessionId,
      UserQuestionRequestedEvent(:final UserQuestionRequest request) =>
        request.sessionId,
      _ => null,
    };
    if (sid == null || sid.isEmpty) continue;
    out[sid] = (out[sid] ?? 0) + 1;
  }
  return out;
}
