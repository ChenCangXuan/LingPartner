import 'dart:async';

import 'package:dsh_remote/dsh_remote.dart';
import 'package:flutter/material.dart';

import '../../app/runtime/app_runtime_container.dart';
import '../../core/theme/app_icons.dart';
import '../../remote/host_link.dart';
import '../../remote/host_ref.dart';
import '../../remote/partner_link/partner_link_base.dart';
import '../../remote/remote_host_settings.dart';
import '../../remote/remote_network_kicks.dart';
import '../../remote/remote_peer_connector.dart';
import '../../remote/remote_session_port.dart';
import '../../widgets/common/app_center_dialog.dart';
import '../../widgets/common/app_dialog_actions.dart';
import '../../widgets/common/app_loading_state.dart';
import '../../widgets/common/partner_surface.dart';
import '../desktop_account.dart';
import '../storage_root.dart' show DesktopChannel;

part 'desktop_dsh_host_menu.dart';

/// 在进入 DSH 工作区选择之前调用。取消或失败时调用方应结束本次打开。
/// 只安装已连接的端口，工作区授权与执行授权仍由调用方单独完成。
Future<bool> connectDesktopDshHost(BuildContext context) =>
    _showHosts(context, () => DesktopAccount.device(DesktopChannel.current.name));

_HostRequest? _opening;

/// 在切换桌面账号、退出登录或退出应用前调用，先让旧会话授权失效。
Future<void> disconnectDesktopDshHost() async {
  final request = _opening;
  _opening = null;
  final runtime = AppRuntimeContainer.instance;
  final port = runtime.remoteSessionPort;
  if (port != null && port.account is _DesktopHostAccount) {
    runtime.remoteSessionPort = null;
    await port.close();
  }
  await request?.discard();
}

typedef _Transport = ({
  Future<List<RemoteHost>> Function() list,
  Future<DshClient> Function(RemoteHost host, HostTrustPrompt confirm) dial,
});

/// 测试只替换目录和拨号，账号恢复、选择、端口和连接代次仍走正式代码。
@visibleForTesting
Future<bool> connectDesktopDshHostForTesting(
  BuildContext context, {
  required DesktopAccount account,
  required Future<List<RemoteHost>> Function() list,
  required Future<DshClient> Function(RemoteHost, HostTrustPrompt) dial,
}) => _showHosts(context, () => account, (list: list, dial: dial));

Future<bool> _showHosts(
  BuildContext context,
  DesktopAccount Function() login, [
  _Transport? transport,
]) async {
  if (!context.mounted || _opening != null) return false;
  final request = _HostRequest(login, transport, () => context.mounted);
  _opening = request;
  try {
    final accepted = await AppCenterDialog.showBuilder<bool>(
      context,
      builder: (_) => _HostMenu(request),
    );
    return accepted == true && request.current && request.ready;
  } finally {
    if (identical(_opening, request)) _opening = null;
    await request.discard();
  }
}

HostLinkErrorKind? _errorKind(Object error) => switch (error) {
  HostLinkError() => error.kind,
  RemoteConnectException() => hostLinkErrorKindOf(error.code),
  _ => null,
};

const _changed = HostLinkError(HostLinkErrorKind.notConfigured, '连接目标已变化');
const _loginRequired = HostLinkError(HostLinkErrorKind.authRequired, '需要登录');
const _untrusted = HostLinkError(HostLinkErrorKind.identityMismatch, '请核对电脑身份');

bool _sameUser(RemoteUser owner, RemoteUser? other) =>
    other != null &&
    owner.serverUrl == other.serverUrl &&
    owner.provider == other.provider &&
    owner.account == other.account &&
    owner.deviceId == other.deviceId;

bool _trustedDescriptor(RemoteHost host) =>
    host.id.isNotEmpty &&
    host.id == host.id.trim() &&
    isPartnerLinkIdentityKey(host.identityKey) &&
    switch (host.trust) {
      RemoteHostTrust.pinned => host.pinnedIdentityKey == host.identityKey,
      RemoteHostTrust.unpinned => host.pinnedIdentityKey == null,
      _ => false,
    };

/// 在原有 RemoteAccount 的首次信任回调上再核对一次用户实际看到的公钥。
/// 已固定的公钥仍由 RemoteAccount 在每次握手前校验，绝不清除或覆盖。
final class _DesktopHostAccount extends RemoteAccount {
  _DesktopHostAccount(this.login, this.owner, this.transport)
    : super(
        secrets: login,
        serverUrl: owner.serverUrl,
        deviceName: 'LingPartner Windows',
        peerConnector: flutterPeerConnector,
      );

