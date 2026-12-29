import 'package:flutter/material.dart';

import '../../app/file_library_detail_route.dart';
import '../../business/file_library_item.dart';
import '../../core/partner/present_result.dart';
import '../../data/db/databases.dart' show FileLibraryEntryV2Row;
import '../../data/repositories/file_library_repository.dart';
import '../../services/file_library/file_storage_service.dart';
import '../../remote/partner_link/partner_link_base.dart';
import 'partner_chat_view_models.dart' show PartnerMessage;
import 'partner_collection_items.dart';
import 'partner_desktop_source.dart';
import 'partner_present_note.dart' show openVerifiedPartnerFile;

typedef RemoteCollectionOpen = Future<CollectionOpenResult> Function(
  BuildContext context,
  int slot,
  bool Function() current,
);

Future<CollectionOpenResult> openPairedCollectionDetail(
  BuildContext context,
  PartnerMessage message,
  DesktopConversation desktop,
  int slot,
  bool Function() current,
) async {
  final entry = message.collection?.items[slot];
  final name = entry?.visibleSummary?.name;
  bool active() => context.mounted && desktop.canReadCollection && current();
  if (name == null || entry?.acknowledgement == null || !active()) {
    return CollectionOpenResult.denied;
  }
  return desktop.whileReading((access) async {
    bool permitted() => access.value && active();
    try {
      final bytes = await desktop.readCollected(message, slot, permitted);
      if (!context.mounted || !permitted()) return CollectionOpenResult.denied;
      final opened = await openVerifiedPartnerFile(
        context,
        name: name,
        bytes: bytes,
        current: permitted,
      );
      return opened
          ? CollectionOpenResult.closed
          : CollectionOpenResult.unavailable;
    } on PartnerLinkRefusal catch (e) {
      return switch (e.code) {
        PartnerLinkCode.unavailable => CollectionOpenResult.offline,
        PartnerLinkCode.invalidFrame => CollectionOpenResult.failed,
        _ => CollectionOpenResult.denied,
      };
    } on Object {
      return CollectionOpenResult.failed;
    }
  });
}

enum CollectionOpenResult {
  closed,
  missing,
  denied,
  offline,
  unavailable,
  failed,
}

/// 只读。宿主在每次异步取件后、导航前复核 current()，不可借此触发授权。
typedef CollectionOpen = Future<CollectionOpenResult> Function(
  BuildContext context,
  CollectionOriginal target,
  bool Function() current,
);

/// 手机本库的详情入口。快聊可传入应用内导航上下文，等待详情退回后恢复快聊。
/// 由宿主按原消息及当前会话精确取行；配对凭据绝不交给手机本库。
Future<CollectionOpenResult> openPhoneCollectionDetail(
  BuildContext context,
  CollectionOriginal target,
  bool Function() current, {
  required Future<FileLibraryEntryV2Row?> Function(CollectionOriginal) read,
  required FileStorageService storage,
}) async {
  if (target.request.source != PresentSource.phone ||
      !FileLibrarySource.visible.contains(target.librarySource) ||
      !current()) {
    return CollectionOpenResult.denied;
  }
  final row = await read(target);
  if (!context.mounted || !current()) return CollectionOpenResult.denied;
  if (row == null || row.deletedAt != null) return CollectionOpenResult.missing;
  if (!FileLibraryRepository.isVisible(row) ||
      row.source != target.librarySource) {
    return CollectionOpenResult.denied;
  }
  if (row.id != target.id ||
      row.contentSha256 != target.sha256 ||
      row.originalFileUri.trim().isEmpty ||
      row.originalFileSize <= 0) {
    return CollectionOpenResult.missing;
  }
  if (row.archiveStatus != 'hot') return CollectionOpenResult.unavailable;
  final exists = await storage.hotFileExists(row.originalFileUri);
  if (!context.mounted || !current()) return CollectionOpenResult.denied;
  if (!exists) return CollectionOpenResult.missing;
  await openFileLibraryDetail(
    context,
    item: FileLibraryItem.fromRow(row),
    storage: storage,
  );
  return CollectionOpenResult.closed;
}
