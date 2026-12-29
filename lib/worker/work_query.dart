import '../core/work/work_types.dart';
import '../data/db/work_index.dart';

part 'work_query_safety.dart';

enum WorkGroup { decisions, risk, active, waiting, history }

WorkGroup groupOf(WorkState work, DateTime now) {
  final status = work.progress;
  if (work.stage != WorkStage.open && status.operations.isEmpty) {
    return WorkGroup.history;
  }
  if (status.questions.isNotEmpty) return WorkGroup.decisions;
  if (status.operations.isNotEmpty ||
      status.blocked ||
      (status.due?.isBefore(now) ?? false) ||
      work.ownerId.trim().isEmpty) {
    return WorkGroup.risk;
  }
  return status.phase == WorkPhase.active
      ? WorkGroup.active
      : WorkGroup.waiting;
}

typedef BoardSummary = ({
  List<WorkState> open,
  List<WorkState> history,
  int people,
  int questions,
  int riskOnly,
});

BoardSummary projectBoard(
  WorkScope viewer,
  Iterable<WorkState> snapshots,
  DateTime now,
) {
  final latest = <WorkKey, WorkState>{};
  for (final work in snapshots) {
    if (work.key.scope != viewer) continue;
    final prior = latest[work.key];
    if (prior == null || prior.version < work.version) latest[work.key] = work;
  }
  final groups = {for (final w in latest.values) w.key: groupOf(w, now)};
  final visible =
      latest.values.where((w) => groups[w.key] != WorkGroup.history).toList()
        ..sort((a, b) {
          final order = groups[a.key]!.index.compareTo(groups[b.key]!.index);
          if (order != 0) return order;
          final x = a.progress.due;
          final y = b.progress.due;
          if (x == null && y != null) return 1;
          if (x != null && y == null) return -1;
          if (x != null && y != null && !x.isAtSameMomentAs(y)) {
            return x.compareTo(y);
          }
          final seq = b.progress.sequence.compareTo(a.progress.sequence);
          return seq != 0 ? seq : a.key.workId.compareTo(b.key.workId);
        });
  final history =
      latest.values.where((w) => groups[w.key] == WorkGroup.history).toList()
        ..sort((a, b) {
          final byTime = b.changedAt.compareTo(a.changedAt);
          return byTime != 0 ? byTime : a.key.workId.compareTo(b.key.workId);
        });
  return (
    open: List<WorkState>.unmodifiable(visible),
    history: List<WorkState>.unmodifiable(history),
    people: groups.values.where((g) => g == WorkGroup.decisions).length,
    questions: visible.expand((w) => w.progress.questions).toSet().length,
    riskOnly: groups.values.where((g) => g == WorkGroup.risk).length,
  );
}

/// Only fields currently authorized for the viewer are supplied here.
final class WorkLabels {
  WorkLabels({
    required this.title,
    Iterable<String> oldTitles = const [],
    this.goal,
    this.workspace,
    Iterable<String> materials = const [],
    this.unread = false,
    Map<String, String> partNames = const {},
  }) : partNames = Map.unmodifiable(partNames),
       oldTitles = List.unmodifiable(oldTitles),
       materials = List.unmodifiable(materials);
  final String title;
  final String? goal, workspace;
  final List<String> oldTitles, materials;
  final Map<String, String> partNames;
  final bool unread;
}

enum BoardFilter { current, history, recent, search }

enum WorkStatusFilter { any, current, recent, history }

enum WorkMuteFilter { any, muted, unmuted }

enum WorkBoardScope { all, decisions, risk }

enum BoardCoverage { complete, unavailable, failed }

enum WorkDetailState { available, denied, missing, failed }

typedef BoardItem = ({
  WorkKey key,
  String title,
  String? workspace,
  WorkGroup group,
  int rev,
  int requiredParts,
  int missing,
  String? missingLabel,
  int rejected,
  String? rejectedLabel,
  int checking,
  bool stopped,
  bool cancelled,
  int questions,
  bool muted,
  int pendingOperations,
  bool blocked,
  bool overdue,
  bool missingOwner,
  DateTime? dueAt,
  DateTime updatedAt,
});
typedef BoardPage = ({
  List<BoardItem> items,
  int total,
  int people,
  int questions,
  int riskOnly,
  int muted,
  BoardCursor? after,
  BoardCoverage coverage,
});

