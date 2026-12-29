/// 服务器与账号页：Server origin、登录、扫码配对、登出与设备名。
///
/// 生产路径全部读既有真源；仅测试用 [_backendOverride] / [_portRebuildOverride]
/// / [_urlLaunchOverride] 三个静态钩子，不另造配置或凭据存储。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:dshpartner/app/runtime/remote_session_bootstrap.dart'
    show rebuildRemoteSessionPort;

import '../../runtime/app_runtime_container.dart';
import '../../../core/config/keystore_secret_store.dart';
import '../../../core/providers/app_providers.dart' show SharedPreferencesCache;
import '../../../devtest/automation_keys.dart';
import '../../../remote/relay_backend_adapter.dart'
    show
        RelayLinkError,
        RelayLinkErrorKind,
        RelayLoginSession,
        RelayPairingError,
        RelayPairingErrorKind,
        RelayPairingOffer,
        RelayPairingSession,
        RelayUser,
        RemoteRelayBackend;
import '../../../remote/remote_host_settings.dart' show RemoteHostSettings;
import '../../../remote/remote_host_settings_prefs.dart'
    show readRemoteHostSettings, writeRemoteHostSettings;
import '../../../core/theme/app_spacing.dart';
import '../../../remote/remote_session_port.dart' show RemoteSessionPort;
import '../../../widgets/common/app_dialog_actions.dart';
import '../../../widgets/common/app_center_dialog.dart';
import '../../../widgets/common/app_input.dart';
import '../settings_index.dart';
import '../settings_page_shell.dart';
import '../settings_rows.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 只给测试注入的后端窄口。生产时由当前 origin 构造 [RemoteRelayBackend]。
abstract class RemoteAccountBackend {
  Future<RelayUser?> currentUser();
  Future<RelayUser> loginWithPassword(String email, String password);
  Future<RelayLoginSession> login({String? providerId});
  Future<void> logout();
  Future<bool> supportsPairing();
  Future<RelayPairingOffer> resolvePairing(String scanned);
  Future<RelayPairingSession> claimPairing(RelayPairingOffer offer);
}

class _RelayBackendAdapter implements RemoteAccountBackend {
  _RelayBackendAdapter(this._inner);
  final RemoteRelayBackend _inner;
  @override
  Future<RelayUser?> currentUser() => _inner.currentUser();
  @override
  Future<RelayUser> loginWithPassword(String e, String p) =>
      _inner.loginWithPassword(e, p);
  @override
  Future<RelayLoginSession> login({String? providerId}) =>
      _inner.login(providerId: providerId);
  @override
  Future<void> logout() => _inner.logout();
  @override
  Future<bool> supportsPairing() => _inner.supportsPairing();
  @override
  Future<RelayPairingOffer> resolvePairing(String s) =>
      _inner.resolvePairing(s);
  @override
  Future<RelayPairingSession> claimPairing(RelayPairingOffer o) =>
      _inner.claimPairing(o);
}

/// 单行输入弹窗：标题 + 一个输入框 + 取消/确认。
///
class _PromptDialog extends StatefulWidget {
  const _PromptDialog({
    required this.label,
    required this.button,
    this.initial = '',
  });
  final String label;
  final String button;
  final String initial;
  @override
  State<_PromptDialog> createState() => _PromptDialogState();
}

class _PromptDialogState extends State<_PromptDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initial,
  );
  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() => Navigator.of(context).pop(_controller.text.trim());

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: <Widget>[
      AppInput(
        label: widget.label,
        controller: _controller,
        autofocus: true,
        onSubmitted: (_) => _submit(),
      ),
      const SizedBox(height: AppSpacing.lg),
      AppDialogActions(
        confirmLabel: widget.button,
        onConfirm: _submit,
        onCancel: () => Navigator.of(context).pop(),
      ),
    ],
  );
}

/// 邮箱密码登录弹窗。
class _LoginDialog extends StatefulWidget {
  const _LoginDialog();
  @override
  State<_LoginDialog> createState() => _LoginDialogState();
}

class _LoginDialogState extends State<_LoginDialog> {
  final TextEditingController _email = TextEditingController();
  final TextEditingController _password = TextEditingController();
  @override
  void dispose() {
    _email.dispose();
    _password.dispose();
    super.dispose();
  }

