/// 已确认收件人子页（M5c-1 W4）。
///
/// 「发信时问过你、你确认过的地址」的增删入口。数据源是
/// [`PersistentMailRecipientGate`]（`phone.mail.confirmed.` 前缀），
/// 页面**自建一份**而不给 `PhoneWorkerRuntime` 加字段：两份实例共用同一个
/// SharedPreferences 与前缀，不产生第二真源。
///
/// 写入一律**整体覆盖**（先读后写）：`setConfirmed` 的语义就是覆盖，
/// 页面只负责把「新集合」算出来。
library;

import 'package:flutter/material.dart';

import '../core/extensions/context_extension.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_token_colors.dart';
import '../core/theme/partner_typography.dart';
import '../devtest/automation_keys.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_confirm_dialog.dart';
import '../widgets/common/app_empty_state.dart';
import '../widgets/common/app_input.dart';
import '../widgets/common/app_loading_state.dart';
import '../widgets/common/app_segmented_control.dart';
import '../worker/phone/mail_accounts.dart';
import '../worker/phone/phone_worker_assembly.dart';
import 'partner_page_scaffold.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
class PartnerMailConfirmedPage extends StatefulWidget {
  const PartnerMailConfirmedPage({
    super.key,
    this.gate,
    this.mailStore,
    this.accountId,
  });

  final PersistentMailRecipientGate? gate;
  final MailAccountStore? mailStore;

  /// 指定账号；null 时按「单账号取默认、多账号让用户选」处理。
  final String? accountId;

  @override
  State<PartnerMailConfirmedPage> createState() =>
      _PartnerMailConfirmedPageState();
}

class _PartnerMailConfirmedPageState extends State<PartnerMailConfirmedPage> {
  late final PersistentMailRecipientGate _gate =
      widget.gate ?? PersistentMailRecipientGate();
  late final MailAccountStore? _store =
      widget.mailStore ?? PhoneWorkerRuntime.current?.accounts;

  final TextEditingController _input = TextEditingController();

