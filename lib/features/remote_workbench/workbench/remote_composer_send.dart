part of 'remote_workbench_composer_coordinator.dart';

const Set<String> _explicitRejectCodes = <String>{
  'gateway/not-found', // endpoint-exempt: 宿主网关错误码而非调用端点
  'gateway/bad-request', // endpoint-exempt: 宿主网关错误码而非调用端点
  'gateway/arguments-invalid', // endpoint-exempt: 宿主网关错误码而非调用端点
  'gateway/input-invalid', // endpoint-exempt: 宿主网关错误码而非调用端点
  'session/not-found',
  'subagent/not-found',
};

const Set<int> _preDispatchHttpRejects = <int>{401, 403, 404, 415};

final class _OpenRemoteSend {
  const _OpenRemoteSend({
    required this.actionId,
    required this.hostId,
    required this.sessionId,
    required this.draftRevision,
    required this.attachmentSignatures,
    required this.payloadText,
    this.sentDraft,
    this.restored = false,
  });

  final String actionId;
  final String hostId;
  final String sessionId;
  final String draftRevision;
  final List<String> attachmentSignatures;
  final String payloadText;
  final RemoteComposerDraft? sentDraft;
  final bool restored;
}

final class _RemoteSendUnknown implements Exception {
  const _RemoteSendUnknown();
}

bool _explicitSendRejection(Object error) {
  if (error is BoundActionRejectedException) return true;
  if (error is StateError && _explicitRejectCodes.contains(error.message)) {
    return true;
  }
  if (error is DshCarrierRefusedException) {
    return true;
  }
  if (error is DshRemoteException) {
    return _explicitRejectCodes.contains(error.code);
  }
  if (error is DshHttpException) {
    return _preDispatchHttpRejects.contains(error.statusCode);
  }
  if (error is HostLinkError) {
    return error.kind == HostLinkErrorKind.notConfigured;
  }
  return false;
}

String _draftKeyOf(String hostId, String sessionId, String draftRevision) =>
    '$hostId\u0000$sessionId\u0000$draftRevision';

String _resolveSendActionId(
  RemoteWorkbenchComposerCoordinator c, {
  required String hostId,
  required String sessionId,
  required String draftRevision,
}) {
  for (final _OpenRemoteSend open in c._openSends.values) {
    if (open.hostId == hostId &&
        open.sessionId == sessionId &&
        open.draftRevision == draftRevision) {
      return open.actionId;
    }
  }
  final String draftKey = _draftKeyOf(hostId, sessionId, draftRevision);
  final String? retryId = c._retryActionByDraft[draftKey];
  if (retryId != null) return retryId;
  c._sendActionNonce++;
  return remoteSendActionId(
    hostId: hostId,
    sessionId: sessionId,
    draftRevision: draftRevision,
    attemptNonce: c._sendActionNonce <= 1 ? 0 : c._sendActionNonce,
  );
}

List<String> _attachmentSignaturesOf(RemoteComposerDraft draft) => <String>[
  for (final RemoteAttachmentDraft attachment in draft.attachments)
    '${attachment.id}|${attachment.name}|${attachment.workspacePath ?? ''}',
];

RemoteFailureReceipt _unknownSendReceipt(String actionId) =>
    RemoteFailureReceipt(
      slot: RemoteFailureSlot.send,
      text: '正在核对是否送达，原消息已锁定请勿重复发送；点「核对发送结果」确认',
      retryable: false,
      actionId: actionId,
      actionLabel: '核对发送结果',
    );

bool _isActiveSendTarget(
  RemoteWorkbenchComposerCoordinator c,
  String hostId,
  String sessionId,
) =>
    !c._disposed &&
    c._hostId == hostId &&
    c.activeSessionIdProvider() == sessionId;

void _publishOpenSend(
  RemoteWorkbenchComposerCoordinator c,
  _OpenRemoteSend open,
) {
  final RemoteFailureReceipt receipt = _unknownSendReceipt(open.actionId);
  c._pendingSendReceipts[open.actionId] = receipt;
  if (!_isActiveSendTarget(c, open.hostId, open.sessionId)) {
    return;
  }
  if (c._publishedSendActionId == open.actionId) {
    return;
  }
  c._publishedSendActionId = open.actionId;
  c.onSetSendReceipt(receipt);
  c._notify();
}

