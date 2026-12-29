import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:dsh_remote/dsh_remote.dart';

import 'storage_root.dart';
import '../remote/partner_link/partner_link_identity.dart';
import '../remote/partner_link/partner_link_secret_store.dart';
import '../remote/partner_link/partner_link_base.dart';

abstract interface class DesktopAccountLogin {
  Future<String> server();
  Future<List<OAuthProvider>> loginProviders(Uri server);
  Future<RemoteLogin> startLogin(Uri server, {String? providerId});
  Future<void> finishLogin(Uri server, RemoteLogin login);
  Future<void> signIn(Uri server, String email, String password);
}

/// Uses the same account client as the phone. The headless process cannot
/// consult Android method channels or trust an identity supplied by a window.
final class DesktopAccount implements SecretStore, DesktopAccountLogin {
  DesktopAccount(this._store, this.channel);

  factory DesktopAccount.device(String channel) =>
      DesktopAccount(PlatformPartnerLinkSecretStore.device(), channel);

  final PartnerLinkSecretStore _store;
  final String channel;

  String _key(String name) => 'desktop.$channel.account.$name';

  @override
  Future<String?> read(String key) => _store.read(_key(key));
  @override
  Future<void> write(String key, String value) =>
      _store.write(_key(key), value);
  @override
  Future<void> delete(String key) => _store.delete(_key(key));

  @override
  Future<String> server() async => await read('origin') ?? '';

  Future<bool> matchesBoundPhone(
    String session,
    String host,
    String phone,
    String identity,
  ) async {
    if (session.isEmpty || host.isEmpty || phone.isEmpty || identity.isEmpty) {
      return false;
    }
    return await read('phoneServiceBinding') ==
        jsonEncode([session, host, phone, identity]);
  }

  Future<void> useLocalPairing() => write('linkMode', 'nearby');
  Future<bool> localPairingPreferred() async =>
      await read('linkMode') == 'nearby' || (await server()).isEmpty;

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

  RemoteAccount _client(Uri server) => RemoteAccount(
    secrets: this,
    serverUrl: server,
    deviceName: 'LingPartner Windows',
  );

  /// 个人版专属 host 账号，与既有 client 账号分区，不复用旧 token 或密钥。
  Future<RemoteAccount?> partnerHostClient() async {
    if (!DesktopChannel.values.any((item) => item.name == channel)) {
      return null;
    }
    final uri = parseServer(await _hostRead('origin') ?? '');
    return uri == null ? null : _partnerHost(uri);
  }

  RemoteAccount _partnerHost(Uri server) => RemoteAccount(
    secrets: this,
    serverUrl: server,
    deviceName: 'LingPartner Windows',
    partnerHost: true,
  );

  Future<void> rememberPartnerHostServer(Uri server) async {
    _requirePersonalHostChannel();
    final uri = parseServer(server.toString());
    if (uri == null || uri.origin != server.origin) {
      throw StateError('account-origin');
    }
    final client = _partnerHost(uri);
    try {
      final user = await client.currentUser();
      if (user == null || user.serverUrl.origin != uri.origin) {
        throw StateError('account-origin');
      }
      await _hostWrite('origin', server.origin);
      await write('phoneEnrollment', user.deviceId);
    } finally {
      await client.close();
    }
  }

  // A server session authenticates an account, not a new grant from the owner.
  // A revoked phone must pair again in person even if its server login survives.
  String _revokedKey(String phone) =>
      'revokedPhone.${sha256.convert(utf8.encode(phone))}';

  Future<bool> mayEnrollOnline(String phone) async =>
      phone.isNotEmpty && await read(_revokedKey(phone)) == null;

  Future<void> endPhoneEnrollment() async {
    await delete('phoneEnrollment');
    final binding = await read('phoneServiceBinding');
    final online = await read('enrolledPhone');
    final phones = <String>{if (online != null && online.isNotEmpty) online};
    if (binding != null) {
      final row = jsonDecode(binding);
      if (row is! List || row.length != 4 || row[2] is! String) {
        throw StateError('binding');
      }
      phones.add(row[2] as String);
    }
    for (final phone in phones) {
      await write(_revokedKey(phone), '1');
    }
    await delete('enrolledPhone');
    await delete('phoneServiceBinding');
  }

