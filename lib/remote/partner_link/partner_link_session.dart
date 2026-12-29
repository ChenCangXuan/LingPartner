/// 配对会话：发起方出示邀请，应答方扫码后加入，两端都必须明确同意。
///
/// 双端在握手和应答后并行展示当面码。发起方授权、应答方确认后才保存凭据。
/// 任何一方未明确同意、
/// 任何校验不过，两端都不写凭据。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dsh_remote/dsh_remote.dart' show NoiseRole;

import 'partner_link_base.dart';
import 'partner_link_channel.dart';
import 'partner_link_frames.dart';
import 'partner_link_guard.dart';
import 'partner_link_identity.dart';

part 'partner_link_session_exchange.dart';

/// 连接建立后、保存凭据前，由本人核对当面码并再次同意共同范围。
typedef PartnerLinkManualApproval = Future<bool> Function(
  String sas,
  Set<PartnerLinkScope> scopes,
);

/// 配对各阶段重新确认本机账号、来源、安装身份与应用渠道仍在场。
typedef PartnerLinkPresenceCheck = Future<void> Function();

/// 桌面配对控制器所需的会话能力。
abstract interface class PartnerLinkSessionControl {
  String get code;
  PartnerLinkEndpoint? get endpoint;
  Future<PartnerLinkResult> complete({
    required String account,
    required String origin,
    required Set<PartnerLinkScope> scopes,
    required Future<bool> Function(String sas, Set<PartnerLinkScope>) approve,
  });
  Future<void> cancel();
}

/// 桌面配对控制器创建会话的工厂。
typedef PartnerLinkHostSessionFactory =
    Future<PartnerLinkSessionControl> Function({
      required PartnerLinkOffer offer,
    });

/// 本端可用的资料范围与授权决定。由真实调用方提供，不从网络接收。
class PartnerLinkDecision {
  const PartnerLinkDecision({
    required this.account,
    required this.origin,
    required this.allowedScopes,
    required this.approved,
    required this.manualApproval,
  });

  /// 本端经核实后得到的账号。不得由对端帧直接采信。
  final String account;

  /// 本端经核实后得到的服务来源。
  final String origin;

  /// 本端愿意授权的资料类型。
  final Set<PartnerLinkScope> allowedScopes;

  /// 本人是否明确同意本次配对。
  final bool approved;

  /// 不得用界面按钮的首次点击代替这次当面核对。
  final PartnerLinkManualApproval manualApproval;
}

/// 一次会话的结果。
class PartnerLinkResult {
  const PartnerLinkResult({
    required this.credential,
    required this.sas,
    required this.scopes,
  });

  final PartnerLinkCredential credential;

  /// 当面核对码。两端必须显示并由本人核对。
  final String sas;
  final Set<PartnerLinkScope> scopes;
}

/// 一段配对的两个角色。
enum PartnerLinkRole { host, client }

/// 把两端各自愿意的范围收敛成最终授权。
Set<PartnerLinkScope> _commonScopes(
  Set<PartnerLinkScope> offered,
  Set<PartnerLinkScope> allowed,
  Set<PartnerLinkScope> peer,
) {
  final Set<PartnerLinkScope> common = offered
      .where((PartnerLinkScope scope) => allowed.contains(scope))
      .where((PartnerLinkScope scope) => peer.contains(scope))
      .toSet();
  if (common.isEmpty) {
    throw const PartnerLinkRefusal(
      PartnerLinkCode.noCommonScope,
      '双方没有共同授权的资料类型。',
    );
  }
  return common;
}

