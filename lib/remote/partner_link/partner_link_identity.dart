/// 本端设备安装身份与凭据。
///
/// 私钥只进平台安全存储；对外只暴露身份公钥的指纹。凭据落盘时
/// 必须由 [PartnerLinkSecretStore] 加密或走系统密钥库，测试替身只在
/// 内存中持有。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart' as hashes;
import 'package:dsh_remote/dsh_remote.dart' show X25519KeyPair;

import 'partner_link_base.dart';

/// 安全存储窄口。生产接 Android Keystore / Windows DPAPI；测试用内存替身。
abstract interface class PartnerLinkSecretStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

/// 内存替身。只用于测试与离线合成验证。
class MemoryPartnerLinkSecretStore implements PartnerLinkSecretStore {
  MemoryPartnerLinkSecretStore([Map<String, String>? initial])
    : _values = <String, String>{...?initial};

  final Map<String, String> _values;

  /// 只给测试断言用：是否有某个键，不暴露内容。
  bool has(String key) => _values.containsKey(key);

  @override
  Future<String?> read(String key) async => _values[key];

  @override
  Future<void> write(String key, String value) async => _values[key] = value;

  @override
  Future<void> delete(String key) async => _values.remove(key);
}

/// 凭据存储不可用或内容损坏。调用方一律当作「没有可信身份」，不得降级。
class PartnerLinkStorageFailure implements Exception {
  const PartnerLinkStorageFailure(this.key, {this.corrupt = false});
  final String key;

  /// true 表示存储可用但内容读不懂；false 表示存储本身不可用。
  final bool corrupt;
  @override
  String toString() => 'PartnerLinkStorageFailure($key, corrupt=$corrupt)';
}

/// 一条凭据的隔离范围。摘要只用于存储键，不替代范围本身。
class PartnerLinkStorageScope {
  const PartnerLinkStorageScope({
    required this.account,
    required this.origin,
    required this.deviceId,
    required this.channel,
  });

  final String account;
  final String origin;
  final String deviceId;
  final String channel;

  String get digest => hashes.sha256
      .convert(
        utf8.encode(
          <String>[account, origin, deviceId, channel].join('\u0000'),
        ),
      )
      .toString();

  String key(String kind) => 'partner_link.v2.$kind.$digest';

  bool accepts(PartnerLinkCredential credential) =>
      credential.account == account &&
      credential.origin == origin &&
      credential.localDeviceId == deviceId &&
      credential.channel == channel;
}

/// 一台设备的安装身份。deviceId 每次安装重新生成，重装不复用。
class PartnerLinkIdentity {
  PartnerLinkIdentity({
    required this.deviceId,
    required this.privateKey,
    required this.publicKey,
    required this.label,
    required this.platform,
  });

  /// SHA-256 十六进制指纹，展示与人工核对用。
  static String fingerprintOf(String publicKey) =>
      hashes.sha256.convert(partnerLinkDecodeKey(publicKey)).toString();

  final String deviceId;
  final String privateKey;
  final String publicKey;

  /// 展示名与平台标签不承载身份，复制、伪造或重名都不影响判定。
  final String label;
  final String platform;

  String get fingerprint => fingerprintOf(publicKey);

  bool isSameInstallation(PartnerLinkIdentity other) =>
      deviceId == other.deviceId &&
      privateKey == other.privateKey &&
      publicKey == other.publicKey;

  static const String _deviceKey = 'partner_link.v1.device';

  // 每次都读安全存储并严格解析。只复用同一存储中已经校验且仍在使用的
  // 完整安装身份，不延长密钥存活时间，不缓存配对、权限或撤销结果。
  static final _verified = Expando<WeakReference<PartnerLinkIdentity>>();

