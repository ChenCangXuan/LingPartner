part of 'desktop_peer_chat.dart';

extension _DesktopPeerDecisions on DesktopPeerChat {
  Future<RpcValues> _decide(String persona, RpcValues params) async {
    final access = _drafts;
    final kind = params['kind'];
    final collection = kind == 'collection';
    if (access == null ||
        access.sessionId.isEmpty ||
        !PartnerLinkScopes.canDecide(access.scopes, kind)) {
      throw LocalRpcError.forbidden;
    }
    final message = params['messageId'];
    final seq = PartnerDesktopDraft.sequence(message);
    final planId = params['planId'];
    final action = params['action'];
    final preview = params['previewId'];
    final version = params['version'];
    final chatVersion = params['chatVersion'];
    final undo = action == 'undo';
    if (params.length != 8 ||
        message is! String ||
        seq == null ||
        !PartnerDesktopChatProtocol.validId(planId) ||
        !PartnerDesktopDraft.validPreview(preview) ||
        !PartnerDesktopDraft.validState(
          undo ? 'committed' : 'pending',
          version,
        ) ||
        chatVersion is! int ||
        chatVersion < 0 ||
        (action != 'confirm' &&
            action != 'cancel' &&
            !(undo && kind == 'task'))) {
      throw LocalRpcError.invalidParams;
    }
    if (collection) await access.recheck();
    final original = await _original(persona, message, seq);
    if (original['planId'] != planId) throw LocalRpcError.denied;

    RpcValues verify(RpcValues plan) {
      final draft = _projectDraft(persona, message, plan, _batchOf(plan));
      if (draft == null ||
          draft['kind'] != kind ||
          draft['planId'] != planId ||
          draft['previewId'] != preview ||
          (undo && draft['items'] == null)) {
        throw LocalRpcError.conflict;
      }
      return draft;
    }

    Future<RpcValues> current() async => verify(
      await _request(_owner, 'companion.plan', {
        'personaId': persona,
        'planId': planId,
      }),
    );

    var observed = await current();
    if (observed['status'] == (undo ? 'committed' : 'pending')) {
      if (observed['version'] != version ||
          original['chatVersion'] != chatVersion) {
        throw LocalRpcError.conflict;
      }
      // 重试与掉线重连复用相同操作号。真正的一次性领取仍在 DesktopPlans 事务内。
      final fingerprint = sha256.convert(utf8.encode('$preview:$action'));
      final operation = 'phone_$fingerprint';
      await access.recheck();
      try {
        final receipt = await _request(_owner, 'companion.decide', {
          'personaId': persona,
          'planId': planId,
          'expectedVersion': version,
          'action': action,
          'operationId': operation,
        });
        if (receipt['operationId'] != operation ||
            receipt['receiptId'] != operation) {
          throw LocalRpcError.invalidResult;
        }
        observed = verify(
          Map.of(receipt)
            ..remove('operationId')
            ..remove('receiptId'),
        );
      } on LocalRpcError catch (error) {
        if (error != LocalRpcError.conflict) rethrow;
        // 电脑或另一条连接抢先操作。只读取同一份草稿，不尝试第二次办理。
        observed = await current();
      }
    }
    if (observed['status'] == 'pending' ||
        (undo && observed['status'] != 'undone')) {
      throw LocalRpcError.conflict;
    }
    final remaining = observed['undoRemainingMs'];
    return {
      'messageId': message,
      'planId': planId,
      'previewId': preview,
      'action': action,
      'status': observed['status'],
      'version': observed['version'],
      if (observed['status'] == 'undone') 'removed': observed['removed'],
      if (remaining is int) 'undoRemainingMs': remaining,
    };
  }
}
