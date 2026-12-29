/// 邮箱账号编辑页（M5c-1 W4）。
///
/// 新增与编辑走同一个页面：[`accountId`] 为 null 即新增。页面上十一项
/// 输入位一行一个，各自有自动化键（见 [`AutomationKeys`]）；授权码走
/// [`MailAccountStore.password`]（Keystore），**界面永不回显**，已保存时
/// 只在输入位 hint 上写「已保存」。
///
/// 测试连接只验登录：调 [`MailConnectionProbe.check`]，不保存、不发信。
/// 失败按稳定码映射固定人话，**绝不显示 hint 或异常原文**（裁定十四后
/// 补充口径：mail_unreachable 的 hint 可能带原始异常文本）。
library;

import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';

import '../core/extensions/context_extension.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_token_colors.dart';
import '../core/theme/partner_typography.dart';
import '../devtest/automation_keys.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_confirm_dialog.dart';
import '../widgets/common/app_loading_state.dart';
import '../widgets/common/app_input.dart';
import '../widgets/common/app_segmented_control.dart';
import '../widgets/common/common_copy.dart';
import '../worker/phone/mail_accounts.dart';
import '../worker/phone/enough_mail_service.dart' show EnoughMailProbe;
import '../worker/phone/mail_service.dart' show MailConnectionProbe, MailToolFailure;
import '../worker/phone/phone_tool_support.dart';
import 'partner_page_scaffold.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
/// 测试连接失败时给用户看的那一句。
///
/// 只看 [`MailToolFailure.code`]：hint 在非认证关键词命中时会带原始异常
/// 文本（`_classifyMailFailure` 的既有行为），拼进界面就等于把内部异常
/// 原文回显给用户。
String mailProbeFailureWord(String code) {
  if (code == PhoneToolCodes.mailAuthFailed) return '授权码或登录名被拒';
  if (code == PhoneToolCodes.mailUnreachable) return '服务器在预算内没有应答';
  return '连不上这个邮箱';
}

class PartnerMailAccountPage extends StatefulWidget {
  const PartnerMailAccountPage({
    super.key,
    required this.store,
    this.accountId,
    this.probe = const EnoughMailProbe(),
  });

  final MailAccountStore store;

  /// null = 新增账号。
  final String? accountId;

  final MailConnectionProbe probe;

  @override
  State<PartnerMailAccountPage> createState() => _PartnerMailAccountPageState();
}

class _PartnerMailAccountPageState extends State<PartnerMailAccountPage> {
  final TextEditingController _email = TextEditingController();
  final TextEditingController _displayName = TextEditingController();
  final TextEditingController _userName = TextEditingController();
  final TextEditingController _incomingHost = TextEditingController();
  final TextEditingController _incomingPort = TextEditingController(
    text: '993',
  );
  final TextEditingController _outgoingHost = TextEditingController();
  final TextEditingController _outgoingPort = TextEditingController(
    text: '465',
  );
  final TextEditingController _sentFolder = TextEditingController();
  final TextEditingController _password = TextEditingController();

