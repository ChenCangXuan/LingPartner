part of 'desktop_peer_chat.dart';

extension _DesktopPeerSend on DesktopPeerChat {
  Future<RpcValues> _send(String persona, RpcValues params) async {
    final operation = params['operationId'];
    final version = params['version'];
    final text = params['text'];
    final attached = params.containsKey('attachments');
    final eligible = params.containsKey('quick');
    final quick = params['quick'];
    if (params.length != (attached || eligible ? 5 : 4) ||
        (attached && eligible) ||
        (eligible && quick is! bool) ||
        !PartnerDesktopChatProtocol.validId(operation) ||
        version is! int ||
        version < 0 ||
        !PartnerDesktopChatProtocol.validText(text)) {
      throw LocalRpcError.invalidParams;
    }
    if (eligible) {
      final access = _drafts;
      if (access == null ||
          access.sessionId.isEmpty ||
          !access.scopes.containsAll(PartnerLinkScopes.todoScopes)) {
        throw LocalRpcError.forbidden;
      }
      await access.recheck();
    }
    // 与电脑窗口的操作编号隔离。正文和版本不能混入编号，重试时由
    // DesktopChatService 核对原文和原版本，换文或换版本仍须报冲突。
    final key = utf8.encode(jsonEncode([persona, operation]));
    final localId = 'phone_${sha256.convert(key)}';
    DesktopChatUpload? upload;
    if (attached) {
      final access = _attachments;
      if (access == null ||
          access.sessionId.isEmpty ||
          !access.scopes.containsAll(PartnerLinkScopes.sendScopes)) {
        throw LocalRpcError.forbidden;
      }
      await access.recheck();
      try {
        final files = PartnerChatAttachment.decode(params['attachments']);
        upload = DesktopChatUpload(
          digest: PartnerChatAttachment.requestDigest(
            sessionId: access.sessionId,
            persona: persona,
            operationId: operation as String,
            version: version,
            text: text as String,
            files: files,
          ),
          files: files,
          recheck: access.recheck,
          authorizeReply: access.authorizeReply,
        );
      } on PartnerLinkRefusal {
        throw LocalRpcError.invalidParams;
      }
    }
    final receipt = await _request(_owner, 'chat.send', {
      'personaId': persona,
      'chatId': 'main',
      'operationId': localId,
      'expectedVersion': version,
      'text': text,
      if (eligible) 'quick': quick,
      'phoneAttachments': ?upload,
    });
    if (receipt['operationId'] != localId ||
        receipt['accepted'] != true ||
        receipt['version'] is! int ||
        receipt['version'] != version + 1 ||
        !PartnerDesktopChatProtocol.validId(receipt['receiptId'])) {
      throw LocalRpcError.invalidResult;
    }
    if (upload != null) {
      if (receipt['attachmentDigest'] != upload.digest ||
          PartnerDesktopDraft.sequence(receipt['receiptId']) == null) {
        throw LocalRpcError.invalidResult;
      }
      return {
        'operationId': operation,
        'accepted': true,
        'attachmentDigest': upload.digest,
        'messageId': receipt['receiptId'],
      };
    }
    if (eligible) {
      if (PartnerDesktopDraft.sequence(receipt['receiptId']) == null) {
        throw LocalRpcError.invalidResult;
      }
      return {
        'operationId': operation,
        'accepted': true,
        'messageId': receipt['receiptId'],
      };
    }
    return {'operationId': operation, 'accepted': true};
  }
}
