/// 2.5 层联邦树血缘与换壳等价类索引（折叠子会话、子代理与阻塞提问计数）。
library;

import '../../data/db/databases.dart';
import '../../remote/host_ask_bridge.dart' show HostAskEntry;
import 'mission_board_metrics.dart';

/// 一次聚合周期内构建的会话血缘、换壳链与提问归属索引。
class MissionSessionLineage {
  MissionSessionLineage._(
    this._parentOf,
    this._explicitRootOf,
    this._handoffNext, {
    required this.mirrorById,
    required this.reportsBySession,
    required this.allKnownSessionIds,
    required this.handoffMembersByCanonical,
    required this.supersededByHandoff,
    required this.childSessionsByRoot,
    required this.subagentIdsByRoot,
    required this.maxSubagentElapsedMsByRoot,
    required this.directAskCountByRoot,
    required this.childAskCountByRoot,
  });

  final Map<String, HostSessionMirrorRow> mirrorById;
  final Map<String, List<HostSessionReportRow>> reportsBySession;
  final Set<String> allKnownSessionIds;
  final Map<String, Set<String>> handoffMembersByCanonical;
  final Set<String> supersededByHandoff;
  final Map<String, Set<String>> childSessionsByRoot;
  final Map<String, Set<String>> subagentIdsByRoot;
  final Map<String, int> maxSubagentElapsedMsByRoot;
  final Map<String, int> directAskCountByRoot;
  final Map<String, int> childAskCountByRoot;

  final Map<String, String> _parentOf;
  final Map<String, String> _explicitRootOf;
  final Map<String, String> _handoffNext;

