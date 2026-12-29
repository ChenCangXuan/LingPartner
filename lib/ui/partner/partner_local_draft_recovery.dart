import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter/widgets.dart'
    show TextEditingController, TextEditingValue, TextSelection;

import '../../router/conversation_runner.dart' show PartnerReply;
import '../../services/file_library/chat_attachment_io.dart'
    show verifySubmittedChatAttachments;
import '../../services/file_library/chat_attachment_service.dart'
    show ChatStagedAttachment;
import 'partner_attachment_submission.dart';
import 'partner_context_anchor.dart';

/// Holds only one local send. A later edit, including typing and deleting,
/// permanently invalidates this turn's right to put its draft back.
Future<void> deliverWithLocalDraftRecovery({
  required PartnerAttachmentSubmission sent,
  required TextEditingController? field,
  required ValueNotifier<List<ChatStagedAttachment>> staged,
  required ValueNotifier<PartnerContextAnchor?> anchor,
  required void Function(PartnerContextAnchor?) restoreAnchor,
  required bool Function() sameConversation,
  required Future<PartnerReply?> Function() deliver,
  required void Function() attachmentChanged,
}) async {
  final input = sent.inputRef;
  // Start immediately after the acknowledged input was cleared. Reuse the
  // same edit watcher as pre-send validation, now watching an empty composer.
  final empty = PartnerAttachmentSubmission(
    draftController: field,
    stagedAttachments: staged,
    contextAnchor: anchor,
    persona: input.persona,
    scope: input.scope,
    localTime: input.localTime,
  );
  bool untouched() =>
      empty.rawDraft.isEmpty &&
      empty.staged.isEmpty &&
      empty.inputRef.quotedItem == null &&
      empty.stillMatches(targetIsOriginal: sameConversation);
  try {
    final reply = await deliver();
    if (reply == null ||
        reply.ok ||
        reply.cancelled ||
        reply.errorCode == PartnerReply.cancelledCode ||
        reply.absorbed ||
        reply.superseded ||
        reply.assignmentIds.isNotEmpty ||
        reply.savedNotes.isNotEmpty ||
        reply.proposalIds.isNotEmpty ||
        reply.reminderOccurrenceIds.isNotEmpty ||
        !untouched()) {
      return;
    }

    final kept = <ChatStagedAttachment>[];
    for (final item in sent.staged) {
      try {
        await verifySubmittedChatAttachments([item]);
        // Keep the submitted reference so retry must check the original again.
        kept.add(item);
      } on FormatException {
        // Preserve the other originals and tell the person to reselect.
      }
      if (!untouched()) return;
    }
    empty.stop();
    final text = sent.rawDraft;
    final selection = sent.selection;
    field?.value = TextEditingValue(
      text: text,
      selection:
          selection != null && selection.isValid && selection.end <= text.length
          ? selection
          : TextSelection.collapsed(offset: text.length),
    );
    if (kept.isNotEmpty) staged.value = List.unmodifiable(kept);
    if (input.quotedItem != null) restoreAnchor(input.quotedItem);
    if (kept.length != sent.staged.length) attachmentChanged();
  } finally {
    empty.stop();
  }
}