  void _submit() =>
      Navigator.of(context).pop(<String>[_email.text.trim(), _password.text]);

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: <Widget>[
      AppInput(
        label: '邮箱',
        hint: '账号邮箱',
        controller: _email,
        autofocus: true,
        keyboardType: TextInputType.emailAddress,
      ),
      const SizedBox(height: AppSpacing.md),
      AppInput(
        label: '密码',
        controller: _password,
        obscureText: true,
        onSubmitted: (_) => _submit(),
      ),
      const SizedBox(height: AppSpacing.lg),
      AppDialogActions(
        confirmLabel: '登录',
        onConfirm: _submit,
        onCancel: () => Navigator.of(context).pop(),
      ),
    ],
  );
}

class _AccountViewState {
  const _AccountViewState({
    this.serverUrl = '',
    this.deviceName = 'DSHPartner',
    this.user = '',
    this.message = '',
    this.pairCode = '',
    this.pairBusy = false,
  });
  final String serverUrl;
  final String deviceName;
  final String user;
  final String message;
  final String pairCode;
  final bool pairBusy;
  _AccountViewState copyWith({
    String? serverUrl,
    String? deviceName,
    String? user,
    String? message,
    String? pairCode,
    bool? pairBusy,
  }) => _AccountViewState(
    serverUrl: serverUrl ?? this.serverUrl,
    deviceName: deviceName ?? this.deviceName,
    user: user ?? this.user,
    message: message ?? this.message,
    pairCode: pairCode ?? this.pairCode,
    pairBusy: pairBusy ?? this.pairBusy,
  );
}

class SettingsRemoteAccountPage extends StatefulWidget {
  const SettingsRemoteAccountPage({super.key, this.portProvider, this.prefs});
  final RemoteSessionPort? Function()? portProvider;
  final SharedPreferences? prefs;
  static RemoteAccountBackend? backendOverride;
  static Future<void> Function(String serverUrl)? portRebuildOverride;
  static Future<bool> Function(Uri url)? urlLaunchOverride;
  @override
  State<SettingsRemoteAccountPage> createState() =>
      _SettingsRemoteAccountPageState();
}

class _SettingsRemoteAccountPageState extends State<SettingsRemoteAccountPage> {
  _AccountViewState _state = const _AccountViewState();
  RemoteAccountBackend? _backend;
  int _loadRevision = 0;
  bool _switching = false;
  RelayLoginSession? _loginSession;
  RelayPairingSession? _pairingSession;

  void _unbind() {
    _loadRevision++;
    final old = _backend;
    _backend = null;
    _loginSession?.cancel();
    _loginSession = null;
    final pairing = _pairingSession;
    _pairingSession = null;
    if (pairing != null) pairing.cancel().ignore();
    if (old is _RelayBackendAdapter) old._inner.close().ignore();
  }

  bool _current(int revision, RemoteAccountBackend backend) =>
      mounted && revision == _loadRevision && identical(_backend, backend);

  @override
  void dispose() {
    _unbind();
    super.dispose();
  }

  bool _supportsPairing = true;

  SharedPreferences? get _prefs =>
      widget.prefs ?? SharedPreferencesCache.instance;

  Future<void> _rebuildPort([String? origin]) async {
    final Future<void> Function(String)? hook =
        SettingsRemoteAccountPage.portRebuildOverride;
    if (hook != null) {
      await hook(origin ?? _state.serverUrl);
      return;
    }
    await rebuildRemoteSessionPort();
  }