final class BoardCursor {
  const BoardCursor._(this._snapshot, this._key);
  final Object _snapshot;
  final WorkKey _key;
}

enum WorkRequirementState { missing, checking, verified, rejected }

typedef WorkRequirementDetail = ({
  String label,
  WorkRequirementState state,
  String stateLabel,
});

typedef WorkVersionDetail = ({
  int rev,
  bool current,
  String statusLabel,
  String? reuseWarning,
  List<WorkRequirementDetail> requirements,
});

final class WorkDetailSnapshot {
  WorkDetailSnapshot({
    required this.title,
    required Iterable<String> oldTitles,
    required this.goal,
    required this.workspace,
    required this.group,
    required this.currentRev,
    required this.recordVersion,
    required this.updatedAt,
    required this.dueAt,
    required this.muted,
    required this.stopped,
    required this.cancelled,
    required this.statusLabel,
    required Iterable<WorkRequirementDetail> currentRequirements,
    required Iterable<WorkVersionDetail> versions,
    this.leadId,
    this.ownerGeneration = 0,
    this.acceptedRev = 0,
    this.pendingTransfer,
    Iterable<String> openQuestions = const <String>[],
  }) : oldTitles = List.unmodifiable(oldTitles),
       currentRequirements = List.unmodifiable(currentRequirements),
       versions = List.unmodifiable(versions),
       openQuestions = List.unmodifiable(openQuestions);

  final String title;
  final List<String> oldTitles;
  final String? goal, workspace;
  final WorkGroup group;
  final int currentRev;
  final int recordVersion;
  final DateTime updatedAt;
  final DateTime? dueAt;
  final bool muted, stopped, cancelled;
  final String statusLabel;
  final List<WorkRequirementDetail> currentRequirements;
  final List<WorkVersionDetail> versions;
  final String? leadId;
  final int ownerGeneration;
  final int acceptedRev;
  final PendingWorkTransfer? pendingTransfer;
  final List<String> openQuestions;

  List<WorkRequirementDetail> get missingRequirements => currentRequirements
      .where((item) => item.state == WorkRequirementState.missing)
      .toList(growable: false);

  List<WorkRequirementDetail> get verifiedEvidence => currentRequirements
      .where((item) => item.state == WorkRequirementState.verified)
      .toList(growable: false);
}

typedef WorkDetailResult = ({
  WorkDetailState state,
  WorkDetailSnapshot? detail,
});

final class WorkQuery {
  WorkQuery(this._index, this._currentScope, this._labels, {this.clock});

  final WorkIndex _index;
  final WorkScope? Function() _currentScope;
  final WorkLabels? Function(WorkKey key) _labels;
  final DateTime Function()? clock;

  bool get authorized => _currentScope() == _index.scope;

  WorkLabels? _visible(WorkKey key) =>
      key.scope == _index.scope && authorized ? _labels(key) : null;

  DateTime _now() => clock?.call() ?? DateTime.now();

  Future<WorkPageSnapshot> snapshot({
    required DateTime now,
    BoardFilter filter = BoardFilter.current,
    WorkBoardScope boardScope = WorkBoardScope.all,
    String text = '',
    String? workspace,
    WorkStatusFilter status = WorkStatusFilter.any,
    WorkMuteFilter mute = WorkMuteFilter.any,
  }) async {
    final scope = _currentScope();
    if (scope != _index.scope) {
      return _emptySnapshot(
        now: now,
        filter: filter,
        boardScope: boardScope,
        text: text,
        workspace: workspace,
        status: status,
        mute: mute,
        coverage: BoardCoverage.unavailable,
      );
    }
    List<WorkState> records;
    try {
      records = await _index.current(allowed: (key) => _visible(key) != null);
    } catch (_) {
      return _emptySnapshot(
        now: now,
        filter: filter,
        boardScope: boardScope,
        text: text,
        workspace: workspace,
        status: status,
        mute: mute,
        coverage: BoardCoverage.failed,
      );
    }
    return _project(
      records: List<WorkState>.unmodifiable(records),
      now: now,
      filter: filter,
      boardScope: boardScope,
      text: text,
      workspace: workspace,
      status: status,
      mute: mute,
    );
  }

