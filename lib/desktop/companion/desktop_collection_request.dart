import '../../core/partner/material_collection_request.dart';
import '../../remote/partner_link/partner_chat_attachment.dart';

Set<int> requestedCollectionSlots(
  String original,
  List<PartnerChatAttachment> files,
) => explicitlyRequestedMaterialSlots(original, [
  for (final file in files) (name: file.name, isImage: file.isImage),
]);
