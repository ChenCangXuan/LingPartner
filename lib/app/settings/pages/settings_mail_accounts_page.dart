/// 邮箱账号（设置 → 本机能力 → 邮箱账号；契约 `08` §8.8 邮箱组）。
///
/// ## 这一页要回答什么
///
/// 有哪些收发信账号、怎么改、发信前要不要逐封问、已确认的收件人有哪些。
/// 四行全是真数据：账号列表读账号库，编辑复用既有整页表单与真探针，
/// 已确认收件人走既有子页，「逐封确认」写的是真实应用偏好（默认关）。
///
/// ## 不重复造表单
///
/// 新增/编辑直接 push 既有 [PartnerMailAccountPage]（十一项输入 + 真探针
/// + 保存/删除全在里面），本页只负责列表与入口。删掉本页的表单就等于
/// 第二份实现，迟早两边走样。
library;

import 'package:flutter/material.dart';

import '../../../devtest/automation_keys.dart';
import '../../../worker/phone/app_config_tools.dart';
import '../../../worker/phone/mail_accounts.dart';
import '../../../worker/phone/enough_mail_service.dart' show EnoughMailProbe;
import '../../../worker/phone/mail_service.dart' show MailConnectionProbe;
import '../../../worker/phone/phone_worker_assembly.dart';
import '../../partner_mail_account_page.dart';
import '../../partner_mail_confirmed_page.dart';
import '../settings_page_shell.dart';
import '../settings_rows.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 邮箱账号总览。
class SettingsMailAccountsPage extends StatefulWidget {
  const SettingsMailAccountsPage({
    super.key,
    this.store,
    this.configStore,
    this.probe = const EnoughMailProbe(),
  });

  /// 账号库（不传回落运行时里的生产库）。
  final MailAccountStore? store;

  /// 应用偏好库（不传回落运行时里的生产库）。
  final AppConfigStore? configStore;

  /// 连接探针（测试注入假探针）。
  final MailConnectionProbe probe;

  @override
  State<SettingsMailAccountsPage> createState() =>
      _SettingsMailAccountsPageState();
}

class _SettingsMailAccountsPageState extends State<SettingsMailAccountsPage> {
  List<MailAccountRecord> _accounts = const <MailAccountRecord>[];
  String? _defaultId;
  bool _confirmEach = false;
  bool _loaded = false;
  bool _busy = false;

  MailAccountStore? get _store =>
      widget.store ?? PhoneWorkerRuntime.current?.accounts;

  AppConfigStore? get _config =>
      widget.configStore ?? PhoneWorkerRuntime.current?.config;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    final MailAccountStore? store = _store;
    final AppConfigStore? config = _config;
    if (store == null || config == null) {
      if (!mounted) return;
      setState(() => _loaded = true);
      return;
    }
    List<MailAccountRecord> accounts = const <MailAccountRecord>[];
    String? defaultId;
    bool confirmEach = false;
    try {
      accounts = await store.list();
      defaultId = (await store.defaultAccount())?.accountId;
      // 未写过就是契约里的默认值 false（`AppConfigKeys` 的 defaultValue）。
      confirmEach =
          (await config.read(AppConfigKeys.mailSendConfirmEach)) == true;
    } catch (_) {
      // 读失败保持空列表 + 默认值，页面不崩。
    }
    if (!mounted) return;
    setState(() {
      _accounts = accounts;
      _defaultId = defaultId;
      _confirmEach = confirmEach;
      _loaded = true;
    });
  }

  Future<void> _openAccount(String? accountId) async {
    final MailAccountStore? store = _store;
    if (store == null || _busy) return;
    setState(() => _busy = true);
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PartnerMailAccountPage(
          store: store,
          accountId: accountId,
          probe: widget.probe,
        ),
      ),
    );
    if (!mounted) return;
    setState(() => _busy = false);
    await _load();
  }

  Future<void> _openConfirmed() async {
    final MailAccountStore? store = _store;
    if (store == null) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PartnerMailConfirmedPage(mailStore: store),
      ),
    );
    if (!mounted) return;
    await _load();
  }

  Future<void> _setConfirmEach(bool value) async {
    final AppConfigStore? config = _config;
    if (config == null) return;
    setState(() => _confirmEach = value);
    try {
      await config.write(
        AppConfigKeys.mailSendConfirmEach,
        value,
        reason: 'settings.mailAccounts.confirmEach',
      );
    } catch (_) {
      if (!mounted) return;
      setState(() => _confirmEach = !value);
    }
  }

  @override
  Widget build(BuildContext context) {
    final MailAccountStore? store = _store;
    final AppConfigStore? config = _config;
    final bool ready = store != null && config != null && _loaded;
    return SettingsPageShell(
      title: '邮箱账号',
      child: SettingsPageBody(
        children: <Widget>[
          SettingsCard(
            title: '账号',
            footnote: ready ? null : '手机上的邮箱功能还没准备好，先回设置看看电脑连接。',
            rows: <Widget>[
              for (final MailAccountRecord account in _accounts)
                SettingsRow(
                  icon: AppIcons.mail,
                  title: account.email.isEmpty
                      ? account.accountId
                      : account.email,
                  subtitle: _protocolLine(account),
                  value: account.accountId == _defaultId ? '默认' : null,
                  valueColor: account.accountId == _defaultId
                      ? SettingsTone.ok(context)
                      : null,
                  onTap: () => _openAccount(account.accountId),
                  rowKey: ValueKey<String>(
                    AutomationKeys.partnerMailAccountRowPrefix +
                        account.accountId,
                  ),
                ),
              if (ready && _accounts.isEmpty)
                SettingsRow(
                  icon: AppIcons.mail,
                  title: '还没有账号',
                  subtitle: '加一个才能真正收发信',
                  onTap: null,
                ),
              SettingsRow(
                icon: AppIcons.add,
                title: '新增账号',
                subtitle: '邮箱、密码、服务器一次填完',
                onTap: store == null ? null : () => _openAccount(null),
                rowKey: AutomationKeys.partnerMailAccountAdd,
              ),
            ],
          ),
          SettingsCard(
            title: '发信确认',
            rows: <Widget>[
              SettingsSwitchRow(
                key: AutomationKeys.partnerMailConfirmEach,
                icon: AppIcons.userCheck,
                title: '每封信都先问我',
                subtitle: '关掉时，确认过的地址直接发',
                value: _confirmEach,
                onChanged: config == null ? null : _setConfirmEach,
              ),
              SettingsRow(
                icon: AppIcons.users,
                title: '已确认的收件人',
                subtitle: '确认过一次就不再问',
                onTap: store == null ? null : _openConfirmed,
                rowKey: AutomationKeys.settingsMailAccountsOpenConfirmed,
              ),
            ],
          ),
        ],
      ),
    );
  }

  /// 收件/发件的服务器一行说明；缺项写「未填」，不画空白。
  String _protocolLine(MailAccountRecord account) {
    final String incoming = account.incomingHost.isEmpty
        ? '未填'
        : account.incomingHost;
    final String outgoing = account.outgoingHost.isEmpty
        ? '未填'
        : account.outgoingHost;
    return '收件 $incoming · 发件 $outgoing';
  }
}