  WorkPageSnapshot _project({
    required List<WorkState> records,
    required DateTime now,
    required BoardFilter filter,
    required WorkBoardScope boardScope,
    required String text,
    required String? workspace,
    required WorkStatusFilter status,
    required WorkMuteFilter mute,
  }) {
    if (!authorized) {
      return _emptySnapshot(
        now: now,
        filter: filter,
        boardScope: boardScope,
        text: text,
        workspace: workspace,
        status: status,
        mute: mute,
        coverage: BoardCoverage.unavailable,
      );
    }
    final board = projectBoard(
      _index.scope,
      records.where((row) => _visible(row.key) != null),
      now,
    );
    final term = filter == BoardFilter.search || text.trim().isNotEmpty
        ? _normalized(text)
        : '';
    final ordered = _orderedRows(board, filter, status, now);
    final ranked = <({int index, int rank, WorkState row})>[];
    for (final (index, row) in ordered.indexed) {
      final labels = _visible(row.key);
      if (labels == null) continue;
      final safeWorkspace = _safeWorkspace(labels.workspace);
      if (workspace != null && safeWorkspace != workspace) continue;
      if (mute == WorkMuteFilter.muted && !row.progress.muted) continue;
      if (mute == WorkMuteFilter.unmuted && row.progress.muted) continue;
      final rank = _rank(labels, term);
      if (rank != null) ranked.add((index: index, rank: rank, row: row));
    }
    ranked.sort(
      (a, b) => a.rank == b.rank
          ? a.index.compareTo(b.index)
          : a.rank.compareTo(b.rank),
    );
    return WorkPageSnapshot._(
      asOf: now,
      records: records,
      items: [for (final entry in ranked) entry.row],
      term: term,
      access: _visible,
      query: this,
      filter: filter,
      boardScope: boardScope,
      workspace: workspace,
      status: status,
      mute: mute,
      coverage: authorized ? BoardCoverage.complete : BoardCoverage.unavailable,
    );
  }

  WorkPageSnapshot _emptySnapshot({
    required DateTime now,
    required BoardFilter filter,
    required WorkBoardScope boardScope,
    required String text,
    required String? workspace,
    required WorkStatusFilter status,
    required WorkMuteFilter mute,
    required BoardCoverage coverage,
  }) => WorkPageSnapshot._(
    asOf: now,
    records: const <WorkState>[],
    items: const <WorkState>[],
    term: _normalized(text),
    access: _visible,
    query: this,
    filter: filter,
    boardScope: boardScope,
    workspace: workspace,
    status: status,
    mute: mute,
    coverage: coverage,
  );

  List<WorkState> _orderedRows(
    BoardSummary page,
    BoardFilter filter,
    WorkStatusFilter status,
    DateTime now,
  ) {
    if (status != WorkStatusFilter.any) {
      return switch (status) {
        WorkStatusFilter.current => page.open,
        WorkStatusFilter.recent => _recent(page.history, now),
        WorkStatusFilter.history => page.history,
        WorkStatusFilter.any => const [],
      };
    }
    return switch (filter) {
      BoardFilter.current => page.open,
      BoardFilter.history => page.history,
      BoardFilter.recent => _recent(page.history, now),
      BoardFilter.search => [...page.open, ...page.history],
    };
  }

  List<WorkState> _recent(List<WorkState> history, DateTime now) => history
      .where(
        (work) =>
            work.stage == WorkStage.done &&
            ((_visible(work.key)?.unread ?? false) ||
                !work.changedAt.isBefore(
                  now.subtract(const Duration(days: 7)),
                )),
      )
      .toList(growable: false);

