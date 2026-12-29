/// 配对帧与扫码载荷的严格定义。
///
/// 扫码载荷只含一次性挑战、到期、服务来源、双方设备身份与本端愿意授权的
/// 资料类型，不含任何密钥、令牌或可直接复用的连接凭据，也不是网址。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart' as hashes;

import 'partner_link_base.dart';
import 'partner_link_identity.dart';

/// 帧类型闭集。
enum PartnerLinkFrameType { pre, accept, grant, confirm, revoke, failed }

/// 一台设备在帧里的自我介绍。标签与平台只用于展示。
class PartnerLinkPeer {
  const PartnerLinkPeer({
    required this.deviceId,
    required this.identityKey,
    required this.label,
    required this.platform,
  });

  final String deviceId;
  final String identityKey;
  final String label;
  final String platform;

  String get fingerprint => PartnerLinkIdentity.fingerprintOf(identityKey);

  Map<String, Object?> toJson() => <String, Object?>{
    'deviceId': deviceId,
    'identityKey': identityKey,
    'label': label,
    'platform': platform,
  };

  static PartnerLinkPeer? tryParse(Object? value) {
    if (value is! Map) return null;
    final Map<String, Object?> map = value.map(
      (Object? key, Object? item) => MapEntry(key.toString(), item),
    );
    const Set<String> allowed = <String>{
      'deviceId',
      'identityKey',
      'label',
      'platform',
    };
    if (!allowed.containsAll(map.keys) || map.length != allowed.length) {
      return null;
    }
    final String? deviceId = partnerLinkSessionId(map['deviceId']);
    final String? label = partnerLinkLabel(map['label']);
    final String? platform = partnerLinkLabel(map['platform'], max: 32);
    if (deviceId == null ||
        label == null ||
        platform == null ||
        !isPartnerLinkIdentityKey(map['identityKey'])) {
      return null;
    }
    return PartnerLinkPeer(
      deviceId: deviceId,
      identityKey: map['identityKey']! as String,
      label: label,
      platform: platform,
    );
  }
}

/// 电脑出示的一次性配对邀请（扫码载荷）。
class PartnerLinkOffer {
  const PartnerLinkOffer({
    required this.versions,
    required this.sessionId,
    required this.challenge,
    required this.issuedAtMs,
    required this.expiresAtMs,
    required this.origin,
    required this.account,
    required this.host,
    required this.scopes,
    required this.endpoint,
  });

  final List<int> versions;
  final String sessionId;

  /// 一次性挑战。只能用于本次会话，不承载身份。
  final String challenge;
  final int issuedAtMs;
  final int expiresAtMs;
  final String origin;
  final String account;
  final PartnerLinkPeer host;

  /// 电脑愿意授权的资料类型。最终范围取双方共同同意的部分。
  final Set<PartnerLinkScope> scopes;

  /// 拨号提示。只说明连哪里，不承载身份。
  final PartnerLinkEndpoint endpoint;

  static const Set<String> _allowed = <String>{
    'v',
    'type',
    'versions',
    'sessionId',
    'challenge',
    'issuedAtMs',
    'expiresAtMs',
    'origin',
    'account',
    'host',
    'scopes',
    'endpoint',
  };

  Map<String, Object?> toJson() => <String, Object?>{
    'v': partnerLinkVersion,
    'type': 'lingpartner.link.offer',
    'versions': versions,
    'sessionId': sessionId,
    'challenge': challenge,
    'issuedAtMs': issuedAtMs,
    'expiresAtMs': expiresAtMs,
    'origin': origin,
    'account': account,
    'host': host.toJson(),
    'scopes': PartnerLinkScopes.encode(scopes),
    'endpoint': endpoint.toJson(),
  };

  String encode() => jsonEncode(toJson());

