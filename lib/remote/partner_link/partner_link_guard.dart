/// 能力检查与撤销台账。
///
/// 每次读取请求都要过这一关：没有本地凭据、版本不符、跨账户、服务来源不同、
/// 对端不是配对时钉住的那台、已撤销、范围未授权、要写、属于旧会话或撤销前的
/// 离线旧指令，一律拒绝。设备名与网络位置不参与任何判定。
library;

import 'dart:convert';

import 'partner_link_base.dart';
import 'partner_link_identity.dart';

/// 撤销记录。撤销后旧连接与撤销前的离线指令都要被拒。
class PartnerLinkRevocation {
  const PartnerLinkRevocation({
    required this.sessionId,
    required this.peerDeviceId,
    required this.revokedAtMs,
    required this.reason,
  });

  final String sessionId;
  final String peerDeviceId;
  final int revokedAtMs;
  final String reason;

  Map<String, Object?> toJson() => <String, Object?>{
    'sessionId': sessionId,
    'peerDeviceId': peerDeviceId,
    'revokedAtMs': revokedAtMs,
    'reason': reason,
  };

  static PartnerLinkRevocation? tryParse(Object? value) {
    if (value is! Map) return null;
    final Map<String, Object?> map = value.map(
      (Object? key, Object? item) => MapEntry(key.toString(), item),
    );
    const Set<String> allowed = <String>{
      'sessionId',
      'peerDeviceId',
      'revokedAtMs',
      'reason',
    };
    if (map.length != allowed.length || !allowed.containsAll(map.keys)) {
      return null;
    }
    final String? sessionId = partnerLinkSessionId(map['sessionId']);
    final String? peerDeviceId = partnerLinkSessionId(map['peerDeviceId']);
    final int? revokedAtMs = partnerLinkMillis(map['revokedAtMs']);
    final Object? reason = map['reason'];
    if (sessionId == null ||
        peerDeviceId == null ||
        revokedAtMs == null ||
        reason is! String ||
        reason.isEmpty ||
        reason.length > 64) {
      return null;
    }
    return PartnerLinkRevocation(
      sessionId: sessionId,
      peerDeviceId: peerDeviceId,
      revokedAtMs: revokedAtMs,
      reason: reason,
    );
  }
}

/// 撤销台账。记录落在安全存储里，重启后仍然拒绝旧连接与旧指令。
abstract interface class PartnerLinkRevocationLedger {
  Future<List<PartnerLinkRevocation>> all();
  Future<void> add(PartnerLinkRevocation revocation);
  Future<void> clear();
}

/// 内存台账，只用于测试与离线合成验证。
class MemoryPartnerLinkRevocationLedger implements PartnerLinkRevocationLedger {
  final List<PartnerLinkRevocation> _items = <PartnerLinkRevocation>[];

  @override
  Future<List<PartnerLinkRevocation>> all() async =>
      List<PartnerLinkRevocation>.unmodifiable(_items);

  @override
  Future<void> add(PartnerLinkRevocation revocation) async =>
      _items.add(revocation);

  @override
  Future<void> clear() async => _items.clear();
}

/// 安全存储台账。读不到或内容损坏一律拒绝，不当作「没有撤销」。
class SecurePartnerLinkRevocationLedger implements PartnerLinkRevocationLedger {
  SecurePartnerLinkRevocationLedger(this._store, this._scope);

  final PartnerLinkSecretStore _store;
  final PartnerLinkStorageScope _scope;

  String get _key => _scope.key('revocations');

  @override
  Future<List<PartnerLinkRevocation>> all() async {
    final String? raw = await _store.read(_key);
    if (raw == null) return const <PartnerLinkRevocation>[];
    final Object? decoded;
    try {
      decoded = decodePartnerLinkJson(raw, maxBytes: 64 * 1024);
    } on FormatException {
      throw PartnerLinkStorageFailure(_key, corrupt: true);
    }
    if (decoded is! List || decoded.length > 64) {
      throw PartnerLinkStorageFailure(_key, corrupt: true);
    }
    final List<PartnerLinkRevocation> items = <PartnerLinkRevocation>[];
    for (final Object? item in decoded) {
      final PartnerLinkRevocation? parsed = PartnerLinkRevocation.tryParse(
        item,
      );
      if (parsed == null) {
        throw PartnerLinkStorageFailure(_key, corrupt: true);
      }
      items.add(parsed);
    }
    return List<PartnerLinkRevocation>.unmodifiable(items);
  }

  @override
  Future<void> add(PartnerLinkRevocation revocation) async {
    final List<PartnerLinkRevocation> items = <PartnerLinkRevocation>[
      ...await all(),
      revocation,
    ];
    if (items.length > 64) items.removeAt(0);
    final String text = jsonEncode(
      items.map((PartnerLinkRevocation item) => item.toJson()).toList(),
    );
    await _store.write(_key, text);
    if (await _store.read(_key) != text) {
      throw PartnerLinkStorageFailure(_key, corrupt: true);
    }
  }

  @override
  Future<void> clear() => _store.delete(_key);
}

/// 一次读取请求。发起时间必须由本端从已认证的通道里取，不由请求方自报。
class PartnerLinkRequest {
  const PartnerLinkRequest({
    required this.peerDeviceId,
    required this.peerIdentityKey,
    required this.sessionId,
    required this.account,
    required this.origin,
    required this.scope,
    required this.access,
    required this.issuedAtMs,
    required this.offline,
  });

