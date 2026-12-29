part of 'checklist_tree_row.dart';

class _BranchTurn extends CustomPainter {
  const _BranchTurn(this.ink, this.indent);
  final double indent;
  final Color ink;
  @override
  void paint(Canvas canvas, Size size) {
    final x = indent - ChecklistGeometry.step + AppSpacing.xl;
    const y = PartnerTheme.sizeTouchTarget / 2;
    canvas.drawPath(
      Path()
        ..moveTo(x, 0)
        ..lineTo(x, y - AppSpacing.sm)
        ..quadraticBezierTo(x, y, x + AppSpacing.sm, y)
        ..lineTo(x + AppSpacing.md, y),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeWidth = AppSpacing.quarter
        ..color = ink,
    );
  }

  @override
  bool shouldRepaint(_BranchTurn old) => old.ink != ink || old.indent != indent;
}

/// The reading indent does not change the right-side placement target or hit
/// geometry. After the fourth level the next turns take less horizontal room.
abstract final class ChecklistOutlineGeometry {
  static Color paper(BuildContext context) {
    final colors = context.tokenColors;
    return Color.lerp(colors.surfaceBase, colors.surfaceSunken, .65)!;
  }

  static Color pen(BuildContext context) {
    final colors = context.tokenColors;
    return Color.lerp(colors.borderStrong, colors.textSecondary, .24)!;
  }

  static double rowInset(BuildContext context, int depth) {
    final tight =
        MediaQuery.sizeOf(context).width <= PartnerTheme.sizeTouchTarget * 7 ||
        MediaQuery.textScalerOf(context).scale(PartnerTypography.bodyLarge) >
            PartnerTypography.bodyLarge * 1.4;
    final step = tight ? AppSpacing.s2_5 : AppSpacing.lg;
    final deeper = tight ? AppSpacing.s1_5 : AppSpacing.sm;
    return depth.clamp(0, 3) * step + (depth - 3).clamp(0, 5) * deeper;
  }

  static double inset(BuildContext context, int depth) {
    final tight =
        MediaQuery.sizeOf(context).width <= PartnerTheme.sizeTouchTarget * 7 ||
        MediaQuery.textScalerOf(context).scale(PartnerTypography.bodyLarge) >
            PartnerTypography.bodyLarge * 1.4;
    final step = tight ? AppSpacing.sm : AppSpacing.md;
    return depth.clamp(0, 3) * step + (depth - 3).clamp(0, 5) * AppSpacing.xs;
  }
}

/// A short attachment at the opening of a real branch. No rails cross rows
/// from other branches or intercept input.
class ChecklistOutlineTurn extends CustomPainter {
  const ChecklistOutlineTurn(
    this.ink,
    this.inset,
    this.parentInset, {
    this.opening = true,
    this.fromSibling = false,
    this.toSibling = false,
  });
  final Color ink;
  final double inset, parentInset;
  final bool opening, fromSibling, toSibling;

  @override
  void paint(Canvas canvas, Size size) {
    final x = parentInset + PartnerTheme.sizeTouchTarget / 2;
    final anchor = inset + PartnerTheme.sizeTouchTarget / 2;
    final edge = anchor - AppSpacing.half;
    const y = PartnerTheme.sizeTouchTarget / 2;
    final pen = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = AppSpacing.dividerWidth
      ..color = ink;
    if (opening && edge > x) {
      canvas.drawPath(
        Path()
          ..moveTo(x, 0)
          ..lineTo(x, y - AppSpacing.xs)
          ..quadraticBezierTo(x, y, edge, y),
        pen,
      );
    }
    // Only an uninterrupted run of adjacent leaves may share a stroke.
    // It stops before the next parent or when the branch returns a level.
    if (fromSibling) {
      canvas.drawLine(Offset(anchor, 0), Offset(anchor, y), pen);
    }
    if (toSibling) {
      canvas.drawLine(Offset(anchor, y), Offset(anchor, size.height), pen);
    }
  }

  @override
  bool shouldRepaint(ChecklistOutlineTurn old) =>
      old.ink != ink ||
      old.inset != inset ||
      old.parentInset != parentInset ||
      old.opening != opening ||
      old.fromSibling != fromSibling ||
      old.toSibling != toSibling;
}

/// One visible ancestor's axis, ending on a real row or carrying to its
/// next direct sibling. Depth alone never decides where it stops.
typedef ChecklistAncestorStem = ({int depth, int? endAt});

/// Paint-only link from the laid out date (or narrow progress) to its row.
/// No post-frame measurement, text estimate, or change to the hit geometry.
class _OutlineOpening {
  RenderBox? row, anchor;

  double? get bottom {
    final a = anchor, r = row;
    if (a == null ||
        r == null ||
        !a.attached ||
        !r.attached ||
        !a.hasSize ||
        !r.hasSize) {
      return null;
    }
    return a.localToGlobal(Offset(0, a.size.height), ancestor: r).dy;
  }

  Widget markAnchor(Widget child) =>
      _OutlinePaintAnchor((box) => anchor = box, child: child);
  Widget markRow(Widget child) =>
      _OutlinePaintAnchor((box) => row = box, child: child);
}

class _OutlinePaintAnchor extends SingleChildRenderObjectWidget {
  const _OutlinePaintAnchor(this.attach, {required super.child});

  final ValueChanged<RenderBox> attach;

  @override
  RenderProxyBox createRenderObject(BuildContext context) {
    final box = RenderProxyBox();
    attach(box);
    return box;
  }

  @override
  void updateRenderObject(BuildContext context, RenderProxyBox renderObject) =>
      attach(renderObject);
}

/// A deeper row carries its real ancestor's axis without another point.
class ChecklistTreeStems extends CustomPainter {
  const ChecklistTreeStems({
    required this.lineColor,
    required this.pointColor,
    required this.inheritedXs,
    required this.ownX,
    required this.continues,
    this.pinY = PartnerTheme.sizeTouchTarget / 2,
    this.endingXs = const [],
    this.openingX,
    this.readOpeningBottom,
  });
  final Color lineColor, pointColor;
  final double pinY;
  final List<double> inheritedXs, endingXs;
  final double? ownX, openingX;
  final bool continues;
  final double? Function()? readOpeningBottom;
  double? get openingBottom => readOpeningBottom?.call();

  @override
  void paint(Canvas canvas, Size size) {
    final pen = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = AppSpacing.dividerWidth
      ..color = lineColor;
    for (final x in inheritedXs) {
      final bottom = endingXs.contains(x) ? pinY : size.height;
      canvas.drawLine(Offset(x, 0), Offset(x, bottom), pen);
    }
    final startX = openingX, startY = openingBottom;
    if (startX != null &&
        startY != null &&
        startY < size.height &&
        !(continues && ownX == startX) &&
        !inheritedXs.contains(startX)) {
      canvas.drawLine(Offset(startX, startY), Offset(startX, size.height), pen);
    }
    final x = ownX;
    if (x == null) return;
    canvas.drawLine(
      Offset(x, 0),
      Offset(x, continues ? size.height : pinY),
      pen,
    );
    canvas.drawCircle(
      Offset(x, pinY),
      AppSpacing.half,
      Paint()..color = pointColor,
    );
  }

  @override
  bool shouldRepaint(ChecklistTreeStems old) =>
      old.pinY != pinY ||
      old.lineColor != lineColor ||
      old.pointColor != pointColor ||
      old.ownX != ownX ||
      old.continues != continues ||
      old.openingX != openingX ||
      old.readOpeningBottom != readOpeningBottom ||
      !listEquals(old.inheritedXs, inheritedXs) ||
      !listEquals(old.endingXs, endingXs);
}