  Future<void> forgetPartnerHostServer() async {
    await endPhoneEnrollment();
    await _hostDelete('origin');
  }

  void _requirePersonalHostChannel() {
    if (!DesktopChannel.values.any((item) => item.name == channel)) {
      throw StateError('partner-host-channel');
    }
  }

  Future<String?> _hostRead(String name) =>
      _store.read('desktop.$channel.partner_host.$name');
  Future<void> _hostWrite(String name, String value) =>
      _store.write('desktop.$channel.partner_host.$name', value);
  Future<void> _hostDelete(String name) =>
      _store.delete('desktop.$channel.partner_host.$name');

  Future<RemoteUser?> currentUser() async {
    final uri = parseServer(await server());
    return uri == null ? null : _client(uri).currentUser();
  }

  /// 个人版专属 host 账号的恢复入口，只认独立分区，不把旧 DSH client 当 host。
  Future<RemoteUser?> currentPartnerHostUser() async {
    final host = await partnerHostClient();
    try {
      return await host?.currentUser();
    } finally {
      await host?.close();
    }
  }

  @override
  Future<void> signIn(Uri server, String email, String password) async {
    final user = await _client(server).loginWithPassword(email, password);
    await _remember(server, user);
  }

  @override
  Future<List<OAuthProvider>> loginProviders(Uri server) =>
      _client(server).loginProviders();

  @override
  Future<RemoteLogin> startLogin(Uri server, {String? providerId}) =>
      _client(server).startLogin(providerId: providerId);

  @override
  Future<void> finishLogin(Uri server, RemoteLogin login) async {
    await _remember(server, await login.result);
  }

  Future<void> _remember(Uri server, RemoteUser user) async {
    if (user.serverUrl.origin != server.origin || user.account.trim().isEmpty) {
      throw StateError('account-origin');
    }
    await write('origin', server.origin);
    await delete('linkMode');
  }

  /// 个人版专属 host 登录入口，使用真实账号在 host 分区登记，不篡改原 client 登录。
  Future<RemoteUser> signInPartnerHost(
    Uri server,
    String email,
    String password,
  ) async {
    _requirePersonalHostChannel();
    final host = _partnerHost(server);
    final user = await host.loginWithPassword(email, password);
    await rememberPartnerHostServer(server);
    return user;
  }

  /// 只撤销专属 host 身份，不动原 DSH 远控 client 凭据。
  Future<void> signOutPartnerHost() async {
    final host = await partnerHostClient();
    await host?.logout();
    await forgetPartnerHostServer();
  }

  Future<void> signOut() async {
    final uri = parseServer(await server());
    if (uri != null) {
      await _client(uri).logout(revokeDevice: false);
    }
    await delete('origin');
  }
}

/// 个人版专属远程主机账号登录外观，独立于原 DSH 远控 client 凭据。
final class DesktopPartnerHostLogin implements DesktopAccountLogin {
  const DesktopPartnerHostLogin(this.account);

  final DesktopAccount account;

  @override
  Future<String> server() async => await account._hostRead('origin') ?? '';

  @override
  Future<List<OAuthProvider>> loginProviders(Uri server) async {
    account._requirePersonalHostChannel();
    return account._partnerHost(server).loginProviders();
  }

  @override
  Future<RemoteLogin> startLogin(Uri server, {String? providerId}) {
    account._requirePersonalHostChannel();
    return account._partnerHost(server).startLogin(providerId: providerId);
  }

  @override
  Future<void> finishLogin(Uri server, RemoteLogin login) async {
    account._requirePersonalHostChannel();
    await login.result;
    await account.rememberPartnerHostServer(server);
  }

  @override
  Future<void> signIn(Uri server, String email, String password) async {
    await account.signInPartnerHost(server, email, password);
  }

  Future<void> signOut() => account.signOutPartnerHost();
}
