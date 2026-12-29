/// Windows 端配对入口。只显示真实邀请与当面码，不自动同意。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../core/extensions/context_extension.dart';
import '../core/theme/app_icon_size.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_theme.dart';
import '../core/theme/partner_typography.dart';
import '../remote/partner_link/partner_link_base.dart';
import '../remote/partner_link/partner_link_service.dart';
import '../remote/partner_link/qr_code_view.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/partner_connection_guide.dart';
import '../widgets/common/app_center_dialog.dart';
import '../widgets/common/app_choice_field.dart';
import '../widgets/common/app_confirm_dialog.dart';
import '../widgets/common/app_dialog_actions.dart';
import '../widgets/common/app_loading_state.dart';
import '../widgets/common/app_toast.dart';
import '../widgets/common/partner_surface.dart';
import 'desktop_account.dart';
import 'storage_root.dart' show DesktopChannel;
import 'companion/desktop_results.dart';
import 'desktop_account_form.dart';
import 'desktop_preference_widgets.dart';
import 'local_rpc.dart' show RpcValues;
import 'windows_launch.dart'
    show PartnerLinkControlConnection, DesktopNotesConnection, desktopChannel;

part 'desktop_pair_invitation.dart';

/// 打开桌面配对窗口。关闭窗口时若仍在等待配对，会取消本次监听。
final class DesktopPartnerLinkSheet {
  DesktopPartnerLinkSheet._();

  static Future<void> show(
    BuildContext context, {
    required PartnerLinkControlConnection connection,
    bool allowAccountChanges = true,
  }) => AppCenterDialog.showBuilder<void>(
    context,
    builder: (BuildContext _) => _DesktopPairingDialog(
      connection: connection,
      allowAccountChanges: allowAccountChanges,
    ),
  );
}

enum _DesktopPairPhase {
  loading,
  account,
  unavailable,
  idle,
  waitingPhone,
  manual,
  submitting,
  cancelling,
  failed,
}

class _DesktopPairingDialog extends StatefulWidget {
  const _DesktopPairingDialog({
    required this.connection,
    required this.allowAccountChanges,
  });
  final bool allowAccountChanges;

  final PartnerLinkControlConnection connection;

  @override
  State<_DesktopPairingDialog> createState() => _DesktopPairingDialogState();
}

class _DesktopPairingDialogState extends State<_DesktopPairingDialog> {
  _DesktopPairPhase _phase = _DesktopPairPhase.loading;
  String? _code;
  bool _rejected = false;
  String? _sas;
  String? _error;
  String? _linkedFingerprint;
  bool _linked = false;
  bool _workAvailable = false;
  bool _nearby = false;
  bool _hasTravel = false;
  bool _workExcluded = false;
  bool _ownerPairing = false;
  final _picked = {PartnerLinkScope.work};
  Set<PartnerLinkScope> _shownScopes = const {};

  void _resetChoices() {
    _picked
      ..clear()
      ..addAll(
        _ownerPairing ? PartnerLinkScopes.all : PartnerLinkScopes.workOnly,
      );
    _shownScopes = const {};
  }

