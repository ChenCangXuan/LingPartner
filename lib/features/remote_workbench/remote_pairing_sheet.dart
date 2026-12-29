/// 手机端「把手机和电脑配起来」向导（v1.7-W2 波次）。
///
/// ## 职责
///
/// 一屏内走完六步：扫码取载荷 → 校验电脑身份 → 输入六位码 → 建立链路 → 测速 →
/// 完成。视觉上是六段进度格，代码里另有第七个取值 [PairingStep.failed]，它是任一
/// 步失败后的终态，不计入六步进度。
///
/// ## 契约依据
///
/// - `docs/spec/08-界面与在场.md` §8.17.1（层级：电脑连接页属 L0，配对是它的子流程）；
/// - `docs/spec/08-界面与在场.md` §8.17.7（状态与文案：失败必须可见，文案不得指向
///   不存在的操作）；
/// - 任务书 §3 / §4.4（v1.7-W2 配对向导的六步视觉进度，以及中继链路不支持扫码时的
///   降级：藏扫码、留粘贴与服务地址）。
library;

import 'package:flutter/material.dart';

import '../../core/accessibility/motion_helper.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/smooth_corner.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_dialog_actions.dart';
import '../../widgets/common/app_center_dialog.dart';
import '../../widgets/common/app_input.dart';
import 'remote_detail_widgets.dart';

/// 配对向导的步骤（闭集）。
///
/// [PairingStep.failed] 是失败终态：任何一步的回调抛错都落进它，
/// 界面只说人话，不把原始异常文本端给用户。
enum PairingStep { scan, verifyHost, confirmCode, link, probe, done, failed }

/// 校验出的电脑身份。
@immutable
class RemotePairingHost {
  const RemotePairingHost({
    required this.hostId,
    required this.name,
    this.platform,
    this.address,
  });

  /// 电脑的稳定标识。
  final String hostId;

  /// 电脑名（展示用）。
  final String name;

  /// 电脑系统（可空，未知时不显示）。
  final String? platform;

  /// 电脑地址（可空，未知时不显示）。
  final String? address;
}

/// 测速结果。
@immutable
class RemotePairingProbe {
  const RemotePairingProbe({required this.latencyMs, this.pathLabel});

  /// 往返延迟（毫秒）。
  final int latencyMs;

  /// 传输路径标签（如 LAN / P2P / TURN / Relay）；未知为 null。
  final String? pathLabel;
}

/// 打开配对向导（宿主页面统一走这个入口）。
///
/// 返回 true 表示配对完成；用户取消、弹窗被关掉都返回 false。
Future<bool> showRemotePairingSheet(
  BuildContext context, {
  required RemotePairingSheet widget,
}) async {
  final bool? done = await AppCenterDialog.showWithTitle<bool>(
    context,
    title: '配对电脑',
    subtitle: '把手机和电脑连起来',
    child: widget,
  );
  return done ?? false;
}

/// 配对向导本体。
///
/// 回调全部允许抛异常：抛了就落 [PairingStep.failed]，并记住失败发生在哪一步，
/// 用户点「重试」回到那一步重来。
class RemotePairingSheet extends StatefulWidget {
  const RemotePairingSheet({
    super.key,
    required this.onScan,
    required this.onVerifyHost,
    required this.onConfirmCode,
    required this.onLink,
    required this.onProbe,
    this.onPayloadPasted,
    this.relaySupportsPairing = true,
    this.initialStep = PairingStep.scan,
    this.debugHost,
    this.debugProbe,
  });

  /// 扫码 / 相册 / 粘贴入口：返回配对载荷；null 表示用户取消。
  final Future<String?> Function() onScan;

  /// 校验电脑身份：返回电脑身份；null 表示没认出这台电脑。
  final Future<RemotePairingHost?> Function(String payload) onVerifyHost;

  /// 确认配对码：true 表示码对上了。
  final Future<bool> Function(RemotePairingHost host, String code)
  onConfirmCode;

