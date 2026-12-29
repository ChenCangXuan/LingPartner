/// 旧工作链接的来源解析与统一 [workId] 寻址（契约 `08` §8.5.1）。
///
/// 旧入口可能只带着旧会话 id、原生 sessionId、任务 id、workId 或旧称标题：
/// - 明确 `workId` 且可见：直达该工作；
/// - 旧链接匹配到 0 项：如实返回未找到；
/// - 匹配到多个可见关联工作：返回候选列表，按标题与身份排序，绝不按
///   最后活跃时间私自挑一个；
/// - 目标不在当前查看范围或已撤权：返回无权限结果，不带出标题或正文。
library;

import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart' show immutable;

import '../core/work/work_types.dart';
import '../data/db/databases.dart';
import '../worker/mission_board/mission_board_models.dart';
import '../worker/work_checklist.dart' show WorkChecklistTarget;
import '../worker/work_query.dart';
import 'worker_filter_semantics.dart' show workerBoardStatusLabel;

enum WorkerLinkKind { workId, assignmentId, sessionId, taskId, title }

@immutable
final class WorkerLinkRequest {
  const WorkerLinkRequest({required this.value, this.kind});

  final String value;
  final WorkerLinkKind? kind;
}

@immutable
final class WorkerLinkCandidate {
  const WorkerLinkCandidate({
    required this.key,
    required this.title,
    this.workspace,
    this.statusLabel = '',
  });

  final WorkKey key;
  final String title;
  final String? workspace;
  final String statusLabel;

  String get workId => key.workId;
}

sealed class WorkerLinkResolution {
  const WorkerLinkResolution();
}

final class WorkerLinkFound extends WorkerLinkResolution {
  const WorkerLinkFound(this.work);

  final WorkerLinkCandidate work;
}

final class WorkerLinkCandidates extends WorkerLinkResolution {
  WorkerLinkCandidates(Iterable<WorkerLinkCandidate> candidates)
    : candidates = List<WorkerLinkCandidate>.unmodifiable(candidates);

  final List<WorkerLinkCandidate> candidates;
}

final class WorkerLinkMissing extends WorkerLinkResolution {
  const WorkerLinkMissing(this.source);

  final String source;
}

final class WorkerLinkDenied extends WorkerLinkResolution {
  const WorkerLinkDenied(this.source);

  final String source;
}

/// 解析器依赖的只读数据口，便于测试注入，也便于把统一查询与旧看板快照
/// 放进同一套解析逻辑。
abstract interface class WorkerLinkCatalog {
  Future<bool> isAuthorized();
  Future<WorkScope?> currentScope();
  Future<List<WorkerLinkCandidate>> visibleWorks();
  Future<List<WorkerLinkCandidate>> searchVisibleWorks(String text);
  Future<WorkDetailResult> detail(WorkKey key);
  Future<Set<String>> workIdsForLegacyId(String value);
  Future<Set<String>> workIdsForTaskId(String value);
  Future<bool> workIdExists(String workId);
}

abstract class _DatabaseLinkLookup implements WorkerLinkCatalog {
  PartnerDatabase? get database;

  @override
  Future<Set<String>> workIdsForLegacyId(String value) async {
    final PartnerDatabase? db = database;
    final String needle = value.trim();
    if (db == null || needle.isEmpty) return const <String>{};
    final WorkScope? scope = await currentScope();
    if (scope == null) return const <String>{};
    final Set<String> workIds = <String>{};

    final links =
        await (db.select(db.workSessionLinks)..where(
              (r) =>
                  r.accountKey.equals(scope.account) &
                  r.personaKey.equals(scope.persona) &
                  (r.nativeSession.equals(needle) |
                      r.originRef.equals('assignment/$needle')),
            ))
            .get();
    for (final row in links) {
      workIds.add(row.workId);
    }

    final assignments =
        await (db.select(db.workerAssignments)..where(
              (r) =>
                  r.personaKey.equals(scope.persona) &
                  (r.id.equals(needle) |
                      r.sessionId.equals(needle) |
                      r.handedOffToSessionId.equals(needle) |
                      r.originSessionId.equals(needle)),
            ))
            .get();
    final Set<String> assignmentIds = <String>{
      needle,
      for (final row in assignments) row.id,
    };
    final bindings =
        await (db.select(db.assignmentWorkBindings)..where(
              (r) =>
                  r.accountKey.equals(scope.account) &
                  r.personaKey.equals(scope.persona) &
                  r.revokedAtMicros.isNull() &
                  r.assignmentId.isIn(assignmentIds),
            ))
            .get();
    for (final row in bindings) {
      workIds.add(row.workId);
    }
    return workIds;
  }