void _clearDraftIfUnchanged(
  RemoteWorkbenchComposerCoordinator c,
  _OpenRemoteSend open,
) {
  final RemoteComposerDraft? sent = open.sentDraft;
  if (sent == null || open.restored) {
    return;
  }
  final RemoteComposerDraft current = c._draftStore.read(
    open.hostId,
    open.sessionId,
  );
  if (current.text != sent.text) {
    return;
  }
  final List<String> currentSignatures = _attachmentSignaturesOf(current);
  if (currentSignatures.length != open.attachmentSignatures.length) {
    return;
  }
  for (int i = 0; i < currentSignatures.length; i++) {
    if (currentSignatures[i] != open.attachmentSignatures[i]) {
      return;
    }
  }
  c._draftStore.write(
    open.hostId,
    open.sessionId,
    RemoteComposerDraft(mode: current.mode, agentPreset: current.agentPreset),
  );
  c._notify();
}

Future<void> remoteComposerSend(
  RemoteWorkbenchComposerCoordinator c,
  String sessionId,
  String text,
  List<PromptImage> images,
  PromptMode mode,
) async {
  final RemoteWorkbenchGateway? gw = c.gatewayProvider();
  if (gw == null) {
    return;
  }
  if (c.readOnlyReasonProvider() != null) {
    return;
  }
  final String serialized = serializeInlineQuotesForSend(text);
  final String payloadText = serialized.isEmpty ? text.trim() : serialized;
  final String hostId = c._hostId;
  final RemoteComposerDraft draftAtSend = c.draftOf(sessionId);
  final List<String> imageSignatures = <String>[
    for (final PromptImage image in images)
      '${image.name}|${image.mediaType}|${image.base64Data}',
  ];
  final List<String> attachmentPaths = <String>[
    for (final RemoteAttachmentDraft attachment in draftAtSend.attachments)
      attachment.workspacePath ?? attachment.id,
  ];
  final List<String> attachmentSignatures = _attachmentSignaturesOf(
    draftAtSend,
  );
  final String draftRevision = remoteDraftRevision(
    text: payloadText,
    imageSignatures: imageSignatures,
    attachmentPaths: attachmentPaths,
  );
  final String actionId = _resolveSendActionId(
    c,
    hostId: hostId,
    sessionId: sessionId,
    draftRevision: draftRevision,
  );
  final String draftKey = _draftKeyOf(hostId, sessionId, draftRevision);
  final _OpenRemoteSend? existing = c._openSends[actionId];
  if (existing != null) {
    _publishOpenSend(c, existing);
    throw const UnconfirmedSubmission();
  }
  final String preGeneratedId = c.pushEcho(
    sessionId,
    payloadText,
    images,
    requestId: actionId,
  );
  String? returnedRequestId;
  final BoundAction action = BoundAction(
    actionId: actionId,
    sessionId: sessionId,
    text: payloadText,
    mode: mode == PromptMode.queue ? 'queue' : 'steer',
    source: kRemoteComposerSendSource,
    hostId: hostId,
    draftRevision: draftRevision,
    attachments: attachmentPaths,
  );
  final SubmitResult result = await c._sendLedger.submit(
    action,
    sender: (BoundAction bound) async {
      final RemoteWorkbenchGateway? liveGw = c.gatewayProvider();
      if (liveGw == null || !liveGw.isConnected) {
        throw const BoundActionRejectedException('host-unreachable');
      }
      if (!identical(liveGw, gw)) {
        throw const BoundActionRejectedException('source-changed');
      }
      if (c.readOnlyReasonProvider() != null) {
        throw const BoundActionRejectedException('read-only');
      }
      try {
        final String requestId = liveGw is RemoteRequestIdPromptGateway
            ? await (liveGw as RemoteRequestIdPromptGateway)
                  .promptWithRequestId(
                    sessionId,
                    payloadText,
                    requestId: actionId,
                    images: images,
                    mode: mode,
                  )
            : await liveGw.prompt(
                sessionId,
                payloadText,
                images: images,
                mode: mode,
              );
        returnedRequestId = requestId;
        if (liveGw is RemotePlacementGateway) {
          try {
            return await (liveGw as RemotePlacementGateway)
                .inspectPromptPlacement(sessionId, requestId);
          } on Object {
            return DeliveryPlacement.unknown;
          }
        }
        return mode == PromptMode.queue
            ? DeliveryPlacement.nextTurn
            : DeliveryPlacement.nextStep;
      } on Object catch (error) {
        if (c._disposed) {
          throw const _RemoteSendUnknown();
        }
        if (_explicitSendRejection(error)) {
          throw BoundActionRejectedException(error.runtimeType.toString());
        }
        throw const _RemoteSendUnknown();
      }
    },
  );
  if (c._disposed) {
    return;
  }
  if (returnedRequestId != null &&
      returnedRequestId != preGeneratedId &&
      returnedRequestId!.isNotEmpty) {
    c._echoes.replaceRange(0, c._echoes.length, <RemotePendingEcho>[
      for (final RemotePendingEcho echo in c._echoes)
        if (echo.requestId == preGeneratedId)
          echo.withRequestId(returnedRequestId!)
        else
          echo,
    ]);
    c._notify();
  }
  final bool active = _isActiveSendTarget(c, hostId, sessionId);
  switch (result.status) {
    case SubmitResultStatus.rejected:
      c._retryActionByDraft[draftKey] = actionId;
      c._echoes.removeWhere(
        (RemotePendingEcho echo) => echo.requestId == preGeneratedId,
      );
      c._pendingSendReceipts.remove(actionId);
      c._openSends.remove(actionId);
      if (active) {
        c._publishedSendActionId = null;
        c.onSetSendReceipt(
          const RemoteFailureReceipt(
            slot: RemoteFailureSlot.send,
            text: '这条指令没送出去，草稿已保留，请检查后再试',
            retryable: true,
          ),
        );
        c._notify();
      }
      throw StateError(result.reason ?? 'rejected');
    case SubmitResultStatus.unknown:
      final _OpenRemoteSend open = _OpenRemoteSend(
        actionId: actionId,
        hostId: hostId,
        sessionId: sessionId,
        draftRevision: draftRevision,
        attachmentSignatures: attachmentSignatures,
        payloadText: payloadText,
        sentDraft: draftAtSend,
      );
      c._openSends[actionId] = open;
      _publishOpenSend(c, open);
      throw const UnconfirmedSubmission();
    case SubmitResultStatus.queued:
      final _OpenRemoteSend open = _OpenRemoteSend(
        actionId: actionId,
        hostId: hostId,
        sessionId: sessionId,
        draftRevision: draftRevision,
        attachmentSignatures: attachmentSignatures,
        payloadText: payloadText,
        sentDraft: draftAtSend,
      );
      c._openSends.remove(actionId);
      c._pendingSendReceipts.remove(actionId);
      c._retryActionByDraft.remove(draftKey);
      _clearDraftIfUnchanged(c, open);
      if (active) {
        c._publishedSendActionId = actionId;
        c.onSetSendReceipt(
          const RemoteFailureReceipt(
            slot: RemoteFailureSlot.send,
            text: '已排队，将在下一轮发送',
            retryable: false,
          ),
        );
        c.onRecordMissionAction?.call(sessionId, RemoteMissionActionKind.send);
        c._notify();
      }
      c.sweepEchoes();
      return;
    case SubmitResultStatus.accepted:
    case SubmitResultStatus.started:
      final _OpenRemoteSend open = _OpenRemoteSend(
        actionId: actionId,
        hostId: hostId,
        sessionId: sessionId,
        draftRevision: draftRevision,
        attachmentSignatures: attachmentSignatures,
        payloadText: payloadText,
        sentDraft: draftAtSend,
      );
      c._openSends.remove(actionId);
      c._pendingSendReceipts.remove(actionId);
      c._retryActionByDraft.remove(draftKey);
      _clearDraftIfUnchanged(c, open);
      if (active) {
        if (c._publishedSendActionId == null ||
            c._publishedSendActionId == actionId) {
          c._publishedSendActionId = null;
          c.onClearSendReceipt();
        }
        c.onRecordMissionAction?.call(sessionId, RemoteMissionActionKind.send);
        c._notify();
      }
      c.sweepEchoes();
      return;
  }
}