  late String? _activeAccountId = widget.accountId;
  bool _loading = true;
  bool _saving = false;
  bool _probing = false;
  bool _passwordSaved = false;
  String _incomingSecurity = 'ssl';
  String _outgoingSecurity = 'ssl';
  List<String> _aliases = const <String>[];
  String? _word;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _email.dispose();
    _displayName.dispose();
    _userName.dispose();
    _incomingHost.dispose();
    _incomingPort.dispose();
    _outgoingHost.dispose();
    _outgoingPort.dispose();
    _sentFolder.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final String? id = _activeAccountId;
    if (id == null) {
      if (mounted) setState(() => _loading = false);
      return;
    }
    MailAccountRecord? record;
    String? saved;
    try {
      record = await widget.store.byId(id);
      saved = await widget.store.password(id);
    } catch (_) {
      record = null;
      saved = null;
    }
    if (!mounted) return;
    if (record == null) {
      setState(() {
        _loading = false;
        _word = '这个账号读不到了';
      });
      return;
    }
    _email.text = record.email;
    _displayName.text = record.displayName;
    _userName.text = record.userName;
    _incomingHost.text = record.incomingHost;
    _incomingPort.text = '${record.incomingPort}';
    _outgoingHost.text = record.outgoingHost;
    _outgoingPort.text = '${record.outgoingPort}';
    _sentFolder.text = record.sentFolder ?? '';
    _incomingSecurity = record.incomingSecurity == 'starttls'
        ? 'starttls'
        : 'ssl';
    _outgoingSecurity = record.outgoingSecurity == 'starttls'
        ? 'starttls'
        : 'ssl';
    setState(() {
      _aliases = record!.aliases;
      _passwordSaved = saved != null && saved.isNotEmpty;
      _loading = false;
    });
  }

  MailAccountRecord? _draft() {
    final String email = _email.text.trim();
    if (email.isEmpty) return null;
    final int incomingPort = int.tryParse(_incomingPort.text.trim()) ?? 993;
    final int outgoingPort = int.tryParse(_outgoingPort.text.trim()) ?? 465;
    final String sent = _sentFolder.text.trim();
    return MailAccountRecord(
      accountId: _activeAccountId ?? const Uuid().v4(),
      email: email,
      displayName: _displayName.text.trim(),
      userName: _userName.text.trim(),
      incomingHost: _incomingHost.text.trim(),
      incomingPort: incomingPort,
      incomingSecurity: _incomingSecurity,
      outgoingHost: _outgoingHost.text.trim(),
      outgoingPort: outgoingPort,
      outgoingSecurity: _outgoingSecurity,
      aliases: _aliases,
      sentFolder: sent.isEmpty ? null : sent,
    );
  }

  Future<void> _probeConnection() async {
    if (_probing || _saving) return;
    final MailAccountRecord? record = _draft();
    if (record == null) {
      setState(() => _word = '先把邮箱地址填上');
      return;
    }
    String password = _password.text;
    if (password.isEmpty && _passwordSaved && _activeAccountId != null) {
      password = (await widget.store.password(_activeAccountId!)) ?? '';
    }
    if (password.isEmpty) {
      setState(() => _word = '先填授权码再测');
      return;
    }
    setState(() {
      _probing = true;
      _word = null;
    });
    String? word;
    try {
      await widget.probe.check(record, password);
      word = '登录成功';
    } on MailToolFailure catch (failure) {
      word = mailProbeFailureWord(failure.code);
    } catch (_) {
      word = '连不上这个邮箱';
    }
    if (!mounted) return;
    setState(() {
      _probing = false;
      _word = word;
    });
  }

  Future<void> _save() async {
    if (_saving || _probing) return;
    final MailAccountRecord? record = _draft();
    if (record == null) {
      setState(() => _word = '没保存上：邮箱地址要填');
      return;
    }
    if (record.incomingHost.isEmpty || record.outgoingHost.isEmpty) {
      setState(() => _word = '没保存上：收信与发信服务器都要填');
      return;
    }
    setState(() {
      _saving = true;
      _word = null;
    });
    String? word;
    try {
      await widget.store.save(
        record,
        password: _password.text.isEmpty ? null : _password.text,
      );
      word = '已保存';
    } catch (_) {
      word = '没保存上';
    }
    if (!mounted) return;
    setState(() {
      _saving = false;
      _word = word;
    });
  }

  Future<void> _delete() async {
    final String? id = _activeAccountId;
    if (id == null) return;
    final String email = _email.text.trim();
    final bool? confirmed = await AppConfirmDialog.show(
      context,
      title: '删除这个账号？',
      content: '$email 的授权码也会一起删掉',
      confirmLabel: CommonCopy.delete,
      cancelLabel: CommonCopy.cancel,
      destructive: true,
      irreversible: true,
    );
    if (confirmed != true) return;
    bool deleted = false;
    String? word;
    try {
      await widget.store.remove(id);
      deleted = true;
      word = '已删除';
    } catch (_) {
      word = '没删掉';
    }
    if (!mounted) return;
    if (deleted) {
      _email.clear();
      _displayName.clear();
      _userName.clear();
      _incomingHost.clear();
      _incomingPort.text = '993';
      _outgoingHost.clear();
      _outgoingPort.text = '465';
      _sentFolder.clear();
      _password.clear();
      setState(() {
        _activeAccountId = null;
        _passwordSaved = false;
        _incomingSecurity = 'ssl';
        _outgoingSecurity = 'ssl';
        _aliases = const <String>[];
        _word = word;
      });
      return;
    }
    setState(() => _word = word);
  }

  @override
  Widget build(BuildContext context) {
    return PartnerPageScaffold(
      pageKey: AutomationKeys.partnerMailAccountPage,
      title: '邮箱账号',
      body: _loading
          ? const Center(child: AppLoadingState(message: '正在读账号'))
          : _buildForm(),
    );
  }

  Widget _buildForm() {
    final PartnerTokenColors tokens = context.tokenColors;
    final TextStyle labelStyle = TextStyle(
      fontSize: PartnerTypography.caption,
      color: tokens.textTertiary,
    );
    // 十一项输入加两个分段控制器，首屏放不下提交行；提交行吸底（见 build
    // 底部那条），列表末尾只需一层呼吸间距。本页是 push 出来的整屏路由，
    // 底栏不在这一屏上。
    return Column(
      children: <Widget>[
        Expanded(
          child: ListView(
            padding: const EdgeInsets.only(bottom: AppSpacing.lg),
            children: <Widget>[
              AppInput(
                key: AutomationKeys.partnerMailFieldEmail,
                controller: _email,
                label: '邮箱地址',
                keyboardType: TextInputType.emailAddress,
                isRequired: true,
                enabled: !_saving,
              ),
              const SizedBox(height: AppSpacing.md),
              AppInput(
                key: AutomationKeys.partnerMailFieldDisplayName,
                controller: _displayName,
                label: '显示名',
                enabled: !_saving,
              ),
              const SizedBox(height: AppSpacing.md),
              AppInput(
                key: AutomationKeys.partnerMailFieldUserName,
                controller: _userName,
                label: '登录名',
                hint: '不填就用邮箱地址',
                enabled: !_saving,
              ),
              const SizedBox(height: AppSpacing.md),
              AppInput(
                key: AutomationKeys.partnerMailFieldIncomingHost,
                controller: _incomingHost,
                label: '收信服务器',
                isRequired: true,
                enabled: !_saving,
              ),
              const SizedBox(height: AppSpacing.md),
              AppInput(
                key: AutomationKeys.partnerMailFieldIncomingPort,
                controller: _incomingPort,
                label: '收信端口',
                keyboardType: TextInputType.number,
                enabled: !_saving,
              ),
              const SizedBox(height: AppSpacing.md),
              Text('收信连接方式', style: labelStyle),
              AppSegmentedControl.singleValue<String>(
                key: AutomationKeys.partnerMailFieldIncomingSecurity,
                segments: const <SegmentItem<String>>[
                  SegmentItem<String>(value: 'ssl', label: 'SSL'),
                  SegmentItem<String>(value: 'starttls', label: 'STARTTLS'),
                ],
                selectedValue: _incomingSecurity,
                onValueChanged: (String value) =>
                    setState(() => _incomingSecurity = value),
                placement: SegmentedPlacement.formField,
              ),
              const SizedBox(height: AppSpacing.md),
              AppInput(
                key: AutomationKeys.partnerMailFieldOutgoingHost,
                controller: _outgoingHost,
                label: '发信服务器',
                isRequired: true,
                enabled: !_saving,
              ),
              const SizedBox(height: AppSpacing.md),
              AppInput(
                key: AutomationKeys.partnerMailFieldOutgoingPort,
                controller: _outgoingPort,
                label: '发信端口',
                keyboardType: TextInputType.number,
                enabled: !_saving,
              ),
              const SizedBox(height: AppSpacing.md),
              Text('发信连接方式', style: labelStyle),
              AppSegmentedControl.singleValue<String>(
                key: AutomationKeys.partnerMailFieldOutgoingSecurity,
                segments: const <SegmentItem<String>>[
                  SegmentItem<String>(value: 'ssl', label: 'SSL'),
                  SegmentItem<String>(value: 'starttls', label: 'STARTTLS'),
                ],
                selectedValue: _outgoingSecurity,
                onValueChanged: (String value) =>
                    setState(() => _outgoingSecurity = value),
                placement: SegmentedPlacement.formField,
              ),
              const SizedBox(height: AppSpacing.md),
              AppInput(
                key: AutomationKeys.partnerMailFieldSentFolder,
                controller: _sentFolder,
                label: '已发送文件夹',
                hint: '不填就按服务器默认',
                enabled: !_saving,
              ),
              const SizedBox(height: AppSpacing.md),
              AppInput(
                key: AutomationKeys.partnerMailFieldPassword,
                controller: _password,
                label: '授权码',
                hint: _passwordSaved ? '已保存' : null,
                obscureText: true,
                enabled: !_saving,
              ),
              if (_activeAccountId != null) ...<Widget>[
                const SizedBox(height: AppSpacing.lg),
                Divider(
                  height: AppSpacing.hairline,
                  thickness: AppSpacing.hairline,
                  color: tokens.dividerLine,
                ),
                const SizedBox(height: AppSpacing.lg),
                AppButton(
                  key: AutomationKeys.partnerMailAccountDelete,
                  label: CommonCopy.delete,
                  variant: AppButtonVariant.neutralText,
                  iconData: AppIcons.delete,
                  onPressed: _probing || _saving ? null : _delete,
                ),
              ],
            ],
          ),
        ),
        // 提交行吸底：填完发信端口不用再往下翻找保存入口。
        Container(
          decoration: BoxDecoration(
            color: tokens.surfaceBase,
            border: Border(
              top: BorderSide(
                color: tokens.dividerLine,
                width: AppSpacing.hairline,
              ),
            ),
          ),
          padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              if (_word != null) ...<Widget>[
                Padding(
                  padding: const EdgeInsets.only(bottom: AppSpacing.sm),
                  child: Text(
                    _word!,
                    style: TextStyle(
                      fontSize: PartnerTypography.bodySmall,
                      color: tokens.textSecondary,
                    ),
                  ),
                ),
              ],
              Row(
            children: <Widget>[
              AppButton(
                key: AutomationKeys.partnerMailProbe,
                label: _probing ? '正在连' : '测试连接',
                variant: AppButtonVariant.secondary,
                onPressed: _probing || _saving ? null : _probeConnection,
              ),
              const SizedBox(width: AppSpacing.md),
              Expanded(
                child: AppButton(
                  key: AutomationKeys.partnerMailSave,
                  label: _saving ? '正在保存' : CommonCopy.save,
                  width: AppButtonWidth.fill,
                  onPressed: _probing || _saving ? null : _save,
                ),
              ),
            ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}