  /// 建立链路。
  final Future<void> Function(RemotePairingHost host) onLink;

  /// 测速；返回 null 表示这次没测出来。
  final Future<RemotePairingProbe?> Function(RemotePairingHost host) onProbe;

  /// 粘贴了配对链接时的通知（可选）。
  ///
  /// 宿主可以在这里接管（例如直接建链路）；不给就走默认路径：粘贴框里的文本
  /// 当作配对载荷，直接进身份校验。
  final ValueChanged<String>? onPayloadPasted;

  /// 这条链路是否支持扫码配对；false 时藏扫码入口，保留粘贴与服务地址。
  final bool relaySupportsPairing;

  /// 起始步骤（便于从某一步续跑）。
  final PairingStep initialStep;

  /// 仅用于模拟器视觉取证：直接从某一步起看时预置的电脑身份。
  final RemotePairingHost? debugHost;

  /// 仅用于模拟器视觉取证：预置的测速结果。
  final RemotePairingProbe? debugProbe;

  @override
  State<RemotePairingSheet> createState() => _RemotePairingSheetState();
}

class _RemotePairingSheetState extends State<RemotePairingSheet> {
  /// 进度格的高度（项目没有更细的档位，故在本文件具名）。
  static const double _progressBarHeight = 4;

  /// 视觉上的六步（失败终态不在其中）。
  /// 配对码最短长度：电脑端有六位与八位两种形态，只挡明显无效的短码。
  static const int _minPairCodeLength = 6;

  static const List<PairingStep> _visualSteps = <PairingStep>[
    PairingStep.scan,
    PairingStep.verifyHost,
    PairingStep.confirmCode,
    PairingStep.link,
    PairingStep.probe,
    PairingStep.done,
  ];

  /// 六位码输入框。
  final TextEditingController _codeController = TextEditingController();

  /// 粘贴框。
  final TextEditingController _pasteController = TextEditingController();

  /// 服务地址（仅在需要填的链路上用）。
  final TextEditingController _relayController = TextEditingController();

  late PairingStep _step;

  /// 失败发生在哪一步（重试时回到这里）。
  PairingStep? _failedFrom;

  /// 已取得的配对载荷。
  String? _payload;

  /// 已校验出的电脑身份。
  RemotePairingHost? _host;

  /// 测速结果。
  RemotePairingProbe? _probe;

  /// 一行提示（说人话，不含原始异常）。
  String? _hint;