PartnerLinkCredential _credential({
  required String account,
  required String origin,
  required String channel,
  required String sessionId,
  required PartnerLinkIdentity identity,
  required PartnerLinkPeer peer,
  required Set<PartnerLinkScope> scopes,
  required DateTime now,
}) => PartnerLinkCredential(
  version: partnerLinkVersion,
  account: account,
  origin: origin,
  channel: channel,
  sessionId: sessionId,
  localDeviceId: identity.deviceId,
  localPublicKey: identity.publicKey,
  peerDeviceId: peer.deviceId,
  peerPublicKey: peer.identityKey,
  scopes: scopes,
  establishedAtMs: now.toUtc().millisecondsSinceEpoch,
);

/// 把会话、挑战、两端身份与服务来源钉进 Noise 的 prologue。
List<int> partnerLinkPrologue({
  required String sessionId,
  required String challenge,
  required String hostDeviceId,
  required String clientDeviceId,
  required String origin,
}) => utf8.encode(
  'LINGPARTNER-LINK\u0000v=$partnerLinkVersion\u0000session=$sessionId'
  '\u0000challenge=$challenge\u0000host=$hostDeviceId'
  '\u0000client=$clientDeviceId\u0000origin=$origin',
);

bool _sameScopes(Set<PartnerLinkScope>? left, Set<PartnerLinkScope> right) {
  if (left == null || left.length != right.length) return false;
  return left.containsAll(right);
}

/// 发起方或应答方。
class PartnerLinkParty {
  PartnerLinkParty({
    required this._role,
    required this._identity,
    required this.decision,
    required this.scope,
    required this._store,
    required this._ledger,
    required this._now,
    required this._nextId,
    this.presenceCheck,
    this._timeout = const Duration(seconds: 30),
  });

  final PartnerLinkRole _role;
  final PartnerLinkIdentity _identity;
  final PartnerLinkDecision decision;
  final PartnerLinkStorageScope scope;
  final PartnerLinkSecretStore _store;
  final PartnerLinkRevocationLedger _ledger;
  final DateTime Function() _now;
  final String Function() _nextId;
  final Duration _timeout;
  final PartnerLinkPresenceCheck? presenceCheck;

  NoiseRole get _noiseRole =>
      _role == PartnerLinkRole.host ? NoiseRole.initiator : NoiseRole.responder;

  /// 发起方：出示邀请，等对方回执，核对当面码后授权，等对方确认才写凭据。
  Future<PartnerLinkResult> host(
    PartnerLinkTransport transport, {
    required PartnerLinkOffer offer,
  }) => _run(transport, () => _host(transport, offer));

  /// 应答方：扫码得到邀请后接入。
  Future<PartnerLinkResult> join(
    PartnerLinkTransport transport, {
    required PartnerLinkOffer offer,
  }) => _run(transport, () => _join(transport, offer));

  /// 无论成败都关掉通道，对端不必空等到超时。
  Future<PartnerLinkResult> _run(
    PartnerLinkTransport transport,
    Future<PartnerLinkResult> Function() body,
  ) async {
    try {
      return await body();
    } on Object {
      await _closeQuietly(transport);
      rethrow;
    }
  }

  static Future<void> _closeQuietly(PartnerLinkTransport transport) async {
    try {
      await transport.close();
    } on Object {
      // 关闭失败不影响已经做出的拒绝。
    }
  }

  /// 本端能自己判定的拒绝。握手完成后必须明确告诉对方，不能让对方把
  /// 「被拒绝」当成「网络断了」去重试。
  PartnerLinkRefusal? _localRefusal(PartnerLinkOffer offer) {
    if (!decision.approved) {
      return const PartnerLinkRefusal(PartnerLinkCode.undecided, '本端没有同意本次配对。');
    }
    if (offer.account != decision.account) {
      return const PartnerLinkRefusal(
        PartnerLinkCode.crossAccount,
        '本端账号与配对邀请的账号不一致。',
      );
    }
    if (offer.origin != decision.origin) {
      return const PartnerLinkRefusal(
        PartnerLinkCode.originMismatch,
        '本端服务来源与配对邀请不一致。',
      );
    }
    if (!offer.scopes.any(decision.allowedScopes.contains)) {
      return const PartnerLinkRefusal(
        PartnerLinkCode.noCommonScope,
        '双方没有共同授权的资料类型。',
      );
    }
    return null;
  }

