import 'package:dsh_remote/dsh_remote.dart'
    show OAuthProvider, RemoteConnectException, RemoteLogin;
import 'package:flutter/material.dart';

import '../core/extensions/context_extension.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/app_spacing.dart';
import '../remote/partner_link/qr_code_view.dart';
import '../widgets/common/app_dialog_actions.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_center_dialog.dart';
import '../widgets/common/app_overflow_menu.dart';
import '../widgets/common/app_loading_state.dart';
import '../widgets/common/app_segmented_control.dart';
import 'desktop_account.dart';
import 'companion/desktop_dsh_host.dart';
import 'desktop_preference_widgets.dart';

/// Account login and the subsequent device approval are separate operations.
final class DesktopAccountForm extends StatefulWidget {
  const DesktopAccountForm({
    super.key,
    required this.account,
    required this.onSignedIn,
    this.builder,
    this.serverHint='只在电脑填写自建服务地址。配对时手机自动取得外出连接设置。',
  });
  final DesktopAccountLogin account;
  final String serverHint;

  static Widget pairingDialog(
    Widget body,
    Widget actions, {
    VoidCallback? back,
  }) => AppCenterDialog(
    onBack: back,
    title: '使用自建服务账号',
    formWidth: true,
    maxHeightFraction: AppCenterDialog.heightTall,
    actions: actions,
    child: body,
  );
  final VoidCallback onSignedIn;

  /// 弹窗可把操作区放到固定底栏，表单本身仍可单独使用。
  final Widget Function(Widget content, Widget actions)? builder;

  @override
  State<DesktopAccountForm> createState() => _DesktopAccountFormState();
}

