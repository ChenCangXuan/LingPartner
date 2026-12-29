import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';

enum StoryMotif { riverBridge, ginkgo }

/// Decorative artwork for an explicitly associated item. The parent owns
/// the action, accessible label and space budget.
class StoryArt extends StatelessWidget {
  const StoryArt(this.motif, {super.key});
  final StoryMotif motif;

  static const weekSize = Size(114, 52);
  static const quoteSize = Size(74, 48);
  static const noteSize = Size(84, 80);

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    return IgnorePointer(
      child: ExcludeSemantics(
        child: FittedBox(
          fit: BoxFit.contain,
          child: CustomPaint(
            size: motif == StoryMotif.riverBridge
                ? const Size(178, 92)
                : const Size(95, 90),
            painter: _StoryPainter(
              motif,
              colors.textPrimary,
              colors.surfaceBase,
              colors.primaryText,
            ),
          ),
        ),
      ),
    );
  }
}

/// Native vector paths from the approved daily screens' sceneArt and leaf.
class _StoryPainter extends CustomPainter {
  const _StoryPainter(this.motif, this.ink, this.paper, this.accent);
  final StoryMotif motif;
  final Color ink, paper, accent;

  @override
  void paint(Canvas canvas, Size size) {
    final pen = Paint()
      ..color = ink
      ..style = PaintingStyle.stroke
      ..strokeJoin = StrokeJoin.round
      ..strokeCap = StrokeCap.round;
    void line(Path path, [double width = 1.4]) {
      canvas.drawPath(path, pen..strokeWidth = width);
    }

    void filled(Path path, Color color, [double width = 1.4]) {
      canvas.drawPath(path, Paint()..color = color);
      line(path, width);
    }

    if (motif == StoryMotif.ginkgo) {
      canvas.drawCircle(const Offset(63, 31), 24, Paint()..color = accent);
      canvas.save();
      canvas.translate(48, 48);
      canvas.rotate(-17 * math.pi / 180);
      canvas.translate(-48, -48);
      filled(
        Path()
          ..moveTo(44, 67)
          ..quadraticBezierTo(33, 46, 6, 37)
          ..quadraticBezierTo(6, 28, 15, 27)
          ..quadraticBezierTo(14, 20, 24, 19)
          ..quadraticBezierTo(26, 11, 33, 14)
          ..quadraticBezierTo(36, 9, 42, 9)
          ..lineTo(47, 28)
          ..lineTo(50, 9)
          ..quadraticBezierTo(60, 8, 62, 12)
          ..quadraticBezierTo(69, 9, 73, 16)
          ..quadraticBezierTo(81, 14, 83, 25)
          ..quadraticBezierTo(91, 27, 89, 37)
          ..quadraticBezierTo(61, 42, 44, 67)
          ..close(),
        paper,
      );
      final veins = Path();
      for (var i = 0; i < 24; i++) {
        final delta = i - 11.5;
        final y = i == 11 || i == 12 ? 30.0 : 13.0 + .158 * delta * delta;
        veins
          ..moveTo(44, 66)
          ..quadraticBezierTo(39.0 + (i - 9) * 1.5, 42, 10.0 + 3.28 * i, y);
      }
      line(veins, .77);
      line(
        Path()
          ..moveTo(44, 67)
          ..quadraticBezierTo(46, 79, 31, 83)
          ..moveTo(44, 67)
          ..quadraticBezierTo(43, 77, 34, 83)
          ..moveTo(10, 79)
          ..lineTo(20, 79)
          ..moveTo(15, 74)
          ..lineTo(15, 84)
          ..moveTo(80, 58)
          ..lineTo(88, 58)
          ..moveTo(84, 54)
          ..lineTo(84, 62),
      );
      canvas.restore();
      return;
    }
    canvas.drawCircle(const Offset(117, 33), 21, Paint()..color = accent);
    filled(
      Path()
        ..moveTo(10, 60)
        ..lineTo(169, 60)
        ..moveTo(19, 55)
        ..lineTo(29, 52)
        ..lineTo(35, 54)
        ..lineTo(64, 42)
        ..lineTo(91, 55)
        ..lineTo(105, 50)
        ..lineTo(133, 56)
        ..lineTo(146, 49)
        ..lineTo(164, 56),
      paper,
      .7,
    );
    final water = Path();
    for (var i = 0; i < 38; i++) {
      final x = 8.0 + 41 * i % 141;
      final y = 64.0 + i % 13 * 1.55;
      water
        ..moveTo(x, y)
        ..lineTo(x + 4 + 5 * i % 16, y);
    }
    line(water, .85);
    filled(
      Path()
        ..moveTo(5, 60)
        ..quadraticBezierTo(89, 7, 173, 60)
        ..lineTo(162, 61)
        ..quadraticBezierTo(139, 48, 137, 61)
        ..lineTo(129, 61)
        ..cubicTo(120, 36, 58, 36, 48, 61)
        ..lineTo(40, 61)
        ..quadraticBezierTo(37, 48, 16, 61)
        ..close(),
      ink,
    );
    line(
      Path()
        ..moveTo(9, 56)
        ..quadraticBezierTo(89, 4, 168, 56)
        ..moveTo(8, 53)
        ..quadraticBezierTo(89, 2, 169, 53),
    );
    final rail = Path();
    for (var i = 0; i < 17; i++) {
      final x = 10.0 + i * 9.8;
      final y = 25.0 + (i - 8) * (i - 8) * .42;
      rail
        ..moveTo(x, y)
        ..lineTo(x, y + 6);
    }
    line(rail, 1.6);
    final grass = Path();
    for (var i = 0; i < 22; i++) {
      final x = 12.0 + i * 1.4;
      grass
        ..moveTo(x, 83)
        ..quadraticBezierTo(
          x - 10 + i % 12,
          71,
          x - 12 + i % 20,
          74.0 - i % 7 * 3,
        );
    }
    line(grass, 1);
    filled(
      Path()
        ..moveTo(103, 70)
        ..lineTo(109, 75)
        ..lineTo(133, 75)
        ..lineTo(141, 69)
        ..lineTo(118, 71)
        ..close(),
      ink,
    );
    filled(
      Path()
        ..moveTo(119, 72)
        ..lineTo(119, 57)
        ..lineTo(130, 68)
        ..lineTo(120, 68)
        ..moveTo(114, 57)
        ..lineTo(105, 68)
        ..lineTo(114, 68)
        ..close(),
      paper,
    );
    line(
      Path()
        ..moveTo(37, 21)
        ..quadraticBezierTo(42, 20, 45, 24)
        ..quadraticBezierTo(46, 19, 51, 18)
        ..moveTo(55, 10)
        ..quadraticBezierTo(59, 10, 61, 13)
        ..quadraticBezierTo(63, 9, 66, 9)
        ..moveTo(62, 21)
        ..quadraticBezierTo(66, 20, 68, 23)
        ..quadraticBezierTo(70, 19, 74, 19),
      1.75,
    );
  }

  @override
  bool shouldRepaint(_StoryPainter oldDelegate) =>
      oldDelegate.motif != motif ||
      oldDelegate.ink != ink ||
      oldDelegate.paper != paper ||
      oldDelegate.accent != accent;
}
