part of 'full_duplex_turn_executor.dart';

InputRef? singleUpstreamAssignmentInputRef(
  Iterable<PendingUserMessage> messages,
) {
  InputRef? found;
  for (final message in messages) {
    final ref = message.inputRef;
    if (ref == null) continue;
    if (found == null) {
      found = ref;
      continue;
    }
    if (found.messageId != ref.messageId ||
        jsonEncode(found.toJson()) != jsonEncode(ref.toJson())) {
      return null;
    }
  }
  return found;
}

bool upstreamAssignmentInputAmbiguous(
  List<PendingUserMessage> messages, {
  required bool userInitiated,
}) =>
    userInitiated &&
    messages.length > 1 &&
    singleUpstreamAssignmentInputRef(messages) == null;

class _PreparedTurnBase {
  const _PreparedTurnBase({
    required this.l0Body,
    required this.narrative,
    required this.now,
    required this.winSession,
    required this.currentTurnUserSeq,
  });

  final String l0Body;
  final List<NarrativeSegment> narrative;
  final DateTime now;
  final PartnerSessionWindowSession? winSession;
  final int? currentTurnUserSeq;
}

class _PreparedRequestContext {
  const _PreparedRequestContext({
    required this.historyMessages,
    required this.inputs,
    required this.coreMemoryIndex,
    required this.turnBridge,
    required this.urgentAlignment,
    required this.effectiveUserText,
    required this.resolvedSurfaceHint,
    required this.silentReceipts,
  });

  final List<ModelMessage> historyMessages;
  final TurnInputs inputs;
  final String coreMemoryIndex;
  final String? turnBridge;
  final String? urgentAlignment;
  final String effectiveUserText;
  final String? resolvedSurfaceHint;
  final List<String> silentReceipts;
}
