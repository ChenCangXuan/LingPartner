import 'package:flutter/material.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icon_size.dart';
import '../domain/smart_lists.dart';

enum TaskDirectoryMark {
  board,
  calendar,
  checklist,
  folder,
  three,
  today,
  tomorrow,
  week,
  history,
  inbox,
  all,
}

/// 与底栏统一的线性轮廓。图形只表达去向，不用排序箭头代替清单。
class TaskDirectoryIcon extends StatelessWidget {
  const TaskDirectoryIcon(
    this.mark, {
    super.key,
    this.color,
    this.size = AppIconSize.lg,
  });
  final Color? color;
  final double size;
  factory TaskDirectoryIcon.forList(String? id) =>
      TaskDirectoryIcon(switch (id) {
        SmartLists.next3d => TaskDirectoryMark.three,
        SmartLists.today => TaskDirectoryMark.today,
        SmartLists.week => TaskDirectoryMark.week,
        SmartLists.tomorrow => TaskDirectoryMark.tomorrow,
        SmartLists.inbox => TaskDirectoryMark.inbox,
        SmartLists.allOpen => TaskDirectoryMark.all,
        SmartLists.last7d || SmartLists.last30d => TaskDirectoryMark.history,
        _ => TaskDirectoryMark.folder,
      });
  final TaskDirectoryMark mark;
  @override
  Widget build(BuildContext context) => CustomPaint(
    size: Size.square(size),
    painter: _Mark(mark, color ?? context.tokenColors.textSecondary),
  );
}

class _Mark extends CustomPainter {
  const _Mark(this.mark, this.ink);
  final TaskDirectoryMark mark;
  final Color ink;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 24, size.height / 24);
    final line = Paint()
      ..style = PaintingStyle.stroke
      ..color = ink
      ..strokeWidth = 1.65
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final fill = Paint()..color = ink;
    void box(double l, double t, double r, double b, [double radius = 2.5]) =>
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTRB(l, t, r, b),
            Radius.circular(radius),
          ),
          line,
        );
    void bar(double a, double b, double c, double d) =>
        canvas.drawLine(Offset(a, b), Offset(c, d), line);
    void dot(double a, double b, [double radius = 1]) =>
        canvas.drawCircle(Offset(a, b), radius, fill);
    void path(Path p) => canvas.drawPath(p, line);
    switch (mark) {
      case TaskDirectoryMark.board:
        box(3, 4, 9.5, 20, 1.7);
        box(13.5, 4, 21, 10, 1.7);
        box(13.5, 14, 21, 20, 1.7);
      case TaskDirectoryMark.checklist:
        for (final y in [7.0, 16.0]) {
          path(
            Path()
              ..moveTo(3, y)
              ..relativeLineTo(2, 2)
              ..relativeLineTo(4, -4),
          );
          bar(12, y, 21, y);
        }
      case TaskDirectoryMark.folder:
        path(
          Path()
            ..moveTo(3, 7)
            ..quadraticBezierTo(3, 4, 6, 4)
            ..lineTo(9, 4)
            ..lineTo(12, 7)
            ..lineTo(18, 7)
            ..quadraticBezierTo(21, 7, 21, 10)
            ..lineTo(21, 17)
            ..quadraticBezierTo(21, 20, 18, 20)
            ..lineTo(6, 20)
            ..quadraticBezierTo(3, 20, 3, 17)
            ..close(),
        );
        bar(8, 12, 16, 12);
      case TaskDirectoryMark.three:
        box(2, 5, 22, 19);
        bar(9, 5, 9, 19);
        bar(15, 5, 15, 19);
        for (final x in [5.5, 12.0, 18.5]) {
          dot(x, 9);
        }
      case TaskDirectoryMark.calendar ||
          TaskDirectoryMark.today ||
          TaskDirectoryMark.tomorrow ||
          TaskDirectoryMark.week:
        box(3, 5, 21, 21, 3.5);
        bar(8, 3, 8, 7);
        bar(16, 3, 16, 7);
        bar(3, 10, 21, 10);
        if (mark == TaskDirectoryMark.today) {
          dot(12, 15.5, 2.1);
        } else if (mark == TaskDirectoryMark.tomorrow) {
          bar(8, 15.5, 16, 15.5);
          path(
            Path()
              ..moveTo(13.5, 13)
              ..lineTo(16, 15.5)
              ..lineTo(13.5, 18),
          );
        } else if (mark == TaskDirectoryMark.week) {
          bar(7, 15.5, 17, 15.5);
        } else {
          for (final x in [8.0, 12.0, 16.0]) {
            dot(x, 14);
            dot(x, 17.5);
          }
        }
      case TaskDirectoryMark.history:
        canvas.drawCircle(const Offset(12, 12), 9, line);
        bar(12, 7, 12, 12);
        bar(12, 12, 16, 14);
      case TaskDirectoryMark.all:
        path(
          Path()
            ..moveTo(12, 3)
            ..lineTo(22, 8)
            ..lineTo(12, 13)
            ..lineTo(2, 8)
            ..close(),
        );
        for (final y in [12.0, 16.0]) {
          path(
            Path()
              ..moveTo(3, y)
              ..relativeLineTo(9, 4.5)
              ..relativeLineTo(9, -4.5),
          );
        }
      case TaskDirectoryMark.inbox:
        path(
          Path()
            ..moveTo(2.5, 13)
            ..lineTo(6, 5)
            ..lineTo(18, 5)
            ..lineTo(21.5, 13)
            ..lineTo(21.5, 17)
            ..quadraticBezierTo(21.5, 20, 18.5, 20)
            ..lineTo(5.5, 20)
            ..quadraticBezierTo(2.5, 20, 2.5, 17)
            ..close()
            ..moveTo(2.5, 13)
            ..lineTo(8, 13)
            ..lineTo(10, 16)
            ..lineTo(14, 16)
            ..lineTo(16, 13)
            ..lineTo(21.5, 13),
        );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_Mark oldDelegate) =>
      oldDelegate.ink != ink || oldDelegate.mark != mark;
}
