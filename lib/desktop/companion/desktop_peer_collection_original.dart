part of 'desktop_peer_chat.dart';

const _collectionOriginalChunkBase64 = 43692;
const _collectionOriginalMaterialKeys = {
  'id',
  'name',
  'mime',
  'size',
  'sha256',
  'saveToLibrary',
  'reused',
  'inserted',
  'result',
};
const _collectionOriginalReadingKeys = {'id', 'source', 'access'};
const _collectionOriginalAccesses = {
  'readable',
  'missing',
  'unreadable',
  'denied',
};
final _collectionOriginalId = RegExp(r'^[A-Za-z0-9_-]{1,128}$');
final _collectionOriginalDigest = RegExp(r'^[a-f0-9]{64}$');

extension _DesktopPeerCollectionOriginal on DesktopPeerChat {
  Future<RpcValues> _readCollectionOriginal(
    String persona,
    RpcValues params,
  ) async {
    PartnerNoteOriginalAccess checkedAccess() {
      final access = _collectionOriginalAccess;
      final drafts = _drafts;
      if (access == null ||
          drafts == null ||
          access.sessionId.isEmpty ||
          drafts.sessionId.isEmpty ||
          access.sessionId != drafts.sessionId ||
          !access.scopes.containsAll(
            PartnerLinkScopes.collectionOriginalScopes,
          ) ||
          !drafts.scopes.containsAll(
            PartnerLinkScopes.collectionOriginalScopes,
          )) {
        throw LocalRpcError.forbidden;
      }
      return access;
    }

    Future<void> recheck() async {
      final access = checkedAccess();
      await access.recheck();
      checkedAccess();
    }

    await recheck();

    const fields = {
      'personaId',
      'messageId',
      'planId',
      'previewId',
      'slot',
      'offset',
      'length',
    };
    final messageId = params['messageId'];
    final planId = params['planId'];
    final previewId = params['previewId'];
    final slot = params['slot'];
    final offset = params['offset'];
    final length = params['length'];
    final seq = messageId is String
        ? PartnerDesktopDraft.sequence(messageId)
        : null;
    if (params.length != fields.length ||
        !fields.every(params.containsKey) ||
        messageId is! String ||
        seq == null ||
        planId is! String ||
        !PartnerDesktopChatProtocol.validId(planId) ||
        previewId is! String ||
        !PartnerDesktopDraft.validPreview(previewId) ||
        slot is! int ||
        slot < 1 ||
        slot > partnerNoteMaterialLimit ||
        offset is! int ||
        offset < 0 ||
        length is! int ||
        length != PartnerDesktopNoteOriginalLimits.chunkBytes) {
      throw LocalRpcError.invalidParams;
    }

    final original = await _original(persona, messageId, seq);
    if (original['planId'] != planId) throw LocalRpcError.denied;
    final request = {'personaId': persona, 'planId': planId};
    final plan = await _request(_owner, 'companion.plan', request);
    if (plan['planId'] != planId ||
        plan['kind'] != 'collection' ||
        plan['status'] != 'committed') {
      throw LocalRpcError.denied;
    }
    final draft = _projectDraft(persona, messageId, plan, null);
    if (draft == null) throw LocalRpcError.invalidResult;
    if (draft['kind'] != 'collection' ||
        draft['planId'] != planId ||
        draft['previewId'] != previewId ||
        draft['status'] != 'committed') {
      throw LocalRpcError.denied;
    }

    final materials = plan['materials'];
    final slots = plan['collectionSlots'];
    final readings = plan['collectionReadings'];
    if (materials is! List ||
        slots is! List ||
        readings is! List ||
        materials.isEmpty ||
        materials.length != slots.length ||
        materials.length != readings.length ||
        materials.length > partnerNoteMaterialLimit) {
      throw LocalRpcError.invalidResult;
    }
    var lastSlot = 0;
    for (final value in slots) {
      if (value is! int ||
          value < 1 ||
          value > partnerNoteMaterialLimit ||
          value <= lastSlot) {
        throw LocalRpcError.invalidResult;
      }
      lastSlot = value;
    }
    final selectedIndex = slots.indexOf(slot);
    if (selectedIndex < 0) throw LocalRpcError.invalidParams;

    String? selectedId;
    String? selectedDigest;
    int? selectedSize;
    for (var index = 0; index < materials.length; index++) {
      final material = materials[index];
      final reading = readings[index];
      if (material is! RpcValues ||
          reading is! RpcValues ||
          material.length != _collectionOriginalMaterialKeys.length ||
          !_collectionOriginalMaterialKeys.every(material.containsKey) ||
          reading.length != _collectionOriginalReadingKeys.length ||
          !_collectionOriginalReadingKeys.every(reading.containsKey)) {
        throw LocalRpcError.invalidResult;
      }
      final id = material['id'];
      final size = material['size'];
      final digest = material['sha256'];
      final readingId = reading['id'];
      final source = reading['source'];
      final access = reading['access'];
      if (id is! String ||
          !_collectionOriginalId.hasMatch(id) ||
          size is! int ||
          size < 1 ||
          size > PartnerDesktopNoteOriginalLimits.maxFileBytes ||
          digest is! String ||
          !_collectionOriginalDigest.hasMatch(digest) ||
          readingId is! String ||
          !_collectionOriginalId.hasMatch(readingId) ||
          source is! String ||
          access is! String ||
          !_collectionOriginalAccesses.contains(access)) {
        throw LocalRpcError.invalidResult;
      }
      if (readingId != id || !FileLibrarySource.visible.contains(source)) {
        throw LocalRpcError.denied;
      }
      if (index == selectedIndex) {
        if (access != 'readable' || offset >= size) {
          throw access == 'readable'
              ? LocalRpcError.invalidParams
              : LocalRpcError.denied;
        }
        selectedId = id;
        selectedDigest = digest;
        selectedSize = size;
      }
    }
    final id = selectedId;
    final digest = selectedDigest;
    final size = selectedSize;
    if (id == null || digest == null || size == null) {
      throw LocalRpcError.invalidResult;
    }

    await recheck();
    final response = await _request(_owner, 'library.open', {
      'attachmentId': id,
      'offset': offset,
      'length': length,
    });
    final encoded = response['chunkBase64'];
    if (response.length != 3 ||
        response['offset'] is! int ||
        response['offset'] != offset ||
        response['eof'] is! bool ||
        encoded is! String ||
        encoded.length > _collectionOriginalChunkBase64) {
      throw LocalRpcError.invalidResult;
    }
    final List<int> bytes;
    try {
      bytes = base64Decode(encoded);
    } on FormatException {
      throw LocalRpcError.invalidResult;
    }
    final end = offset + bytes.length;
    final remaining = size - offset;
    final expectedLength = remaining < length ? remaining : length;
    if (bytes.isEmpty ||
        base64Encode(bytes) != encoded ||
        bytes.length != expectedLength ||
        end != offset + expectedLength ||
        end > size ||
        response['eof'] != (end == size)) {
      throw LocalRpcError.invalidResult;
    }
    if (offset == 0 &&
        end == size &&
        sha256.convert(bytes).toString() != digest) {
      throw LocalRpcError.invalidResult;
    }

    await recheck();
    return {
      'offset': offset,
      'size': size,
      'chunkBase64': encoded,
      'eof': response['eof'],
      'sha256': digest,
    };
  }
}
