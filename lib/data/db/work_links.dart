import 'package:drift/drift.dart';

import '../../core/work/work_types.dart';
import 'databases.dart';

typedef SourceKey = ({
  String provider,
  String account,
  String device,
  String service,
});

/// Turns use the stable ordinal within an explicitly identified session.
/// The end is excluded. An unbounded link is a reference, never an approval.
final class WorkLink {
  const WorkLink(
    this.work,
    this.source,
    this.session,
    this.origin, {
    this.from = 0,
    this.until,
  });
  final WorkKey work;
  final SourceKey source;
  final String session;
  final String origin;
  final int from;
  final int? until;
}

final class WorkLinks {
  WorkLinks(this._db, this.scope);
  final PartnerDatabase _db;
  final WorkScope scope;

  bool _valid(SourceKey source, String session) => [
    scope.account,
    scope.persona,
    source.provider,
    source.account,
    source.device,
    source.service,
    session,
  ].every((v) => v.isNotEmpty && v.trim() == v);

  Future<int> attach(Iterable<WorkLink> links) => _db.transaction(() async {
    var added = 0;
    for (final link in links) {
      if (link.work.scope != scope ||
          !_valid(link.source, link.session) ||
          link.origin.trim().isEmpty ||
          link.from < 0 ||
          (link.until != null && link.until! <= link.from)) {
        throw ArgumentError('Invalid work reference');
      }
      final row = WorkSessionLinkRow(
        accountKey: scope.account,
        personaKey: scope.persona,
        workId: link.work.workId,
        provider: link.source.provider,
        sourceAccount: link.source.account,
        device: link.source.device,
        service: link.source.service,
        nativeSession: link.session,
        originRef: link.origin,
        firstTurn: link.from,
        endTurn: link.until,
      );
      final found = await (_db.select(
        _db.workSessionLinks,
      )..whereSamePrimaryKey(row)).getSingleOrNull();
      if (found != null) {
        if (found != row) {
          throw StateError('Work reference already belongs to another target');
        }
        continue;
      }
      await _db.into(_db.workSessionLinks).insert(row);
      added++;
    }
    return added;
  });

  Future<List<WorkKey>> forSession(
    SourceKey source,
    String session, {
    int? turn,
  }) async {
    if (!_valid(source, session) || turn != null && turn < 0) return const [];
    final table = _db.workSessionLinks;
    final query = _db.selectOnly(table, distinct: true)
      ..addColumns([table.workId])
      ..where(
        table.accountKey.equals(scope.account) &
            table.personaKey.equals(scope.persona) &
            table.provider.equals(source.provider) &
            table.sourceAccount.equals(source.account) &
            table.device.equals(source.device) &
            table.service.equals(source.service) &
            table.nativeSession.equals(session),
      )
      ..orderBy([OrderingTerm.asc(table.workId)]);
    if (turn != null) {
      query.where(
        table.firstTurn.isSmallerOrEqualValue(turn) &
            (table.endTurn.isNull() | table.endTurn.isBiggerThanValue(turn)),
      );
    }
    return [
      for (final row in await query.get())
        (scope: scope, workId: row.read(table.workId)!),
    ];
  }
}