  final String peerDeviceId;
  final String peerIdentityKey;
  final String sessionId;
  final String account;
  final String origin;
  final PartnerLinkScope scope;
  final PartnerLinkAccess access;
  final int issuedAtMs;

  /// 断线期间攒下的指令。撤销前或配对前发出的都要拒。
  final bool offline;
}

/// 能力检查结论。
class PartnerLinkVerdict {
  const PartnerLinkVerdict._(this.allowed, this.code);

  const PartnerLinkVerdict.allow() : this._(true, null);
  const PartnerLinkVerdict.deny(String code) : this._(false, code);

  final bool allowed;
  final String? code;

  @override
  String toString() => allowed ? 'allow' : 'deny($code)';
}

/// 离线指令最长可接受的时间。
const Duration partnerLinkMaxOfflineAge = Duration(days: 7);

/// 能力检查。全部条件必须同时成立。
Future<PartnerLinkVerdict> checkPartnerLinkAccess({
  required PartnerLinkCredential? credential,
  required PartnerLinkRequest request,
  required PartnerLinkRevocationLedger ledger,
  required DateTime now,
}) async {
  if (credential == null) {
    return const PartnerLinkVerdict.deny(PartnerLinkCode.notLinked);
  }
  if (credential.version != partnerLinkVersion) {
    return const PartnerLinkVerdict.deny(PartnerLinkCode.versionMismatch);
  }
  if (credential.account != request.account) {
    return const PartnerLinkVerdict.deny(PartnerLinkCode.crossAccount);
  }
  if (credential.origin != request.origin) {
    return const PartnerLinkVerdict.deny(PartnerLinkCode.originMismatch);
  }
  if (credential.peerDeviceId != request.peerDeviceId ||
      credential.peerPublicKey != request.peerIdentityKey) {
    return const PartnerLinkVerdict.deny(PartnerLinkCode.peerMismatch);
  }
  if (request.sessionId != credential.sessionId) {
    return const PartnerLinkVerdict.deny(PartnerLinkCode.staleSession);
  }
  final DateTime issued = DateTime.fromMillisecondsSinceEpoch(
    request.issuedAtMs,
    isUtc: true,
  );
  final DateTime current = now.toUtc();
  if (issued.isAfter(current.add(partnerLinkClockSkew))) {
    return const PartnerLinkVerdict.deny(PartnerLinkCode.expired);
  }
  for (final PartnerLinkRevocation revocation in await ledger.all()) {
    // 撤销按会话与对端设备号记。命中当前会话即为已撤销；
    // 命中历史会话时，只拒撤销之前发出的离线旧指令，新会话的实时请求不受影响。
    final bool sameSession =
        revocation.sessionId == credential.sessionId &&
        revocation.peerDeviceId == credential.peerDeviceId;
    if (sameSession) {
      return const PartnerLinkVerdict.deny(PartnerLinkCode.revoked);
    }
    // 命中同一条配对关系的历史会话：该对端在撤销前攒下的离线指令一律拒收。
    if (revocation.peerDeviceId == credential.peerDeviceId &&
        request.offline &&
        request.issuedAtMs <= revocation.revokedAtMs) {
      return const PartnerLinkVerdict.deny(PartnerLinkCode.offlineStale);
    }
  }
  if (request.offline) {
    if (request.issuedAtMs < credential.establishedAtMs) {
      return const PartnerLinkVerdict.deny(PartnerLinkCode.offlineStale);
    }
    if (current.difference(issued) > partnerLinkMaxOfflineAge) {
      return const PartnerLinkVerdict.deny(PartnerLinkCode.offlineStale);
    }
  }
  if (request.access != PartnerLinkAccess.read) {
    return const PartnerLinkVerdict.deny(PartnerLinkCode.scopeNotGranted);
  }
  if (!credential.scopes.contains(request.scope)) {
    return const PartnerLinkVerdict.deny(PartnerLinkCode.scopeNotGranted);
  }
  return const PartnerLinkVerdict.allow();
}

/// 撤销一条配对：删本地凭据并登记撤销，之后旧连接与旧离线指令一律拒绝。
Future<bool> revokePartnerLink({
  required PartnerLinkSecretStore store,
  required PartnerLinkRevocationLedger ledger,
  required PartnerLinkStorageScope scope,
  required PartnerLinkCredential credential,
  required DateTime now,
  String reason = 'owner',
}) async {
  await ledger.add(
    PartnerLinkRevocation(
      sessionId: credential.sessionId,
      peerDeviceId: credential.peerDeviceId,
      revokedAtMs: now.toUtc().millisecondsSinceEpoch,
      reason: reason,
    ),
  );
  try {
    await PartnerLinkCredential.clear(store, scope);
    return true;
  } on Object {
    // 撤销台账已经先写入，本机后续检查仍会立即拒绝；这里只报告本地旧值
    // 是否成功清除，不能把“本机已停用”倒回成“撤销没发生”。
    return false;
  }
}

/// 当前可读范围，供界面如实展示。没有任何凭据时为空。
Set<PartnerLinkScope> readablePartnerLinkScopes(
  PartnerLinkCredential? credential,
) => credential == null || credential.version != partnerLinkVersion
    ? const <PartnerLinkScope>{}
    : Set<PartnerLinkScope>.unmodifiable(credential.scopes);
