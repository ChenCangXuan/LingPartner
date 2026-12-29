import '../../core/partner/material_collection_request.dart';
import 'chat_attachment_service.dart'
    show ChatStagedAttachment, PendingWorkspaceFile;

/// 把原始输入上的收藏授权逐件绑定到本轮附件。
///
/// [hasQuotedContext] 为真时，输入混有引用或其他上下文，整批不授予收藏权限。
List<PendingWorkspaceFile> buildSubmittedPhoneFiles({
  required String originalUserText,
  required List<ChatStagedAttachment> staged,
  required bool hasQuotedContext,
}) {
  final List<MaterialCollectionCandidate> candidates =
      <MaterialCollectionCandidate>[
        for (final ChatStagedAttachment attachment in staged)
          (name: attachment.name, isImage: attachment.isImage),
      ];
  final Set<int> authorized = hasQuotedContext
      ? const <int>{}
      : explicitlyRequestedMaterialSlots(originalUserText, candidates);
  return <PendingWorkspaceFile>[
    for (final (index, ChatStagedAttachment attachment) in staged.indexed)
      PendingWorkspaceFile.fromAttachment(
        attachment,
        collectionAuthorized: authorized.contains(index + 1),
      ),
  ];
}