  final DesktopAccount login;
  final RemoteUser owner;
  final _Transport? transport;
  RemoteHost? selected;
  bool _closed = false;

  // RemoteAccount 在第一次读取后会缓存身份。窗口里的退出登录或换号
  // 走另一实例，所以调用方再次取用户时也要核对本机当前渠道。
  @override
  Future<RemoteUser?> currentUser() async {
    final cached = await super.currentUser();
    if (_closed || !_sameUser(owner, cached)) return null;
    final user = await login.currentUser();
    return !_closed && _sameUser(owner, user) ? user : null;
  }

  Future<void> verifyLogin() async {
    if (await currentUser() == null) throw _loginRequired;
  }

  @override
  Future<List<RemoteHost>> listHosts() async {
    final hosts = await (transport?.list() ?? super.listHosts());
    final ids = <String>{};
    if (hosts.any((host) => !ids.add(host.id) || host.id == owner.deviceId)) {
      throw _untrusted;
    }
    return hosts;
  }

  @override
  Future<DshClient> connectHost(
    RemoteHost host, {
    void Function(RemoteConnectionState state)? onState,
    HostTrustPrompt? confirmNewHost,
    MuxOptions muxOptions = const MuxOptions(),
    Duration timeout = const Duration(seconds: 30),
    Duration healthInterval = const Duration(seconds: 25),
    Duration healthTimeout = const Duration(seconds: 10),
    DshTracer? tracer,
  }) async {
    final approved = selected;
    if (approved == null ||
        approved.id != host.id ||
        approved.membershipId != host.membershipId ||
        approved.identityKey != host.identityKey ||
        approved.trust != host.trust ||
        !_trustedDescriptor(host)) {
      throw _untrusted;
    }
    if (!host.online) {
      throw const HostLinkError(HostLinkErrorKind.hostOffline, '电脑已离线');
    }
    await verifyLogin();
    Future<bool> confirm(RemoteHost peer) async {
      if (approved.trust != RemoteHostTrust.unpinned ||
          peer.id != approved.id ||
          peer.membershipId != approved.membershipId ||
          peer.identityKey != approved.identityKey ||
          !peer.online ||
          !identical(selected, approved)) {
        return false;
      }
      await verifyLogin();
      return confirmNewHost != null && await confirmNewHost(peer);
    }

    final fixture = transport;
    if (fixture != null) return fixture.dial(host, confirm);
    return super.connectHost(
      host,
      confirmNewHost: confirm,
      onState: onState,
      muxOptions: muxOptions,
      timeout: timeout,
      healthInterval: healthInterval,
      healthTimeout: healthTimeout,
      tracer: tracer,
    );
  }

  @override
  Future<void> close() {
    _closed = true;
    selected = null;
    return super.close();
  }
}

class _HostRequest {
  _HostRequest(this.login, this.transport, this.mounted) {
    _capture();
  }
  final DesktopAccount Function() login;
  final _Transport? transport;
  final bool Function() mounted;
  final runtime = AppRuntimeContainer.instance;
  RemoteSessionPort? _previous;
  late int _revision;
  String? openingHost;
  _DesktopHostAccount? _directory;
  RemoteSessionPort? _pending;

  void _capture() {
    _previous = runtime.remoteSessionPort;
    _revision = runtime.remoteAccountRevision.value;
    openingHost = _previous?.activeHostId;
  }

  bool get current =>
      identical(_opening, this) &&
      mounted() &&
      runtime.remoteAccountRevision.value == _revision &&
      identical(runtime.remoteSessionPort, _previous);

  bool _live(RemoteSessionPort port, _DesktopHostAccount account, String id) =>
      identical(port.account, account) &&
      account.selected?.id == id &&
      port.activeHostId == id &&
      !port.isStorageScopeTemporary &&
      port.storageScope ==
          RemoteSessionPort.scopeFor(account.serverUrl, account.owner, id) &&
      port.isHostConnected &&
      port.hostIdentity.allowLive &&
      port.client?.mux.generation != null;