class _DesktopAccountFormState extends State<DesktopAccountForm> {
  final _server = TextEditingController();
  final _email = TextEditingController();
  final _password = TextEditingController();
  final _serverFocus = FocusNode();
  final _emailFocus = FocusNode();
  final _passwordFocus = FocusNode();
  RemoteLogin? _login;
  bool _busy = false;
  bool _loading = true;
  bool _editingServer = false;
  List<OAuthProvider> _providers = const [];
  int _attempt = 0;
  bool _usePassword = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final server = await widget.account.server();
      if (!mounted) return;
      _server.text = server;
      setState(() {
        _loading = false;
        _editingServer = DesktopAccount.parseServer(server) == null;
      });
      if (!_editingServer) await _signIn();
    } on Object {
      if (mounted) {
        setState(() {
          _loading = false;
          _editingServer = true;
          _error = '无法读取这台电脑保存的登录信息。';
        });
      }
    }
  }

  @override
  void dispose() {
    _attempt++;
    _login?.cancel();
    _serverFocus.dispose();
    _emailFocus.dispose();
    _passwordFocus.dispose();
    _server.dispose();
    _email.dispose();
    _password.dispose();
    super.dispose();
  }

  void _cancelQr() {
    _attempt++;
    _login?.cancel();
    _login = null;
    _busy = false;
  }

  Future<void> _signIn({String? providerId}) async {
    if (_busy) return;
    final uri = DesktopAccount.parseServer(_server.text);
    if (uri == null) {
      _serverFocus.requestFocus();
      setState(() => _error = '请输入 HTTPS 服务地址，只填写域名和端口。');
      return;
    }
    if (_usePassword &&
        (_email.text.trim().isEmpty || _password.text.isEmpty)) {
      (_email.text.trim().isEmpty ? _emailFocus : _passwordFocus)
          .requestFocus();
      setState(() => _error = '请填写邮箱和密码。');
      return;
    }
    final attempt = ++_attempt;
    setState(() {
      _editingServer = false;
      _busy = true;
      _error = null;
    });
    try {
      if (_usePassword) {
        final request = widget.account.signIn(
          uri,
          _email.text.trim(),
          _password.text,
        );
        _password.clear();
        await request;
      } else {
        if (providerId == null) {
          final options = await widget.account.loginProviders(uri);
          if (!mounted || attempt != _attempt) return;
          if (options.isEmpty) {
            setState(() {
              _usePassword = true;
              _error = '此服务未开启扫码登录，请使用邮箱登录。';
            });
            return;
          }
          _providers = options;
        }
        final login = await widget.account.startLogin(
          uri,
          providerId: providerId ?? _providers.first.id,
        );
        if (!mounted || attempt != _attempt) {
          login.cancel();
          await login.result;
          return;
        }
        setState(() => _login = login);
        await widget.account.finishLogin(uri, login);
      }
      // Opening a QR invitation must not disconnect an existing host.
      if (widget.account is! DesktopPartnerHostLogin) {
        await disconnectDesktopDshHost();
      }
      if (mounted) widget.onSignedIn();
    } on Object catch (error) {
      if (attempt != _attempt) return;
      if (error is RemoteConnectException && error.code == 'LOGIN_CANCELLED') {
        return;
      }
      if (mounted) {
        setState(
          () => _error = _usePassword
              ? '登录未完成，请核对服务地址和账号。'
              : '扫码登录未完成。如果服务不支持扫码，请使用邮箱登录。',
        );
      }
    } finally {
      if (mounted && attempt == _attempt) {
        setState(() {
          _login = null;
          _busy = false;
        });
      }
    }
  }

  void _switchLogin(bool usePassword) {
    if ((_busy && _usePassword) || _usePassword == usePassword) return;
    _cancelQr();
    setState(() {
      _password.clear();
      _usePassword = usePassword;
      _error = null;
    });
    if (!usePassword && !_editingServer) _signIn();
  }

  Widget _provider(RemoteLogin login) {
    final name =
        _providers
            .where((p) => p.id == login.providerId)
            .firstOrNull
            ?.displayName ??
        login.providerId;
    final method = '通过$name登录';
    if (_providers.length < 2) return Text(method, textAlign: TextAlign.center);
    return Center(
      child: AppOverflowMenu(
        tooltip: '选择登录方式',
        items: [
          for (final provider in _providers)
            AppOverflowMenuItem(
              label: provider.displayName,
              selected: provider.id == login.providerId,
              onTap: () {
                if (provider.id == login.providerId || !mounted) return;
                _cancelQr();
                _signIn(providerId: provider.id);
              },
            ),
        ],
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.md,
            vertical: AppSpacing.sm,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  method,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: AppSpacing.xs),
              const Icon(AppIcons.chevronDown, size: 16),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final login = _login;
    if (_loading) {
      const waiting = AppLoadingState(message: '正在读取账号服务…');
      return widget.builder?.call(waiting, const SizedBox.shrink()) ?? waiting;
    }
    final colors = context.tokenColors;
    final canChange = !_busy || !_usePassword;
    final secondary = context.textTheme.bodySmall?.copyWith(
      color: colors.textSecondary,
    );
    final body = ConstrainedBox(
      constraints: BoxConstraints(
        minHeight:
            widget.builder != null &&
                MediaQuery.sizeOf(context).height >= 660 &&
                !_editingServer
            ? 342
            : 0,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Align(
            alignment: Alignment.center,
            child: AppSegmentedControl.singleValue<bool>(
              placement: SegmentedPlacement.topBarCenter,
              segments: const [
                SegmentItem(value: false, label: '扫码登录'),
                SegmentItem(value: true, label: '邮箱登录'),
              ],
              selectedValue: _usePassword,
              onValueChanged: _switchLogin,
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
          if (_editingServer) ...[
            Text(widget.serverHint,style:secondary),
            const SizedBox(height: AppSpacing.md),
            DesktopPreferenceField(
              label: '账号服务地址',
              hint: 'https://',
              icon: AppIcons.globe,
              controller: _server,
              focusNode: _serverFocus,
              enabled: !_busy,
              keyboardType: TextInputType.url,
              action: _usePassword
                  ? TextInputAction.next
                  : TextInputAction.done,
              onSubmitted: _usePassword ? null : (_) => _signIn(),
            ),
          ],
          if (_usePassword) ...[
            if (_editingServer)
              const SizedBox(height: AppSpacing.md)
            else ...[
              Text('使用手机灵伙伴的账号登录，下一步配对这台电脑。', style: secondary),
              const SizedBox(height: AppSpacing.lg),
            ],
            DesktopPreferenceField(
              label: '邮箱',
              hint: '手机上使用的邮箱',
              icon: AppIcons.mail,
              controller: _email,
              focusNode: _emailFocus,
              enabled: !_busy,
              keyboardType: TextInputType.emailAddress,
              action: TextInputAction.next,
            ),
            const SizedBox(height: AppSpacing.md),
            DesktopPreferenceField(
              label: '账号密码',
              hint: '灵伙伴账号的密码',
              icon: AppIcons.lock,
              controller: _password,
              focusNode: _passwordFocus,
              enabled: !_busy,
              obscureText: true,
              keyboardType: TextInputType.visiblePassword,
              onSubmitted: (_) => _signIn(),
            ),
          ] else if (login != null) ...[
            Center(
              child: PartnerQrCodeView(
                data: login.loginUrl.toString(),
                size: 196,
              ),
            ),
            _provider(login),
            const Text('用手机相机扫码，登录手机端使用的账号。', textAlign: TextAlign.center),
            const SizedBox(height: AppSpacing.xs),
            Text(
              '下一步，在同一局域网内用灵伙伴扫码配对。',
              textAlign: TextAlign.center,
              style: secondary,
            ),
          ] else if (_busy)
            const AppLoadingState(message: '正在获取登录二维码…'),
        ],
      ),
    );
    final actions = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_error case final error?) ...[
          DesktopPreferenceNotice(error, error: true),
          const SizedBox(height: AppSpacing.md),
        ],
        Row(
          children: [
            if (!_editingServer)
              Expanded(
                child: Row(
                  children: [
                    Flexible(
                      child: Text(
                        DesktopAccount.parseServer(_server.text)?.authority ??
                            '',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: secondary,
                      ),
                    ),
                    AppButton(
                      label: '更换服务',
                      variant: AppButtonVariant.neutralText,
                      onPressed: !canChange
                          ? null
                          : () {
                              _cancelQr();
                              setState(() {
                                _editingServer = true;
                                _error = null;
                                _password.clear();
                                _providers = const [];
                              });
                            },
                    ),
                  ],
                ),
              )
            else
              const Spacer(),
            if (_usePassword || !_busy)
              Flexible(
                child: AppDialogActions(
                  confirmLabel: _usePassword
                      ? '登录'
                      : _editingServer
                      ? '获取登录二维码'
                      : '重新获取',
                  confirmLoading: _busy,
                  confirmLoadingLabel: '正在登录…',
                  onConfirm: _busy ? null : _signIn,
                ),
              ),
          ],
        ),
      ],
    );
    return widget.builder?.call(body, actions) ??
        Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            body,
            const SizedBox(height: AppSpacing.lg),
            actions,
          ],
        );
  }
}
