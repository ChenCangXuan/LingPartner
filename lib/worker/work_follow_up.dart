part of 'work_runtime.dart';

/// A collector receives a work-bound request for *one* missing part.
/// [lookup] is a read of a prior attempt. It must never submit a new one.
abstract interface class WorkCollector {
  Future<ArtifactRef?> request(DueAction action, Part part);
  Future<ArtifactRef?> lookup(DueAction action);
}

typedef OwnerDisplay = ({
  WorkKey key,
  int revision,
  String notice,
  String owner,
});

/// Only the designated owner's actual display is a receipt. A queue insert,
/// push attempt, or generation of a reply does not satisfy this interface.
abstract interface class OwnerDisplayPort {
  Future<OwnerDisplay?> show(OwnerDisplay expected);
  Future<OwnerDisplay?> lookup(OwnerDisplay expected);
}

typedef FollowUpResult = ({DueAction action, Mutation result});

/// Internal scheduler API. No path for sending a file or approving an action.
/// Claims are durable before any adapter is called. On process restart the
/// only allowed operations for existing claims are reads and local checks.
extension WorkFollowUp on WorkRuntime {
  Future<List<FollowUpResult>> advance(
    WorkKey key,
    DateTime now, {
    required WorkCollector collector,
    required OwnerDisplayPort display,
    int limit = 16,
  }) async {
    if (!_allows(key) || limit <= 0) return const [];
    final writer = _writer!;
    final batch = limit.clamp(1, 64);
    final at = now.toUtc();
    final results = <FollowUpResult>[];

    Future<void> run(DueAction action, {required bool lookup}) async {
      if (!_allows(key) || action.key != key) return;
      final row = await writer.store.read(key);
      if (row == null ||
          !_allows(key) ||
          row.progress.frozen ||
          row.ownerId != writer.authority.owner) {
        return;
      }
      final oldNotice = row.progress.pastNotices[action.rev];
      final historical =
          lookup &&
          action.kind == FollowUpKind.notifyOwner &&
          oldNotice?.id == action.id &&
          oldNotice?.receivedAt == null;
      final current = historical
          ? action
          : followUps(row)
                .where(
                  (item) => item.id == action.id && item.kind == action.kind,
                )
                .singleOrNull;
      if (current == null) return;
      final version = row.version;
      const unknown = Mutation(
        MutationStatus.unknown,
        0,
        reason: 'receipt-missing',
      );
      const stale = Mutation(
        MutationStatus.stale,
        0,
        reason: 'material-version',
      );
      Future<Mutation> execute() async {
        switch (current.kind) {
          case FollowUpKind.collect:
            final part = row.current.parts[current.partId]!;
            final ref = lookup
                ? await collector.lookup(action)
                : await collector.request(action, part);
            if (!_allows(key)) return WorkRuntime._denied;
            if (ref == null) return unknown;
            if (ref.work != key ||
                ref.part != part.id ||
                ref.rev != action.rev) {
              return stale;
            }
            // The policy preserves this exact action ID only for a date-only
            // change with the same requirements and dependency versions.
            // Carry the original as an unchecked candidate, never its verdict.
            if (current.rev != action.rev &&
                (action.rev < row.progress.contentRev ||
                    action.rev > current.rev ||
                    row.progress.carryRef == null)) {
              return stale;
            }
            return _write(
              key,
              (writer) => writer.service.apply(
                Actor(scope, writer.authority.producer, WorkRole.producer),
                WorkCommand(
                  key,
                  'collect/${current.id}/$version',
                  version,
                  current.rev,
                  ref.originalRef,
                  Present(ref.part, ref.material, ref.version, ref.originalRef),
                ),
              ),
            );
          case FollowUpKind.verify:
            final material = row.current.materials[current.partId]!;
            final ref = ArtifactRef(
              work: key,
              rev: current.rev,
              part: current.partId!,
              material: material.id,
              version: material.version,
              originalRef: material.evidenceRef,
            );
            return verify('check/${current.id}/$version', version, ref);
          case FollowUpKind.close:
            return intent(
              WorkCommand(
                key,
                'close/${current.id}/$version',
                version,
                current.rev,
                row.current.sourceRef,
                const CloseWork(),
              ),
            );
          case FollowUpKind.notifyOwner:
            final expected = (
              key: key,
              revision: current.rev,
              notice: current.id,
              owner: row.ownerId,
            );
            final receipt = lookup
                ? await display.lookup(expected)
                : await display.show(expected);
            if (!_allows(key)) return WorkRuntime._denied;
            if (receipt != expected) return unknown;
            return _write(
              key,
              (writer) => writer.service.apply(
                Actor(scope, writer.authority.owner, WorkRole.owner),
                WorkCommand(
                  key,
                  'shown/${current.id}/$version',
                  version,
                  current.rev,
                  current.id,
                  ConfirmNotice(current.id),
                ),
              ),
            );
        }
      }

      try {
        final result = await execute();
        if (_allows(key)) results.add((action: current, result: result));
      } on Exception {
        // The claim remains unresolved. Do not expose raw adapter errors,
        // automatically retry a send, or stall unrelated parts.
        if (_allows(key)) results.add((action: current, result: unknown));
      }
    }

    // New work and receipt checks share one budget. Never look up a claim
    // just made in the same invocation or let a missing receipt block a part.
    final visited = <String>{};
    for (var i = 0; i < batch && _allows(key); i++) {
      try {
        final next = await _db.transaction<({DueAction action, bool lookup})?>(
          () async {
            final row = await writer.store.read(key);
            if (row == null ||
                row.ownerId != writer.authority.owner ||
                !_allows(key) ||
                row.progress.frozen) {
              return null;
            }
            final claimed = await writer.store.due(at, 1, workId: key.workId);
            final action =
                claimed.singleOrNull ??
                await writer.store.nextReview(key, at, visited);
            if (!_allows(key)) throw const _Revoked();
            return action == null
                ? null
                : (action: action, lookup: claimed.isEmpty);
          },
        );
        if (next == null) break;
        visited.add(next.action.id);
        await run(next.action, lookup: next.lookup);
      } on _Revoked {
        return const [];
      }
    }
    return _allows(key) ? List.unmodifiable(results) : const [];
  }
}
