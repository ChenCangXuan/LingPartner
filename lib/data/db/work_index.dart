import 'package:drift/drift.dart';

import '../../core/work/work_types.dart';
import 'databases.dart';
import 'work_ownership_store.dart';
import 'work_store.dart';

/// Read the current revision in one query. History and evidence access for an
/// individual detail screen are separate from the board's membership query.
final class WorkIndex {
  const WorkIndex(this._db, this.scope);
  final PartnerDatabase _db;
  final WorkScope scope;

  Future<List<WorkState>> current({bool Function(WorkKey)? allowed}) async {
    final roots = _db.workRoots;
    final versions = _db.workRevisions;
    final rows =
        await (_db.select(roots).join([
              innerJoin(
                versions,
                versions.accountKey.equalsExp(roots.accountKey) &
                    versions.personaKey.equalsExp(roots.personaKey) &
                    versions.workId.equalsExp(roots.workId) &
                    versions.revision.equalsExp(roots.revision),
              ),
            ])..where(
              roots.accountKey.equals(scope.account) &
                  roots.personaKey.equals(scope.persona),
            ))
            .get();
    final loaded = <WorkState>[];
    for (final row in rows) {
      final root = row.readTable(roots);
      final key = (scope: scope, workId: root.workId);
      if (allowed != null && !allowed(key)) continue;
      loaded.add(currentWorkState(root, row.readTable(versions)));
    }
    if (loaded.isEmpty) return <WorkState>[];
    final hydrated = await PartnerWorkOwnershipStore.hydrateAll(
      _db,
      scope,
      loaded,
    );
    final result = <WorkState>[];
    for (final state in hydrated) {
      if (allowed == null || allowed(state.key)) result.add(state);
    }
    return result;
  }

  /// One scoped query for the original subject of revised rows on a page.
  Future<Map<String, WorkRevision>> firstRevisions(Set<String> workIds) async {
    if (workIds.isEmpty) return const {};
    final rows =
        await (_db.select(_db.workRevisions)..where(
              (r) =>
                  r.accountKey.equals(scope.account) &
                  r.personaKey.equals(scope.persona) &
                  r.revision.equals(1) &
                  r.workId.isIn(workIds),
            ))
            .get();
    return {for (final row in rows) row.workId: decodeWorkRevision(row)};
  }

  Future<WorkState?> read(
    WorkKey key, {
    bool Function(WorkKey)? allowed,
  }) async {
    if (key.scope != scope || (allowed != null && !allowed(key))) return null;
    final roots = _db.workRoots;
    final root =
        await (_db.select(roots)..where(
              (r) =>
                  r.accountKey.equals(scope.account) &
                  r.personaKey.equals(scope.persona) &
                  r.workId.equals(key.workId),
            ))
            .getSingleOrNull();
    if (root == null) return null;
    final versions = _db.workRevisions;
    final revisions =
        await (_db.select(versions)
              ..where(
                (r) =>
                    r.accountKey.equals(scope.account) &
                    r.personaKey.equals(scope.persona) &
                    r.workId.equals(key.workId),
              )
              ..orderBy([(r) => OrderingTerm.asc(r.revision)]))
            .get();
    if (revisions.isEmpty ||
        revisions.length != root.revision ||
        revisions.indexed.any((entry) => entry.$2.revision != entry.$1 + 1)) {
      throw StateError('Incomplete work revision history');
    }
    return PartnerWorkOwnershipStore.hydrate(
      _db,
      currentWorkState(
        root,
        revisions.last,
        history: revisions.take(revisions.length - 1).map(decodeWorkRevision),
      ),
    );
  }
}