  bool get ready {
    final port = _previous;
    final account = port?.account;
    final id = port?.activeHostId;
    return port != null &&
        account is _DesktopHostAccount &&
        id != null &&
        _live(port, account, id);
  }

  String? get connected => ready ? _previous?.activeHostId : null;
  bool get switching => _previous?.isHostConnected ?? false;

  void _check() {
    if (!current) throw _changed;
  }

  Future<void> _retire() async {
    _check();
    final previous = _previous;
    if (previous == null) return;
    if (identical(previous.account, _directory)) _directory = null;
    _install(null);
    await previous.close();
    _check();
  }

  Future<void> failed(Object error) async {
    final previous = _previous;
    await discard();
    if (current &&
        previous?.account is _DesktopHostAccount &&
        _errorKind(error) == HostLinkErrorKind.authRequired) {
      await _retire();
    }
  }

  Future<List<RemoteHost>> load({required bool retry}) async {
    // 只有用户手动刷新时才重新采纳已更换的运行时，迟到的回包不能重选。
    if (retry && !current && identical(_opening, this) && mounted()) {
      _capture();
    }
    await discard();
    _check();
    final desktop = login();
    final owner = await desktop.currentUser();
    _check();
    final existing = _previous?.account;
    if (existing is _DesktopHostAccount &&
        (desktop.channel != existing.login.channel ||
            !_sameUser(existing.owner, owner) ||
            !ready)) {
      await _retire();
    }
    if (owner == null ||
        partnerLinkAccount(owner.account) == null ||
        owner.account.trim().isEmpty ||
        owner.deviceId.trim().isEmpty ||
        DesktopAccount.parseServer(owner.serverUrl.toString()) == null) {
      throw _loginRequired;
    }
    final active = _previous?.account;
    final account = active is _DesktopHostAccount
        ? active
        : _DesktopHostAccount(desktop, owner, transport);
    _directory = account;
    await account.verifyLogin();
    _check();
    final hosts = await account.listHosts();
    await account.verifyLogin();
    _check();
    final activeHost = connected;
    if (activeHost != null) {
      final same = hosts.where((host) => host.id == activeHost).firstOrNull;
      if (same != null && !_matchesLiveHost(account, same)) {
        await _retire();
        throw _untrusted;
      }
    }
    return hosts;
  }

  bool _matchesLiveHost(_DesktopHostAccount account, RemoteHost host) =>
      _trustedDescriptor(host) &&
      host.trust == RemoteHostTrust.pinned &&
      account.selected?.identityKey == host.identityKey &&
      account.selected?.membershipId == host.membershipId;

  Future<void> connect(RemoteHost host) async {
    final account = _directory;
    if (account == null || !_trustedDescriptor(host) || !host.online) {
      throw _untrusted;
    }
    await account.verifyLogin();
    _check();
    if (connected == host.id) {
      if (!_matchesLiveHost(account, host)) throw _untrusted;
      return;
    }
    // 同一设备只允许一条连接。用户确认切换之前不动当前连接。
    final RemoteSessionPort port;
    if (identical(_previous?.account, account)) {
      port = _previous!;
      _install(null);
    } else {
      await _retire();
      _check();
      port = RemoteSessionPort(
        settings: RemoteHostSettings(
          serverUrl: account.serverUrl,
          secrets: account.login,
          deviceName: account.deviceName,
        ),
        account: account,
        kicks: transport == null
            ? null
            : RemoteNetworkKicks(
                connectivityChanges: () => const Stream.empty(),
              ),
      );
    }
    _pending = port;
    account.selected = host;
    final client = await port.connectHost(
      HostRef.relay(host.id, name: host.name),
    );
    final session = client.mux.generation;
    await account.verifyLogin();
    _check();
    if (session == null ||
        !identical(client.mux.generation, session) ||
        !identical(client, port.client) ||
        !_live(port, account, host.id)) {
      throw _changed;
    }
    _pending = null;
    _install(port);
  }

  void _install(RemoteSessionPort? port) {
    _previous = port;
    runtime.remoteSessionPort = port;
    _revision = runtime.remoteAccountRevision.value;
  }

  /// 只回收未交给运行时的连接。关闭菜单不干扰正在使用的电脑。
  Future<void> discard() async {
    final port = _pending;
    final account = _directory;
    _pending = null;
    _directory = null;
    if (port != null) {
      await port.close();
    } else if (account != null && !identical(account, _previous?.account)) {
      await account.close();
    }
  }
}