Future<String?> remoteComposerRegenerate(
  RemoteWorkbenchComposerCoordinator c,
  int assistantSeq,
) async {
  final RemoteWorkbenchGateway? gw = c.gatewayProvider();
  final String? sid = c.activeSessionIdProvider();
  if (gw == null || sid == null) {
    return null;
  }
  UserChatItem? previous;
  for (final ChatItem item in c.transcriptProvider().items) {
    if (item is UserChatItem && item.seq < assistantSeq) {
      previous = item;
    }
  }
  if (previous == null) {
    return '找不到这一轮的原话，没法重答';
  }
  final String text = previous.text.trim();
  if (text.isEmpty) {
    return '这一轮没有文字内容，没法重答';
  }
  if (gw is RemoteForkAtGateway && c.onSwitchVersionSession != null) {
    int? cutSeq;
    for (final SessionLogEvent event in c.transcriptProvider().events) {
      if (event.seq < previous.seq) {
        cutSeq = event.seq;
      } else {
        break;
      }
    }
    if (cutSeq != null) {
      try {
        final ForkOutcome outcome = await (gw as RemoteForkAtGateway).forkAt(
          sid,
          cutSeq,
          sourceTitle: c.currentSessionTitleProvider?.call(),
          bumpTitle: false,
        );
        if (c._disposed) {
          return null;
        }
        c.replyVersions?.recordVersion(
          parentSessionId: sid,
          parentPromptSeq: previous.seq,
          childSessionId: outcome.sessionId,
          childPromptSeq: previous.seq,
        );
        await c.onSwitchVersionSession!(outcome.sessionId);
        final String reqId = c.pushEcho(
          outcome.sessionId,
          text,
          const <PromptImage>[],
        );
        if (gw is RemoteRequestIdPromptGateway) {
          await (gw as RemoteRequestIdPromptGateway).promptWithRequestId(
            outcome.sessionId,
            text,
            requestId: reqId,
            mode: PromptMode.queue,
          );
        } else {
          await gw.prompt(outcome.sessionId, text, mode: PromptMode.queue);
        }
        c.sweepEchoes();
        return null;
      } on Object catch (error) {
        if (c._disposed) {
          return null;
        }
        c.onSetSendReceipt(
          RemoteFailureReceipt(
            slot: RemoteFailureSlot.send,
            text: '没重新送出去，${formatRemoteStreamFailure(error)}',
            retryable: true,
          ),
        );
        return null;
      }
    }
  }
  final RemoteComposerDraft current = c.draftOf(sid);
  if (current.text.trim().isEmpty) {
    c._draftStore.write(c._hostId, sid, current.copyWith(text: text));
    c._notify();
  }
  return '当前连接不能只重做这一轮，已把原话放回输入框；先停止当前会话，再重新发送';
}

