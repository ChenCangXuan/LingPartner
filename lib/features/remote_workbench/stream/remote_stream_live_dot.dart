/// 远控对话流里唯一会动的那一处：正文尾部的呼吸点与「等待回应」提示。
///
/// 只跟着内容增长跳一下，没有新内容就静止；减弱动效时完全静止。
library;

import 'package:flutter/material.dart';

import '../../../core/accessibility/motion_helper.dart';
import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_typography.dart';

/// 正文增长时尾部的呼吸点：每来一段新内容轻轻亮一次，停下就静止。
///
/// 只跟着内容增长跳动，不做无限循环——没有新内容时不留任何排帧，
/// 读屏只在阶段变化时播一次「正在回复」。
class RemoteStreamingTail extends StatefulWidget {
  const RemoteStreamingTail({super.key, required this.pulseToken});

  /// 内容增长的计数（这里用正文字数）：变了就跳一下。
  final int pulseToken;

  @override
  State<RemoteStreamingTail> createState() => _RemoteStreamingTailState();
}

class _RemoteStreamingTailState extends State<RemoteStreamingTail>
    with SingleTickerProviderStateMixin {
  static const Duration _pulseDuration = Duration(milliseconds: 900);
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: _pulseDuration,
  );

  @override
  void initState() {
    super.initState();
    _pulse.value = 1;
  }

  @override
  void didUpdateWidget(RemoteStreamingTail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pulseToken != widget.pulseToken) {
      _pulse.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final bool still = MotionHelper.shouldReduceMotion(context);
    return Padding(
      key: const ValueKey<String>('remote.stream.tail'),
      padding: const EdgeInsets.only(top: AppSpacing.xs),
      child: Semantics(
        liveRegion: true,
        label: '正在回复',
        child: ExcludeSemantics(
          child: AnimatedBuilder(
            animation: _pulse,
            builder: (BuildContext context, Widget? _) => RemoteLiveDot(
              color: tokens.primaryText,
              strength: still ? 1 : _pulse.value,
            ),
          ),
        ),
      ),
    );
  }
}

/// 那一颗指示「这里还在动」的小点，不做动画，动画由外层的计数驱动。
class RemoteLiveDot extends StatelessWidget {
  const RemoteLiveDot({super.key, required this.color, this.strength = 1});

  final Color color;

  /// 0 到 1：越小越淡，用来做一次呼吸。
  final double strength;

  @override
  Widget build(BuildContext context) {
    return Opacity(
      opacity: 0.35 + 0.45 * strength,
      child: Container(
        width: AppSpacing.s1_5,
        height: AppSpacing.s1_5,
        decoration: BoxDecoration(shape: BoxShape.circle, color: color),
      ),
    );
  }
}

/// 电脑已接手、正文还没到：一行安静的字 + 一个呼吸点，不留空白和省略号。
class RemoteAwaitingReplyRow extends StatelessWidget {
  const RemoteAwaitingReplyRow({super.key});

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Semantics(
      liveRegion: true,
      label: '等待电脑回应',
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          ExcludeSemantics(
            child: RemoteLiveDot(color: tokens.primaryText),
          ),
          const SizedBox(width: AppSpacing.xs),
          Text(
            '等待回应',
            style: TextStyle(
              fontSize: PartnerTypography.label,
              color: tokens.textTertiary,
            ),
          ),
        ],
      ),
    );
  }
}