  /// 严格解析。任何多余字段、重复键、未知类型或到期都拒绝。
  static PartnerLinkOffer parse(String text, {required DateTime now}) {
    final Map<String, Object?> map = partnerLinkObject(
      decodePartnerLinkJson(text),
      _allowed,
    );
    if (map.length != _allowed.length ||
        map['v'] != partnerLinkVersion ||
        map['type'] != 'lingpartner.link.offer') {
      partnerLinkInvalid();
    }
    final List<int>? versions = partnerLinkVersions(map['versions']);
    // 两端没有共同版本就拒绝，不降级到别的版本。
    if (versions == null || !versions.contains(partnerLinkVersion)) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.versionMismatch,
        '这台电脑的配对版本与本机不兼容，请更新其中一边。',
      );
    }
    final String? sessionId = partnerLinkSessionId(map['sessionId']);
    final Object? rawChallenge = map['challenge'];
    final String? challenge = rawChallenge is String ? rawChallenge : null;
    final int? issuedAtMs = partnerLinkMillis(map['issuedAtMs']);
    final int? expiresAtMs = partnerLinkMillis(map['expiresAtMs']);
    final String? origin = partnerLinkRealm(map['origin']);
    final String? account = partnerLinkAccount(map['account']);
    final PartnerLinkPeer? host = PartnerLinkPeer.tryParse(map['host']);
    final Set<PartnerLinkScope>? scopes = partnerLinkScopeSet(map['scopes']);
    final PartnerLinkEndpoint? endpoint = PartnerLinkEndpoint.tryParse(
      map['endpoint'],
    );
    if (sessionId == null ||
        challenge == null ||
        !isPartnerLinkIdentityKey(challenge) ||
        issuedAtMs == null ||
        expiresAtMs == null ||
        origin == null ||
        account == null ||
        host == null ||
        (origin == nearbyDeviceOrigin && account != host.fingerprint) ||
        scopes == null ||
        endpoint == null) {
      partnerLinkInvalid();
    }
    final DateTime expires = DateTime.fromMillisecondsSinceEpoch(
      expiresAtMs,
      isUtc: true,
    );
    final DateTime issued = DateTime.fromMillisecondsSinceEpoch(
      issuedAtMs,
      isUtc: true,
    );
    if (expires.isBefore(now.subtract(partnerLinkClockSkew))) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.expired,
        '这个配对邀请已过期，请在电脑上重新发起。',
      );
    }
    if (issued.isAfter(now.add(partnerLinkClockSkew)) ||
        expires.difference(issued) > partnerLinkMaxChallengeTtl ||
        !expires.isAfter(issued)) {
      partnerLinkInvalid('这个配对邀请的时间范围不合法。');
    }
    return PartnerLinkOffer(
      versions: versions,
      sessionId: sessionId,
      challenge: challenge,
      issuedAtMs: issuedAtMs,
      expiresAtMs: expiresAtMs,
      origin: origin,
      account: account,
      host: host,
      scopes: scopes,
      endpoint: endpoint,
    );
  }
}

/// 通道内的一帧。全部字段都必须在加密通道里传输。
class PartnerLinkFrame {
  const PartnerLinkFrame({
    required this.type,
    required this.sessionId,
    required this.challenge,
    required this.frameId,
    required this.issuedAtMs,
    this.peer,
    this.account,
    this.scopes,
    this.sas,
    this.approved,
    this.reason,
  });

  final PartnerLinkFrameType type;
  final String sessionId;
  final String challenge;
  final String frameId;
  final int issuedAtMs;
  final PartnerLinkPeer? peer;
  final String? account;
  final Set<PartnerLinkScope>? scopes;

  /// 双方各自算出的当面核对码。相等才算同一对设备。
  final String? sas;

  /// 明确同意或拒绝。缺省即未表态，按拒绝处理。
  final bool? approved;

  /// 失败或撤销的稳定原因码。
  final String? reason;

  Map<String, Object?> toJson() => <String, Object?>{
    'v': partnerLinkVersion,
    'type': type.name,
    'sessionId': sessionId,
    'challenge': challenge,
    'frameId': frameId,
    'issuedAtMs': issuedAtMs,
    if (peer != null) 'peer': peer!.toJson(),
    if (account != null) 'account': account,
    if (scopes != null) 'scopes': PartnerLinkScopes.encode(scopes!),
    if (sas != null) 'sas': sas,
    if (approved != null) 'approved': approved,
    if (reason != null) 'reason': reason,
  };

  String encode() => jsonEncode(toJson());

  static const Set<String> _required = <String>{
    'v',
    'type',
    'sessionId',
    'challenge',
    'frameId',
    'issuedAtMs',
  };
  static const Set<String> _optional = <String>{
    'peer',
    'account',
    'scopes',
    'sas',
    'approved',
    'reason',
  };

