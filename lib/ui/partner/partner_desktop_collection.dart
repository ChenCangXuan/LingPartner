part of 'partner_desktop_source.dart';

/// 仅在电脑回读逐件保存结果后显示成功。决定回执不含原件，不能凭它猜测归属。
_DesktopMessage _projectCollection(
  _DesktopMessage message,
  PartnerDesktopDraft draft,
) {
  final items = <int, CollectionItem>{};
  final receipt = draft.added;
  final slots = draft.collectionSlots;
  if (slots.length != draft.materials.length) throw const FormatException();
  for (final (index, file) in draft.materials.indexed) {
    final phase = switch (draft.status) {
      'pending' => CollectionPhase.pending,
      'confirming' => CollectionPhase.saving,
      'cancelled' => CollectionPhase.cancelled,
      'failed' => CollectionPhase.failed,
      'committed' when receipt != null =>
        receipt[index] ? CollectionPhase.saved : CollectionPhase.reused,
      _ => CollectionPhase.unknown,
    };
    items[slots[index]] = CollectionItem(
      phase: phase,
      summary: (name: file.name, origin: '电脑资料库', bytes: null),
      acknowledgement: receipt == null ? null : draft.previewId,
    );
  }
  return _DesktopMessage(
    message.id,
    fromPartner: true,
    createdAt: message.createdAt,
    draft: draft,
    deliveryFirst: message.deliveryFirst,
    deliveryCount: message.deliveryCount,
    text: '',
    collection: CollectionMessage(
      request: (
        source: PresentSource.pairedDesktop,
        scope: draft.previewId,
        messageId: message.id,
        requestId: draft.planId,
      ),
      revision: draft.version,
      items: items,
      canDecide: draft.status == 'pending',
    ),
  );
}

extension DesktopConversationCollections on DesktopConversation {
  bool get canReadCollection =>
      _hasCollectionOriginals && !_denied && _current();

  Future<Uint8List> readCollected(
    PartnerMessage message,
    int slot,
    bool Function() current,
  ) async {
    final target = message is _DesktopMessage
        ? message
        : _resolveDeliveryPart(message, (part) => part.collection != null);
    final draft = target?.draft;
    if (target == null ||
        draft == null ||
        draft.status != 'committed' ||
        draft.kind != 'collection' ||
        draft.added == null ||
        draft.collectionSlots.length != draft.materials.length ||
        !draft.collectionSlots.contains(slot)) {
      throw const PartnerLinkRefusal(PartnerLinkCode.staleSession, '请重新打开收藏结果');
    }
    final id = target.id;
    final previewId = draft.previewId;
    final planId = draft.planId;
    bool same(_DesktopMessage item) =>
        item.id == id &&
        item.draft?.previewId == previewId &&
        item.draft?.planId == planId &&
        item.draft?.status == 'committed';
    bool active() =>
        current() &&
        canReadCollection &&
        _foreground &&
        (message is PartnerDeliveryMessage
            ? _resolveDeliveryPart(message, same) != null
            : _items.any(same));

    Future<PartnerDesktopChat> resolve() async {
      final peer = await resolveDesktopChat();
      if (!active() ||
          peer == null ||
          !_matches(peer) ||
          !peer.canReadCollectionOriginal) {
        throw const PartnerLinkRefusal(
          PartnerLinkCode.scopeNotGranted,
          '无法核对查看权限',
        );
      }
      return peer;
    }

    final peer = await resolve();
    final bytes = await peer.readCollectionOriginal(
      persona,
      id,
      draft,
      slot,
      current: active,
    );
    await resolve();
    return bytes;
  }
}