  Future<void> _load() async {
    final revision = ++_loadRevision;
    final SharedPreferences? prefs = _prefs;
    String server = '';
    String device = 'DSHPartner';
    if (prefs != null) {
      try {
        final RemoteHostSettings? s = readRemoteHostSettings(
          prefs,
          secrets: KeystoreSecretStore(),
        );
        if (s != null) {
          server = s.serverUrl.origin;
          device = s.deviceName;
        }
      } on Object {
        server = '';
      }
    }
    if (server.isEmpty &&
        !(prefs?.containsKey(RemoteHostSettings.kServerUrlKey) ?? false)) {
      final RemoteSessionPort? port = widget.portProvider?.call();
      if (port != null) server = port.settings.serverUrl.origin;
    }
    RemoteAccountBackend? backend;
    if (server.isNotEmpty) {
      backend =
          SettingsRemoteAccountPage.backendOverride ??
          _RelayBackendAdapter(RemoteRelayBackend(serverUrl: server));
    }
    String user = '';
    bool pairing = true;
    if (backend != null) {
      try {
        user = (await backend.currentUser())?.displayName ?? '';
      } on Object {
        user = '';
      }
      try {
        pairing = await backend.supportsPairing();
      } on Object {
        pairing = false;
      }
    } else if (!(prefs?.containsKey(RemoteHostSettings.kServerUrlKey) ??
        false)) {
      final RemoteSessionPort? port = widget.portProvider?.call();
      if (port != null) {
        try {
          user = (await port.currentUser())?.account ?? '';
        } on Object {
          user = '';
        }
      }
    }
    if (!mounted || revision != _loadRevision) {
      if (backend is _RelayBackendAdapter) await backend._inner.close();
      return;
    }
    final old = _backend;
    if (old is _RelayBackendAdapter) unawaited(old._inner.close());
    setState(() {
      _backend = backend;
      _supportsPairing = pairing;
      _state = _state.copyWith(
        serverUrl: server,
        deviceName: device,
        user: user,
      );
    });
  }

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  String? _readHostId(SharedPreferences prefs) {
    try {
      return prefs.getString(RemoteHostSettings.kHostIdKey);
    } on Object {
      return null;
    }
  }

  Future<void> _saveServer() async {
    final String? input = await AppCenterDialog.showWithTitle<String>(
      context,
      title: '服务器地址',
      subtitle: '填写与电脑端相同的服务器地址。留空保存可断开连接。',
      child: _PromptDialog(
        label: 'https:// 开头的完整地址',
        button: '保存',
        initial: _state.serverUrl,
      ),
    );
    if (input == null || !mounted || _switching) return;
    final String origin;
    try {
      origin = input.isEmpty ? '' : RemoteRelayBackend.normalizeServer(input);
    } on Object {
      if (mounted) setState(() => _state = _state.copyWith(message: '地址不对'));
      return;
    }
    final SharedPreferences? prefs = _prefs;
    if (prefs == null) {
      if (mounted) {
        setState(() => _state = _state.copyWith(message: '还没准备好保存，稍后再试'));
      }
      return;
    }
    setState(() {
      _switching = true;
      _unbind();
      _state = _state.copyWith(
        user: '',
        pairCode: '',
        pairBusy: false,
        message: '正在切换服务器',
      );
    });
    try {
      await writeRemoteHostSettings(
        prefs,
        serverUrl: origin,
        hostId: origin == _state.serverUrl ? _readHostId(prefs) : null,
        deviceName: _state.deviceName,
      );
      AppRuntimeContainer.instance.notifyRemoteAccountChanged();
      await _rebuildPort(origin);
      if (mounted) {
        setState(
          () => _state = _state.copyWith(
            serverUrl: origin,
            message: origin.isEmpty ? '已断开服务器' : '已保存',
          ),
        );
      }
    } on Object {
      if (mounted) {
        setState(() => _state = _state.copyWith(message: '未能完成切换，请检查服务器设置'));
      }
    } finally {
      if (mounted) {
        setState(() => _switching = false);
        unawaited(_load());
      }
    }
  }

  Future<void> _saveDeviceName() async {
    final SharedPreferences? prefs = _prefs;
    if (prefs == null) {
      if (mounted) {
        setState(() => _state = _state.copyWith(message: '还没准备好保存，稍后再试'));
      }
      return;
    }
    final String? input = await AppCenterDialog.showWithTitle<String>(
      context,
      title: '本机设备名',
      subtitle: '电脑端看到的名称',
      child: _PromptDialog(
        label: '电脑端看到的名称',
        button: '保存',
        initial: _state.deviceName,
      ),
    );
    if (input == null || input.isEmpty) return;
    try {
      await writeRemoteHostSettings(
        prefs,
        serverUrl: _state.serverUrl,
        hostId: _readHostId(prefs),
        deviceName: input,
      );
    } on Object {
      if (mounted) {
        setState(() => _state = _state.copyWith(message: '没保存上，再试一次'));
      }
      return;
    }
    if (!mounted) return;
    setState(() => _state = _state.copyWith(deviceName: input, message: '已保存'));
  }

