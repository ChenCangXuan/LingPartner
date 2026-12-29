part of 'partner_desktop_source.dart';

extension DesktopConversationOriginals on DesktopConversation {
  bool get canReadNoteOriginals => _hasOriginals && !_denied && _current();

  Future<({PartnerDesktopChat peer, String messageId})> _originalsPeer(
    PartnerMessage message,
    PresentResult result,
  ) async {
    final peer = await resolveDesktopChat();
    final messageId = _resultTarget(message, result)?.id;
    if (!canReadNoteOriginals ||
        peer == null ||
        !_matches(peer) ||
        !peer.canReadNoteOriginals ||
        messageId == null ||
        result.kind != PresentKind.note ||
        result.source != PresentSource.pairedDesktop ||
        !_items.any(
          (m) =>
              m.id == messageId &&
              m.results.any((item) => item.identity == result.identity),
        )) {
      throw const PartnerLinkRefusal(PartnerLinkCode.staleSession, '请重新打开原笔记。');
    }
    return (peer: peer, messageId: messageId);
  }

  Future<PartnerDesktopNoteOriginalManifest?> readNoteOriginals(
    PartnerMessage message,
    PresentResult result,
  ) async {
    final resolved = await _originalsPeer(message, result);
    final manifest = await resolved.peer.readNoteOriginals(
      persona,
      resolved.messageId,
      result,
    );
    await _originalsPeer(message, result);
    return manifest;
  }

  Future<Uint8List> readNoteOriginal(
    PartnerMessage message,
    PresentResult result,
    PartnerDesktopNoteOriginalManifest note,
    PartnerDesktopNoteOriginal asset,
  ) async {
    if (note.key != result.id) partnerLinkInvalid();
    final resolved = await _originalsPeer(message, result);
    final data = await resolved.peer.readNoteOriginal(
      persona,
      messageId: resolved.messageId,
      note: note,
      original: asset,
    );
    await _originalsPeer(message, result);
    return data;
  }
}