  Future<WorkDetailResult> detail(WorkKey key) async {
    if (key.scope != _index.scope || !authorized || _visible(key) == null) {
      return (state: WorkDetailState.denied, detail: null);
    }
    try {
      final work = await _index.read(
        key,
        allowed: (candidate) => _visible(candidate) != null,
      );
      final labels = _visible(key);
      if (labels == null) {
        return (state: WorkDetailState.denied, detail: null);
      }
      if (work == null) {
        return (state: WorkDetailState.missing, detail: null);
      }
      return (
        state: WorkDetailState.available,
        detail: _safeDetail(work, labels),
      );
    } catch (_) {
      return (state: WorkDetailState.failed, detail: null);
    }
  }

  WorkDetailSnapshot _safeDetail(WorkState work, WorkLabels rawLabels) {
    final labels = _safeLabels(rawLabels);
    WorkVersionDetail version(WorkRevision revision, {required bool current}) {
      final requirements = <WorkRequirementDetail>[];
      for (final part in revision.parts.values) {
        final name = _safeDisplay(
          labels.partNames[part.id] ?? _partDisplayName(part.id),
          fallback: '一项要求',
        );
        final material = revision.materials[part.id];
        final check = revision.checks[part.id];
        final (state, stateLabel) = material == null
            ? (WorkRequirementState.missing, '还缺材料')
            : check == null
            ? (WorkRequirementState.checking, '待核实')
            : check.passed &&
                  check.materialId == material.id &&
                  check.version == material.version &&
                  check.checkedBy != material.producer
            ? (WorkRequirementState.verified, '已核实')
            : (WorkRequirementState.rejected, '未通过核对');
        requirements.add((label: name, state: state, stateLabel: stateLabel));
      }
      final status = current && work.stage == WorkStage.cancelled
          ? '已取消'
          : current && work.stage == WorkStage.done
          ? '已交付'
          : requirements.isEmpty
          ? '未列明材料要求'
          : requirements.any(
              (item) => item.state == WorkRequirementState.rejected,
            )
          ? '有材料未通过核对'
          : requirements.any(
              (item) => item.state == WorkRequirementState.missing,
            )
          ? '还在补材料'
          : requirements.any(
              (item) => item.state == WorkRequirementState.checking,
            )
          ? '材料正在核实'
          : current
          ? '要求材料已核实'
          : '当版材料已核实';
      return (
        rev: revision.rev,
        current: current,
        statusLabel: status,
        reuseWarning: current
            ? null
            : '已被后来的第 ${work.current.rev} 版替代：要求已经更新，'
                  '这一版的核对结果不能沿用到当前版本。',
        requirements: List.unmodifiable(requirements),
      );
    }

    final current = version(work.current, current: true);
    final versions = <WorkVersionDetail>[
      current,
      for (final revision in work.history.reversed)
        version(revision, current: false),
    ];
    return WorkDetailSnapshot(
      title: _safeDisplay(labels.title, fallback: '一项工作'),
      oldTitles: [
        for (final title in labels.oldTitles)
          if (_safeDisplay(title).isNotEmpty) _safeDisplay(title),
      ],
      goal: _safeDisplay(labels.goal ?? ''),
      workspace: _safeWorkspace(labels.workspace),
      group: groupOf(work, _now()),
      currentRev: work.current.rev,
      recordVersion: work.version,
      updatedAt: work.changedAt,
      dueAt: work.progress.due,
      muted: work.progress.muted,
      stopped: work.progress.frozen,
      cancelled: work.stage == WorkStage.cancelled,
      statusLabel: current.statusLabel,
      currentRequirements: current.requirements,
      versions: versions,
      leadId: work.leadId,
      ownerGeneration: work.ownerGeneration,
      acceptedRev: work.acceptedRev,
      pendingTransfer: work.pendingTransfer,
      openQuestions: work.progress.questions,
    );
  }
}