  Future<void> _loginPassword() async {
    final revision = _loadRevision;
    final backend = _backend;
    if (backend == null || _state.serverUrl.isEmpty) {
      setState(() => _state = _state.copyWith(message: '先填服务器地址'));
      return;
    }
    final List<String>? values =
        await AppCenterDialog.showWithTitle<List<String>>(
          context,
          title: '邮箱密码登录',
          child: const _LoginDialog(),
        );
    if (values == null || !_current(revision, backend)) return;
    final String account = values[0];
    final String secret = values[1];
    if (account.isEmpty || secret.isEmpty) {
      if (_current(revision, backend)) {
        setState(() => _state = _state.copyWith(message: '先填服务器地址，再填邮箱密码'));
      }
      return;
    }
    try {
      final RelayUser user = await backend.loginWithPassword(account, secret);
      AppRuntimeContainer.instance.notifyRemoteAccountChanged();
      if (backend is _RelayBackendAdapter && _current(revision, backend)) {
        await _rebuildPort();
      }
      if (_current(revision, backend)) {
        setState(
          () =>
              _state = _state.copyWith(user: user.displayName, message: '登录成功'),
        );
      }
    } on RelayLinkError catch (e) {
      if (_current(revision, backend)) {
        setState(
          () => _state = _state.copyWith(
            message: e.kind == RelayLinkErrorKind.authFailed
                ? '邮箱或密码不对'
                : '登录没成功，稍后再试',
          ),
        );
      }
    } on Object {
      if (_current(revision, backend)) {
        setState(() => _state = _state.copyWith(message: '登录没成功，稍后再试'));
      }
    }
  }

  Future<void> _loginOAuth() async {
    final revision = _loadRevision;
    final RemoteAccountBackend? backend = _backend;
    if (backend == null) {
      setState(() => _state = _state.copyWith(message: '先填服务器地址'));
      return;
    }
    try {
      final RelayLoginSession session = await backend.login();
      session.completed.ignore();
      if (!_current(revision, backend)) {
        session.cancel();
        return;
      }
      _loginSession = session;
      final Future<bool> Function(Uri)? launcher =
          SettingsRemoteAccountPage.urlLaunchOverride;
      final bool opened = launcher != null
          ? await launcher(session.loginUrl)
          : await launchUrl(
              session.loginUrl,
              mode: LaunchMode.inAppBrowserView,
            );
      if (!opened) {
        session.cancel();
        if (_current(revision, backend)) {
          setState(() => _state = _state.copyWith(message: '打不开浏览器'));
        }
        return;
      }
      if (_current(revision, backend)) {
        setState(() => _state = _state.copyWith(message: '已打开登录页，等待登录'));
      }
      final RelayUser user = await session.completed;
      AppRuntimeContainer.instance.notifyRemoteAccountChanged();
      if (backend is _RelayBackendAdapter && _current(revision, backend)) {
        await _rebuildPort();
      }
      if (_current(revision, backend)) {
        setState(
          () =>
              _state = _state.copyWith(user: user.displayName, message: '登录成功'),
        );
      }
    } on Object {
      if (_current(revision, backend)) {
        setState(() => _state = _state.copyWith(message: '登录没成功，稍后再试'));
      }
    }
  }

  Future<void> _pair() async {
    final revision = _loadRevision;
    final RemoteAccountBackend? backend = _backend;
    if (backend == null) {
      setState(() => _state = _state.copyWith(message: '先填服务器地址'));
      return;
    }
    final String? input = await AppCenterDialog.showWithTitle<String>(
      context,
      title: '扫码配对电脑',
      subtitle: '粘贴电脑显示的配对串',
      child: const _PromptDialog(label: '粘贴电脑显示的配对串', button: '开始配对'),
    );
    if (input == null || input.isEmpty || !_current(revision, backend)) return;
    if (_current(revision, backend)) {
      setState(
        () => _state = _state.copyWith(pairBusy: true, message: '正在核对配对串'),
      );
    }
    try {
      final RelayPairingOffer offer = await backend.resolvePairing(input);
      if (!_current(revision, backend)) return;
      final RelayPairingSession session = await backend.claimPairing(offer);
      session.completed.ignore();
      if (!_current(revision, backend)) {
        session.cancel().ignore();
        return;
      }
      _pairingSession = session;
      if (_current(revision, backend)) {
        setState(
          () => _state = _state.copyWith(
            pairCode: session.code,
            message: '把验证码 ${session.code} 填到电脑上',
          ),
        );
      }
      await session.completed;
      AppRuntimeContainer.instance.notifyRemoteAccountChanged();
      if (!_current(revision, backend)) return;
      final RelayUser? user = await backend.currentUser();
      if (_current(revision, backend)) {
        setState(
          () => _state = _state.copyWith(
            user: user?.displayName ?? '已登录',
            message: '已配对',
            pairCode: '',
            pairBusy: false,
          ),
        );
      }
    } on RelayPairingError catch (e) {
      final String word = e.kind == RelayPairingErrorKind.invalidCode
          ? '配对串看不懂'
          : e.kind == RelayPairingErrorKind.expired
          ? '等待电脑确认超时'
          : '配对没成功，稍后再试';
      if (_current(revision, backend)) {
        setState(
          () => _state = _state.copyWith(pairBusy: false, message: word),
        );
      }
    } on Object {
      if (_current(revision, backend)) {
        setState(
          () =>
              _state = _state.copyWith(pairBusy: false, message: '配对没成功，稍后再试'),
        );
      }
    }
  }