  /// 正在跑回调（按钮进入加载态）。
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _step = widget.initialStep;
    _host = widget.debugHost;
    _probe = widget.debugProbe;
  }

  @override
  void dispose() {
    _codeController.dispose();
    _pasteController.dispose();
    _relayController.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------- 取载荷

  /// 扫码 / 相册入口：拿到载荷后进入身份校验。
  Future<void> _runScan() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _hint = null;
    });
    try {
      final String? payload = await widget.onScan();
      if (!mounted) return;
      if (payload == null || payload.trim().isEmpty) {
        setState(() {
          _busy = false;
          _hint = '这次没取到配对码，再试一次就好';
        });
        return;
      }
      setState(() {
        _busy = false;
        _payload = payload.trim();
      });
      await _enterVerifyHost();
    } on Object {
      if (!mounted) return;
      _fail(PairingStep.scan);
    }
  }

  /// 粘贴入口：粘贴框里的文本就是配对载荷。
  Future<void> _usePastedPayload(String text) async {
    final String trimmed = text.trim();
    if (trimmed.isEmpty) {
      setState(() {
        _hint = '先粘贴电脑上的配对链接';
      });
      return;
    }
    final ValueChanged<String>? hook = widget.onPayloadPasted;
    if (hook != null) {
      try {
        hook(trimmed);
      } on Object {
        if (!mounted) return;
        _fail(PairingStep.scan);
        return;
      }
    }
    if (!mounted) return;
    setState(() {
      _payload = trimmed;
      _hint = null;
    });
    await _enterVerifyHost();
  }

  // ---------------------------------------------------------------- 身份校验

  /// 进入身份校验步：拿到电脑身份后停在「确认是这台电脑」等用户点继续。
  Future<void> _enterVerifyHost() async {
    setState(() {
      _step = PairingStep.verifyHost;
      _busy = true;
      _hint = null;
      _host = null;
    });
    try {
      final RemotePairingHost? host = await widget.onVerifyHost(_payload ?? '');
      if (!mounted) return;
      if (host == null) {
        setState(() {
          _busy = false;
        });
        _fail(PairingStep.verifyHost);
        return;
      }
      setState(() {
        _host = host;
        _busy = false;
      });
      _prefillCodeFromPayload();
    } on Object {
      if (!mounted) return;
      _fail(PairingStep.verifyHost);
    }
  }

  // ---------------------------------------------------------------- 配对码

  /// 扫码载荷里若带了六位码，先把它填进输入框（用户仍可改）。
  ///
  /// 载荷形如 `dsh://pair?host=h1&code=123456`：码已经在屏幕上，
  /// 没必要让用户再照着输一遍。
  void _prefillCodeFromPayload() {
    final String payload = _payload ?? '';
    if (payload.isEmpty) return;
    if (_codeController.text.trim().isNotEmpty) return;
    final RegExpMatch? match = RegExp(r'[?&]code=([0-9]{6})')
        .firstMatch(payload);
    final String? code = match?.group(1);
    if (code == null) return;
    _codeController.text = code;
  }

  Future<void> _confirmCode() async {
    final RemotePairingHost? host = _host;
    if (host == null) {
      _fail(PairingStep.verifyHost);
      return;
    }
    final String code = _codeController.text.trim();
    // 电脑端确认码既有六位也有八位形态：只挡明显无效的短码，
    // 真实校验交给电脑端（回调返回 false 才算对不上）。
    if (code.length < _minPairCodeLength) {
      setState(() {
        _hint = '把电脑屏幕上显示的配对码输进来';
      });
      return;
    }
    setState(() {
      _busy = true;
      _hint = null;
    });
    try {
      final bool accepted = await widget.onConfirmCode(host, code);
      if (!mounted) return;
      if (!accepted) {
        setState(() {
          _busy = false;
          _hint = '这个码没对上，再输一次电脑上的配对码';
        });
        return;
      }
      setState(() {
        _busy = false;
      });
      await _enterLink();
    } on Object {
      if (!mounted) return;
      _fail(PairingStep.confirmCode);
    }
  }

  // ---------------------------------------------------------------- 建链路 / 测速

  Future<void> _enterLink() async {
    final RemotePairingHost? host = _host;
    if (host == null) {
      _fail(PairingStep.verifyHost);
      return;
    }
    setState(() {
      _step = PairingStep.link;
      _busy = true;
      _hint = null;
    });
    try {
      await widget.onLink(host);
      if (!mounted) return;
      setState(() {
        _busy = false;
      });
      await _enterProbe();
    } on Object {
      if (!mounted) return;
      _fail(PairingStep.link);
    }
  }

  Future<void> _enterProbe() async {
    final RemotePairingHost? host = _host;
    if (host == null) {
      _fail(PairingStep.verifyHost);
      return;
    }
    setState(() {
      _step = PairingStep.probe;
      _busy = true;
      _hint = null;
      _probe = null;
    });
    try {
      final RemotePairingProbe? probe = await widget.onProbe(host);
      if (!mounted) return;
      setState(() {
        _probe = probe;
        _busy = false;
      });
    } on Object {
      if (!mounted) return;
      _fail(PairingStep.probe);
    }
  }

  // ---------------------------------------------------------------- 失败 / 重试

  /// 落进失败终态：只记「失败在哪一步」，不记也不展示原始异常。
  void _fail(PairingStep from) {
    if (!mounted) return;
    setState(() {
      _failedFrom = from;
      _step = PairingStep.failed;
      _busy = false;
    });
  }

  /// 重试：回到失败前那一步。
  void _retry() {
    final PairingStep? from = _failedFrom;
    setState(() {
      _busy = false;
      _hint = null;
    });
    if (from == null) {
      setState(() {
        _step = PairingStep.scan;
      });
      return;
    }
    switch (from) {
      case PairingStep.scan:
        _runScan();
        break;
      case PairingStep.verifyHost:
        _enterVerifyHost();
        break;
      case PairingStep.confirmCode:
        setState(() {
          _step = PairingStep.confirmCode;
        });
        break;
      case PairingStep.link:
        _enterLink();
        break;
      case PairingStep.probe:
        _enterProbe();
        break;
      case PairingStep.done:
      case PairingStep.failed:
        setState(() {
          _step = PairingStep.scan;
        });
        break;
    }
  }

  // ---------------------------------------------------------------- 动作

  /// 主行动：每步只有一个。
  Future<void> _onPrimary() async {
    switch (_step) {
      case PairingStep.scan:
        if (widget.relaySupportsPairing) {
          await _runScan();
        } else {
          await _usePastedPayload(_pasteController.text);
        }
        break;
      case PairingStep.verifyHost:
        setState(() {
          _step = PairingStep.confirmCode;
        });
        break;
      case PairingStep.confirmCode:
        await _confirmCode();
        break;
      case PairingStep.link:
        break;
      case PairingStep.probe:
        if (_busy) break;
        setState(() {
          _step = PairingStep.done;
        });
        break;
      case PairingStep.done:
        _finish();
        break;
      case PairingStep.failed:
        _retry();
        break;
    }
  }

  /// 完成：弹窗返回 true。
  void _finish() {
    final NavigatorState navigator = Navigator.of(context);
    if (!navigator.canPop()) return;
    navigator.maybePop(true);
  }

  /// 取消：弹窗返回 false。
  void _cancel() {
    final NavigatorState navigator = Navigator.of(context);
    if (!navigator.canPop()) return;
    navigator.maybePop(false);
  }

  /// 打开「服务地址」配置弹窗（中继链路不支持扫码时的兜底入口）。
  Future<void> _openRelayAddress() async {
    final String? address = await AppCenterDialog.showWithTitle<String>(
      context,
      title: '中继服务地址',
      subtitle: '填电脑端用的中继地址',
      child: AppInput(
        hint: '中继服务地址',
        controller: _relayController,
        keyboardType: TextInputType.url,
      ),
      actions: AppDialogActions(
        confirmLabel: '保存',
        onConfirm: () => Navigator.of(context).pop(_relayController.text),
        onCancel: () => Navigator.of(context).pop(),
      ),
    );
    if (!mounted) return;
    if (address == null) return;
    final String trimmed = address.trim();
    if (trimmed.isEmpty) return;
    setState(() {
      _relayController.text = trimmed;
    });
  }

  // ---------------------------------------------------------------- 文案

  String _titleOf(PairingStep step) => switch (step) {
    PairingStep.scan => '扫描电脑上的配对码',
    PairingStep.verifyHost => '确认是这台电脑',
    PairingStep.confirmCode => '输入电脑上显示的配对码',
    PairingStep.link => '正在建立链路',
    PairingStep.probe => '正在测速',
    PairingStep.done => '配对完成',
    PairingStep.failed => '没配上',
  };

  String _descriptionOf(PairingStep step) => switch (step) {
    PairingStep.scan => '在电脑端打开配对页，把屏幕上的码扫进来。也可以粘贴配对链接。',
    PairingStep.verifyHost => '看看下面这台是不是你要连的电脑。',
    PairingStep.confirmCode => '电脑屏幕上会显示配对码，把它输在这里。',
    PairingStep.link => '正在连上这台电脑，稍等一下。',
    PairingStep.probe => '连上之后先量一下速度。',
    PairingStep.done => '这台电脑已经配好了，可以开始用了。',
    PairingStep.failed => _failureText(),
  };

  /// 失败文案：说人话，不带原始异常文本。
  String _failureText() => switch (_failedFrom) {
    PairingStep.scan => '没扫到配对码，检查一下电脑端是不是还在等着配对。',
    PairingStep.verifyHost => '没认出这台电脑，确认一下配对链接是不是最新的。',
    PairingStep.confirmCode => '配对码没对上，重新输一次电脑上的六位码。',
    PairingStep.link => '没连上电脑，检查一下电脑端是不是还在等着配对。',
    PairingStep.probe => '这次没量出速度，可以再试一次。',
    _ => '没配上，检查一下电脑端是不是还在等着配对。',
  };

  String _primaryLabelOf(PairingStep step) => switch (step) {
    PairingStep.scan => widget.relaySupportsPairing ? '扫码' : '继续',
    PairingStep.verifyHost => '继续',
    PairingStep.confirmCode => '确认',
    PairingStep.link => '正在连上…',
    PairingStep.probe => _busy ? '正在测速…' : '下一步',
    PairingStep.done => '开始使用',
    PairingStep.failed => '重试',
  };

  bool _primaryEnabled(PairingStep step) => switch (step) {
    PairingStep.link => false,
    _ => !_busy,
  };

  bool _primaryLoading(PairingStep step) => switch (step) {
    PairingStep.link => true,
    PairingStep.probe => _busy,
    _ => false,
  };

  // ---------------------------------------------------------------- 视图

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _buildProgress(context),
          const SizedBox(height: AppSpacing.lg),
          AnimatedSwitcher(
            duration: MotionHelper.effectiveDuration(
              context,
              const Duration(milliseconds: 180),
            ),
            layoutBuilder: (Widget? current, List<Widget> previous) => Stack(
              alignment: Alignment.topLeft,
              children: <Widget>[...previous, ?current],
            ),
            child: KeyedSubtree(
              key: ValueKey<String>('remote.pairing.step.${_step.name}'),
              child: SizedBox(
                width: double.infinity,
                child: _buildStep(context),
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
          _buildActions(context),
        ],
      ),
    );
  }

  /// 六格进度：当前步高亮、已走过的步用弱主色、没开始的用分隔线。
  Widget _buildProgress(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final int currentIndex = _step == PairingStep.failed
        ? -1
        : _visualSteps.indexOf(_step);
    return Row(
      children: <Widget>[
        for (int i = 0; i < _visualSteps.length; i++)
          Expanded(
            child: Padding(
              padding: EdgeInsets.only(right: _gapAfter(i)),
              child: Container(
                height: _progressBarHeight,
                decoration: smoothDecoration(
                  color: _segmentColor(tokens, i, currentIndex),
                  radius: context.shape.pill,
                ),
              ),
            ),
          ),
      ],
    );
  }

  /// 最后一格不留缝，其余格之间留一档小间距。
  double _gapAfter(int index) {
    final bool last = index == _visualSteps.length - 1;
    return last ? AppSpacing.none : AppSpacing.xs;
  }

  Color _segmentColor(PartnerTokenColors tokens, int index, int currentIndex) {
    if (currentIndex < 0) return tokens.dividerLine;
    if (index < currentIndex) return tokens.primaryMuted;
    if (index == currentIndex) return tokens.primary;
    return tokens.dividerLine;
  }

  Widget _buildStep(BuildContext context) {
    return switch (_step) {
      PairingStep.scan => _buildScan(context),
      PairingStep.verifyHost => _buildVerifyHost(context),
      PairingStep.confirmCode => _buildConfirmCode(context),
      PairingStep.link => _buildLink(context),
      PairingStep.probe => _buildProbe(context),
      PairingStep.done => _buildDone(context),
      PairingStep.failed => _buildFailed(context),
    };
  }

  Widget _buildScan(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Expanded(child: _stepHeading(context)),
            if (widget.relaySupportsPairing)
              RemoteIconAction(
                key: const ValueKey<String>('remote.pairing.scan'),
                label: '扫描电脑上的配对码',
                icon: AppIcons.scan,
                onPressed: _busy ? null : _runScan,
              ),
          ],
        ),
        const SizedBox(height: AppSpacing.sm),
        AppInput(
          key: const ValueKey<String>('remote.pairing.paste'),
          hint: '粘贴配对链接',
          controller: _pasteController,
          keyboardType: TextInputType.url,
          onSubmitted: _usePastedPayload,
        ),
        if (!widget.relaySupportsPairing) ...<Widget>[
          const SizedBox(height: AppSpacing.sm),
          Align(
            alignment: Alignment.centerLeft,
            child: AppButton(
              variant: AppButtonVariant.text,
              size: AppButtonSize.small,
              corner: AppButtonCorner.dialog,
              label: '服务地址',
              onPressed: _openRelayAddress,
            ),
          ),
          if (_relayController.text.trim().isNotEmpty)
            Text(
              '服务地址：${_relayController.text.trim()}',
              style: TextStyle(
                fontSize: PartnerTypography.bodySmall,
                color: tokens.textTertiary,
              ),
            ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            '这条链路不支持扫码配对，请粘贴配对链接或填写服务地址。',
            style: TextStyle(
              fontSize: PartnerTypography.bodySmall,
              color: tokens.textSecondary,
            ),
          ),
        ],
        if (_hint != null) ...<Widget>[
          const SizedBox(height: AppSpacing.xs),
          Text(
            _hint!,
            style: TextStyle(
              fontSize: PartnerTypography.bodySmall,
              color: tokens.textSecondary,
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildVerifyHost(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final RemotePairingHost? host = _host;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _stepHeading(context),
        const SizedBox(height: AppSpacing.md),
        if (host == null)
          Text(
            '正在确认这台电脑…',
            style: TextStyle(
              fontSize: PartnerTypography.bodySmall,
              color: tokens.textSecondary,
            ),
          )
        else
          RemotePaperItem(
            divided: true,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                _infoRow(context, '电脑名', host.name),
                if (host.platform != null && host.platform!.isNotEmpty)
                  _infoRow(context, '系统', host.platform!),
                if (host.address != null && host.address!.isNotEmpty)
                  _infoRow(context, '地址', host.address!),
              ],
            ),
          ),
        if (_hint != null) ...<Widget>[
          const SizedBox(height: AppSpacing.xs),
          Text(
            _hint!,
            style: TextStyle(
              fontSize: PartnerTypography.bodySmall,
              color: tokens.textSecondary,
            ),
          ),
        ],
      ],
    );
  }

  /// 输入框右侧的位数提示，只在已经输入时显示。
  String? _codeCounterText() {
    final int length = _codeController.text.trim().length;
    if (length == 0) return null;
    return '$length/$_minPairCodeLength';
  }

  Widget _buildConfirmCode(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _stepHeading(context),
        const SizedBox(height: AppSpacing.md),
        AppInput(
          key: const ValueKey<String>('remote.pairing.code'),
          hint: '六位配对码',
          controller: _codeController,
          keyboardType: TextInputType.number,
          // 自己数位数，不用 TextField 的 maxLength 计数器：
          // 它会渲染成英文「6 characters remaining」，和本页中文文案不搭。
          suffixText: _codeCounterText(),
          onChanged: (_) => setState(() {}),
        ),
        if (_hint != null) ...<Widget>[
          const SizedBox(height: AppSpacing.xs),
          Text(
            _hint!,
            style: TextStyle(
              fontSize: PartnerTypography.bodySmall,
              color: tokens.textSecondary,
            ),
          ),
        ],
        const SizedBox(height: AppSpacing.xs),
        Text(
          '六位码只在这台电脑上显示，别人的码不要输。',
          style: TextStyle(
            fontSize: PartnerTypography.bodySmall,
            color: tokens.textTertiary,
          ),
        ),
      ],
    );
  }

  Widget _buildLink(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _stepHeading(context),
        const SizedBox(height: AppSpacing.md),
        const LinearProgressIndicator(),
        const SizedBox(height: AppSpacing.sm),
        Text(
          '正在连上这台电脑。',
          style: TextStyle(
            fontSize: PartnerTypography.bodySmall,
            color: tokens.textSecondary,
          ),
        ),
      ],
    );
  }

  Widget _buildProbe(BuildContext context) {
    final RemotePairingProbe? probe = _probe;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _stepHeading(context),
        const SizedBox(height: AppSpacing.md),
        if (_busy) const LinearProgressIndicator(),
        RemotePaperItem(
          divided: !_busy,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              _infoRow(context, '延迟', _latencyText(probe)),
              _infoRow(context, '路径', _pathText(probe)),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildDone(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final RemotePairingHost? host = _host;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _stepHeading(context),
        const SizedBox(height: AppSpacing.md),
        RemotePaperItem(
          divided: true,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              _infoRow(context, '电脑', host?.name ?? '这台电脑'),
              _infoRow(context, '延迟', _latencyText(_probe)),
            ],
          ),
        ),
        const SizedBox(height: AppSpacing.xs),
        Text(
          '下次直接从「电脑」里选它就行。',
          style: TextStyle(
            fontSize: PartnerTypography.bodySmall,
            color: tokens.textTertiary,
          ),
        ),
      ],
    );
  }

  Widget _buildFailed(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    // 失败原因已经由 _stepHeading 的说明行给出（就是 _failureText），
    // 这里只补一句下一步怎么做，避免同一句话在弹窗里连说两遍。
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _stepHeading(context),
        const SizedBox(height: AppSpacing.md),
        Text(
          '点下面的重试重新走一遍，或者让电脑端生成一条新的配对链接。',
          style: TextStyle(
            fontSize: PartnerTypography.bodySmall,
            color: tokens.textTertiary,
          ),
        ),
      ],
    );
  }

  /// 每步的标题与说明。
  Widget _stepHeading(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          _titleOf(_step),
          style: TextStyle(
            fontSize: PartnerTypography.titleMedium,
            fontWeight: FontWeight.w600,
            color: tokens.textPrimary,
          ),
        ),
        const SizedBox(height: AppSpacing.xs),
        Text(
          _descriptionOf(_step),
          style: TextStyle(
            fontSize: PartnerTypography.bodySmall,
            color: tokens.textSecondary,
          ),
        ),
      ],
    );
  }

  Widget _infoRow(BuildContext context, String label, String value) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.xs),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            label,
            style: TextStyle(
              fontSize: PartnerTypography.bodySmall,
              color: tokens.textSecondary,
            ),
          ),
          const SizedBox(width: AppSpacing.md),
          Expanded(
            child: Text(
              value,
              textAlign: TextAlign.end,
              style: TextStyle(
                fontSize: PartnerTypography.bodySmall,
                fontWeight: FontWeight.w600,
                color: tokens.textPrimary,
              ),
            ),
          ),
        ],
      ),
    );
  }

  String _latencyText(RemotePairingProbe? probe) {
    if (probe == null) return '未测量';
    return '延迟 ${probe.latencyMs} ms';
  }

  String _pathText(RemotePairingProbe? probe) {
    final String? label = probe?.pathLabel;
    if (label == null || label.trim().isEmpty) return '未测量';
    return label;
  }

  /// 底部动作：等宽双按钮（取消 + 主行动），口径见 [AppDialogActions]。
  Widget _buildActions(BuildContext context) {
    return AppDialogActions(
      confirmLabel: _primaryLabelOf(_step),
      confirmKey: const ValueKey<String>('remote.pairing.primary'),
      onConfirm: _primaryEnabled(_step) ? _onPrimary : null,
      onCancel: _cancel,
      confirmLoading: _primaryLoading(_step),
    );
  }
}