  @override
  Future<Set<String>> workIdsForTaskId(String value) async {
    final PartnerDatabase? db = database;
    final String raw = value.trim();
    final String taskId = raw.startsWith('task:')
        ? raw.substring('task:'.length)
        : raw;
    if (db == null || taskId.isEmpty) return const <String>{};
    final WorkScope? scope = await currentScope();
    if (scope == null) return const <String>{};
    final Set<String> workIds = <String>{};

    final assignments =
        await (db.select(db.workerAssignments)..where(
              (r) =>
                  r.personaKey.equals(scope.persona) &
                  r.linkedTaskId.equals(taskId),
            ))
            .get();
    final Set<String> assignmentIds = <String>{
      for (final row in assignments) row.id,
    };
    if (assignmentIds.isNotEmpty) {
      final bindings =
          await (db.select(db.assignmentWorkBindings)..where(
                (r) =>
                    r.accountKey.equals(scope.account) &
                    r.personaKey.equals(scope.persona) &
                    r.revokedAtMicros.isNull() &
                    r.assignmentId.isIn(assignmentIds),
              ))
              .get();
      for (final row in bindings) {
        workIds.add(row.workId);
      }
    }

    final roots =
        await (db.select(db.workRoots)..where(
              (r) =>
                  r.accountKey.equals(scope.account) &
                  r.personaKey.equals(scope.persona),
            ))
            .get();
    for (final root in roots) {
      try {
        final Object? decoded = jsonDecode(root.progressJson);
        if (decoded is! Map) continue;
        final Object? link = decoded['link'];
        if (link is! String) continue;
        final WorkChecklistTarget? target = WorkChecklistTarget.tryParseRef(
          link,
        );
        if (target != null && '${target.taskId}' == taskId) {
          workIds.add(root.workId);
        }
      } on Object {
        continue;
      }
    }
    return workIds;
  }

  @override
  Future<bool> workIdExists(String workId) async {
    final PartnerDatabase? db = database;
    if (db == null || workId.trim().isEmpty) return false;
    final rows =
        await (db.select(db.workRoots)..where(
              (r) => r.workId.equals(workId.trim()),
            ))
            .get();
    return rows.isNotEmpty;
  }
}

Future<List<BoardItem>> _allBoardItems(WorkPageSnapshot snapshot) async {
  final List<BoardItem> result = <BoardItem>[];
  BoardCursor? cursor;
  while (true) {
    final BoardPage page = snapshot.page(after: cursor);
    result.addAll(page.items);
    cursor = page.after;
    if (cursor == null) break;
  }
  return result;
}

WorkerLinkCandidate _candidateOfBoardItem(BoardItem item) =>
    WorkerLinkCandidate(
      key: item.key,
      title: item.title,
      workspace: item.workspace,
      statusLabel: workerBoardStatusLabel(item),
    );