  static PartnerLinkFrame parse(String text) {
    final Map<String, Object?> map = partnerLinkObject(
      decodePartnerLinkJson(text),
      <String>{..._required, ..._optional},
    );
    if (!map.keys.toSet().containsAll(_required)) partnerLinkInvalid();
    if (map['v'] != partnerLinkVersion) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.versionMismatch,
        '对端的配对版本与本机不兼容。',
      );
    }
    final PartnerLinkFrameType? type = _frameType(map['type']);
    final String? sessionId = partnerLinkSessionId(map['sessionId']);
    final Object? rawChallenge = map['challenge'];
    final String? challenge = rawChallenge is String ? rawChallenge : null;
    final String? frameId = partnerLinkFrameId(map['frameId']);
    final int? issuedAtMs = partnerLinkMillis(map['issuedAtMs']);
    if (type == null ||
        sessionId == null ||
        challenge == null ||
        !isPartnerLinkIdentityKey(challenge) ||
        frameId == null ||
        issuedAtMs == null) {
      partnerLinkInvalid();
    }
    final Object? approved = map['approved'];
    final Object? sas = map['sas'];
    final Object? reason = map['reason'];
    final String? account = map.containsKey('account')
        ? partnerLinkAccount(map['account'])
        : null;
    final Set<PartnerLinkScope>? scopes = map.containsKey('scopes')
        ? partnerLinkScopeSet(map['scopes'])
        : null;
    final PartnerLinkPeer? peer = map.containsKey('peer')
        ? PartnerLinkPeer.tryParse(map['peer'])
        : null;
    if ((map.containsKey('account') && account == null) ||
        (map.containsKey('scopes') && scopes == null) ||
        (map.containsKey('peer') && peer == null) ||
        (approved != null && approved is! bool) ||
        (sas != null &&
            (sas is! String || !RegExp(r'^\d{6}$').hasMatch(sas))) ||
        (reason != null &&
            (reason is! String || reason.isEmpty || reason.length > 64))) {
      partnerLinkInvalid();
    }
    return PartnerLinkFrame(
      type: type,
      sessionId: sessionId,
      challenge: challenge,
      frameId: frameId,
      issuedAtMs: issuedAtMs,
      peer: peer,
      account: account,
      scopes: scopes,
      sas: sas is String ? sas : null,
      approved: approved is bool ? approved : null,
      reason: reason is String ? reason : null,
    );
  }

  static PartnerLinkFrameType? _frameType(Object? value) {
    for (final PartnerLinkFrameType item in PartnerLinkFrameType.values) {
      if (item.name == value) return item;
    }
    return null;
  }
}

/// 握手前的明文预告帧。只带公开身份，不带任何秘密。
class PartnerLinkPreamble {
  const PartnerLinkPreamble({
    required this.sessionId,
    required this.challenge,
    required this.deviceId,
    required this.identityKey,
  });

  final String sessionId;
  final String challenge;
  final String deviceId;
  final String identityKey;

  String encode() => jsonEncode(<String, Object?>{
    'v': partnerLinkVersion,
    'type': 'lingpartner.link.pre',
    'sessionId': sessionId,
    'challenge': challenge,
    'deviceId': deviceId,
    'identityKey': identityKey,
  });

  static PartnerLinkPreamble parse(String text) {
    final Map<String, Object?> map = partnerLinkObject(
      decodePartnerLinkJson(text),
      const <String>{
        'v',
        'type',
        'sessionId',
        'challenge',
        'deviceId',
        'identityKey',
      },
    );
    final String? sessionId = partnerLinkSessionId(map['sessionId']);
    final String? deviceId = partnerLinkSessionId(map['deviceId']);
    final Object? challenge = map['challenge'];
    final Object? identityKey = map['identityKey'];
    if (map.length != 6 ||
        map['type'] != 'lingpartner.link.pre' ||
        sessionId == null ||
        deviceId == null ||
        !isPartnerLinkIdentityKey(challenge) ||
        !isPartnerLinkIdentityKey(identityKey)) {
      partnerLinkInvalid();
    }
    if (map['v'] != partnerLinkVersion) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.versionMismatch,
        '对端的配对版本与本机不兼容。',
      );
    }
    return PartnerLinkPreamble(
      sessionId: sessionId,
      challenge: challenge! as String,
      deviceId: deviceId,
      identityKey: identityKey! as String,
    );
  }
}

/// 当面核对码：由会话、挑战与双方身份共同决定。
///
/// 任何一方被顶替都会算出不同的六位码。它只用于人工比对，不是密钥。
String partnerLinkSas({
  required String sessionId,
  required String challenge,
  required String hostDeviceId,
  required String hostIdentityKey,
  required String clientDeviceId,
  required String clientIdentityKey,
}) {
  final List<int> digest = hashes.sha256
      .convert(
        utf8.encode(
          <String>[
            'lingpartner.link.sas.v$partnerLinkVersion',
            sessionId,
            challenge,
            hostDeviceId,
            hostIdentityKey,
            clientDeviceId,
            clientIdentityKey,
          ].join('\u0000'),
        ),
      )
      .bytes;
  final int value =
      (digest[0] << 24) | (digest[1] << 16) | (digest[2] << 8) | digest[3];
  return (value % 1000000).toString().padLeft(6, '0');
}