  /// 根据派活行、宿主镜像、报告与待处理提问一次性构建血缘索引。
  factory MissionSessionLineage.build({
    required List<WorkerAssignmentRow> assignments,
    required List<HostSessionMirrorRow> mirrors,
    required List<HostSessionReportRow> reports,
    required List<HostAskEntry> needsYouAsks,
  }) {
    final Map<String, HostSessionMirrorRow> mirrorById =
        <String, HostSessionMirrorRow>{
          for (final HostSessionMirrorRow m in mirrors)
            if (m.sessionId.trim().isNotEmpty) m.sessionId.trim(): m,
        };
    final Map<String, List<HostSessionReportRow>> reportsBySession =
        <String, List<HostSessionReportRow>>{};
    for (final HostSessionReportRow r in reports) {
      final String sid = r.sessionId.trim();
      if (sid.isEmpty) continue;
      reportsBySession.putIfAbsent(sid, () => <HostSessionReportRow>[]).add(r);
    }
    for (final List<HostSessionReportRow> list in reportsBySession.values) {
      list.sort(compareMissionReportsAsc);
    }

    final Map<String, String> parentOf = <String, String>{};
    final Map<String, String> explicitRootOf = <String, String>{};
    final Map<String, String> handoffNext = <String, String>{};
    for (final HostSessionMirrorRow m in mirrors) {
      final String sid = m.sessionId.trim();
      if (sid.isEmpty) continue;
      final String? parent = m.dispatchedParentId?.trim();
      if (parent != null && parent.isNotEmpty && parent != sid) {
        parentOf[sid] = parent;
      }
      final String? root = m.rootSessionId?.trim();
      if (root != null && root.isNotEmpty) {
        explicitRootOf[sid] = root;
      }
      final String? handedOff = m.handedOffToSessionId?.trim();
      if (handedOff != null && handedOff.isNotEmpty && handedOff != sid) {
        handoffNext[sid] = handedOff;
      }
    }
    for (final WorkerAssignmentRow a in assignments) {
      final String sid = a.sessionId.trim();
      final String? handedOff = a.handedOffToSessionId?.trim();
      if (sid.isNotEmpty &&
          handedOff != null &&
          handedOff.isNotEmpty &&
          handedOff != sid) {
        handoffNext.putIfAbsent(sid, () => handedOff);
      }
    }
    for (final HostSessionReportRow r in reports) {
      final String sid = r.sessionId.trim();
      if (sid.isEmpty) continue;
      final String? parent = r.parentSessionId?.trim();
      if (parent != null && parent.isNotEmpty && parent != sid) {
        parentOf.putIfAbsent(sid, () => parent);
      }
      final String? root = r.rootSessionId?.trim();
      if (root != null && root.isNotEmpty) {
        explicitRootOf.putIfAbsent(sid, () => root);
      }
    }
    // 将所有父镜像 subagentSummaryJson 中列出的子代理 ID 也登记进血缘映射，
    // 确保即便子代理自身镜像尚未补齐 dispatchedParentId，也绝不作为独立卡片平铺在主看板。
    for (final HostSessionMirrorRow m in mirrors) {
      final String parentSid = m.sessionId.trim();
      if (parentSid.isEmpty) continue;
      final String? rawSub = m.subagentSummaryJson;
      if (rawSub == null || rawSub.trim().isEmpty) continue;
      final ParsedSubagents parsed = parseSubagentsJson(rawSub);
      for (final String subId in parsed.ids) {
        if (subId != parentSid) {
          parentOf.putIfAbsent(subId, () => parentSid);
        }
      }
    }

    final Set<String> allKnownSessionIds = <String>{
      ...mirrorById.keys,
      ...reportsBySession.keys,
      ...handoffNext.keys,
      ...handoffNext.values,
    };

    final Map<String, Set<String>> handoffMembersByCanonical =
        <String, Set<String>>{};
    final Set<String> supersededByHandoff = <String>{};
    final Map<String, Set<String>> childSessionsByRoot =
        <String, Set<String>>{};
    final Map<String, Set<String>> subagentIdsByRoot = <String, Set<String>>{};
    final Map<String, int> maxSubagentElapsedMsByRoot = <String, int>{};
    final Map<String, int> directAskCountByRoot = <String, int>{};
    final Map<String, int> childAskCountByRoot = <String, int>{};

    final MissionSessionLineage lineage = MissionSessionLineage._(
      parentOf,
      explicitRootOf,
      handoffNext,
      mirrorById: mirrorById,
      reportsBySession: reportsBySession,
      allKnownSessionIds: allKnownSessionIds,
      handoffMembersByCanonical: handoffMembersByCanonical,
      supersededByHandoff: supersededByHandoff,
      childSessionsByRoot: childSessionsByRoot,
      subagentIdsByRoot: subagentIdsByRoot,
      maxSubagentElapsedMsByRoot: maxSubagentElapsedMsByRoot,
      directAskCountByRoot: directAskCountByRoot,
      childAskCountByRoot: childAskCountByRoot,
    );

    // 换壳等价类映射：规范最新根 -> 整条换壳链成员（旧壳在前、新壳在后）。
    for (final String sid in allKnownSessionIds) {
      final String canonical = lineage.resolveCanonicalHandoff(sid);
      handoffMembersByCanonical
          .putIfAbsent(canonical, () => <String>{})
          .add(sid);
      handoffMembersByCanonical[canonical]!.add(canonical);
      if (canonical != sid) {
        supersededByHandoff.add(sid);
      }
    }

    // 折叠每个规范根会话名下的全部子会话与子代理（跨换壳代次统一归拢）。
    for (final String sid in allKnownSessionIds) {
      final String rootId = lineage.resolveRoot(sid);
      final Set<String> rootHandoffChain =
          handoffMembersByCanonical[rootId] ?? <String>{rootId};
      if (sid != rootId &&
          !rootHandoffChain.contains(sid) &&
          lineage.isChildSession(sid)) {
        childSessionsByRoot.putIfAbsent(rootId, () => <String>{}).add(sid);
      }
      final HostSessionMirrorRow? mirror = mirrorById[sid];
      if (mirror?.subagentSummaryJson != null &&
          mirror!.subagentSummaryJson!.trim().isNotEmpty) {
        final ParsedSubagents parsed = parseSubagentsJson(
          mirror.subagentSummaryJson!,
        );
        if (parsed.ids.isNotEmpty) {
          subagentIdsByRoot
              .putIfAbsent(rootId, () => <String>{})
              .addAll(parsed.ids);
        }
        if (parsed.maxElapsedMs > (maxSubagentElapsedMsByRoot[rootId] ?? 0)) {
          maxSubagentElapsedMsByRoot[rootId] = parsed.maxElapsedMs;
        }
      }
    }

    // 汇总每个规范根会话的直接与子会话阻塞 HostAsk 计数。
    for (final HostAskEntry entry in needsYouAsks) {
      final String askSid = entry.request.sessionId.trim();
      if (askSid.isEmpty) continue;
      final String rootId = lineage.resolveRoot(askSid);
      final Set<String> chain =
          handoffMembersByCanonical[rootId] ?? <String>{rootId};
      if (askSid == rootId || chain.contains(askSid)) {
        directAskCountByRoot[rootId] = (directAskCountByRoot[rootId] ?? 0) + 1;
      } else {
        childAskCountByRoot[rootId] = (childAskCountByRoot[rootId] ?? 0) + 1;
      }
    }

    return lineage;
  }

  /// 沿换壳链前推（最多 8 跳，防环），返回规范最新会话 id。
  String resolveCanonicalHandoff(String sessionId) {
    String current = sessionId;
    final Set<String> seen = <String>{current};
    for (int hop = 0; hop < 8; hop++) {
      final String? next = _handoffNext[current];
      if (next == null || next.isEmpty || seen.contains(next)) break;
      seen.add(next);
      current = next;
    }
    return current;
  }