final class WorkPageSnapshot {
  WorkPageSnapshot._({
    required this.asOf,
    required this._records,
    required List<WorkState> items,
    required this._term,
    required this._access,
    required this._query,
    required this._filter,
    required this._boardScope,
    required this._workspace,
    required this._status,
    required this._mute,
    required this.coverage,
  }) : _items = List.unmodifiable(items);

  final DateTime asOf;
  final List<WorkState> _records;
  final List<WorkState> _items;
  final String _term;
  final WorkLabels? Function(WorkKey key) _access;
  final WorkQuery _query;
  final BoardFilter _filter;
  final WorkBoardScope _boardScope;
  final String? _workspace;
  final WorkStatusFilter _status;
  final WorkMuteFilter _mute;
  final BoardCoverage coverage;
  final _identity = Object();

  bool get authorized =>
      coverage != BoardCoverage.unavailable && _query.authorized;
  String get text => _term;
  WorkStatusFilter get statusFilter => _status;
  WorkMuteFilter get muteFilter => _mute;
  WorkBoardScope get boardScope => _boardScope;
  WorkScope get scope => _query._index.scope;

  bool get hasMore => page().after != null;

  WorkPageSnapshot withBoardScope(WorkBoardScope scope) => WorkPageSnapshot._(
    asOf: asOf,
    records: _records,
    items: _items,
    term: _term,
    access: _access,
    query: _query,
    filter: _filter,
    boardScope: scope,
    workspace: _workspace,
    status: _status,
    mute: _mute,
    coverage: coverage,
  );

  Future<WorkPageSnapshot> refresh() => _query.snapshot(
    now: _query._now(),
    filter: _filter,
    boardScope: _boardScope,
    text: _term,
    workspace: _workspace,
    status: _status,
    mute: _mute,
  );

  Future<WorkPageSnapshot> current() =>
      withFilters(filter: BoardFilter.current, status: WorkStatusFilter.any);

  Future<WorkPageSnapshot> recent() =>
      withFilters(filter: BoardFilter.recent, status: WorkStatusFilter.any);

  Future<WorkPageSnapshot> history() =>
      withFilters(filter: BoardFilter.history, status: WorkStatusFilter.any);

  Future<WorkPageSnapshot> search(String text) => withFilters(
    filter: BoardFilter.search,
    text: text,
    status: WorkStatusFilter.any,
  );

  Future<WorkPageSnapshot> withWorkspace(String? workspace) {
    if (coverage != BoardCoverage.complete) {
      return _query.snapshot(
        now: _query._now(),
        filter: _filter,
        boardScope: _boardScope,
        text: _term,
        workspace: workspace,
        status: _status,
        mute: _mute,
      );
    }
    return Future<WorkPageSnapshot>.value(
      _derive(
        filter: _filter,
        text: _term,
        workspace: workspace,
        status: _status,
        mute: _mute,
      ),
    );
  }

  Future<WorkPageSnapshot> withMute(WorkMuteFilter mute) =>
      withFilters(mute: mute);

  Future<WorkPageSnapshot> withFilters({
    BoardFilter? filter,
    String? text,
    WorkStatusFilter? status,
    WorkMuteFilter? mute,
  }) {
    final nextFilter = filter ?? _filter;
    final nextText = text ?? _term;
    final nextStatus = status ?? _status;
    final nextMute = mute ?? _mute;
    if (coverage != BoardCoverage.complete) {
      return _query.snapshot(
        now: _query._now(),
        filter: nextFilter,
        boardScope: _boardScope,
        text: nextText,
        workspace: _workspace,
        status: nextStatus,
        mute: nextMute,
      );
    }
    return Future<WorkPageSnapshot>.value(
      _derive(
        filter: nextFilter,
        text: nextText,
        workspace: _workspace,
        status: nextStatus,
        mute: nextMute,
      ),
    );
  }

  WorkPageSnapshot _derive({
    required BoardFilter filter,
    required String text,
    required String? workspace,
    required WorkStatusFilter status,
    required WorkMuteFilter mute,
  }) => _query._project(
    records: _records,
    now: _query._now(),
    filter: filter,
    boardScope: _boardScope,
    text: text,
    workspace: workspace,
    status: status,
    mute: mute,
  );

