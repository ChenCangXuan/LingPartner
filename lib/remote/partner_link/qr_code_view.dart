/// 将纯 Dart 生成的二维码矩阵绘制成 Flutter 组件（不引入第三方运行时）。
library;

import 'package:flutter/material.dart';

import '../../core/theme/semantic_colors.dart';
import 'qr_code_encoder.dart';

final class PartnerQrCodeView extends StatelessWidget {
  const PartnerQrCodeView({
    super.key,
    required this.data,
    this.size = 216,
    this.quietZoneModules = 4,
  });

  final String data;
  final double size;
  final int quietZoneModules;

  @override
  Widget build(BuildContext context) {
    final QrMatrix matrix = QrCodeEncoder.encode(data);
    return Semantics(
      label: 'LingPartner',
      image: true,
      child: SizedBox.square(
        dimension: size,
        child: CustomPaint(
          painter: _QrPainter(
            matrix: matrix,
            quietZoneModules: quietZoneModules,
            foreground: Theme.of(context).colorScheme.scrim,
          ),
        ),
      ),
    );
  }
}

final class _QrPainter extends CustomPainter {
  const _QrPainter({
    required this.matrix,
    required this.quietZoneModules,
    required this.foreground,
  });

  final QrMatrix matrix;
  final int quietZoneModules;
  final Color foreground;

  @override
  void paint(Canvas canvas, Size size) {
    final double extent = size.shortestSide;
    final double side = extent / (matrix.size + quietZoneModules * 2);
    final Paint bg = Paint()..color = SemanticColors.white;
    canvas.drawRect(Offset.zero & Size.square(extent), bg);
    final Paint fg = Paint()..color = foreground;
    final double origin = quietZoneModules * side;
    // Merge contiguous horizontal runs in a row into rectangles for speed.
    for (int row = 0; row < matrix.size; row++) {
      int col = 0;
      while (col < matrix.size) {
        if (!matrix.isDark(row, col)) {
          col++;
          continue;
        }
        final int start = col;
        while (col < matrix.size && matrix.isDark(row, col)) {
          col++;
        }
        final double left = origin + start * side;
        final double top = origin + row * side;
        canvas.drawRect(
          Rect.fromLTWH(left, top, (col - start) * side, side),
          fg,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_QrPainter oldDelegate) =>
      oldDelegate.matrix.modules != matrix.modules ||
      oldDelegate.quietZoneModules != quietZoneModules ||
      oldDelegate.foreground != foreground;
}
