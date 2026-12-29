/// 对话准备态三点丝滑波浪占位气泡（Muse 呼吸节奏）。
///
/// 伙伴收到消息但尚未吐出首字时展示，三枚圆点以约 `0.22` 周期相位差做居中对称的
/// 正弦波浪起伏，并叠加深浅明度与不透明度（`0.35 -> 0.95`）平滑轮换；
/// 严格尊重 `MediaQuery.disableAnimationsOf(context)` 与减弱动态偏好（开启时定格为
/// 静止三点，不启循环动画）。
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/accessibility/motion_helper.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/cockpit_tokens.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/smooth_corner.dart';

/// 单颗准备态圆点在给定动画进度下的位移、透明度、缩放与深浅插值快照。
typedef PreparingDotMotion = ({
  double offsetY,
  double opacity,
  double scale,
  double toneT,
});

/// 伙伴首字到达前的三点波浪准备气泡。
class PartnerPreparingBubble extends StatefulWidget {
  const PartnerPreparingBubble({super.key});

  /// 波浪循环周期（1200ms，柔和克制不焦躁）。
  static const Duration waveCycleDuration = Duration(milliseconds: 1200);

  /// 相邻两颗圆点的相位差（约 0.22 个完整周期）。
  static const double dotPhaseStep = 0.22;

  /// 圆点最低与最高不透明度（深浅柔和轮换）。
  static const double minDotOpacity = 0.35;
  static const double maxDotOpacity = 0.95;

  /// 圆点微幅呼吸缩放区间。
  static const double minDotScale = 0.88;
  static const double maxDotScale = 1.08;

  /// 减弱动态模式下的静态不透明度与色阶权重。
  static const double staticOpacity = 0.62;
  static const double staticToneT = 0.55;

  /// 居中对称上下振幅系数（基于 [PartnerPreparingBubbleTokens.bounceAmplitude]）。
  static const double _centeredAmplitudeFactor = 0.72;

  /// 计算第 [index] 颗圆点在周期进度 [progress]（`0.0..1.0`）处的纯运动状态。
  static PreparingDotMotion sampleDotMotion(
    double progress,
    int index, {
    bool reduceMotion = false,
  }) {
    if (reduceMotion) {
      return (
        offsetY: 0.0,
        opacity: staticOpacity,
        scale: 1.0,
        toneT: staticToneT,
      );
    }
    final double shifted = (progress - index * dotPhaseStep) % 1.0;
    final double normalized = shifted < 0 ? shifted + 1.0 : shifted;
    final double rawSin = math.sin(normalized * math.pi * 2.0);
    final double wave = (rawSin + 1.0) * 0.5;
    final double amplitude =
        PartnerPreparingBubbleTokens.bounceAmplitude * _centeredAmplitudeFactor;
    final double offsetY = -rawSin * amplitude;
    final double opacity =
        minDotOpacity + (maxDotOpacity - minDotOpacity) * wave;
    final double scale = minDotScale + (maxDotScale - minDotScale) * wave;
    return (
      offsetY: offsetY,
      opacity: opacity.clamp(minDotOpacity, maxDotOpacity),
      scale: scale,
      toneT: wave.clamp(0.0, 1.0),
    );
  }

  @override
  State<PartnerPreparingBubble> createState() => _PartnerPreparingBubbleState();
}

class _PartnerPreparingBubbleState extends State<PartnerPreparingBubble>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: PartnerPreparingBubble.waveCycleDuration,
  );

  bool _reduceMotion = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final bool nextReduce =
        MediaQuery.disableAnimationsOf(context) ||
        MotionHelper.shouldReduceMotion(context);
    _reduceMotion = nextReduce;
    if (_reduceMotion) {
      if (_controller.isAnimating) {
        _controller.stop();
      }
    } else if (!_controller.isAnimating) {
      _controller.repeat();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final BorderRadius pillRadius = BorderRadius.circular(
      PartnerPreparingBubbleTokens.radius,
    );
    return Align(
      alignment: Alignment.centerLeft,
      child: Semantics(
        key: const ValueKey<String>('partner_preparing_bubble'),
        label: '伙伴正在准备回复',
        liveRegion: true,
        child: Container(
          width: PartnerPreparingBubbleTokens.width,
          height: PartnerPreparingBubbleTokens.height,
          decoration: smoothDecoration(
            color: tokens.bubblePartnerBg,
            borderRadius: pillRadius,
            borderColor: tokens.borderHairline,
            borderWidth: PartnerPreparingBubbleTokens.borderWidth,
          ),
          alignment: Alignment.center,
          child: AnimatedBuilder(
            animation: _controller,
            builder: (BuildContext context, _) {
              return Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  for (
                    int i = 0;
                    i < PartnerPreparingBubbleTokens.dotCount;
                    i++
                  ) ...<Widget>[
                    if (i > 0)
                      const SizedBox(
                        width: PartnerPreparingBubbleTokens.dotSpacing,
                      ),
                    _buildDot(tokens, i),
                  ],
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildDot(PartnerTokenColors tokens, int index) {
    final PreparingDotMotion motion = PartnerPreparingBubble.sampleDotMotion(
      _controller.value,
      index,
      reduceMotion: _reduceMotion,
    );
    final Color dotColor =
        Color.lerp(tokens.textTertiary, tokens.textPrimary, motion.toneT) ??
        tokens.textSecondary;
    return Transform.translate(
      offset: Offset(0, motion.offsetY),
      child: Transform.scale(
        scale: motion.scale,
        child: Opacity(
          opacity: motion.opacity,
          child: Container(
            key: ValueKey<String>('partner_preparing_dot_$index'),
            width: PartnerPreparingBubbleTokens.dotDiameter,
            height: PartnerPreparingBubbleTokens.dotDiameter,
            decoration: BoxDecoration(
              color: dotColor,
              shape: BoxShape.circle,
            ),
          ),
        ),
      ),
    );
  }
}
