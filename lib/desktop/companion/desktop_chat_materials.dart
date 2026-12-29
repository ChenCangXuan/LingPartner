import 'dart:async';
import 'dart:typed_data';

import '../../core/partner/material_collection_request.dart';
import '../../core/partner/material_insert_intent.dart';
import '../../remote/partner_link/partner_chat_attachment.dart';
import '../desktop_material_store.dart' show DesktopMaterialReservations;
import 'desktop_chat_attachments.dart';
import 'desktop_collection_request.dart';

final class DesktopChatReceivedMaterial {
  const DesktopChatReceivedMaterial(this.slot, this.file);

  final int slot;
  final PartnerChatAttachment file;

  String get name => file.name;
  String get mime => file.mime;
  String get digest => file.digest;
  int get size => file.bytes.length;
  Uint8List get bytes => file.bytes;
  bool get isImage => file.isImage;
}

/// 绑定本轮已核实的附件，只允许草稿引用列表中的编号，不把路径交给模型。
final class DesktopChatMaterialBatch {
  DesktopChatMaterialBatch(
    this.requestDigest,
    List<PartnerChatAttachment> files,
    String original,
  ) : onlyCollection = onlyMaterialCollection(original, [
        for (final file in files) (name: file.name, isImage: file.isImage),
      ]),
      insertions = explicitlyInsertedSlots(original, [
        for (final file in files) (name: file.name, isImage: file.isImage),
      ]),
      asksForTask =
          RegExp(r'提醒我|记个待办|建(?:一条|个)?待办|加(?:一条|个)?待办').hasMatch(original) &&
          !RegExp(r'不要提醒|不用提醒|不要建|取消|不建待办|不加待办').hasMatch(original),
      excludesNote = forbidsCollectionNote(original),
      requested = requestedCollectionSlots(original, files),
      materials = List.unmodifiable([
        for (final (index, file) in files.indexed)
          DesktopChatReceivedMaterial(index + 1, file),
      ]);

  static const proposalKey = '__lingMaterialBatch';

  final reservations = DesktopMaterialReservations();
  final String requestDigest;
  final Set<int> requested, insertions;
  final bool asksForTask;
  final bool excludesNote;
  final bool onlyCollection;
  final List<DesktopChatReceivedMaterial> materials;
}

final Object _materialZoneKey = Object();

DesktopChatMaterialBatch? get currentDesktopChatMaterialBatch =>
    Zone.current[_materialZoneKey] as DesktopChatMaterialBatch?;

Future<T> runWithDesktopChatMaterials<T>(
  DesktopChatMaterialBatch? materials,
  Future<T> Function() action,
) => materials == null
    ? action()
    : runZoned(action, zoneValues: {_materialZoneKey: materials});

Future<T> withDesktopUploadMaterials<T>(
  DesktopChatUpload? upload,
  String original,
  Future<T> Function() action,
) => upload == null
    ? action()
    : runWithDesktopChatMaterials(
        DesktopChatMaterialBatch(upload.digest, upload.files, original),
        action,
      );