extension RemoteComposerSendRecovery on RemoteWorkbenchComposerCoordinator {
  /// 切到某条会话时恢复该会话未决的发送核对状态。
  Future<void> refreshPendingSend(String? sessionId) =>
      _refreshPendingSend(this, sessionId);

  /// 「核对发送结果」：按动作号回查统一动作簿，不盲目重发。
  Future<SubmitResult> recheckSend(String actionId) =>
      _recheckSend(this, actionId);
}

Future<void> _refreshPendingSend(
  RemoteWorkbenchComposerCoordinator c,
  String? sessionId,
) async {
  if (c._disposed) {
    return;
  }
  final String hostId = c._hostId;
  try {
    final List<BoundActionOpenRecord> rows = await c._sendLedger.openActions(
      source: kRemoteComposerSendSource,
      hostId: hostId,
    );
    if (c._disposed) {
      return;
    }
    for (final BoundActionOpenRecord row in rows) {
      if (row.status != 'unknown') {
        continue;
      }
      c._openSends.putIfAbsent(
        row.actionId,
        () => _OpenRemoteSend(
          actionId: row.actionId,
          hostId: row.hostId ?? hostId,
          sessionId: row.sessionId,
          draftRevision: row.draftRevision ?? '',
          attachmentSignatures: const <String>[],
          payloadText: row.text,
          restored: true,
        ),
      );
    }
  } on Object {
    // 读不到未决记录时不伪造回执；草稿照常保留。
  }
  if (c._disposed || sessionId == null) {
    return;
  }
  _OpenRemoteSend? match;
  for (final _OpenRemoteSend open in c._openSends.values) {
    if (open.hostId == hostId && open.sessionId == sessionId) {
      match = open;
    }
  }
  if (match != null) {
    _publishOpenSend(c, match);
    return;
  }
  final String? published = c._publishedSendActionId;
  if (published != null && !c._pendingSendReceipts.containsKey(published)) {
    c._publishedSendActionId = null;
    c.onClearSendReceipt();
    c._notify();
  }
}

