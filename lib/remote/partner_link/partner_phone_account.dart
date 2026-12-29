/// 手机端灵伙伴独立账号。
///
/// 账号、设备身份与服务地址都不再依附旧的远程会话。凭据写入独立命名空间，
/// 两版、旧 DSH 客户端与电脑端账号互不覆盖；未登录或读取失败一律视为没有账号。
library;

import 'package:dsh_remote/dsh_remote.dart'
    show
        PartnerHostSession,
        RemoteAccount,
        RemoteHost,
        RemoteUser,
        SecretStore,
        DeviceTokenPair;

import '../remote_peer_connector.dart';
import 'partner_online_pairing.dart';
import 'partner_work_preview.dart';
import 'partner_device_exchange.dart';
import 'partner_link_transport.dart';

import '../../core/config/app_edition.dart';
import '../../core/config/app_version.dart';
import 'partner_link_base.dart';
import 'partner_link_identity.dart';
import 'partner_link_secret_store.dart';

final class PartnerPhoneAccount {
  PartnerPhoneAccount._();

  static const String _version = 'partner_phone.v1.';
  static final PartnerLinkSecretStore _store =
      PlatformPartnerLinkSecretStore.deviceByPlatform();
  static final String _edition = AppEdition.personal ? 'personal' : 'community';
  static final String _namespace = '$_version$_edition.';

  /// The owner configuration reader needs the same installation namespace,
  /// never the host's token. The community edition has no owner receiver.
  static String? get ownerIdentityNamespace =>
      AppEdition.personal ? _namespace : null;
  static RemoteAccount? _current;
  static Future<RemoteAccount?>? _opening;

  /// 账号服务上的平台标识。电脑端据此区分两版手机，不能共用旧 DSH 身份。
  static String get platform => AppEdition.personal
      ? 'lingpartner-android-personal'
      : 'lingpartner-android-community';

  /// 已恢复或刚登录的账号客户端；首次使用前先调用 [currentUser]。
  static RemoteAccount? get account => _current;

  static String get _originKey => '${_namespace}account.origin';

  static Uri? parseServer(String text) {
    final input = Uri.tryParse(text.trim());
    if (input == null ||
        input.scheme != 'https' ||
        input.host.isEmpty ||
        input.userInfo.isNotEmpty ||
        input.hasQuery ||
        input.hasFragment ||
        (input.path.isNotEmpty && input.path != '/')) {
      return null;
    }
    final value = normalizePartnerLinkOrigin(input.origin);
    return value == null ? null : Uri.tryParse(value);
  }

  static Future<String> server() async => await _store.read(_originKey) ?? '';

  static RemoteAccount _build(Uri server) => RemoteAccount(
    secrets: PartnerPhoneSecretStore(_store, _namespace),
    serverUrl: server,
    deviceName: '灵伙伴手机',
    peerConnector: flutterPeerConnector,
    platform: platform,
    clientVersion: AppVersion.versionName,
  );

  static Future<RemoteAccount?> _ensure() {
    final RemoteAccount? existing = _current;
    if (existing != null) {
      return Future<RemoteAccount?>.value(existing);
    }
    return _opening ??= _restore().whenComplete(() => _opening = null);
  }

  static Future<RemoteAccount?> _restore() async {
    try {
      final Uri? uri = parseServer(await server());
      if (uri == null) {
        return null;
      }
      return _current = _build(uri);
    } on Object {
      return null;
    }
  }

  /// 恢复当前登录用户；未登录、过期或凭据不可读时为 null。
  static Future<RemoteUser?> currentUser() async {
    try {
      return await (await _ensure())?.currentUser();
    } on Object {
      return null;
    }
  }

  /// 登录会把真实账号绑定到本机安装身份，并允许同账号同版本灵伙伴手机建立本人连接。
  static Future<RemoteUser> signIn(
    Uri server,
    String email,
    String password,
  ) async {
    final Uri? uri = parseServer(server.toString());
    if (uri == null || uri.origin != server.origin) {
      throw ArgumentError.value(server, 'server', '账号服务地址无效');
    }
    final RemoteAccount account = _build(uri);
    final RemoteUser user = await account.loginWithPassword(
      email.trim(),
      password,
    );
    if (user.serverUrl.origin != uri.origin || user.account.trim().isEmpty) {
      throw StateError('account-origin');
    }
    await _store.write(_originKey, uri.origin);
    _current = account;
    return user;
  }

  /// 仅返回同版本灵伙伴电脑；旧 DSH 主机或身份不全的记录不进入列表。
  static Future<List<RemoteHost>> listHosts() async {
    final RemoteAccount? client = await _ensure();
    if (client == null) {
      return const <RemoteHost>[];
    }
    final List<RemoteHost> hosts = await client.listHosts();
    return List<RemoteHost>.unmodifiable(
      hosts.where(
        (RemoteHost host) =>
            host.platform == RemoteAccount.partnerHostPlatform &&
            host.identityKey != null &&
            host.id.isNotEmpty,
      ),
    );
  }

  static final _binding = <String, Future<String>>{};