  Future<WorkDetailResult> detail(WorkKey key) => _query.detail(key);

  BoardPage page({BoardCursor? after}) {
    if (after != null && !identical(after._snapshot, _identity)) {
      throw ArgumentError('Cursor belongs to another query');
    }
    var people = 0, risk = 0, total = 0, muted = 0;
    final questions = <String>{};
    final visible = <WorkState>[];
    for (final state in _items) {
      final labels = _access(state.key);
      if (labels == null || _rank(labels, _term) == null) continue;
      final group = groupOf(state, asOf);
      if (_boardScope == WorkBoardScope.decisions &&
          group != WorkGroup.decisions) {
        continue;
      }
      if (_boardScope == WorkBoardScope.risk && group != WorkGroup.risk) {
        continue;
      }
      if (state.progress.muted) muted++;
      if (group == WorkGroup.decisions) {
        people++;
        questions.addAll(state.progress.questions);
      } else if (group == WorkGroup.risk) {
        risk++;
      }
      total++;
      visible.add(state);
    }
    var start = 0;
    if (after != null) {
      final index = visible.indexWhere((state) => state.key == after._key);
      start = index < 0 ? visible.length : index + 1;
    }
    final selected = visible.skip(start).take(30).toList(growable: false);
    final rows = [for (final state in selected) _boardItem(state)];
    return (
      items: List<BoardItem>.unmodifiable(rows),
      total: total,
      people: people,
      questions: questions.length,
      riskOnly: risk,
      muted: muted,
      after: start + selected.length < visible.length && selected.isNotEmpty
          ? BoardCursor._(_identity, selected.last.key)
          : null,
      coverage: _query.authorized ? coverage : BoardCoverage.unavailable,
    );
  }

  BoardItem _boardItem(WorkState state) {
    final rawLabels = _access(state.key);
    if (rawLabels == null) throw StateError('Visible work lost its labels');
    final labels = _safeLabels(rawLabels);
    final group = groupOf(state, asOf);
    final missing = state.current.parts.keys
        .where((id) => !state.current.materials.containsKey(id))
        .toList(growable: false);
    final rejected = state.current.parts.keys
        .where((id) {
          final material = state.current.materials[id];
          if (material == null) return false;
          final check = state.current.checks[id];
          if (check == null) return false;
          return !(check.passed &&
              check.materialId == material.id &&
              check.version == material.version &&
              check.checkedBy != material.producer);
        })
        .toList(growable: false);
    String? joinedLabels(Iterable<String> ids) {
      final names = [for (final id in ids) labels.partNames[id]?.trim()];
      if (names.isEmpty ||
          names.length > 2 ||
          !names.every((value) => value != null && value.isNotEmpty)) {
        return null;
      }
      return names.map((value) => _safeDisplay(value!)).join('、');
    }

    return (
      key: state.key,
      title: _safeDisplay(labels.title, fallback: '一项工作'),
      workspace: _safeWorkspace(labels.workspace),
      group: group,
      rev: state.current.rev,
      requiredParts: state.current.parts.length,
      missing: missing.length,
      missingLabel: joinedLabels(missing),
      rejected: rejected.length,
      rejectedLabel: joinedLabels(rejected),
      checking: state.current.parts.keys
          .where(
            (id) =>
                state.current.materials.containsKey(id) &&
                state.current.checks[id] == null,
          )
          .length,
      stopped: state.progress.frozen,
      cancelled: state.stage == WorkStage.cancelled,
      questions: state.progress.questions.length,
      muted: state.progress.muted,
      pendingOperations: state.progress.operations.length,
      blocked: state.progress.blocked,
      overdue: state.progress.due?.isBefore(asOf) ?? false,
      missingOwner: state.ownerId.trim().isEmpty,
      dueAt: state.progress.due,
      updatedAt: state.changedAt,
    );
  }
}
