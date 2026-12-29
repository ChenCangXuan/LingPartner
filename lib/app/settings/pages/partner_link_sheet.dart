/// 手机端「与电脑配对」核对页。
///
/// 先选资料，再核对电脑上的六位数字；本人确认前不得写入配对记录。
/// 取消、关闭和系统返回只在尚未提交核对时生效；提交后必须等待明确结果。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../remote/partner_link/partner_link_base.dart';
import '../../../remote/partner_link/partner_link_frames.dart';
import '../../../remote/partner_link/partner_link_service.dart';
import '../../../remote/partner_link/partner_link_session.dart';
import '../../../widgets/common/app_center_dialog.dart';
import '../../../widgets/common/app_choice_field.dart';
import '../../../widgets/common/app_dialog_actions.dart';
import '../../../widgets/common/app_loading_state.dart';

part 'settings_skills_panel.dart';

/// 配对核对与本机凭据保存。工作地址由调用方另行保存。
typedef PartnerLinkJoiner = Future<PartnerLinkResult> Function(
  PartnerLinkOffer offer,
  Set<PartnerLinkScope> scopes,
  PartnerLinkManualApproval manualApproval,
);

/// 返回 true 仅表示本机已保存配对。工作地址单独保存，不影响配对结果。
Future<bool?> showPartnerLinkSheet(
  BuildContext context, {
  required PartnerLinkOffer offer,
  required PartnerLinkJoiner joiner,
  required DateTime now,
  Future<bool> Function(PartnerLinkResult result)? saveWorkAddress,
  Future<String>? Function()? travelStatus,
}) => AppCenterDialog.showBuilder<bool>(
  context,
  builder: (BuildContext _) => _PartnerLinkSheet(
    offer: offer,
    joiner: joiner,
    now: now,
    saveWorkAddress: saveWorkAddress,
    travelStatus: travelStatus,
  ),
);

enum _PartnerLinkPhase {
  choose,
  connecting,
  manual,
  submitting,
  success,
  failed,
}

class _PartnerLinkSheet extends StatefulWidget {
  const _PartnerLinkSheet({
    required this.offer,
    required this.joiner,
    required this.now,
    required this.saveWorkAddress,
    this.travelStatus,
  });

  final PartnerLinkOffer offer;
  final PartnerLinkJoiner joiner;
  final DateTime now;
  final Future<bool> Function(PartnerLinkResult result)? saveWorkAddress;
  final Future<String>? Function()? travelStatus;

  @override
  State<_PartnerLinkSheet> createState() => _PartnerLinkSheetState();
}

class _PartnerLinkSheetState extends State<_PartnerLinkSheet> {
  bool get _ownerPairing =>
      widget.offer.scopes.containsAll(PartnerLinkScopes.all);
  // 旧的部分授权仍按原范围核实，不能以新版登录自动提权。
  late final Set<PartnerLinkScope> _picked = _ownerPairing
      ? PartnerLinkScopes.all
      : <PartnerLinkScope>{};
  _PartnerLinkPhase _phase = _PartnerLinkPhase.choose;
  String? _error;
  String? _notice;
  PartnerLinkResult? _result;
  bool? _addressSaved;
  String? _manualSas;
  Set<PartnerLinkScope>? _manualScopes;
  Completer<bool>? _manualDecision;
  bool _closing = false;

  bool get _canDismissRoute =>
      _phase == _PartnerLinkPhase.choose ||
      _phase == _PartnerLinkPhase.connecting ||
      _phase == _PartnerLinkPhase.manual;

  bool get _showsCloseButton => _canDismissRoute;

  @override
  void dispose() {
    _closing = true;
    _settleManual(false);
    super.dispose();
  }

  void _settleManual(bool approved) {
    final Completer<bool>? decision = _manualDecision;
    _manualDecision = null;
    if (decision == null || decision.isCompleted) return;
    decision.complete(approved);
  }

