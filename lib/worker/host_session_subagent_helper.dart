/// 宿主会话子代理存活态提取与清理工具（兼容 HostKit 3.0 精简 `session/list`）。
library;

import 'dart:convert';

import 'package:dsh_client/dsh_client.dart'
    show AgentProjections, SessionSummary, SubagentCatalogEntry, SubagentTiming;

/// 从 `session/list` 中提取每个父会话关联的活跃/在途子代理摘要列表。
///
/// 兼容完整 `subagentCatalog` + `subagentTiming` 与 HostKit 3.0 精简 `session/list`
///（`running: true` 标记与顶层 `activeSubagents`）。
Map<String, List<Map<String, Object?>>> collectSubagentSummariesFromList(
  List<SessionSummary> sessions,
  Map<String, SessionSummary> byId,
) {
  final Map<String, List<Map<String, Object?>>> out =
      <String, List<Map<String, Object?>>>{};
  for (final SessionSummary summary in sessions) {
    final List<SubagentCatalogEntry>? catalog =
        summary.projections.subagentCatalog;
    final List<Map<String, Object?>> rows = <Map<String, Object?>>[];
    if (catalog != null && catalog.isNotEmpty) {
      for (final SubagentCatalogEntry entry in catalog) {
        final SessionSummary? child = byId[entry.id];
        final SubagentTiming? timing = child?.projections.subagentTiming;
        final bool compactRunning =
            entry.running == true || child?.running == true;
        rows.add(<String, Object?>{
          'id': entry.id,
          'taskLabel': entry.label ?? entry.id,
          'status': compactRunning ? 'running' : entry.mode.wire,
          'elapsedMs': timing == null ? 0 : timing.total.inMilliseconds,
          '_timing': timing,
          '_running': compactRunning,
        });
      }
    } else {
      final Object? rawActive = summary.raw['activeSubagents'];
      if (rawActive is List) {
        for (final Object? item in rawActive) {
          if (item is! Map) continue;
          final String id = (item['id'] is String ? item['id'] as String : '')
              .trim();
          if (id.isEmpty) continue;
          final SessionSummary? child = byId[id];
          final SubagentTiming? timing = child?.projections.subagentTiming;
          final bool compactRunning =
              item['running'] != false && item['active'] != false;
          final String label = (item['label'] is String &&
                  (item['label'] as String).trim().isNotEmpty)
              ? (item['label'] as String).trim()
              : id;
          rows.add(<String, Object?>{
            'id': id,
            'taskLabel': label,
            'status': compactRunning ? 'running' : 'idle',
            'elapsedMs': timing == null ? 0 : timing.total.inMilliseconds,
            '_timing': timing,
            '_running': compactRunning,
          });
        }
      }
    }
    if (rows.isNotEmpty) {
      out[summary.sessionId] = rows;
    }
  }
  return out;
}

/// 读取 HostKit 3.0 精简 `session/list` 行上的 `waitingSubagents` / `activeSubagentCount` 标记。
bool hasCompactWaitingSubagentsFlag(SessionSummary summary) {
  if (summary.raw['waitingSubagents'] == true) return true;
  final Object? count = summary.raw['activeSubagentCount'];
  if (count is num && count > 0) return true;
  final Map<String, Object?> projValues = summary.projections.values;
  if (projValues['waitingSubagents'] == true) return true;
  final Object? projCount = projValues['activeSubagentCount'];
  return projCount is num && projCount > 0;
}

/// 判断单条子代理摘要行是否仍处于未闭合/活跃状态。
bool isSubagentSummaryOpen(Map<String, Object?> row) {
  if (row['_running'] == true) return true;
  final SubagentTiming? timing = row['_timing'] as SubagentTiming?;
  if (timing == null) return false;
  return timing.lastTurnCompleted != true || timing.activeThrough == null;
}

/// 剥离 `_` 前缀内部键并序列化为镜像 `subagent_summary_json`（绝不整行丢弃）。
String? encodeCleanSubagentSummaryJson(List<Map<String, Object?>> rows) {
  if (rows.isEmpty) return null;
  return jsonEncode(<Map<String, Object?>>[
    for (final Map<String, Object?> row in rows)
      <String, Object?>{
        for (final MapEntry<String, Object?> entry in row.entries)
          if (!entry.key.startsWith('_')) entry.key: entry.value,
      },
  ]);
}