  /// 只读已有安装身份。缺失返回 null，损坏拒绝，绝不生成或写入。
  static Future<PartnerLinkIdentity?> readExisting({
    required PartnerLinkSecretStore store,
    String label = '',
    String platform = '',
  }) async {
    final String? raw = await store.read(_deviceKey);
    if (raw == null) {
      _verified[store] = null;
      return null;
    }
    final Object? decoded;
    try {
      decoded = decodePartnerLinkJson(raw);
    } on FormatException {
      throw const PartnerLinkStorageFailure(_deviceKey, corrupt: true);
    } on PartnerLinkRefusal {
      throw const PartnerLinkStorageFailure(_deviceKey, corrupt: true);
    }
    final Map<String, Object?> map;
    try {
      map = partnerLinkObject(decoded, const {
        'deviceId',
        'privateKey',
        'publicKey',
        'label',
        'platform',
      });
    } on PartnerLinkRefusal {
      throw const PartnerLinkStorageFailure(_deviceKey, corrupt: true);
    }
    // 已落盘的身份以存储为准：重启后新生成的设备号不得覆盖它，
    // 否则同一台设备每次启动都会变成「另一台」。
    final String? storedDevice = partnerLinkSessionId(map['deviceId']);
    final Object? storedPrivate = map['privateKey'];
    final Object? storedPublic = map['publicKey'];
    if (storedDevice == null ||
        !isPartnerLinkIdentityKey(storedPrivate) ||
        !isPartnerLinkIdentityKey(storedPublic)) {
      throw const PartnerLinkStorageFailure(_deviceKey, corrupt: true);
    }
    final candidate = PartnerLinkIdentity(
      deviceId: storedDevice,
      privateKey: storedPrivate as String,
      publicKey: storedPublic as String,
      label: partnerLinkLabel(map['label']) ?? label,
      platform: partnerLinkLabel(map['platform'], max: 32) ?? platform,
    );
    final prior = _verified[store]?.target;
    if (prior != null &&
        prior.isSameInstallation(candidate) &&
        prior.label == candidate.label &&
        prior.platform == candidate.platform) {
      return prior;
    }
    final pair = X25519KeyPair.fromPrivateKey(
      partnerLinkDecodeKey(candidate.privateKey),
    );
    if (pair.publicKeyBase64Url != candidate.publicKey) {
      throw const PartnerLinkStorageFailure(_deviceKey, corrupt: true);
    }
    _verified[store] = WeakReference(candidate);
    return candidate;
  }

  /// 读出已有身份，或仅在首次安装时生成并写入。安全存储不可用时拒绝，
  /// 不临时造一个只在内存里的身份冒充已配对。
  static Future<PartnerLinkIdentity> load({
    required PartnerLinkSecretStore store,
    required String deviceId,
    required String label,
    required String platform,
    required List<int> Function(int length) randomBytes,
  }) async {
    final PartnerLinkIdentity? existing = await readExisting(
      store: store,
      label: label,
      platform: platform,
    );
    if (existing != null) return existing;
    final X25519KeyPair pair = X25519KeyPair.fromPrivateKey(randomBytes(32));
    final PartnerLinkIdentity created = PartnerLinkIdentity(
      deviceId: deviceId,
      privateKey: pair.privateKeyBase64Url,
      publicKey: pair.publicKeyBase64Url,
      label: label,
      platform: platform,
    );
    await store.write(_deviceKey, jsonEncode(created.toJson()));
    return created;
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'deviceId': deviceId,
    'privateKey': privateKey,
    'publicKey': publicKey,
    'label': label,
    'platform': platform,
  };

  /// 对外只描述身份，不含私钥。
  Map<String, Object?> describe() => <String, Object?>{
    'deviceId': deviceId,
    'identityKey': publicKey,
    'fingerprint': fingerprint,
    'label': label,
    'platform': platform,
  };
}

/// 已建立的配对凭据。两端各存一份，撤销即删除并写入撤销记录。
class PartnerLinkCredential {
  const PartnerLinkCredential({
    required this.version,
    required this.account,
    required this.origin,
    required this.channel,
    required this.sessionId,
    required this.localDeviceId,
    required this.localPublicKey,
    required this.peerDeviceId,
    required this.peerPublicKey,
    required this.scopes,
    required this.establishedAtMs,
  });

  final int version;
  final String account;
  final String origin;
  final String channel;
  final String sessionId;
  final String localDeviceId;
  final String localPublicKey;
  final String peerDeviceId;
  final String peerPublicKey;
  final Set<PartnerLinkScope> scopes;
  final int establishedAtMs;

  String get peerFingerprint =>
      PartnerLinkIdentity.fingerprintOf(peerPublicKey);

  bool isSameCredential(PartnerLinkCredential other) =>
      jsonEncode(toJson()) == jsonEncode(other.toJson());

