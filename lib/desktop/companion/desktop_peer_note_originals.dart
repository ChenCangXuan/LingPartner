part of 'desktop_peer_chat.dart';

typedef _VerifiedNoteOriginal = ({
  String record,
  String title,
  String body,
  int version,
  List<DesktopNoteFile> files,
});

extension _DesktopPeerNoteOriginals on DesktopPeerChat {
  Future<RpcValues> _readNoteOriginals(String persona, RpcValues params) async {
    final access = _noteOriginalAccess;
    final drafts = _drafts;
    if (access == null ||
        drafts == null ||
        access.sessionId.isEmpty ||
        drafts.sessionId != access.sessionId ||
        !access.scopes.containsAll(PartnerLinkScopes.noteOriginalScopes) ||
        !drafts.scopes.containsAll(PartnerLinkScopes.noteOriginalScopes)) {
      throw LocalRpcError.forbidden;
    }
    await access.recheck();
    final keys = params.keys.toSet();
    const reference = {'personaId', 'messageId', 'key'};
    if (keys.length == reference.length && keys.containsAll(reference)) {
      final message = params['messageId'];
      final key = params['key'];
      if (message is! String ||
          key is! String ||
          PartnerDesktopDraft.sequence(message) == null ||
          !PartnerDesktopDraft.validPreview(key)) {
        throw LocalRpcError.invalidParams;
      }
      final note = await _verifiedOriginalNote(persona, message, key);
      if (note == null) {
        return {
          'messageId': message,
          'key': key,
          'kind': 'note',
          'found': false,
        };
      }
      return {
        'messageId': message,
        'key': key,
        'kind': 'note',
        'found': true,
        'title': note.title,
        'body': note.body,
        'version': note.version,
        'assets': [for (final file in note.files) file.wire],
      };
    }

    const chunk = {
      'personaId',
      'messageId',
      'key',
      'version',
      'attachmentId',
      'digest',
      'offset',
      'length',
    };
    if (keys.length != chunk.length || !keys.containsAll(chunk)) {
      throw LocalRpcError.invalidParams;
    }
    final message = params['messageId'];
    final key = params['key'];
    final version = params['version'];
    final attachmentId = params['attachmentId'];
    final digest = params['digest'];
    final offset = params['offset'];
    final length = params['length'];
    if (message is! String ||
        key is! String ||
        PartnerDesktopDraft.sequence(message) == null ||
        !PartnerDesktopDraft.validPreview(key) ||
        version is! int ||
        version < 1 ||
        attachmentId is! String ||
        !RegExp(r'^[a-zA-Z0-9_-]{1,128}$').hasMatch(attachmentId) ||
        digest is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(digest) ||
        offset is! int ||
        offset < 0 ||
        length is! int ||
        length < 1 ||
        length > PartnerDesktopNoteOriginalLimits.chunkBytes) {
      throw LocalRpcError.invalidParams;
    }
    final note = await _verifiedOriginalNote(persona, message, key);
    if (note == null) throw LocalRpcError.denied;
    if (note.version != version) throw LocalRpcError.conflict;
    final file = note.files
        .where((item) => item.id == attachmentId)
        .firstOrNull;
    if (file == null || file.hash != digest) throw LocalRpcError.denied;
    if (offset >= file.size) throw LocalRpcError.invalidParams;

    await access.recheck();
    final response = await _request(_owner, 'note.assets.read', {
      'noteId': note.record,
      'expectedVersion': note.version,
      'attachmentId': file.id,
      'digest': file.hash,
      'offset': offset,
      'length': length,
    });
    final encoded = response['chunkBase64'];
    if (response.length != 3 ||
        response['offset'] is! int ||
        response['offset'] != offset ||
        response['eof'] is! bool ||
        encoded is! String ||
        encoded.length > 43692) {
      throw LocalRpcError.invalidResult;
    }
    final List<int> bytes;
    try {
      bytes = base64Decode(encoded);
    } on FormatException {
      throw LocalRpcError.invalidResult;
    }
    final end = offset + bytes.length;
    if (bytes.isEmpty ||
        base64Encode(bytes) != encoded ||
        bytes.length > length ||
        end > file.size ||
        response['eof'] != (end == file.size) ||
        (response['eof'] == false && bytes.length != length)) {
      throw LocalRpcError.invalidResult;
    }
    return {
      'messageId': message,
      'key': key,
      'version': note.version,
      'attachmentId': file.id,
      'digest': file.hash,
      'offset': offset,
      'eof': response['eof'],
      'chunkBase64': encoded,
    };
  }

