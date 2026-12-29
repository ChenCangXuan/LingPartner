part of 'partner_desktop_chat_protocol.dart';

final _collectionOriginalDigest = RegExp(r'^[0-9a-f]{64}$');

Never _collectionOriginalStale() =>
    throw const PartnerLinkRefusal(PartnerLinkCode.staleSession, '这次原件读取已取消。');

/// 当前对话里已核对收藏结果的逐段读取。每次分片都重新核对权限和关闭信号。
extension PartnerCollectionOriginalProtocol on PartnerDesktopChatProtocol {
  bool get canReadCollectionOriginal =>
      _canRead &&
      sessionId.isNotEmpty &&
      _scopes.containsAll(PartnerLinkScopes.collectionOriginalScopes);

  Future<Uint8List> readCollectionOriginal(
    String persona,
    String messageId,
    PartnerDesktopDraft draft,
    int slot, {
    required bool Function() current,
  }) async {
    _check(persona, allowed: canReadCollectionOriginal);
    final receipts = draft.added;
    if (draft.kind != 'collection' ||
        draft.status != 'committed' ||
        receipts == null ||
        receipts.length != draft.materials.length ||
        draft.collectionSlots.length != receipts.length ||
        !PartnerDesktopChatProtocol.validId(draft.planId) ||
        !PartnerDesktopDraft.validPreview(draft.previewId) ||
        PartnerDesktopDraft.sequence(messageId) == null ||
        !draft.collectionSlots.contains(slot)) {
      partnerLinkInvalid();
    }
    var offset = 0;
    int? size;
    String? digest;
    final bytes = BytesBuilder(copy: false);
    while (size == null || offset < size) {
      if (!current()) _collectionOriginalStale();
      final reply = await _call(
        PartnerDesktopChatProtocol.collectionOriginalMethod,
        {
          'personaId': persona,
          'messageId': messageId,
          'planId': draft.planId,
          'previewId': draft.previewId,
          'slot': slot,
          'offset': offset,
          'length': PartnerDesktopNoteOriginalLimits.chunkBytes,
        },
      ).timeout(PartnerDesktopChatProtocol._timeout);
      if (!current()) _collectionOriginalStale();
      final data = partnerLinkObject(reply, const {
        'offset',
        'size',
        'chunkBase64',
        'eof',
        'sha256',
      });
      final replyOffset = data['offset'];
      final replySize = data['size'];
      final encoded = data['chunkBase64'];
      final eof = data['eof'];
      final replyDigest = data['sha256'];
      if (data.length != 5 ||
          replyOffset is! int ||
          replyOffset != offset ||
          replySize is! int ||
          replySize < 1 ||
          replySize > PartnerDesktopNoteOriginalLimits.maxFileBytes ||
          replySize <= offset ||
          (size != null && replySize != size) ||
          eof is! bool ||
          encoded is! String ||
          encoded.length > 43692 ||
          replyDigest is! String ||
          !_collectionOriginalDigest.hasMatch(replyDigest) ||
          (digest != null && replyDigest != digest)) {
        partnerLinkInvalid();
      }
      final Uint8List chunk;
      try {
        chunk = base64Decode(encoded);
      } on FormatException {
        partnerLinkInvalid();
      }
      if (base64Encode(chunk) != encoded) partnerLinkInvalid();
      final end = offset + chunk.length;
      final remaining = replySize - offset;
      final expected = remaining < PartnerDesktopNoteOriginalLimits.chunkBytes
          ? remaining
          : PartnerDesktopNoteOriginalLimits.chunkBytes;
      if (chunk.length != expected ||
          end > replySize ||
          eof != (end == replySize)) {
        partnerLinkInvalid();
      }
      size ??= replySize;
      digest ??= replyDigest;
      bytes.add(chunk);
      offset = end;
    }
    final value = bytes.takeBytes();
    if (value.length != size || sha256.convert(value).toString() != digest) {
      partnerLinkInvalid();
    }
    return value;
  }
}