  Future<bool> _manualApproval(String sas, Set<PartnerLinkScope> scopes) {
    if (!mounted ||
        _closing ||
        _manualDecision != null ||
        scopes.isEmpty ||
        scopes.length != _picked.length ||
        !_picked.containsAll(scopes) ||
        !widget.offer.scopes.containsAll(scopes) ||
        !PartnerLinkScopes.validActions(scopes) ||
        _phase != _PartnerLinkPhase.connecting) {
      return Future<bool>.value(false);
    }
    final Completer<bool> decision = Completer<bool>();
    setState(() {
      _phase = _PartnerLinkPhase.manual;
      _manualSas = sas;
      _manualScopes = Set<PartnerLinkScope>.unmodifiable(scopes);
      _manualDecision = decision;
      _notice = null;
    });
    return decision.future;
  }

  Future<void> _confirm() async {
    if (_phase != _PartnerLinkPhase.choose || _picked.isEmpty || _closing) {
      return;
    }
    final Set<PartnerLinkScope> picked = Set<PartnerLinkScope>.unmodifiable(
      _picked,
    );
    setState(() {
      _phase = _PartnerLinkPhase.connecting;
      _error = null;
      _notice = null;
    });
    try {
      final save = widget.saveWorkAddress;
      final PartnerLinkResult result = await widget.joiner(
        widget.offer,
        picked,
        _manualApproval,
      );
      if (save != null && result.scopes.contains(PartnerLinkScope.work)) {
        try {
          _addressSaved = await save(result);
        } on Object {
          _addressSaved = false;
        }
      }
      if (!mounted || _closing) return;
      setState(() {
        _phase = _PartnerLinkPhase.success;
        _result = result;
        _manualSas = null;
        _manualScopes = null;
        _notice = null;
      });
    } on PartnerLinkRefusal catch (error) {
      if (!mounted || _closing) return;
      _settleManual(false);
      if (error.code == PartnerLinkCode.cancelled) {
        _close(null);
        return;
      }
      setState(() {
        _phase = _PartnerLinkPhase.failed;
        _error = _refusalMessage(error);
        _manualSas = null;
        _manualScopes = null;
        _notice = null;
      });
    } on Object {
      if (!mounted || _closing) return;
      _settleManual(false);
      setState(() {
        _phase = _PartnerLinkPhase.failed;
        _error = '未能确认本机配对。请检查两端的配对记录，若只有一端已保存，请先撤销再重新扫码。';
        _manualSas = null;
        _manualScopes = null;
        _notice = null;
      });
    }
  }

  void _acceptManual() {
    if (_phase != _PartnerLinkPhase.manual || _closing) return;
    final Completer<bool>? decision = _manualDecision;
    if (decision == null || decision.isCompleted) return;
    _manualDecision = null;
    setState(() {
      _phase = _PartnerLinkPhase.submitting;
      _manualSas = null;
      _manualScopes = null;
      _notice = null;
    });
    decision.complete(true);
  }

  void _cancelManual() {
    if (_phase != _PartnerLinkPhase.manual || _closing) return;
    _settleManual(false);
    _close(null);
  }

  void _close(bool? result) {
    if (_closing) return;
    _closing = true;
    _settleManual(false);
    Navigator.of(context).pop(result);
  }

  void _onPopInvoked(bool didPop) {
    if (didPop) {
      _closing = true;
      _settleManual(false);
      return;
    }
    if (_phase == _PartnerLinkPhase.submitting) {
      setState(() {
        _notice = '正在核对本机配对记录，请稍候。';
      });
      return;
    }
    if (_phase == _PartnerLinkPhase.success) {
      _close(true);
      return;
    }
    if (_phase == _PartnerLinkPhase.failed) {
      _close(false);
    }
  }

