import 'work_types.dart';

abstract interface class WorkService {
  Future<Mutation> apply(Actor actor, WorkCommand command);
  Future<List<DueAction>> due(DateTime now, int limit);

  /// Recovery is read only. Check the original receipt before retrying anything.
  Future<List<DueAction>> unconfirmed(DateTime claimedThrough, int limit);
}

/// A transaction includes the current state, the command receipt and the next
/// local action. The callback must see the latest committed state for this key.
abstract interface class WorkStore {
  Future<Mutation> transact(
    WorkKey key,
    String commandId,
    String fingerprint,
    ChangeSet Function(WorkState? previous) update,
    List<DueAction> Function(WorkState next) followUps,
  );

  Future<List<DueAction>> due(DateTime now, int limit);

  /// Recovery is read only. Check the original receipt before retrying anything.
  Future<List<DueAction>> unconfirmed(DateTime claimedThrough, int limit);
}
