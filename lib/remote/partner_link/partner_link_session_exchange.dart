part of 'partner_link_session.dart';

/// 会话共用的校验与帧收发。
class _Exchange {
  _Exchange({
    required this.channel,
    required this.identity,
    required this.role,
    required this.sessionId,
    required this.challenge,
    required this.peer,
    required this.now,
    required this.timeout,
    required this.nextId,
  });

  final PartnerLinkChannel channel;
  final PartnerLinkIdentity identity;
  final NoiseRole role;
  final String sessionId;
  final String challenge;
  final PartnerLinkPeer peer;
  final DateTime Function() now;
  final Duration timeout;
  final String Function() nextId;
  final Set<String> _seenFrames = <String>{};
  Set<PartnerLinkScope> _lastPeerScopes = const <PartnerLinkScope>{};

  Set<PartnerLinkScope> get lastPeerScopes => _lastPeerScopes;

  bool get _isHost => role == NoiseRole.initiator;

  /// 两端各自算出的当面核对码。任何一方被顶替都会算出不同的六位码。
  String get sas => partnerLinkSas(
    sessionId: sessionId,
    challenge: challenge,
    hostDeviceId: _isHost ? identity.deviceId : peer.deviceId,
    hostIdentityKey: _isHost ? identity.publicKey : peer.identityKey,
    clientDeviceId: _isHost ? peer.deviceId : identity.deviceId,
    clientIdentityKey: _isHost ? peer.identityKey : identity.publicKey,
  );

  void checkFresh(PartnerLinkFrame frame) {
    final DateTime issued = DateTime.fromMillisecondsSinceEpoch(
      frame.issuedAtMs,
      isUtc: true,
    );
    final DateTime current = now().toUtc();
    if (issued.isAfter(current.add(partnerLinkClockSkew)) ||
        issued.isBefore(current.subtract(partnerLinkMaxChallengeTtl))) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.expired,
        '这条配对消息已过期。',
      );
    }
    if (frame.sessionId != sessionId || frame.challenge != challenge) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.staleSession,
        '这条配对消息不属于本次会话。',
      );
    }
    if (!_seenFrames.add(frame.frameId)) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.replay,
        '这条配对消息已被处理过。',
      );
    }
  }

  /// 收一帧并核对它自称的发送者确实是本次钉住的对端。
  Future<PartnerLinkFrame> receive() async {
    final PartnerLinkFrame frame = PartnerLinkFrame.parse(
      await channel.receive(timeout),
    );
    checkFresh(frame);
    final PartnerLinkPeer? described = frame.peer;
    if (described == null ||
        described.deviceId != peer.deviceId ||
        described.identityKey != peer.identityKey) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.peerMismatch,
        '对端设备身份与本次配对不符。',
      );
    }
    final Set<PartnerLinkScope>? scopes = frame.scopes;
    if (scopes != null) {
      _lastPeerScopes = Set<PartnerLinkScope>.unmodifiable(scopes);
    }
    return frame;
  }

  Future<void> send(PartnerLinkFrame frame) => channel.send(frame.encode());

  PartnerLinkFrame build(
    PartnerLinkFrameType type, {
    String? account,
    Set<PartnerLinkScope>? scopes,
    bool? approved,
    String? reason,
  }) => PartnerLinkFrame(
    type: type,
    sessionId: sessionId,
    challenge: challenge,
    frameId: nextId(),
    issuedAtMs: now().toUtc().millisecondsSinceEpoch,
    peer: PartnerLinkPeer(
      deviceId: identity.deviceId,
      identityKey: identity.publicKey,
      label: identity.label,
      platform: identity.platform,
    ),
    account: account,
    scopes: scopes,
    sas: sas,
    approved: approved,
    reason: reason,
  );

  /// 对方必须明确同意、账号一致、当面码一致并给出范围。
  void requireAgreement(PartnerLinkFrame frame, PartnerLinkFrameType type) {
    if (frame.type != type ||
        frame.approved != true ||
        frame.sas != sas ||
        frame.account == null ||
        frame.scopes == null) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.undecided,
        '对方没有明确同意本次配对。',
      );
    }
  }
}