  /// The first scan proves both installation identities. The service
  /// description and the handset grant only cross that protected link.
  static Future<String> configureFromComputer(PartnerWorkPreview preview) {
    final id = preview.credential.sessionId;
    return _binding[id] ??= _configure(preview)
        .whenComplete(() => _binding.remove(id));
  }

  static Future<String> _configure(PartnerWorkPreview preview) async {
    final credential = preview.credential;
    if (credential.origin != nearbyDeviceOrigin ||
        !credential.scopes.containsAll(PartnerLinkScopes.all)) {
      return '请用新版电脑上的配对码重新连接。';
    }
    final exchange = PartnerDeviceExchange(preview);
    Future<Map<String, Object?>> request(Map<String, Object?> params) =>
        exchange.call(
          const PartnerLinkTcpTransportConnector(),
          PartnerDeviceExchange.enrollMethod,
          params,
        );
    RemoteAccount? candidate;
    try {
      final config = await request({'action': 'describe'});
      if (config['status'] == 'local') {
        return '仅同网可用。可在电脑上配置外出连接。';
      }
      if (config['status'] != 'available') {
        return '仅同网可用。请在电脑上检查服务账号。';
      }
      final origin = config['origin'],
          owner = config['owner'],
          host = config['hostId'],
          key = config['hostKey'];
      if (origin is! String ||
          owner is! String ||
          owner.isEmpty ||
          host is! String ||
          host.isEmpty ||
          key is! String ||
          !isPartnerLinkIdentityKey(key)) {
        throw const FormatException();
      }
      final uri = parseServer(origin);
      if (uri == null || uri.origin != origin) {
        throw const FormatException();
      }
      final before = await currentUser();
      if (before != null &&
          (before.serverUrl.origin != origin || before.account != owner)) {
        return '仅同网可用。已有服务账号与电脑不一致，已保留原配置。';
      }
      final pin = await PartnerServerPin.read(
        preview.service.secretStore,
        credential,
      );
      if (pin != null &&
          before != null &&
          pin.hostKey == key &&
          pin.hostId == host &&
          pin.phoneId == before.deviceId &&
          pin.origin == origin &&
          pin.owner == owner) {
        return '同网和外出连接已配置。';
      }
      final phone = candidate = _build(uri);
      final descriptor = await phone.partnerDescriptor();
      final answer = await request({
        'action': 'register',
        'origin': origin,
        'hostId': host,
        'deviceId': descriptor.deviceId,
        'publicKey': descriptor.identityKey,
        'version': descriptor.clientVersion,
      });
      if (answer['status'] == 'unsupported') {
        return '仅同网可用。电脑的服务需要升级才能为手机登记。';
      }
      if (answer['status'] != 'registered' ||
          answer['deviceId'] != descriptor.deviceId ||
          answer['hostId'] != host) {
        throw const FormatException();
      }
      final current = await preview.service.current(
        account: credential.account,
        origin: credential.origin,
        accountProvider: preview.accountProvider,
      );
      if (current == null || !current.isSameCredential(credential)) {
        throw const FormatException();
      }
      await phone.acceptPartnerRegistration(
        device: descriptor,
        owner: owner,
        grant: DeviceTokenPair.parse(answer['grant']),
      );
      await PartnerServerPin(
        descriptor.deviceId,
        host,
        key,
        origin: origin,
        owner: owner,
      ).bind(preview.service.secretStore, credential);
      await _store.write(_originKey, origin);
      final previous = _current;
      _current = phone;
      candidate = null;
      await previous?.close();
      return '同网和外出连接已配置。';
    } on Object {
      return '已保留同网配对。外出连接暂未确认，可在这里重新检查。';
    } finally {
      await candidate?.close();
    }
  }

  static Future<void> releasePairedService(
    PartnerLinkCredential credential,
    PartnerLinkSecretStore store,
  ) async {
    if (credential.origin != nearbyDeviceOrigin) {
      return;
    }
    final pin = await PartnerServerPin.read(store, credential);
    final current = await currentUser();
    if (pin != null &&
        current != null &&
        current.deviceId == pin.phoneId &&
        current.serverUrl.origin == pin.origin &&
        current.account == pin.owner) {
      await signOut();
    }
  }

  static Future<void> signOut() async {
    final RemoteAccount? client = _current ?? await _ensure();
    _current = null;
    try {
      await client?.logout(revokeDevice: true);
    } finally {
      await client?.close();
      await _store.delete(_originKey);
    }
  }
}

/// 给账号客户端的独立键空间：RemoteAccount 自己的键也只会落在这里。
final class PartnerPhoneSecretStore implements SecretStore {
  const PartnerPhoneSecretStore(this._inner, this._namespace);

  final PartnerLinkSecretStore _inner;
  final String _namespace;

  @override
  Future<String?> read(String key) => _inner.read('$_namespace$key');

  @override
  Future<void> write(String key, String value) =>
      _inner.write('$_namespace$key', value);

  @override
  Future<void> delete(String key) => _inner.delete('$_namespace$key');
}