  Future<PartnerLinkResult> _host(
    PartnerLinkTransport transport,
    PartnerLinkOffer offer,
  ) async {
    if (_role != PartnerLinkRole.host) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.unavailable,
        '本端不是这次配对的发起方。',
      );
    }
    if (offer.host.deviceId != _identity.deviceId ||
        offer.host.identityKey != _identity.publicKey) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.peerMismatch,
        '配对邀请里的电脑身份与本机不符。',
      );
    }
    await _requirePresence();
    await _assertLive(offer.sessionId, offer.expiresAtMs);
    final PartnerLinkChannel channel = PartnerLinkChannel(transport);
    try {
      // 明文阶段只换公开身份：对方是谁由它自己说，最终仍以握手为准。
      await channel.sendPublic(
        PartnerLinkPreamble(
          sessionId: offer.sessionId,
          challenge: offer.challenge,
          deviceId: _identity.deviceId,
          identityKey: _identity.publicKey,
        ).encode(),
      );
      final PartnerLinkPreamble preamble = PartnerLinkPreamble.parse(
        await channel.receivePublic(_timeout),
      );
      if (preamble.sessionId != offer.sessionId ||
          preamble.challenge != offer.challenge ||
          preamble.deviceId == _identity.deviceId ||
          preamble.identityKey == _identity.publicKey) {
        throw const PartnerLinkRefusal(
          PartnerLinkCode.peerMismatch,
          '对端设备身份与本次配对不符。',
        );
      }
      final PartnerLinkPeer peer = PartnerLinkPeer(
        deviceId: preamble.deviceId,
        identityKey: preamble.identityKey,
        label: '',
        platform: '',
      );
      await channel.handshake(
        role: NoiseRole.initiator,
        localPrivateKey: _identity.privateKey,
        localPublicKey: _identity.publicKey,
        expectedPeerKey: peer.identityKey,
        prologue: partnerLinkPrologue(
          sessionId: offer.sessionId,
          challenge: offer.challenge,
          hostDeviceId: _identity.deviceId,
          clientDeviceId: peer.deviceId,
          origin: offer.origin,
        ),
        timeout: _timeout,
      );
      final _Exchange exchange = _exchange(
        channel,
        sessionId: offer.sessionId,
        challenge: offer.challenge,
        peer: peer,
      );
      await _requirePresence();
      await _assertLive(offer.sessionId, offer.expiresAtMs);
      final PartnerLinkRefusal? local = _localRefusal(offer);
      if (local != null) {
        await exchange.send(
          exchange.build(PartnerLinkFrameType.failed, reason: local.code),
        );
        throw local;
      }
      final PartnerLinkFrame accepted = await exchange.receive();
      if (accepted.type == PartnerLinkFrameType.failed) {
        // 对方明确拒绝，按对方的选择收尾，不写凭据。
        throw partnerLinkRefusalFromReason(accepted.reason);
      }
      if (accepted.type != PartnerLinkFrameType.accept) {
        throw const PartnerLinkRefusal(
          PartnerLinkCode.undecided,
          '对方没有接受本次配对。',
        );
      }
      if (accepted.account != decision.account) {
        throw const PartnerLinkRefusal(
          PartnerLinkCode.crossAccount,
          '对方账号与本端不一致。',
        );
      }
      if (accepted.approved != true) {
        throw const PartnerLinkRefusal(
          PartnerLinkCode.undecided,
          '对方没有同意本次配对。',
        );
      }
      final Set<PartnerLinkScope> scopes = _commonScopes(
        offer.scopes,
        decision.allowedScopes,
        accepted.scopes ?? const <PartnerLinkScope>{},
      );
      await _requirePresence();
      if (!await decision.manualApproval(exchange.sas, scopes)) {
        await exchange.send(
          exchange.build(
            PartnerLinkFrameType.failed,
            reason: PartnerLinkCode.cancelled,
          ),
        );
        throw const PartnerLinkRefusal(PartnerLinkCode.cancelled, '配对已取消。');
      }
      await _requirePresence();
      await _assertLive(offer.sessionId, offer.expiresAtMs);
      await exchange.send(
        exchange.build(
          PartnerLinkFrameType.grant,
          account: decision.account,
          scopes: scopes,
          approved: true,
        ),
      );
      final PartnerLinkFrame confirmed = await exchange.receive();
      if (confirmed.type == PartnerLinkFrameType.failed) {
        throw partnerLinkRefusalFromReason(confirmed.reason);
      }
      exchange.requireAgreement(confirmed, PartnerLinkFrameType.confirm);
      if (confirmed.account != decision.account ||
          !_sameScopes(confirmed.scopes, scopes)) {
        throw const PartnerLinkRefusal(
          PartnerLinkCode.peerMismatch,
          '对方确认的范围与授权不一致。',
        );
      }
      return await _finish(
        channel: channel,
        exchange: exchange,
        offer: offer,
        origin: offer.origin,
        sessionId: offer.sessionId,
        scopes: scopes,
      );
    } on Object {
      await channel.close();
      rethrow;
    }
  }

  Future<PartnerLinkResult> _join(
    PartnerLinkTransport transport,
    PartnerLinkOffer offer,
  ) async {
    if (_role != PartnerLinkRole.client) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.unavailable,
        '本端不是这次配对的应答方。',
      );
    }
    if (offer.host.deviceId == _identity.deviceId ||
        offer.host.identityKey == _identity.publicKey) {
      throw const PartnerLinkRefusal(PartnerLinkCode.selfPairing, '不能与自己配对。');
    }
    await _requirePresence();
    await _assertLive(offer.sessionId, offer.expiresAtMs);
    final PartnerLinkChannel channel = PartnerLinkChannel(transport);
    try {
      final PartnerLinkPreamble preamble = PartnerLinkPreamble.parse(
        await channel.receivePublic(_timeout),
      );
      if (preamble.sessionId != offer.sessionId ||
          preamble.challenge != offer.challenge ||
          preamble.deviceId != offer.host.deviceId ||
          preamble.identityKey != offer.host.identityKey) {
        throw const PartnerLinkRefusal(
          PartnerLinkCode.peerMismatch,
          '对端设备身份与本次配对不符。',
        );
      }
      await channel.sendPublic(
        PartnerLinkPreamble(
          sessionId: offer.sessionId,
          challenge: offer.challenge,
          deviceId: _identity.deviceId,
          identityKey: _identity.publicKey,
        ).encode(),
      );
      await channel.handshake(
        role: NoiseRole.responder,
        localPrivateKey: _identity.privateKey,
        localPublicKey: _identity.publicKey,
        expectedPeerKey: offer.host.identityKey,
        prologue: partnerLinkPrologue(
          sessionId: offer.sessionId,
          challenge: offer.challenge,
          hostDeviceId: offer.host.deviceId,
          clientDeviceId: _identity.deviceId,
          origin: offer.origin,
        ),
        timeout: _timeout,
      );
      final _Exchange exchange = _exchange(
        channel,
        sessionId: offer.sessionId,
        challenge: offer.challenge,
        peer: offer.host,
      );
      await _requirePresence();
      await _assertLive(offer.sessionId, offer.expiresAtMs);
      final PartnerLinkRefusal? local = _localRefusal(offer);
      if (local != null) {
        // 明确拒绝也送到对端，对端据此不写凭据，也不必重试。
        await exchange.send(
          exchange.build(PartnerLinkFrameType.failed, reason: local.code),
        );
        throw local;
      }
      await exchange.send(
        exchange.build(
          PartnerLinkFrameType.accept,
          account: decision.account,
          scopes: decision.allowedScopes,
          approved: true,
        ),
      );
      // Both screens must show the same digits *before* either user approves.
      // The grant is still required and must match the displayed scope.
      final scopes = _commonScopes(
        offer.scopes,
        decision.allowedScopes,
        offer.scopes,
      );
      await _requirePresence();
      Future<void> confirmLocally() async {
        if (!await decision.manualApproval(exchange.sas, scopes)) {
          await exchange.send(
            exchange.build(
              PartnerLinkFrameType.failed,
              reason: PartnerLinkCode.cancelled,
            ),
          );
          throw const PartnerLinkRefusal(PartnerLinkCode.cancelled, '配对已取消。');
        }
      }

      Future<void> verifyGrant() async {
        final granted = await exchange.receive();
        if (granted.type == PartnerLinkFrameType.failed) {
          throw partnerLinkRefusalFromReason(granted.reason);
        }
        exchange.requireAgreement(granted, PartnerLinkFrameType.grant);
        if (granted.account != decision.account) {
          throw const PartnerLinkRefusal(
            PartnerLinkCode.crossAccount,
            '对方账号与本端不一致。',
          );
        }
        if (!_sameScopes(granted.scopes, scopes)) {
          throw const PartnerLinkRefusal(
            PartnerLinkCode.peerMismatch,
            '对方授权的范围与本次核对不一致。',
          );
        }
      }

      await Future.wait([verifyGrant(), confirmLocally()], eagerError: true);
      await _requirePresence();
      await _assertLive(offer.sessionId, offer.expiresAtMs);
      await exchange.send(
        exchange.build(
          PartnerLinkFrameType.confirm,
          account: decision.account,
          scopes: scopes,
          approved: true,
        ),
      );
      return await _finish(
        channel: channel,
        exchange: exchange,
        offer: offer,
        origin: offer.origin,
        sessionId: offer.sessionId,
        scopes: scopes,
      );
    } on Object {
      await channel.close();
      rethrow;
    }
  }

  _Exchange _exchange(
    PartnerLinkChannel channel, {
    required String sessionId,
    required String challenge,
    required PartnerLinkPeer peer,
  }) => _Exchange(
    channel: channel,
    identity: _identity,
    role: _noiseRole,
    sessionId: sessionId,
    challenge: challenge,
    peer: peer,
    now: _now,
    timeout: _timeout,
    nextId: _nextId,
  );

  Future<void> _assertLive(String sessionId, int expiresAtMs) async {
    for (final PartnerLinkRevocation revocation in await _ledger.all()) {
      if (revocation.sessionId == sessionId) {
        throw const PartnerLinkRefusal(
          PartnerLinkCode.revoked,
          '这次配对会话已被撤销，请重新发起。',
        );
      }
    }
    final DateTime expires = DateTime.fromMillisecondsSinceEpoch(
      expiresAtMs,
      isUtc: true,
    );
    if (_now().toUtc().isAfter(expires.add(partnerLinkClockSkew))) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.expired,
        '这个配对邀请已过期，请重新发起。',
      );
    }
  }

  Future<void> _requirePresence() async {
    final PartnerLinkPresenceCheck? check = presenceCheck;
    if (check != null) {
      await check();
      return;
    }
    final PartnerLinkIdentity? stored = await PartnerLinkIdentity.readExisting(
      store: _store,
      label: _identity.label,
      platform: _identity.platform,
    );
    if (stored == null || !stored.isSameInstallation(_identity)) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.identityUnverified,
        '本机安装身份已缺失或发生变化，未继续配对。',
      );
    }
  }

  Future<void> _rollbackSaved(PartnerLinkCredential credential) async {
    try {
      final PartnerLinkCredential? stored = await PartnerLinkCredential.load(
        _store,
        scope,
      );
      if (stored == null || !stored.isSameCredential(credential)) return;
    } on Object {
      return;
    }
    try {
      await revokePartnerLink(
        store: _store,
        ledger: _ledger,
        scope: scope,
        credential: credential,
        now: _now(),
        reason: 'presence_lost',
      );
    } on Object {
      try {
        await PartnerLinkCredential.clear(_store, scope);
      } on Object {
        // 回滚清理失败不覆盖原始拒绝结果。
      }
    }
  }

  Future<PartnerLinkResult> _finish({
    required PartnerLinkChannel channel,
    required _Exchange exchange,
    required PartnerLinkOffer offer,
    required String origin,
    required String sessionId,
    required Set<PartnerLinkScope> scopes,
  }) async {
    await _assertLive(offer.sessionId, offer.expiresAtMs);
    await _requirePresence();
    if (exchange.sessionId != offer.sessionId ||
        exchange.challenge != offer.challenge) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.staleSession,
        '配对会话已经变化，请重新发起。',
      );
    }
    if (decision.account != offer.account ||
        partnerLinkRealm(origin) != scope.origin) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.crossAccount,
        '账号或服务来源在确认过程中发生变化。',
      );
    }
    if (scopes.isEmpty ||
        !offer.scopes.containsAll(scopes) ||
        !decision.allowedScopes.containsAll(scopes) ||
        !exchange.lastPeerScopes.containsAll(scopes)) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.noCommonScope,
        '双方共同授权范围在确认过程中发生了变化。',
      );
    }
    final PartnerLinkCredential credential = _credential(
      account: decision.account,
      origin: origin,
      channel: scope.channel,
      sessionId: sessionId,
      identity: _identity,
      peer: exchange.peer,
      scopes: scopes,
      now: _now(),
    );
    try {
      await PartnerLinkCredential.save(_store, scope, credential);
      await _requirePresence();
      await _assertLive(offer.sessionId, offer.expiresAtMs);
      final PartnerLinkCredential? stored = await PartnerLinkCredential.load(
        _store,
        scope,
      );
      if (stored == null) {
        throw const PartnerLinkRefusal(
          PartnerLinkCode.revoked,
          '配对凭据在保存后已被撤销。',
        );
      }
      if (!stored.isSameCredential(credential)) {
        throw const PartnerLinkRefusal(
          PartnerLinkCode.staleSession,
          '配对凭据在保存后发生了变化。',
        );
      }
    } on Object {
      await _rollbackSaved(credential);
      rethrow;
    }
    await channel.close();
    return PartnerLinkResult(
      credential: credential,
      sas: exchange.sas,
      scopes: scopes,
    );
  }
}

/// 发起方生成一次性邀请。挑战与会话号每次都新造，账号与范围取本端真实值。
PartnerLinkOffer newPartnerLinkOffer({
  required PartnerLinkIdentity identity,
  required String sessionId,
  required String challenge,
  required String account,
  required String origin,
  required Set<PartnerLinkScope> scopes,
  required PartnerLinkEndpoint endpoint,
  required DateTime now,
  Duration ttl = const Duration(minutes: 3),
}) => PartnerLinkOffer(
  versions: const <int>[partnerLinkVersion],
  sessionId: sessionId,
  challenge: challenge,
  issuedAtMs: now.toUtc().millisecondsSinceEpoch,
  expiresAtMs: now.toUtc().add(ttl).millisecondsSinceEpoch,
  origin: origin,
  account: account,
  host: PartnerLinkPeer(
    deviceId: identity.deviceId,
    identityKey: identity.publicKey,
    label: identity.label,
    platform: identity.platform,
  ),
  scopes: scopes,
  endpoint: endpoint,
);

/// 32 字节随机串的规范编码，用作挑战或会话号。
String partnerLinkRandomToken(List<int> bytes) =>
    partnerLinkEncodeKey(Uint8List.fromList(bytes));