  List<MailAccountRecord> _accounts = const <MailAccountRecord>[];
  String? _accountId;
  Set<String> _confirmed = <String>{};
  bool _loading = true;
  bool _busy = false;
  String? _word;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final MailAccountStore? store = _store;
    List<MailAccountRecord> accounts = const <MailAccountRecord>[];
    if (store != null) {
      try {
        accounts = await store.list();
      } catch (_) {
        accounts = const <MailAccountRecord>[];
      }
    }
    String? accountId = widget.accountId;
    if (accountId == null) {
      accountId = accounts.isEmpty ? null : accounts.first.accountId;
      if (store != null && accounts.isNotEmpty) {
        try {
          final MailAccountRecord? def = await store.defaultAccount();
          if (def != null) accountId = def.accountId;
        } catch (_) {
          // 默认账号读不到就用列表第一个，不编造账号。
        }
      }
    }
    Set<String> confirmed = <String>{};
    if (accountId != null) {
      try {
        confirmed = await _gate.confirmed(accountId);
      } catch (_) {
        confirmed = <String>{};
      }
    }
    if (!mounted) return;
    setState(() {
      _accounts = accounts;
      _accountId = accountId;
      _confirmed = confirmed;
      _loading = false;
    });
  }

  Future<void> _selectAccount(String accountId) async {
    if (accountId == _accountId) return;
    Set<String> confirmed = <String>{};
    try {
      confirmed = await _gate.confirmed(accountId);
    } catch (_) {
      confirmed = <String>{};
    }
    if (!mounted) return;
    setState(() {
      _accountId = accountId;
      _confirmed = confirmed;
    });
  }

  Future<void> _add() async {
    final String? accountId = _accountId;
    final String address = _input.text.trim();
    if (accountId == null) return;
    if (address.isEmpty) {
      setState(() => _word = '先填一个地址');
      return;
    }
    setState(() {
      _busy = true;
      _word = null;
    });
    String? word;
    try {
      final Set<String> current = await _gate.confirmed(accountId);
      await _gate.setConfirmed(accountId, <String>{...current, address});
      final Set<String> next = await _gate.confirmed(accountId);
      if (!mounted) return;
      setState(() {
        _confirmed = next;
        _input.clear();
        word = '已加入';
      });
    } catch (_) {
      word = '没加上';
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _word = word;
    });
  }

  Future<void> _remove(String address) async {
    final String? accountId = _accountId;
    if (accountId == null) return;
    final bool? confirmed = await AppConfirmDialog.show(
      context,
      title: '不再自动确认这个地址？',
      content: address,
    );
    if (confirmed != true) return;
    String? word;
    try {
      await _gate.forgetConfirmed(accountId, address);
      final Set<String> next = await _gate.confirmed(accountId);
      if (!mounted) return;
      setState(() {
        _confirmed = next;
        word = '已删掉';
      });
    } catch (_) {
      word = '没删掉';
    }
    if (!mounted) return;
    setState(() {
      _busy = false;
      _word = word;
    });
  }

  @override
  Widget build(BuildContext context) {
    return PartnerPageScaffold(
      pageKey: AutomationKeys.partnerMailConfirmedPage,
      title: '已确认收件人',
      body: _loading
          ? const Center(child: AppLoadingState(message: '正在读已确认的地址'))
          : _buildBody(),
    );
  }

  Widget _buildBody() {
    final PartnerTokenColors tokens = context.tokenColors;
    final List<String> addresses = _confirmed.toList()..sort();
    return ListView(
      padding: const EdgeInsets.only(bottom: AppSpacing.lg),
      children: <Widget>[
        if (_accounts.length > 1)
          AppSegmentedControl.singleValue<String>(
            segments: <SegmentItem<String>>[
              for (final MailAccountRecord account in _accounts)
                SegmentItem<String>(
                  value: account.accountId,
                  label: account.email,
                ),
            ],
            selectedValue: _accountId,
            onValueChanged: _selectAccount,
            placement: SegmentedPlacement.pageToolbar,
          ),
        if (_accountId == null)
          const AppEmptyState(
            compact: true,
            title: '还没有账号',
            description: '先加一个邮箱账号，再谈自动确认。',
          )
        else ...<Widget>[
          if (addresses.isEmpty)
            const AppEmptyState(
              compact: true,
              title: '还没有已确认的地址',
              description: '发信时问过你、你确认过的地址会列在这里。',
            )
          else
            Column(
              key: AutomationKeys.partnerMailConfirmedList,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                for (final String address in addresses)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      vertical: AppSpacing.sm,
                    ),
                    child: Row(
                      children: <Widget>[
                        Expanded(
                          child: Text(
                            address,
                            style: TextStyle(
                              fontSize: PartnerTypography.bodyMedium,
                              color: tokens.textPrimary,
                            ),
                          ),
                        ),
                        AppButton(
                          label: '删掉',
                          variant: AppButtonVariant.text,
                          size: AppButtonSize.small,
                          onPressed: _busy ? null : () => _remove(address),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          const SizedBox(height: AppSpacing.md),
          AppInput(
            key: AutomationKeys.partnerMailConfirmedInput,
            controller: _input,
            label: '邮箱地址',
            keyboardType: TextInputType.emailAddress,
            enabled: !_busy,
          ),
          const SizedBox(height: AppSpacing.md),
          AppButton(
            key: AutomationKeys.partnerMailConfirmedAdd,
            label: '加入',
            iconData: AppIcons.add,
            onPressed: _busy ? null : _add,
          ),
        ],
        if (_word != null) ...<Widget>[
          const SizedBox(height: AppSpacing.md),
          Text(
            _word!,
            style: TextStyle(
              fontSize: PartnerTypography.bodySmall,
              color: tokens.textSecondary,
            ),
          ),
        ],
      ],
    );
  }
}
