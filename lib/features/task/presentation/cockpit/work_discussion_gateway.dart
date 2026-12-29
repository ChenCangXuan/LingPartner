import '../../../../core/work/work_types.dart' show MutationStatus, WorkKey;
import '../../../../worker/work_query.dart' show WorkDetailSnapshot;
import '../../../../worker/work_runtime.dart';

typedef WorkDiscussionGatewayBuilder = WorkDiscussionGateway Function(
  WorkKey workKey,
  WorkDetailSnapshot detail,
);

/// UI-facing port for one work's discussion. Implementations must delegate to
/// the durable coordination service; this is not a second coordination layer.
abstract interface class WorkDiscussionGateway {
  Future<WorkDiscussionSnapshot> load();

  Future<CoordinationMutation> postMessage({
    required String actionId,
    required String body,
    required CoordinationMessageKind kind,
    required CoordinationAudience audience,
    String? recipient,
    Iterable<String> materialRefs = const <String>[],
  });
}

final class CoordinationWorkDiscussionGateway implements WorkDiscussionGateway {
  CoordinationWorkDiscussionGateway({required this.open});

  final Future<WorkCoordination?> Function() open;

  Future<WorkCoordination?> _port() async {
    try {
      return await open();
    } on Object {
      return null;
    }
  }

  @override
  Future<WorkDiscussionSnapshot> load() async {
    final port = await _port();
    if (port == null) {
      return const WorkDiscussionSnapshot.unavailable(
        'coordination-unavailable',
      );
    }
    return port.discussion();
  }

  @override
  Future<CoordinationMutation> postMessage({
    required String actionId,
    required String body,
    required CoordinationMessageKind kind,
    required CoordinationAudience audience,
    String? recipient,
    Iterable<String> materialRefs = const <String>[],
  }) async {
    final port = await _port();
    if (port == null) {
      return const CoordinationMutation(
        MutationStatus.denied,
        0,
        reason: 'coordination-unavailable',
      );
    }
    return port.postMessage(
      actionId: actionId,
      body: body,
      kind: kind,
      audience: audience,
      recipient: recipient,
      materialRefs: materialRefs,
    );
  }
}