Future<SubmitResult> _recheckSend(
  RemoteWorkbenchComposerCoordinator c,
  String actionId,
) async {
  SubmitResult result = await c._sendLedger.lookup(actionId);
  if (result.status == SubmitResultStatus.unknown &&
      result.reason != 'proven-absent') {
    final _OpenRemoteSend? open = c._openSends[actionId];
    if (open != null && !c._disposed) {
      SubmitResultStatus? evidence;
      DeliveryPlacement? seenPlacement;
      final bool traced = c.transcriptProvider().items.any(
        (ChatItem item) => item is UserChatItem && item.requestId == actionId,
      );
      if (traced) {
        evidence = SubmitResultStatus.started;
        seenPlacement = DeliveryPlacement.claimed;
      } else {
        final RemoteWorkbenchGateway? gw = c.gatewayProvider();
        if (gw != null &&
            gw.isConnected &&
            gw is RemotePlacementGateway) {
          try {
            final DeliveryPlacement placement =
                await (gw as RemotePlacementGateway).inspectPromptPlacement(
                  open.sessionId,
                  actionId,
                );
            if (placement == DeliveryPlacement.nextTurn) {
              evidence = SubmitResultStatus.queued;
              seenPlacement = placement;
            } else if (placement == DeliveryPlacement.nextStep ||
                placement == DeliveryPlacement.claimed) {
              evidence = SubmitResultStatus.started;
              seenPlacement = placement;
            }
          } on Object {
            // 读不到落点就保持未决，不能把查不到当作拒绝。
          }
        }
      }
      if (evidence != null) {
        result = await c._sendLedger.settle(
          actionId,
          status: evidence,
          placement: seenPlacement?.wire,
        );
      }
    }
  }
  if (result.status == SubmitResultStatus.unknown &&
      result.reason != 'proven-absent') {
    final _OpenRemoteSend? open = c._openSends[actionId];
    if (open != null && c._publishedSendActionId != actionId) {
      _publishOpenSend(c, open);
    }
    return result;
  }
  final _OpenRemoteSend? open = c._openSends.remove(actionId);
  c._pendingSendReceipts.remove(actionId);
  if (c._disposed) {
    return result;
  }
  if (result.status == SubmitResultStatus.queued) {
    if (c._publishedSendActionId == actionId) {
      c.onSetSendReceipt(
        const RemoteFailureReceipt(
          slot: RemoteFailureSlot.send,
          text: '已排队，将在下一轮发送',
          retryable: false,
        ),
      );
      c._notify();
    }
    return result;
  }
  if (result.status == SubmitResultStatus.accepted ||
      result.status == SubmitResultStatus.started) {
    if (open != null) {
      _clearDraftIfUnchanged(c, open);
    }
    if (c._publishedSendActionId == actionId) {
      c._publishedSendActionId = null;
      c.onClearSendReceipt();
      c._notify();
    }
    return result;
  }
  if (c._publishedSendActionId == actionId) {
    c._publishedSendActionId = null;
    c.onSetSendReceipt(
      const RemoteFailureReceipt(
        slot: RemoteFailureSlot.send,
        text: '已确认这条没送出去，草稿还在，可以检查后重发',
        retryable: true,
      ),
    );
    c._notify();
  }
  return result;
}
