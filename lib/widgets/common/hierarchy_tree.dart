import 'package:flutter/material.dart';

import '../../features/task/domain/status_aggregation.dart';
import '../../core/theme/app_icon_size.dart';
import 'task_status_badge.dart';

/// 层级树行几何常量与纯几何组件（Phase 3.5 从事件树抽出）。
///
/// 为什么抽出来：清单视图与事件视图必须用**同一套几何**，否则同一份数据
/// 在两个视图里的缩进/竖线位置不同，看起来像两套实现。这个文件只放纯几何，
/// 不含任何事件或任务业务逻辑，两边共用。
///
/// 几何恒等式（2026-09-26 像素实测，勿凭感觉改）：
/// - 每层缩进 [indentPerDepth] = 16（= AppSpacing.lg）
/// - 行首外 margin [rowMargin] = 6，基准内缩 [baseInset] = 3
/// - 状态点槽宽 [statusDotSlot] = 30，圆心在槽中心（半径 8）
/// - 竖线心 = [rowMargin] + [baseInset] + depth*slot + [railInset]
///   而 depth 行圆圈心 = 同上 → 线正好落在父圆圈正中。
///
/// 少抄任何一个常量（尤其 [statusDotSlot] 与 [baseInset]）都会让两边的
/// 一级符号错开约 7px。
class HierarchyGeometry {
  HierarchyGeometry._();

  /// 每层缩进格宽。
  static const double indentPerDepth = 16.0;

  /// 行首外边距（行容器 padding 的一部分）。
  static const double rowMargin = 6.0;

  /// 基准内缩（圆圈墨迹左缘对齐缩进步长）。
  static const double baseInset = 3.0;

  /// 状态点槽宽（圆圈 + 两侧留白）。
  static const double statusDotSlot = 30.0;

  /// 竖线在格内的偏移（= 状态圆圈半径），使竖线落在父任务圆圈中心。
  static const double railInset = 15.0;

  /// 竖线宽度。
  static const double railWidth = 1.0;

  /// 一行的固定行高（两行制）。
  static const double rowHeight = 40.0;

  /// 本行状态点左侧需要预留的宽度（margin + 基准内缩）。
  static const double leadingWidth = rowMargin + baseInset;

  /// 某 depth 行的状态点圆心相对行左缘的 x。
  static double dotCenterX(int depth) =>
      rowMargin + baseInset + depth * indentPerDepth + railInset;
}

/// 祖先列竖线画笔：在 `0..depth-1` 每层画一条竖线。
///
/// 逐层线色由调用方给（按深度递实），本类只管几何。
class HierarchyRailsPainter extends CustomPainter {
  /// 本行 depth（≥1 才会被创建）。
  final int depth;

  /// 每层缩进格宽。
  final double slot;

  /// 竖线在格内的偏移（= 状态圆圈半径）。
  final double inset;

  /// 每层线色，索引 0 = 第 1 层。
  final List<Color> colors;

  final double width;

  HierarchyRailsPainter({
    required this.depth,
    required this.slot,
    required this.inset,
    required this.colors,
    required this.width,
  });

  @override
  void paint(Canvas canvas, Size size) {
    for (var i = 0; i < depth; i++) {
      final x = i * slot + inset;
      if (x > size.width) continue;
      final paint = Paint()
        ..color = colors[i]
        ..strokeWidth = width;
      // 满行高：上下贯通，与相邻行的同列线首尾相接成一条长线。
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
    }
  }

  @override
  bool shouldRepaint(covariant HierarchyRailsPainter old) =>
      old.depth != depth ||
      old.slot != slot ||
      old.inset != inset ||
      old.width != width ||
      !_listEq(old.colors, colors);

  static bool _listEq<T>(List<T> a, List<T> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

/// 行首状态点：三态签名（复用 [TaskStatusBadge.progress]）。
///
/// pending↔completed 单击直切（完成经调用方守卫）；dropped 由调用方决定可点性。
class HierarchyStatusDot extends StatelessWidget {
  final TaskProgressStatus progress;
  final VoidCallback? onTap;

  const HierarchyStatusDot({super.key, required this.progress, this.onTap});

  @override
  Widget build(BuildContext context) {
    final interactive =
        progress == TaskProgressStatus.pending ||
        progress == TaskProgressStatus.completed;
    return SizedBox(
      width: HierarchyGeometry.statusDotSlot,
      child: Center(
        child: TaskStatusBadge.progress(
          status: progress,
          size: AppIconSize.sm,
          onTap: interactive ? onTap : null,
        ),
      ),
    );
  }
}