  Future<void> _logout() async {
    final revision = _loadRevision;
    final RemoteAccountBackend? backend = _backend;
    if (backend == null) {
      setState(() => _state = _state.copyWith(message: '还没有登录'));
      return;
    }
    try {
      await backend.logout();
      AppRuntimeContainer.instance.notifyRemoteAccountChanged();
      if (backend is _RelayBackendAdapter && _current(revision, backend)) {
        await _rebuildPort();
      }
      if (_current(revision, backend)) {
        setState(() => _state = _state.copyWith(user: '', message: '已退出'));
      }
    } on Object {
      if (_current(revision, backend)) {
        setState(() => _state = _state.copyWith(message: '没退成，稍后再试'));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final int slot = SettingsPageId.remoteAccount.colorSlot;
    final hasServer = _state.serverUrl.isNotEmpty;
    return SettingsPageShell(
      title: '服务器与账号',
      child: SettingsPageBody(
        children: <Widget>[
          SettingsCard(
            title: '连接',
            rows: <Widget>[
              SettingsRow(
                rowKey: AutomationKeys.settingsRemoteAccountServer,
                icon: AppIcons.remoteHost,
                title: '服务器地址',
                subtitle: hasServer ? null : '填写与电脑端相同的地址',
                value: _state.serverUrl.isEmpty ? '未设置' : _state.serverUrl,
                monoValue: _state.serverUrl.isNotEmpty,
                onTap: _switching ? null : _saveServer,
                colorSlot: slot,
              ),
              SettingsInfoRow(
                label: '账号状态',
                value: _switching
                    ? '切换中'
                    : _state.user.isEmpty
                    ? '未登录'
                    : _state.user,
              ),
              if (_state.message.isNotEmpty)
                SettingsCaption(_state.message, live: true),
            ],
          ),
          SettingsCard(
            title: '登录与配对',
            rows: <Widget>[
              SettingsRow(
                rowKey: AutomationKeys.settingsRemoteAccountLogin,
                icon: AppIcons.logIn,
                title: '邮箱密码登录',
                onTap: _backend == null ? null : _loginPassword,
                colorSlot: slot,
              ),
              SettingsRow(
                icon: AppIcons.externalLink,
                title: '第三方登录',
                subtitle: '打开网页完成登录',
                onTap: _backend == null ? null : _loginOAuth,
                colorSlot: slot,
              ),
              if (_supportsPairing)
                SettingsRow(
                  rowKey: AutomationKeys.settingsRemoteAccountPair,
                  icon: AppIcons.scan,
                  title: '配对电脑',
                  subtitle: '粘贴电脑给出的配对串',
                  value: _state.pairCode.isEmpty ? null : _state.pairCode,
                  monoValue: _state.pairCode.isNotEmpty,
                  onTap: !_state.pairBusy && _backend != null ? _pair : null,
                  colorSlot: slot,
                ),
              SettingsRow(
                rowKey: AutomationKeys.settingsRemoteAccountLogout,
                icon: AppIcons.logOut,
                title: '登出',
                showChevron: false,
                onTap: _state.user.isEmpty ? null : _logout,
                colorSlot: slot,
              ),
            ],
          ),
          SettingsCard(
            title: '本机',
            rows: <Widget>[
              SettingsRow(
                rowKey: AutomationKeys.settingsRemoteAccountDeviceName,
                icon: AppIcons.smartphone,
                title: '本机设备名',
                subtitle: '电脑端看到的名称',
                value: _state.deviceName,
                onTap: _switching ? null : _saveDeviceName,
                colorSlot: slot,
              ),
            ],
          ),
        ],
      ),
    );
  }
}