/// 基于真实 [WorkQuery] 与持久链接表的解析数据源。
final class WorkQueryLinkCatalog
    extends _DatabaseLinkLookup {
  WorkQueryLinkCatalog({
    required this.query,
    this.database,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final WorkQuery query;
  @override
  final PartnerDatabase? database;
  final DateTime Function() _clock;

  Future<WorkPageSnapshot> _snapshot({String text = ''}) => query.snapshot(
    now: _clock(),
    filter: BoardFilter.search,
    text: text,
  );

  @override
  Future<bool> isAuthorized() async {
    final WorkPageSnapshot snapshot = await _snapshot();
    return snapshot.authorized && snapshot.coverage == BoardCoverage.complete;
  }

  @override
  Future<WorkScope?> currentScope() async {
    final WorkPageSnapshot snapshot = await _snapshot();
    return snapshot.scope;
  }

  @override
  Future<List<WorkerLinkCandidate>> visibleWorks() async {
    final WorkPageSnapshot snapshot = await _snapshot();
    return <WorkerLinkCandidate>[
      for (final BoardItem item in await _allBoardItems(snapshot))
        _candidateOfBoardItem(item),
    ];
  }

  @override
  Future<List<WorkerLinkCandidate>> searchVisibleWorks(String text) async {
    final WorkPageSnapshot snapshot = await _snapshot(text: text);
    return <WorkerLinkCandidate>[
      for (final BoardItem item in await _allBoardItems(snapshot))
        _candidateOfBoardItem(item),
    ];
  }

  @override
  Future<WorkDetailResult> detail(WorkKey key) async {
    final WorkPageSnapshot snapshot = await _snapshot();
    return snapshot.detail(key);
  }
}

/// 基于单个已授权工作快照的解析数据源（列表页直接用当前快照解析入口链接）。
final class WorkSnapshotLinkCatalog
    extends _DatabaseLinkLookup {
  WorkSnapshotLinkCatalog({required this.snapshot, this.database});

  final WorkPageSnapshot snapshot;
  @override
  final PartnerDatabase? database;

  @override
  Future<bool> isAuthorized() async =>
      snapshot.authorized && snapshot.coverage == BoardCoverage.complete;

  @override
  Future<WorkScope?> currentScope() async => snapshot.scope;

  @override
  Future<List<WorkerLinkCandidate>> visibleWorks() async => <WorkerLinkCandidate>[
    for (final BoardItem item in await _allBoardItems(snapshot))
      _candidateOfBoardItem(item),
  ];

  @override
  Future<List<WorkerLinkCandidate>> searchVisibleWorks(String text) async {
    final WorkPageSnapshot filtered = await snapshot.withFilters(
      filter: BoardFilter.search,
      text: text,
      status: WorkStatusFilter.any,
      mute: WorkMuteFilter.any,
    );
    return <WorkerLinkCandidate>[
      for (final BoardItem item in await _allBoardItems(filtered))
        _candidateOfBoardItem(item),
    ];
  }

  @override
  Future<WorkDetailResult> detail(WorkKey key) => snapshot.detail(key);
}

/// 旧看板快照（无统一绑定时）的解析数据源：复用看板已授权的根事项。
final class MissionSnapshotLinkCatalog implements WorkerLinkCatalog {
  MissionSnapshotLinkCatalog(this.snapshot, {String? persona})
    : persona = persona ?? 'local';

  final MissionBoardSnapshot snapshot;
  final String persona;

  WorkScope get _scope => (account: 'local', persona: persona);

  String _workIdOf(RootMissionItem item) =>
      item.assignmentId ?? item.rootSessionId ?? item.id;

  WorkerLinkCandidate _candidateOf(RootMissionItem item) =>
      WorkerLinkCandidate(
        key: (scope: _scope, workId: _workIdOf(item)),
        title: item.title,
        statusLabel: item.progressLabel,
      );

  @override
  Future<bool> isAuthorized() async => true;

  @override
  Future<WorkScope?> currentScope() async => _scope;

  @override
  Future<List<WorkerLinkCandidate>> visibleWorks() async => <WorkerLinkCandidate>[
    for (final RootMissionItem item in snapshot.allMissions) _candidateOf(item),
  ];

  @override
  Future<List<WorkerLinkCandidate>> searchVisibleWorks(String text) async {
    final String term = text.trim().toLowerCase();
    return <WorkerLinkCandidate>[
      for (final RootMissionItem item in snapshot.allMissions)
        if (term.isEmpty || item.title.toLowerCase().contains(term))
          _candidateOf(item),
    ];
  }

  @override
  Future<WorkDetailResult> detail(WorkKey key) async {
    for (final RootMissionItem item in snapshot.allMissions) {
      if (_workIdOf(item) != key.workId) continue;
      final bool done = item.isApproved;
      return (
        state: WorkDetailState.available,
        detail: WorkDetailSnapshot(
          title: item.title,
          oldTitles: const <String>[],
          goal: item.workpad.hasMeaningfulObjective
              ? item.workpad.objective
              : null,
          workspace: null,
          group: done ? WorkGroup.history : WorkGroup.active,
          currentRev: 1,
          recordVersion: 1,
          updatedAt: item.updatedAt,
          dueAt: null,
          muted: item.mutedOnBoard,
          stopped: item.stopState == 'stopped',
          cancelled: false,
          statusLabel: item.progressLabel,
          currentRequirements: const <WorkRequirementDetail>[],
          versions: <WorkVersionDetail>[
            (
              rev: 1,
              current: true,
              statusLabel: item.progressLabel,
              reuseWarning: null,
              requirements: const <WorkRequirementDetail>[],
            ),
          ],
          leadId: null,
          ownerGeneration: 0,
          acceptedRev: 0,
          pendingTransfer: null,
          openQuestions: const <String>[],
        ),
      );
    }
    return (state: WorkDetailState.missing, detail: null);
  }

  @override
  Future<Set<String>> workIdsForLegacyId(String value) async {
    final Set<String> ids = <String>{};
    for (final RootMissionItem item in snapshot.allMissions) {
      if (item.assignmentId == value ||
          item.rootSessionId == value ||
          item.id == value ||
          item.id == 'assignment:$value' ||
          item.id == 'session:$value') {
        ids.add(_workIdOf(item));
      }
    }
    return ids;
  }

  @override
  Future<Set<String>> workIdsForTaskId(String value) async {
    final Set<String> ids = <String>{};
    for (final RootMissionItem item in snapshot.allMissions) {
      if (item.linkedTaskId == value && item.linkedTaskId != null) {
        ids.add(_workIdOf(item));
      }
    }
    return ids;
  }

  @override
  Future<bool> workIdExists(String workId) async => snapshot.allMissions.any(
    (item) => _workIdOf(item) == workId,
  );
}

/// 统一解析入口。
final class WorkerLinkResolver {
  const WorkerLinkResolver({required this.catalog});

  final WorkerLinkCatalog catalog;

  Future<WorkerLinkResolution> resolve(WorkerLinkRequest request) async {
    final String value = request.value.trim();
    if (value.isEmpty) return const WorkerLinkMissing('');
    switch (request.kind) {
      case WorkerLinkKind.workId:
        return await _resolveWorkId(value) ?? WorkerLinkMissing(value);
      case WorkerLinkKind.assignmentId:
      case WorkerLinkKind.sessionId:
        return await _resolveLegacy(value) ?? WorkerLinkMissing(value);
      case WorkerLinkKind.taskId:
        return await _resolveTask(value) ?? WorkerLinkMissing(value);
      case WorkerLinkKind.title:
        return _resolveTitle(value);
      case null:
        break;
    }
    final WorkerLinkResolution? work = await _resolveWorkId(value);
    if (work != null) return work;
    final WorkerLinkResolution? legacy = await _resolveLegacy(value);
    if (legacy != null) return legacy;
    final WorkerLinkResolution? task = await _resolveTask(value);
    if (task != null) return task;
    return _resolveTitle(value);
  }

  Future<WorkerLinkResolution?> _resolveWorkId(String value) async {
    final List<WorkerLinkCandidate> visible = await catalog.visibleWorks();
    final List<WorkerLinkCandidate> hits = <WorkerLinkCandidate>[
      for (final WorkerLinkCandidate c in visible)
        if (c.workId == value) c,
    ];
    if (hits.length == 1) return WorkerLinkFound(hits.single);
    if (hits.length > 1) return WorkerLinkCandidates(_sorted(hits));
    if (await catalog.workIdExists(value)) return WorkerLinkDenied(value);
    return null;
  }

  Future<WorkerLinkResolution?> _resolveLegacy(String value) async {
    final Set<String> ids = await catalog.workIdsForLegacyId(value);
    return _resolveIds(ids, source: value);
  }

  Future<WorkerLinkResolution?> _resolveTask(String value) async {
    final Set<String> ids = await catalog.workIdsForTaskId(value);
    return _resolveIds(ids, source: value);
  }

  Future<WorkerLinkResolution?> _resolveIds(
    Set<String> ids, {
    required String source,
  }) async {
    if (ids.isEmpty) return null;
    final List<WorkerLinkCandidate> visible = await catalog.visibleWorks();
    final List<WorkerLinkCandidate> hits = <WorkerLinkCandidate>[
      for (final WorkerLinkCandidate c in visible)
        if (ids.contains(c.workId)) c,
    ];
    if (hits.length == 1) return WorkerLinkFound(hits.single);
    if (hits.length > 1) return WorkerLinkCandidates(_sorted(hits));
    for (final String id in ids) {
      if (await catalog.workIdExists(id)) return WorkerLinkDenied(source);
    }
    return WorkerLinkMissing(source);
  }

  Future<WorkerLinkResolution> _resolveTitle(String value) async {
    if (!await catalog.isAuthorized()) return WorkerLinkDenied(value);
    final List<WorkerLinkCandidate> hits =
        await catalog.searchVisibleWorks(value);
    if (hits.isEmpty) return WorkerLinkMissing(value);
    if (hits.length == 1) return WorkerLinkFound(hits.single);
    return WorkerLinkCandidates(_sorted(hits));
  }

  static List<WorkerLinkCandidate> _sorted(
    Iterable<WorkerLinkCandidate> candidates,
  ) {
    final List<WorkerLinkCandidate> sorted =
        List<WorkerLinkCandidate>.of(candidates)
          ..sort((WorkerLinkCandidate a, WorkerLinkCandidate b) {
            final int byWorkId = a.workId.compareTo(b.workId);
            if (byWorkId != 0) return byWorkId;
            return a.title.compareTo(b.title);
          });
    return sorted;
  }

  Future<WorkDetailResult> detail(WorkKey key) => catalog.detail(key);
}