  Future<_VerifiedNoteOriginal?> _verifiedOriginalNote(
    String persona,
    String message,
    String key,
  ) async {
    final sequence = PartnerDesktopDraft.sequence(message);
    if (sequence == null || !PartnerDesktopDraft.validPreview(key)) {
      throw LocalRpcError.invalidParams;
    }
    final original = await _original(persona, message, sequence);
    final planId = original['planId'];
    if (!PartnerDesktopChatProtocol.validId(planId)) {
      throw LocalRpcError.denied;
    }
    final request = {'personaId': persona, 'planId': planId};
    final plan = await _request(_owner, 'companion.plan', request);
    if (plan['planId'] != planId || plan['kind'] != 'note') {
      throw LocalRpcError.denied;
    }
    final target = _targets(
      persona,
      message,
      plan,
      _batchOf(plan),
    ).where((item) => item.key == key).firstOrNull;
    if (target == null) throw LocalRpcError.denied;

    final detail = await _request(_owner, 'companion.plan', {
      ...request,
      'readResult': true,
    });
    if (detail['planId'] != planId ||
        detail['kind'] != 'note' ||
        detail['recordId'] != target.record ||
        detail['found'] is! bool) {
      throw LocalRpcError.invalidResult;
    }
    if (detail['found'] == false) {
      if (detail.length != 4) throw LocalRpcError.invalidResult;
      return null;
    }
    final title = detail['title'];
    final rawBody = detail['body'];
    final version = detail['version'];
    final body = DesktopPeerChat._displayBody(rawBody);
    const fields = {
      'planId',
      'kind',
      'recordId',
      'found',
      'title',
      'body',
      'version',
    };
    if (detail.length != fields.length ||
        !fields.containsAll(detail.keys) ||
        !PartnerDesktopChatProtocol.validText(title, limit: 256) ||
        body is! String ||
        !PartnerDesktopChatProtocol.validText(body, limit: 65536) ||
        version is! int ||
        version < 1) {
      throw LocalRpcError.invalidResult;
    }

    final listed = await _request(_owner, 'note.assets.list', {
      'noteId': target.record,
      'expectedVersion': version,
    });
    final rawAssets = listed['assets'];
    if (listed.length != 3 ||
        listed['noteId'] != target.record ||
        listed['version'] != version ||
        !DesktopNoteFile.validList(rawAssets, missing: true)) {
      throw LocalRpcError.invalidResult;
    }
    final byId = <String, DesktopNoteFile>{};
    for (final raw in rawAssets as List) {
      final file = DesktopNoteFile.parse(raw, missing: true)!;
      byId[file.id] = file;
    }

    final files = <DesktopNoteFile>[];
    var total = 0;
    for (final id in PortableNoteAttachment.referenceIds(body)) {
      final file = byId[id];
      if (file == null || file.hash.isEmpty) continue;
      if (file.size > PartnerDesktopNoteOriginalLimits.maxFileBytes) {
        throw LocalRpcError.tooLarge;
      }
      total += file.size;
      if (total > PartnerDesktopNoteOriginalLimits.maxBatchBytes ||
          files.length >= PartnerDesktopNoteOriginalLimits.maxCount) {
        throw LocalRpcError.tooLarge;
      }
      files.add(file);
    }
    final checkedTitle = title as String;
    final checkedVersion = version;
    return (
      record: target.record,
      title: checkedTitle,
      body: body,
      version: checkedVersion,
      files: List<DesktopNoteFile>.unmodifiable(files),
    );
  }
}