  List<String> _networks = const [];
  int _network = 0;
  late final _account = DesktopAccount.device(desktopChannel.name);
  late final _login = DesktopPartnerHostLogin(_account);
  bool _closing = false;
  bool _switchingAccount = false;
  bool _revoking = false;
  bool _commitStarted = false;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_refreshStatus());
  }

  @override
  void dispose() {
    _close();
    super.dispose();
  }

  void _close() {
    if (_closing) {
      return;
    }
    _closing = true;
    _generation++;
    if (!_commitStarted && _phase != _DesktopPairPhase.cancelling) {
      unawaited(_safeCancel());
    }
  }

  Future<void> _safeCancel() async {
    try {
      await widget.connection.partnerLinkControl('cancel');
    } on Object {
      // 窗口关闭时的清理失败不覆盖用户已看到的结果。
    }
  }

  Future<void> _refreshStatus({bool afterConfirm = false}) async {
    final int gen = ++_generation;
    setState(() {
      _phase = _DesktopPairPhase.loading;
      _resetChoices();
      _error = null;
      _rejected = false;
    });
    try {
      final RpcValues result = await widget.connection.partnerLinkControl(
        'status',
      );
      // 当面扫码与外出账号可同时存在，局域网配对标志不能代表账号状态。
      bool hasTravel = false;
      if (widget.allowAccountChanges && result['ok'] == true) {
        try {
          hasTravel = await _account.currentPartnerHostUser() != null;
        } on Object {
          // 账号状态不可读时仍允许同网配对。
        }
      }
      if (!mounted || _closing || gen != _generation) {
        return;
      }
      setState(() {
        if (result['ok'] != true) {
          _phase =
              result['reason'] == 'account-unavailable' &&
                  widget.allowAccountChanges
              ? _DesktopPairPhase.account
              : _DesktopPairPhase.unavailable;
          return;
        }
        _ownerPairing = result['ownerPairing'] == true;
        _resetChoices();
        _nearby = result['accountKnown'] == false;
        _hasTravel = hasTravel;
        _linked = result['linked'] == true;
        final scopes = result['scopes'];
        _shownScopes = partnerLinkScopeSet(scopes) ?? const {};
        _workExcluded =
            scopes is List && !scopes.contains(PartnerLinkScope.work.name);
        _workAvailable = !_workExcluded && result['workAvailable'] == true;
        _networks = (result['networks'] as List?)?.cast<String>() ?? const [];
        _network = 0;
        _linkedFingerprint = result['peerFingerprint'] as String?;
        _phase = _DesktopPairPhase.idle;
        if (afterConfirm && !_linked) {
          _error = '电脑上没有读到配对记录。若手机已保存，请先在手机上撤销，再重新扫码。';
        }
      });
      if (_nearby &&
          !_linked &&
          !afterConfirm &&
          _networks.isNotEmpty &&
          _phase == _DesktopPairPhase.idle) {
        await _startPairing();
      }
    } on Object {
      if (!mounted || _closing || gen != _generation) {
        return;
      }
      setState(() {
        _linked = false;
        _phase = _DesktopPairPhase.unavailable;
      });
    }
  }

  Future<void> _startPairing() async {
    if ((_phase != _DesktopPairPhase.idle &&
            _phase != _DesktopPairPhase.failed) ||
        _switchingAccount ||
        _linked ||
        _closing) {
      return;
    }
    final int gen = ++_generation;
    setState(() {
      _phase = _DesktopPairPhase.waitingPhone;
      _code = null;
      _sas = null;
      _error = null;
      _rejected = false;
    });
    try {
      if (_ownerPairing) {
        final result = await widget.connection.partnerLinkControl(
          'offer.owner',
        );
        if (!mounted || _closing || gen != _generation) {
          return;
        }
        if (result['ok'] != true) {
          throw StateError('pairing-owner-denied');
        }
      } else {
        for (final scope in _picked.difference(PartnerLinkScopes.workOnly)) {
          final choice = await widget.connection.partnerLinkControl(
            'offer.${scope.name}',
          );
          if (!mounted || _closing || gen != _generation) {
            return;
          }
          if (choice['ok'] != true) {
            throw StateError('pairing-option-denied');
          }
        }
      }
      final RpcValues begin = await widget.connection.partnerLinkControl(
        'begin',
        params: _networks.isEmpty ? null : {'cursor': _network},
      );
      final Object? raw = begin['code'];
      if (begin['ok'] != true || raw is! String || raw.isEmpty) {
        throw StateError('pairing-begin-denied');
      }
      if (!mounted || _closing || gen != _generation) {
        return;
      }
      final offer = decodePartnerLinkJson(raw);
      final proposed = offer is Map ? offer['scopes'] : null;
      if (proposed != null || _picked.length > 1) {
        final scopes = partnerLinkScopeSet(proposed);
        if (scopes == null ||
            scopes.length != _picked.length ||
            !scopes.containsAll(_picked)) {
          throw StateError('pairing-offer-mismatch');
        }
      }
      setState(() => _code = raw);
      // 立即开始监听，手机扫到二维码时电脑已经在 accept，不必再手动点一次。
      unawaited(_listen(gen));
    } on Object {
      if (!mounted || _closing || gen != _generation) {
        return;
      }
      await _safeCancel();
      if (!mounted || _closing || gen != _generation) {
        return;
      }
      setState(() {
        _resetChoices();
        _phase = _DesktopPairPhase.failed;
        _error = '未能生成配对码';
      });
    }
  }

  Future<void> _listen(int gen) async {
    try {
      RpcValues result;
      do {
        result = await widget.connection.partnerLinkControl(
          // 复用同一轮监听，让取消和读取状态能在等待期间响应。
          'listen',
        );
        if (!mounted || _closing || gen != _generation) {
          return;
        }
      } while (result['pending'] == true);
      final Object? rawSas = result['sas'];
      if (result['ok'] != true) {
        throw StateError('pairing-listen-denied');
      }
      if (rawSas is! String || !RegExp(r'^[0-9]{6}$').hasMatch(rawSas)) {
        await _safeCancel();
        if (!mounted || _closing || gen != _generation) {
          return;
        }
        setState(() {
          _resetChoices();
          _phase = _DesktopPairPhase.failed;
          _error = '未能读取六位核对数字';
        });
        return;
      }
      // 旧后台的六位码只对应原来的工作邀请，扩展邀请必须有双方的明确范围。
      final agreed = !result.containsKey('scopes') && _picked.length == 1
          ? PartnerLinkScopes.workOnly
          : partnerLinkScopeSet(result['scopes']);
      if (agreed == null ||
          !PartnerLinkScopes.validWorkSelection(agreed) ||
          !_picked.containsAll(agreed) ||
          (_ownerPairing && !agreed.containsAll(PartnerLinkScopes.all))) {
        throw StateError('pairing-scope-mismatch');
      }
      setState(() {
        _shownScopes = agreed;
        _sas = rawSas;
        _phase = _DesktopPairPhase.manual;
      });
    } on Object {
      if (!mounted || _closing || gen != _generation) {
        return;
      }
      await _safeCancel();
      if (!mounted || _closing || gen != _generation) {
        return;
      }
      setState(() {
        _resetChoices();
        _phase = _DesktopPairPhase.failed;
        _error = '配对已超时或中断';
      });
    }
  }

  Future<void> _confirmSas() async {
    if (_phase != _DesktopPairPhase.manual || _closing) {
      return;
    }
    final int gen = _generation;
    setState(() {
      _phase = _DesktopPairPhase.submitting;
      _commitStarted = true;
    });
    try {
      RpcValues saved;
      do {
        saved = await widget.connection.partnerLinkControl('complete');
        if (!mounted || _closing || gen != _generation) {
          return;
        }
      } while (saved['pending'] == true);
      if (!mounted || _closing || gen != _generation) {
        return;
      }
      _commitStarted = false;
      // 完成核对与工作连接的状态分开读取，避免把配对结果当作手机在线。
      await _refreshStatus(afterConfirm: true);
      if (!mounted || _closing || _phase != _DesktopPairPhase.idle) {
        return;
      }
      if (saved['ok'] == true && _linked && _workAvailable) {
        AppToast.show(context, message: '电脑已保存配对。请在手机上打开「电脑上的交办」确认连接。');
        Navigator.of(context).pop();
      }
    } on Object {
      if (!mounted || _closing || gen != _generation) {
        return;
      }
      _commitStarted = false;
      await _refreshStatus(afterConfirm: true);
    }
  }

  Future<void> _cancelPairing() async {
    final rejected = _phase == _DesktopPairPhase.manual;
    if (_closing || (!rejected && _phase != _DesktopPairPhase.waitingPhone)) {
      return;
    }
    final int gen = ++_generation;
    setState(() => _phase = _DesktopPairPhase.cancelling);
    await _safeCancel();
    if (!mounted || _closing || gen != _generation) {
      return;
    }
    setState(() {
      _phase = _DesktopPairPhase.idle;
      _code = null;
      _sas = null;
      _resetChoices();
      _rejected = rejected;
      _error = null;
    });
  }

  Future<void> _switchAccount() async {
    if (_closing ||
        _switchingAccount ||
        (_linked && (!_nearby || _hasTravel)) ||
        _phase != _DesktopPairPhase.idle) {
      return;
    }
    if (_nearby) {
      setState(() => _phase = _DesktopPairPhase.account);
      return;
    }
    setState(() {
      _switchingAccount = true;
      _rejected = false;
      _error = null;
    });
    try {
      await _login.signOut();
      if (mounted && !_closing) {
        await _refreshStatus();
      }
    } on Object {
      if (mounted && !_closing) {
        setState(() => _error = '退出登录失败，请稍后重试。');
      }
    } finally {
      if (mounted && !_closing) {
        setState(() => _switchingAccount = false);
      }
    }
  }

  Future<void> _revoke() async {
    if (_closing || !_linked || _revoking) {
      return;
    }
    final bool confirmed =
        await AppConfirmDialog.show(
          context,
          title: '撤销这台手机的连接？',
          content: '撤销后这台电脑将不再接受该手机发来的指令。之后如需再用，要重新配对。',
          confirmLabel: '撤销连接',
          cancelLabel: '保留连接',
          destructive: true,
          irreversible: false,
          confirmKey: const ValueKey<String>(
            'desktop.partnerLink.confirmRevoke',
          ),
        ) ??
        false;
    if (!confirmed || !mounted || _closing) {
      return;
    }
    setState(() => _revoking = true);
    try {
      final RpcValues result = await widget.connection.partnerLinkControl(
        'revoke',
      );
      if (!mounted || _closing) {
        return;
      }
      if (result['ok'] == true) {
        await _refreshStatus();
      } else {
        setState(() => _error = '撤销未完成，请重试。');
      }
    } on Object {
      if (mounted && !_closing) {
        setState(() => _error = '撤销未完成，请重试。');
      }
    } finally {
      if (mounted && !_closing) {
        setState(() => _revoking = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) => PopScope<void>(
    canPop: !_commitStarted,
    onPopInvokedWithResult: (didPop, _) {
      if (didPop) {
        _close();
      }
    },
    child: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(
          maxWidth: PartnerTheme.formMaxWidth + AppSpacing.pageMargin * 4,
        ),
        child: _phase == _DesktopPairPhase.account
            ? DesktopAccountForm(
                account: _login,
                onSignedIn: _refreshStatus,
                builder: (body, actions) => DesktopAccountForm.pairingDialog(
                  body,
                  _nearby
                      ? actions
                      : Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            actions,
                            AppButton(
                              label: '使用局域网配对',
                              variant: AppButtonVariant.neutralText,
                              onPressed: () async {
                                await _account.useLocalPairing();
                                if (mounted && !_closing) {
                                  await _refreshStatus();
                                }
                              },
                            ),
                          ],
                        ),
                  back: _nearby ? () => _refreshStatus() : null,
                ),
              )
            : AppCenterDialog(
                // 网络列表、扫码和核对数字各自从顶部开始阅读。
                key: ValueKey(_phase),
                title: '与手机配对',
                showClose: !_commitStarted,
                maxHeightFraction: AppCenterDialog.heightTall,
                actions: _actions(),
                child: _content(context),
              ),
      ),
    ),
  );

  Widget? _actions() => switch (_phase) {
    _DesktopPairPhase.unavailable => AppDialogActions(
      confirmLabel: '重新读取',
      onConfirm: _refreshStatus,
    ),
    _DesktopPairPhase.waitingPhone when _nearby => _NearbyActions(
      onChange: _cancelPairing,
      onCancel: () => Navigator.of(context).pop(),
    ),
    _DesktopPairPhase.waitingPhone => AppDialogActions.dismissOnly(
      label: '取消本次配对',
      onDismiss: _cancelPairing,
      cancelKey: const ValueKey<String>('desktop.partnerLink.stop'),
    ),
    _DesktopPairPhase.manual => LayoutBuilder(
      builder: (_, bounds) {
        const fullWidth =
            (PartnerTypography.button * 9 + AppSpacing.xxl) * 2 + AppSpacing.sm;
        return AppDialogActions(
          confirmLabel: bounds.maxWidth < fullWidth ? '一致，配对' : '数字一致，完成配对',
          cancelLabel: '不一致，取消',
          onConfirm: _confirmSas,
          onCancel: _cancelPairing,
          confirmKey: const ValueKey<String>('desktop.partnerLink.confirmSas'),
          cancelKey: const ValueKey<String>('desktop.partnerLink.rejectSas'),
        );
      },
    ),
    _DesktopPairPhase.idle when _linked => AppDialogActions.dismissOnly(
      cancelKey: const ValueKey<String>('desktop.partnerLink.revoke'),
      label: _revoking ? '正在撤销…' : '撤销连接',
      onDismiss: _revoke,
      cancelEnabled: !_revoking,
    ),
    _DesktopPairPhase.failed => AppDialogActions(
      confirmKey: const ValueKey<String>('desktop.partnerLink.begin'),
      confirmLabel: '重新生成配对码',
      onConfirm: _startPairing,
      cancelLabel: '配对选项',
      onCancel: () => setState(() {
        _error = null;
        _phase = _DesktopPairPhase.idle;
      }),
    ),
    _DesktopPairPhase.idle => Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_error != null || _rejected) ...[
          DesktopPreferenceNotice(
            _error ?? '已取消本次配对。',
            key: const ValueKey<String>('desktop.partnerLink.error'),
            error: _error != null,
          ),
          const SizedBox(height: AppSpacing.md),
        ],
        AppDialogActions(
          confirmKey: const ValueKey<String>('desktop.partnerLink.begin'),
          confirmLabel: _nearby && _networks.isEmpty
              ? '重新检查网络'
              : _rejected
              ? '重新生成配对码'
              : '生成配对二维码',
          onConfirm: _switchingAccount
              ? null
              : _nearby && _networks.isEmpty
              ? _refreshStatus
              : _startPairing,
        ),
        if (widget.allowAccountChanges) ...[
          const SizedBox(height: AppSpacing.xs),
          AppButton(
            variant: AppButtonVariant.neutralText,
            icon: AppIcons.arrowLeftRight,
            label: _nearby && !_hasTravel ? '使用自建服务账号' : '切换登录账号',
            loading: _switchingAccount,
            onPressed: _switchAccount,
          ),
        ],
      ],
    ),
    _ => null,
  };

  Widget _content(BuildContext context) => switch (_phase) {
    _DesktopPairPhase.loading => const AppLoadingState(message: '正在读取配对状态…'),
    _DesktopPairPhase.unavailable => const DesktopPreferenceNotice(
      '无法读取配对状态，请检查电脑后台后重试。',
      error: true,
    ),
    _DesktopPairPhase.idle when _linked => _linkedPhone(context),
    _DesktopPairPhase.waitingPhone =>
      _code == null
          ? const AppLoadingState(message: '正在生成配对二维码…')
          : _PairInvitation(
              code: _code!,
              scopes: _picked,
              nearby: _nearby,
              hasTravel: _hasTravel,
              network: _networks.isEmpty ? null : _networks[_network],
            ),
    _DesktopPairPhase.manual => Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const SizedBox(height: AppSpacing.md),
        const Text('手机已接入。请核对手机和电脑上的六位数字完全一致。', textAlign: TextAlign.center),
        const SizedBox(height: AppSpacing.lg),
        Semantics(
          liveRegion: true,
          child: Text(
            '${_sas!.substring(0, 3)} ${_sas!.substring(3)}',
            key: const ValueKey<String>('desktop.partnerLink.sas'),
            textAlign: TextAlign.center,
            style: PartnerTypography.monoNum(
              context.tokenColors.primaryText,
              size: PartnerTypography.display,
              weight: FontWeight.w600,
            ),
          ),
        ),
        const SizedBox(height: AppSpacing.md),
        Text(
          _ownerPairing
              ? '核对两端数字一致后，这台手机即可使用本人的全部功能。'
              : '本次授权给手机的功能\n${PartnerLinkService.scopeSummary(_shownScopes)}',
          key: const ValueKey('desktop.partnerLink.agreed'),
          textAlign: TextAlign.center,
        ),
      ],
    ),
    _DesktopPairPhase.submitting => const AppLoadingState(message: '正在确认配对结果…'),
    _DesktopPairPhase.cancelling => const AppLoadingState(message: '正在取消配对…'),
    _DesktopPairPhase.account => const SizedBox.shrink(),
    _DesktopPairPhase.failed => Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Semantics(
          liveRegion: true,
          child: Text(
            _error ?? '本次配对已结束。',
            key: const ValueKey<String>('desktop.partnerLink.error'),
            style: context.textTheme.titleMedium,
          ),
        ),
        const SizedBox(height: AppSpacing.sm),
        Text(
          '请确认两台设备在同一局域网，准备好手机后再生成新码。',
          style: context.textTheme.bodyMedium?.copyWith(
            color: context.tokenColors.textSecondary,
          ),
        ),
        const SizedBox(height: AppSpacing.md),
        Text('本次范围 · ${PartnerLinkService.scopeSummary(_picked)}'),
      ],
    ),
    _DesktopPairPhase.idle when _nearby && _networks.isEmpty => const Text(
      '还没找到可用的局域网。请让电脑和手机连接同一网络，再重新检查。',
    ),
    _DesktopPairPhase.idle => Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_ownerPairing)
          const Text('只与自己的手机配对。扫码并核对数字后，两端都能查看和修改对话、文件、工作和设置。')
        else ...[
          const Text('旧版连接仅提供以下功能。'),
          PartnerSection(
            title: '手机可用的功能',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text('工作与交付为必选项，包括查看工作、交办和申请调整。以下功能需在两台设备上分别勾选。'),
                for (final scope in PartnerLinkScopes.choices(
                  PartnerLinkScopes.workOptions,
                ))
                  if (scope != PartnerLinkScope.work &&
                      PartnerLinkScopes.offeredByEdition(
                        scope,
                        personal: desktopChannel == DesktopChannel.personal,
                      ))
                    _option(scope),
              ],
            ),
          ),
        ],
        const PartnerConnectionGuide(),
        if (_networks.isNotEmpty)
          PartnerSection(
            title: '与手机在同一局域网的连接',
            child: Column(
              children: [
                for (final (index, name) in _networks.indexed)
                  DesktopPreferenceChoice(
                    key: ValueKey<String>('desktop.partnerLink.network.$index'),
                    label: name,
                    leading: Icon(
                      AppIcons.router,
                      size: AppIconSize.lg,
                      color: context.tokenColors.textSecondary,
                    ),
                    selected: _network == index,
                    onTap: _switchingAccount
                        ? null
                        : () => setState(() => _network = index),
                  ),
              ],
            ),
          ),
      ],
    ),
  };

  Widget _option(PartnerLinkScope scope) {
    const offered = PartnerLinkScopes.workOptions;
    final hint = PartnerLinkService.choiceHint(scope, _picked);
    return AppCheckRow(
      key: ValueKey('desktop.partnerLink.scope.${scope.name}'),
      title: Text(PartnerLinkService.choiceLabel(scope, offered)),
      subtitle: hint == null ? null : Text(hint),
      value: _picked.contains(scope),
      onChanged:
          !_switchingAccount &&
              PartnerLinkScopes.canPick(scope, _picked, offered)
          ? (value) => setState(
              () => PartnerLinkScopes.pick(scope, value, _picked, offered),
            )
          : null,
    );
  }
}