  Map<String, Object?> toJson() => <String, Object?>{
    'version': version,
    'account': account,
    'origin': origin,
    'channel': channel,
    'sessionId': sessionId,
    'localDeviceId': localDeviceId,
    'localPublicKey': localPublicKey,
    'peerDeviceId': peerDeviceId,
    'peerPublicKey': peerPublicKey,
    'scopes': PartnerLinkScopes.encode(scopes),
    'establishedAtMs': establishedAtMs,
  };

  static PartnerLinkCredential? tryParse(Object? value) {
    if (value is! Map) return null;
    final Map<String, Object?> map = value.map(
      (Object? key, Object? item) => MapEntry(key.toString(), item),
    );
    const Set<String> allowed = <String>{
      'version',
      'account',
      'origin',
      'channel',
      'sessionId',
      'localDeviceId',
      'localPublicKey',
      'peerDeviceId',
      'peerPublicKey',
      'scopes',
      'establishedAtMs',
    };
    if (map.length != allowed.length || !allowed.containsAll(map.keys)) {
      return null;
    }
    final String? account = partnerLinkAccount(map['account']);
    final String? origin = partnerLinkRealm(map['origin']);
    final String? channel = partnerLinkLabel(map['channel'], max: 128);
    final String? sessionId = partnerLinkSessionId(map['sessionId']);
    final String? localDeviceId = partnerLinkSessionId(map['localDeviceId']);
    final String? peerDeviceId = partnerLinkSessionId(map['peerDeviceId']);
    final Set<PartnerLinkScope>? scopes = partnerLinkScopeSet(map['scopes']);
    final int? establishedAtMs = partnerLinkMillis(map['establishedAtMs']);
    if (map['version'] != partnerLinkVersion ||
        account == null ||
        origin == null ||
        channel == null ||
        sessionId == null ||
        localDeviceId == null ||
        peerDeviceId == null ||
        scopes == null ||
        establishedAtMs == null ||
        !isPartnerLinkIdentityKey(map['localPublicKey']) ||
        !isPartnerLinkIdentityKey(map['peerPublicKey']) ||
        localDeviceId == peerDeviceId) {
      return null;
    }
    return PartnerLinkCredential(
      version: partnerLinkVersion,
      account: account,
      origin: origin,
      channel: channel,
      sessionId: sessionId,
      localDeviceId: localDeviceId,
      localPublicKey: map['localPublicKey']! as String,
      peerDeviceId: peerDeviceId,
      peerPublicKey: map['peerPublicKey']! as String,
      scopes: scopes,
      establishedAtMs: establishedAtMs,
    );
  }

  /// 从安全存储读凭据。缺失返回 null，损坏一律拒绝，不得当作未配对后重发挑战。
  static Future<PartnerLinkCredential?> load(
    PartnerLinkSecretStore store,
    PartnerLinkStorageScope scope,
  ) async {
    final String key = scope.key('credential');
    final String? raw = await store.read(key);
    if (raw == null) return null;
    final Object? decoded;
    try {
      decoded = decodePartnerLinkJson(raw);
    } on FormatException {
      throw PartnerLinkStorageFailure(key, corrupt: true);
    } on PartnerLinkRefusal {
      throw PartnerLinkStorageFailure(key, corrupt: true);
    }
    final PartnerLinkCredential? credential;
    try {
      credential = tryParse(decoded);
    } on PartnerLinkRefusal {
      throw PartnerLinkStorageFailure(key, corrupt: true);
    }
    if (credential == null || !scope.accepts(credential)) {
      throw const PartnerLinkStorageFailure(
        'partner_link.v2.credential',
        corrupt: true,
      );
    }
    return credential;
  }

  static Future<void> save(
    PartnerLinkSecretStore store,
    PartnerLinkStorageScope scope,
    PartnerLinkCredential credential,
  ) {
    if (!scope.accepts(credential)) {
      throw const PartnerLinkStorageFailure(
        'partner_link.v2.credential',
        corrupt: true,
      );
    }
    return store.write(
      scope.key('credential'),
      jsonEncode(credential.toJson()),
    );
  }

  static Future<void> clear(
    PartnerLinkSecretStore store,
    PartnerLinkStorageScope scope,
  ) => store.delete(scope.key('credential'));
}
