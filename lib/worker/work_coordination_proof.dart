import '../core/work/work_account_scope.dart';
import '../core/work/work_types.dart';
import '../data/db/databases.dart';
import '../data/db/work_store.dart';
import 'work_coordination_models.dart';

/// Production trusted source for coordination.
///
/// It answers only from records the trusted side itself owns. Today the
/// durable records that bind an authenticated channel to a coordination
/// subject, that carry a native receipt for a submitted result, that state
/// whether a previous writer can still write, and that record a granted
/// approval do not exist in this build. Every question therefore returns
/// "not proven", which keeps the dependent command unavailable.
///
/// This class must never be replaced by an implementation that answers from a
/// caller flag, a report, a message or a title. An unavailable capability is
/// reported as unavailable, never as success.
final class UnprovenCoordinationSource implements CoordinationTrustedSource {
  const UnprovenCoordinationSource();

  @override
  bool provesRosterScope({
    required WorkKey work,
    required CoordinationActor actor,
    required String rosterAccount,
  }) => false;

  @override
  Future<CoordinationChannelProof?> channelFor({
    required WorkKey work,
    required int revision,
    required CoordinationActor actor,
  }) async => null;

  @override
  Future<CoordinationNativeReceipt?> receiptFor({
    required WorkKey work,
    required int revision,
    required CoordinationActor actor,
    required CoordinationResultProof proof,
  }) async => null;

  @override
  Future<CoordinationWriterState?> writerStateFor({
    required WorkKey work,
    required int revision,
    required String assignmentId,
    required String fromExecutor,
    required String toExecutor,
  }) async => null;

  @override
  Future<bool> confirmApproval({
    required WorkKey work,
    required int revision,
    required CoordinationActor actor,
    required CoordinationApprovalRequest request,
  }) async => false;
}

/// Production trusted source backed by the live work state and the proven
/// account link opened for that work.
///
/// This source only proves the local work owner's discussion ability. It does
/// not invent native receipts, writer state or approvals, so dispatch,
/// transfer, result registration and approval remain unavailable until their
/// own durable records exist. A missing link or a mismatched source always
/// fails closed.
final class DurableCoordinationSource implements CoordinationTrustedSource {
  DurableCoordinationSource({required this.database, required this.link});

  final PartnerDatabase database;
  final ProvenAccountLink? link;

  bool _linkMatches({
    required WorkKey work,
    required CoordinationActor actor,
    required String rosterAccount,
  }) {
    final proven = link;
    if (proven == null ||
        rosterAccount.trim().isEmpty ||
        rosterAccount.startsWith(WorkAccountScope.localPrefix) ||
        !proven.coversWork(work.scope) ||
        proven.rosterAccount != rosterAccount ||
        actor.account != proven.workAccount ||
        actor.persona != proven.persona ||
        !proven.coversSource(
          account: actor.account,
          device: actor.device,
          service: actor.service,
        )) {
      return false;
    }
    return true;
  }

  @override
  bool provesRosterScope({
    required WorkKey work,
    required CoordinationActor actor,
    required String rosterAccount,
  }) => _linkMatches(work: work, actor: actor, rosterAccount: rosterAccount);

  @override
  Future<CoordinationChannelProof?> channelFor({
    required WorkKey work,
    required int revision,
    required CoordinationActor actor,
  }) async {
    final proven = link;
    if (proven == null ||
        !proven.coversWork(work.scope) ||
        actor.account != proven.workAccount ||
        actor.persona != proven.persona ||
        !proven.coversSource(
          account: actor.account,
          device: actor.device,
          service: actor.service,
        )) {
      return null;
    }
    final state = await PartnerWorkStore(
      database,
      work.scope,
      actor.device,
    ).read(work);
    if (state == null ||
        state.stage != WorkStage.open ||
        state.current.rev != revision ||
        state.ownerId.trim().isEmpty) {
      return null;
    }
    return CoordinationChannelProof(
      subjectId: state.ownerId.trim(),
      source: actor.source,
      grant: const CoordinationGrant(
        discussionWrite: true,
        materialShare: false,
        invite: false,
        delivery: false,
        write: false,
        approval: false,
        resultIntake: false,
        review: false,
        transfer: false,
      ),
    );
  }

  @override
  Future<CoordinationNativeReceipt?> receiptFor({
    required WorkKey work,
    required int revision,
    required CoordinationActor actor,
    required CoordinationResultProof proof,
  }) async => null;

  @override
  Future<CoordinationWriterState?> writerStateFor({
    required WorkKey work,
    required int revision,
    required String assignmentId,
    required String fromExecutor,
    required String toExecutor,
  }) async => null;

  @override
  Future<bool> confirmApproval({
    required WorkKey work,
    required int revision,
    required CoordinationActor actor,
    required CoordinationApprovalRequest request,
  }) async => false;
}