  /// 按换壳先后顺序返回等价类成员（旧壳在前、最新规范根在后）。
  List<String> orderedHandoffChain(String canonicalId) {
    final Set<String> members =
        handoffMembersByCanonical[canonicalId] ?? <String>{canonicalId};
    if (members.length <= 1) return <String>[canonicalId];
    final Set<String> hasPred = <String>{};
    for (final String m in members) {
      final String? next = _handoffNext[m];
      if (next != null && members.contains(next)) {
        hasPred.add(next);
      }
    }
    final List<String> ordered = <String>[];
    final Set<String> visited = <String>{};
    for (final String start in members) {
      if (hasPred.contains(start)) continue;
      String? cur = start;
      while (cur != null && members.contains(cur) && visited.add(cur)) {
        ordered.add(cur);
        cur = _handoffNext[cur];
      }
    }
    for (final String m in members) {
      if (visited.add(m)) ordered.add(m);
    }
    ordered.remove(canonicalId);
    ordered.add(canonicalId);
    return ordered;
  }

  /// 沿父链与显式根上溯并归一到规范最新根。
  String resolveRoot(String sessionId) {
    final Set<String> visited = <String>{sessionId};
    String current = sessionId;
    while (true) {
      final String? parent = _parentOf[current];
      if (parent != null && parent.isNotEmpty && !visited.contains(parent)) {
        visited.add(parent);
        current = parent;
        continue;
      }
      final String? declared = _explicitRootOf[current];
      if (declared != null &&
          declared.isNotEmpty &&
          declared != current &&
          !visited.contains(declared)) {
        visited.add(declared);
        current = declared;
        continue;
      }
      return resolveCanonicalHandoff(current);
    }
  }

  /// 判断某会话是否为被折叠的子会话/子代理。
  bool isChildSession(String sessionId) {
    final HostSessionMirrorRow? m = mirrorById[sessionId];
    if (m != null) {
      if ((m.dispatchedParentId?.trim().isNotEmpty ?? false) ||
          m.hierarchyDepth > 0) {
        return true;
      }
    }
    final List<HostSessionReportRow>? rList = reportsBySession[sessionId];
    if (rList != null && rList.isNotEmpty) {
      final HostSessionReportRow latest = rList.last;
      if ((latest.parentSessionId?.trim().isNotEmpty ?? false) ||
          latest.hierarchyDepth > 0) {
        return true;
      }
    }
    final String canonicalSelf = resolveCanonicalHandoff(sessionId);
    return resolveRoot(sessionId) != canonicalSelf;
  }

  /// 折叠在规范根下的子会话与子代理总数。
  int childCountOf(String rootId) {
    final Set<String> combined = <String>{
      ...?childSessionsByRoot[rootId],
      ...?subagentIdsByRoot[rootId],
    };
    combined.remove(rootId);
    final Set<String>? chain = handoffMembersByCanonical[rootId];
    if (chain != null) combined.removeAll(chain);
    return combined.length;
  }

  /// 规范根下当前处于 `working` 态的子会话数。
  int activeChildCountOf(String rootId) {
    int active = 0;
    for (final String cid in childSessionsByRoot[rootId] ?? const <String>{}) {
      if (mirrorById[cid]?.activity == 'working') {
        active++;
      }
    }
    return active;
  }

  /// 规范根是否正在等待子代理完成。
  ///
  /// `last_stop_reason == 'waiting_subagents'` 只说明**父会话停下那一刻**名下还有
  /// 子代理没收工。这个标记一旦写进镜像就不会自己消失：宿主归档会话后不再下发
  /// 该行，观察器的全量清退又只清 `activity == 'working'` 的僵尸行，于是
  /// 「父已停、标记停在等待」的历史行会被永久当成在跑（面板「电脑」页签虚高的
  /// 直接来源）。
  ///
  /// 所以这里在标记之上再核一次**子代理的实际存活**：只有当至少一个子代理在镜像
  /// 里仍是 `working` 才算真在等。子代理行缺失（宿主过滤掉子代理）按未知处理，
  /// 保留旧的「在等」判定——宁可多留一条，也不把还在跑的活标成结束。
  bool hasActiveSubagentsOf(String rootId) {
    final HostSessionMirrorRow? m = mirrorById[rootId];
    if (m?.lastStopReason != 'waiting_subagents') return false;
    final Set<String> children = <String>{
      ...?childSessionsByRoot[rootId],
      ...?subagentIdsByRoot[rootId],
    }..remove(rootId);
    if (children.isEmpty) return true;
    for (final String cid in children) {
      final HostSessionMirrorRow? child = mirrorById[cid];
      // 子代理行不在镜像里：观测不到，不据此断言「没在跑」。
      if (child == null) return true;
      if (child.activity == 'working') return true;
    }
    return false;
  }

  /// 按换壳代次合并整条换壳链上的全部会话报告。
  List<HostSessionReportRow> reportsForChain(String canonicalId) {
    final List<String> chain = orderedHandoffChain(canonicalId);
    final List<HostSessionReportRow> merged = <HostSessionReportRow>[];
    for (final String member in chain) {
      final List<HostSessionReportRow>? list = reportsBySession[member];
      if (list != null && list.isNotEmpty) {
        merged.addAll(list);
      }
    }
    return merged;
  }
}
