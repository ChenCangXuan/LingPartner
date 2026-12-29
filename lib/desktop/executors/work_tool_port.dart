/// Per-session boundary shared by desktop work and user-selected executors.
/// This interface conveys facts and explicit user actions, never grants.
abstract interface class WorkToolPort {
  String get sessionId;
  bool get connected;
  bool get running;
  bool get canInterrupt;

  /// Emit after updating the snapshot. Keep history in presentation order.
  Stream<void> get changes;
  List<WorkToolLine> get lines;
  List<WorkToolAsk> get requests;

  /// Submit once. A transport acknowledgment is not a finished task.
  Future<void> send(String text, {required String operationId});
  Future<void> interrupt();
  Future<void> answer(String requestId, {String? optionId, String? text});
  Future<void> close();
}

/// Paths explicitly confirmed by the tool for the current turn.
abstract interface class WorkToolOutputs {
  Set<String> get changedFiles;
}

enum WorkToolSpeaker { user, assistant, tool, notice, failure }

final class WorkToolLine {
  const WorkToolLine(this.speaker, this.text);
  final WorkToolSpeaker speaker;
  final String text;
}

enum WorkToolQuestion { permission, clarification }

typedef WorkToolOption = ({String id, String label});

final class WorkToolAsk {
  const WorkToolAsk({
    required this.id,
    required this.kind,
    required this.title,
    this.description = '',
    this.options = const [],
    this.acceptsText = false,
  });
  final String id, title, description;
  final WorkToolQuestion kind;
  final List<WorkToolOption> options;
  final bool acceptsText;
}

/// Message suitable for the user. No raw transport responses, keys or paths.
final class WorkToolFailure implements Exception {
  const WorkToolFailure(this.message);
  final String message;
}
