import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/partner_chat_metrics.dart';
import '../../core/theme/semantic_colors.dart';

/// A textual toolbar can use the standard curve. The artwork and overlapping
/// nameplate need quieter ink alongside their silhouette until it clears.
enum ChatReadingTopTreatment { standard, floatingSeat }

/// Mask only the reading surface, never the actions or status above it.
class ChatReadingTopFade extends StatelessWidget {
  const ChatReadingTopFade({
    super.key,
    required this.maskKey,
    required this.recoveryBottom,
    required this.child,
    this.treatment = ChatReadingTopTreatment.standard,
  });

  final Key maskKey;
  final double recoveryBottom;
  final Widget child;
  final ChatReadingTopTreatment treatment;

  // Same actual edge and monotone anchors as the standard curve: change only
  // the text contrast behind a companion, never the chrome or the dock below.
  static const _seatAlphas = [0.0, 0.025, 0.05, 0.095, 0.24, 1.0];

  @override
  Widget build(BuildContext context) {
    final alphas = switch (treatment) {
      ChatReadingTopTreatment.standard => PartnerChatMetrics.topFadeAlphas,
      ChatReadingTopTreatment.floatingSeat => _seatAlphas,
    };
    return ShaderMask(
      key: maskKey,
      blendMode: BlendMode.dstIn,
      shaderCallback: (bounds) {
        // Only the alpha of this opaque ink matters to dstIn.
        const maskInk = SemanticColors.white;
        final height = bounds.height;
        final end = height <= 0
            ? 0.0
            : (recoveryBottom / height).clamp(0.0, 1.0);
        if (end <= 0) {
          return const LinearGradient(colors: [maskInk, maskInk])
              .createShader(bounds);
        }
        return LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            for (final alpha in alphas) maskInk.withValues(alpha: alpha),
            if (end < 1) maskInk,
          ],
          stops: [
            for (final stop in PartnerChatMetrics.topFadeStops) end * stop,
            if (end < 1) 1.0,
          ],
        ).createShader(bounds);
      },
      child: child,
    );
  }
}

/// The already-laid-out header edge in the reading viewport's coordinates.
/// The header context must belong to the viewport subtree. Any transform around
/// the entire viewport (such as moving a quick chat card) cancels out.
double? chatReadingHeaderBottom(
  BuildContext? viewportContext,
  BuildContext? headerContext,
) {
  final viewport = viewportContext?.findRenderObject();
  final header = headerContext?.findRenderObject();
  if (viewport is! RenderBox ||
      !viewport.attached ||
      !viewport.hasSize ||
      header is! RenderBox ||
      !header.attached ||
      !header.hasSize ||
      header.size.isEmpty) {
    return null;
  }
  final bottom = header
      .localToGlobal(Offset(0, header.size.height), ancestor: viewport)
      .dy;
  return bottom.isFinite && bottom > 0 ? bottom : null;
}

/// Physical height of a laid-out surface, independent of its position.
double? chatReadingLayoutHeight(GlobalKey key) {
  final context = key.currentContext;
  final box = context is Element ? context.renderObject : null;
  if (box is! RenderBox || !box.attached || !box.hasSize) return null;
  return box.size.height;
}

/// Measure the first already-painted dock surface in the reading stack.
double? chatReadingDockHeight(
  GlobalKey stackKey,
  BuildContext? surfaceContext,
) {
  final stack = stackKey.currentContext?.findRenderObject();
  final surface = surfaceContext?.mounted == true
      ? surfaceContext?.findRenderObject()
      : null;
  if (stack is! RenderBox ||
      !stack.hasSize ||
      surface is! RenderBox ||
      !surface.hasSize ||
      surface.size.isEmpty) {
    return null;
  }
  final top = surface.localToGlobal(Offset.zero, ancestor: stack).dy;
  return (stack.size.height - top).clamp(0.0, stack.size.height);
}

/// The solid sibling below the real dock. Both paint and hits end here.
/// Keep it behind the existing dock, never above its buttons.
class ChatReadingDockBackdrop extends StatelessWidget {
  const ChatReadingDockBackdrop({
    super.key,
    required this.height,
    this.followInput = true,
  });

  final bool followInput;

  final double height;

  @override
  Widget build(BuildContext context) {
    return Positioned(
      left: 0,
      right: 0,
      bottom: 0,
      height: height,
      child: Listener(
        behavior: HitTestBehavior.opaque,
        child: ClipRect(
          clipper: _DockPaint(followInput),
          child: ColoredBox(
            color: context.tokenColors.surfaceBase.withValues(alpha: 1),
          ),
        ),
      ),
    );
  }
}

// 顶部弧线由真正的输入框遮挡，不给它再画一个近似圆角。底板从弧线切点以下才覆盖全宽。
// 仍保留原始布局高度和整块点击保护，滚动到末尾时文字能完整停在输入框上方。
final class _DockPaint extends CustomClipper<Rect> {
  const _DockPaint(this.rounded);
  final bool rounded;
  @override
  Rect getClip(Size size) {
    final top = rounded
        ? PartnerChatMetrics.composerRadius.clamp(0.0, size.height)
        : 0.0;
    return Rect.fromLTRB(0, top, size.width, size.height);
  }

  @override
  bool shouldReclip(_DockPaint other) => rounded != other.rounded;
}