  String _refusalMessage(PartnerLinkRefusal error) {
    if (error.code == PartnerLinkCode.crossAccount ||
        error.code == PartnerLinkCode.originMismatch ||
        error.code == PartnerLinkCode.identityUnverified) {
      return '账号或登录状态已变化，没有完成配对。请重新打开本页核对。';
    }
    if (error.code == PartnerLinkCode.alreadyLinked) {
      return '已经与一台电脑配对，请先撤销原连接。';
    }
    if (error.code == PartnerLinkCode.expired ||
        error.code == PartnerLinkCode.revoked ||
        error.code == PartnerLinkCode.replay ||
        error.code == PartnerLinkCode.staleSession ||
        error.code == PartnerLinkCode.offlineStale ||
        error.code == PartnerLinkCode.unavailable) {
      return '这次配对已失效，没有建立连接，请重新扫码开始。';
    }
    if (error.code == PartnerLinkCode.noCommonScope ||
        error.code == PartnerLinkCode.undecided) {
      return '双方没有同意相同的资料，没有建立连接。';
    }
    return '没有完成配对，请重新扫码开始。';
  }

  @override
  Widget build(BuildContext context) {
    return PopScope<bool?>(
      canPop: _canDismissRoute,
      onPopInvokedWithResult: (bool didPop, bool? _) => _onPopInvoked(didPop),
      child: AppCenterDialog(
        key: ValueKey(_phase),
        title: '确认两台设备',
        subtitle: _ownerPairing ? '请确认这是你本人的电脑' : '旧版连接，请核对授权范围',
        showClose: _showsCloseButton,
        maxHeightFraction: AppCenterDialog.heightTall,
        actions: _actions(),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            const _Wordmark(key: ValueKey<String>('settings.partnerLink.logo')),
            const SizedBox(height: AppSpacing.lg),
            switch (_phase) {
              _PartnerLinkPhase.choose => _buildChoose(),
              _PartnerLinkPhase.connecting => const Text(
                '正在连接电脑，请确认电脑上的配对窗口仍开着。',
              ),
              _PartnerLinkPhase.manual => _buildManual(context),
              _PartnerLinkPhase.submitting => _buildSubmitting(),
              _PartnerLinkPhase.success => _buildSuccess(),
              _PartnerLinkPhase.failed => Text(_error ?? '没有完成配对。'),
            },
          ],
        ),
      ),
    );
  }

  Widget _buildChoose() => _PairingCapabilities(
    offer: widget.offer,
    hostLabel: _hostLabel(widget.offer),
    ownerPairing: _ownerPairing,
    picked: _picked,
    change: (scope, value) => setState(
      () => PartnerLinkScopes.pick(scope, value, _picked, widget.offer.scopes),
    ),
  );

  // 选择和核对共用固定操作区。提交后必须等到明确结果才出现出口。
  Widget? _actions() => switch (_phase) {
    _PartnerLinkPhase.choose => AppDialogActions(
      confirmLabel: '同意并连接',
      onCancel: () => _close(null),
      onConfirm: _picked.isEmpty ? null : _confirm,
    ),
    _PartnerLinkPhase.connecting => AppDialogActions(
      confirmLabel: '继续',
      confirmLoading: true,
      confirmLoadingLabel: '连接中',
      onCancel: () => _close(null),
      onConfirm: null,
    ),
    _PartnerLinkPhase.manual => AppDialogActions(
      confirmLabel: '数字一致，完成配对',
      cancelLabel: '不一致，取消',
      onCancel: _cancelManual,
      onConfirm: _acceptManual,
    ),
    _PartnerLinkPhase.submitting => null,
    _PartnerLinkPhase.success => AppDialogActions(
      confirmKey: const ValueKey<String>('settings.partnerLink.done'),
      confirmLabel: '完成',
      onConfirm: () => _close(true),
    ),
    _PartnerLinkPhase.failed => AppDialogActions.dismissOnly(
      label: '关闭',
      onDismiss: () => _close(false),
    ),
  };

  Widget _buildManual(BuildContext context) {
    final String sas = _manualSas!;
    final Set<PartnerLinkScope> scopes =
        _manualScopes ?? const <PartnerLinkScope>{};
    final PartnerTokenColors tokens = context.tokenColors;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const Text('请核对电脑上显示的六位数字。两边完全一致才能继续。'),
        const SizedBox(height: AppSpacing.md),
        Semantics(
          liveRegion: true,
          child: Text(
            PartnerLinkService.formatSas(sas),
            key: const ValueKey<String>('settings.partnerLink.sas'),
            textAlign: TextAlign.center,
            style: PartnerTypography.monoNum(
              tokens.primary,
              size: PartnerTypography.display,
              weight: FontWeight.w600,
            ),
          ),
        ),
        if (scopes.isNotEmpty) ...<Widget>[
          const SizedBox(height: AppSpacing.md),
          Text(
            _ownerPairing
                ? '仅当两端数字一致时完成本人配对。'
                : '本次授权给手机的功能\n${PartnerLinkService.scopeSummary(scopes)}',
            textAlign: TextAlign.center,
          ),
        ],
      ],
    );
  }

  Widget _buildSubmitting() {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const AppLoadingState(message: '六位数字已确认，正在核对并保存本机配对记录。请稍候。'),
        if (_notice != null) ...<Widget>[
          const SizedBox(height: AppSpacing.md),
          Text(
            _notice!,
            key: const ValueKey<String>('settings.partnerLink.notice'),
            textAlign: TextAlign.center,
          ),
        ],
      ],
    );
  }

  Widget _buildSuccess() {
    final PartnerLinkResult result = _result!;
    if (_ownerPairing && _addressSaved != false) {
      final pending = widget.travelStatus?.call();
      if (pending == null) return const Text('设备已配对。');
      return FutureBuilder<String>(
        future: pending,
        builder: (context, snapshot) => Text(
          snapshot.hasError
              ? '设备已配对。外出连接暂未确认，可在电脑与配对中重试。'
              : snapshot.data == null
              ? '同网配对已完成，正在检查外出连接。关闭后会继续。'
              : '设备已配对。${snapshot.data}',
        ),
      );
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const Text('本机已保存配对。'),
        if (result.scopes.contains(PartnerLinkScope.work)) ...[
          const SizedBox(height: AppSpacing.sm),
          Text(
            _addressSaved == false
                ? '未能确认工作地址已保存。请返回配对页检查。若地址缺失，请在两端撤销旧配对后重新扫码。'
                : '请在电脑上核对配对结果，再打开「电脑上的交办」确认能否连接。',
          ),
        ],
        const SizedBox(height: AppSpacing.sm),
        Text(
          _ownerPairing
              ? '本人设备已配对。'
              : '已授权给手机的功能\n${PartnerLinkService.scopeSummary(result.scopes)}',
        ),
      ],
    );
  }

  String _hostLabel(PartnerLinkOffer offer) {
    final String label = offer.host.label;
    if (_ownerPairing && label.isNotEmpty) return label;
    final String fingerprint = PartnerLinkService.formatFingerprint(
      offer.host.fingerprint,
    );
    return label.isEmpty ? fingerprint : '$label · $fingerprint';
  }
}

class _Wordmark extends StatelessWidget {
  const _Wordmark({super.key});

  static const double _wordmarkWidth = 146;
  static const double _aspectRatio = 906 / 154;

  @override
  Widget build(BuildContext context) {
    final bool dark = Theme.of(context).brightness == Brightness.dark;
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        if (constraints.maxWidth < 200) return const SizedBox.shrink();
        return Align(
          alignment: Alignment.center,
          child: SvgPicture.asset(
            dark
                ? 'assets/brand/LingPartner-Gummy-row-reverse.svg'
                : 'assets/brand/LingPartner-Gummy-row.svg',
            width: _wordmarkWidth,
            height: _wordmarkWidth / _aspectRatio,
            semanticsLabel: 'LingPartner',
          ),
        );
      },
    );
  }
}

class _Info extends StatelessWidget {
  const _Info({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          label,
          style: theme.textTheme.labelMedium?.copyWith(
            color: context.tokenColors.textSecondary,
          ),
        ),
        const SizedBox(height: AppSpacing.xs),
        Text(value, style: theme.textTheme.bodyMedium),
      ],
    );
  }
}
