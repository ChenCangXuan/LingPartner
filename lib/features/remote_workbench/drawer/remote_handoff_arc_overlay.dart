/// 远控工作台会话抽屉的交接直虚线时间轴叠加层与子会话纯竖线缩进导轨。
library;

import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../../core/accessibility/motion_helper.dart';
import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_spacing.dart';
import 'remote_drawer_family_logic.dart';

/// 按当前设备像素比将线条起点贴齐整数物理像素边缘，避免在非整数缩放屏上
/// 跨两列物理像素抗锯齿而显得发粗发虚。
double snapRemoteDrawerStrokeCenter(
  double logicalPos,
  double strokeWidth,
  double dpr,
) {
  final double safeDpr = dpr > 0 ? dpr : 1.0;
  final double halfPhys = (strokeWidth * safeDpr) / 2.0;
  final double edgePhys = (logicalPos * safeDpr - halfPhys).roundToDouble();
  return (edgePhys + halfPhys) / safeDpr;
}

/// 交接虚线轴心 x（逻辑像素）：与会话行状态点圆心同一坐标空间、同一竖线。
/// 行卡外层 Padding 左 AppSpacing.sm + 行内 16dp 槽正中 kRemoteDrawerStatusDotCenterInset。
double remoteHandoffArcAxisX(double devicePixelRatio) {
  return snapRemoteDrawerStrokeCenter(
    AppSpacing.sm + kRemoteDrawerStatusDotCenterInset,
    AppSpacing.hairline,
    devicePixelRatio,
  );
}

/// 激活态左侧同级交接直虚线时间轴覆盖层（仅在激活会话属于同区交接链时挂载）。
class RemoteHandoffArcOverlay extends StatefulWidget {
  const RemoteHandoffArcOverlay({
    super.key,
    required this.stackKey,
    required this.scrollController,
    required this.orderedChainIds,
    required this.rowKeys,
    required this.color,
    this.openListenable,
  });

  final GlobalKey stackKey;
  final ScrollController scrollController;
  final List<String> orderedChainIds;
  final Map<String, GlobalKey> rowKeys;
  final Color color;
  final ValueListenable<bool>? openListenable;

  @override
  State<RemoteHandoffArcOverlay> createState() =>
      _RemoteHandoffArcOverlayState();
}

class _RemoteHandoffArcOverlayState extends State<RemoteHandoffArcOverlay>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1200),
  );
  List<({String id, double y})> _points = const <({String id, double y})>[];
  bool _measureScheduled = false;

  @override
  void initState() {
    super.initState();
    widget.scrollController.addListener(_scheduleMeasure);
    widget.openListenable?.addListener(_syncAnimation);
    _scheduleMeasure();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncAnimation();
    _scheduleMeasure();
  }

  @override
  void didUpdateWidget(RemoteHandoffArcOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.scrollController != widget.scrollController) {
      oldWidget.scrollController.removeListener(_scheduleMeasure);
      widget.scrollController.addListener(_scheduleMeasure);
    }
    if (oldWidget.openListenable != widget.openListenable) {
      oldWidget.openListenable?.removeListener(_syncAnimation);
      widget.openListenable?.addListener(_syncAnimation);
    }
    _syncAnimation();
    _scheduleMeasure();
  }

  void _syncAnimation() {
    if (!mounted) return;
    final bool reduced = MotionHelper.shouldReduceMotion(context);
    final bool open = widget.openListenable?.value ?? true;
    if (reduced || !open) {
      if (_controller.isAnimating) _controller.stop();
      _controller.value = 0;
    } else if (!_controller.isAnimating) {
      _controller.repeat();
    }
  }

  void _scheduleMeasure() {
    if (_measureScheduled) return;
    _measureScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _measureScheduled = false;
      if (!mounted) return;
      _measureNow();
    });
  }

  void _measureNow() {
    final RenderObject? stackRo =
        widget.stackKey.currentContext?.findRenderObject();
    if (stackRo is! RenderBox || !stackRo.hasSize) return;
    final List<({String id, double y})> next = <({String id, double y})>[];
    for (final String sid in widget.orderedChainIds) {
      final RenderObject? ro =
          widget.rowKeys[sid]?.currentContext?.findRenderObject();
      if (ro is! RenderBox || !ro.hasSize) continue;
      final Offset globalCenter = ro.localToGlobal(
        Offset(0, ro.size.height / 2),
      );
      final Offset localCenter = stackRo.globalToLocal(globalCenter);
      next.add((id: sid, y: localCenter.dy));
    }
    if (_samePoints(_points, next)) return;
    setState(() => _points = next);
  }

  static bool _samePoints(
    List<({String id, double y})> a,
    List<({String id, double y})> b,
  ) {
    if (a.length != b.length) return false;
    for (int i = 0; i < a.length; i++) {
      if (a[i].id != b[i].id || (a[i].y - b[i].y).abs() > 0.5) {
        return false;
      }
    }
    return true;
  }

  @override
  void dispose() {
    widget.scrollController.removeListener(_scheduleMeasure);
    widget.openListenable?.removeListener(_syncAnimation);
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_points.length < 2) return const SizedBox.shrink();
    final double dpr = MediaQuery.devicePixelRatioOf(context);
    return AnimatedBuilder(
      animation: _controller,
      builder: (BuildContext context, Widget? _) {
        return CustomPaint(
          painter: _RemoteHandoffArcPainter(
            points: _points,
            newestId: widget.orderedChainIds.last,
            phase: _controller.value,
            color: widget.color,
            surfaceColor: context.tokenColors.drawerSurface,
            devicePixelRatio: dpr,
          ),
        );
      },
    );
  }
}

class _RemoteHandoffArcPainter extends CustomPainter {
  const _RemoteHandoffArcPainter({
    required this.points,
    required this.newestId,
    required this.phase,
    required this.color,
    required this.surfaceColor,
    required this.devicePixelRatio,
  });

  final List<({String id, double y})> points;
  final String newestId;
  final double phase;
  final Color color;
  final Color surfaceColor;
  final double devicePixelRatio;

  @override
  void paint(Canvas canvas, Size size) {
    if (points.length < 2) return;
    // 笔直同心 1dp 流动虚线竖轴：轴心 x = 状态点圆心 x，二者同一坐标空间
    // （RemoteHandoffArcOverlay 与 ListView 是同一 Stack 的兄弟，行卡外层
    //  Padding 左 AppSpacing.sm + 行内 16dp 槽正中 = AppSpacing.sm + 8dp），
    // 贴齐物理像素边缘；零波浪、零支臂；节点用空心圆 + 实心头点并避让圆环净空。
    const double strokeW = AppSpacing.hairline;
    final double axisX = remoteHandoffArcAxisX(devicePixelRatio);
    const double dashLen = 3.0;
    const double gapLen = 3.0;
    const double period = dashLen + gapLen;

    final double firstY = points.first.y;
    final double lastY = points.last.y;
    final double dir = lastY < firstY ? -1.0 : 1.0;
    double yMin = points.first.y;
    double yMax = points.first.y;
    for (final ({String id, double y}) pt in points) {
      if (pt.y < yMin) yMin = pt.y;
      if (pt.y > yMax) yMax = pt.y;
    }
    final double startY = dir < 0 ? yMax : yMin;
    final double totalLen = (yMax - yMin).abs();

    final List<({double lo, double hi})> knockouts = <({double lo, double hi})>[
      for (final ({String id, double y}) pt in points)
        (
          lo: pt.y - (pt.id == newestId ? 4.0 : 3.1),
          hi: pt.y + (pt.id == newestId ? 4.0 : 3.1),
        ),
    ]..sort((({double lo, double hi}) a, ({double lo, double hi}) b) =>
        a.lo.compareTo(b.lo));

    final Paint dashPaint = Paint()
      ..color = color
      ..strokeWidth = strokeW
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.butt;

    final Path dashPath = Path();
    double cursor = (phase * period) % period - period;
    while (cursor < totalLen) {
      final double d0 = cursor.clamp(0.0, totalLen);
      final double d1 = (cursor + dashLen).clamp(0.0, totalLen);
      if (d1 - d0 > 0.4) {
        final double ya = startY + dir * d0;
        final double yb = startY + dir * d1;
        double segLo = math.min(ya, yb);
        final double segHi = math.max(ya, yb);
        for (final ({double lo, double hi}) ko in knockouts) {
          if (ko.hi <= segLo) continue;
          if (ko.lo >= segHi) break;
          if (ko.lo > segLo + 0.3) {
            dashPath
              ..moveTo(axisX, segLo)
              ..lineTo(axisX, ko.lo);
          }
          segLo = math.max(segLo, ko.hi);
          if (segLo >= segHi) break;
        }
        if (segHi > segLo + 0.3) {
          dashPath
            ..moveTo(axisX, segLo)
            ..lineTo(axisX, segHi);
        }
      }
      cursor += period;
    }
    canvas.drawPath(dashPath, dashPaint);

    final Paint peerFill = Paint()
      ..color = surfaceColor
      ..style = PaintingStyle.fill;
    final Paint peerStroke = Paint()
      ..color = color
      ..strokeWidth = 1.15
      ..style = PaintingStyle.stroke;
    final Paint headFill = Paint()
      ..color = color
      ..style = PaintingStyle.fill;

    for (final ({String id, double y}) pt in points) {
      final Offset center = Offset(axisX, pt.y);
      if (pt.id == newestId) {
        canvas.drawCircle(center, 2.6, headFill);
      } else {
        canvas.drawCircle(center, 2.5, peerFill);
        canvas.drawCircle(center, 2.5, peerStroke);
      }
    }
  }

  @override
  bool shouldRepaint(_RemoteHandoffArcPainter oldDelegate) =>
      oldDelegate.phase != phase ||
      oldDelegate.points != points ||
      oldDelegate.newestId != newestId ||
      oldDelegate.color != color ||
      oldDelegate.surfaceColor != surfaceColor ||
      oldDelegate.devicePixelRatio != devicePixelRatio;
}

/// 子会话极简纯竖线缩进导轨（与交接直虚线时间轴共用 1dp 直竖线语言，零弯钩零支臂）。
///
/// 通过预混合 100% 不透明实色、物理像素边缘贴齐以及跨行 1dp 微延，
/// 在任意 DPI 下保持单像素利落且零拼接缝隙。
class RemoteSessionBranchGuide extends StatelessWidget {
  const RemoteSessionBranchGuide({
    super.key,
    required this.color,
    required this.isFirst,
    required this.isLast,
    required this.child,
  });

  final Color color;
  final bool isFirst;
  final bool isLast;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final Color solidColor = Color.alphaBlend(
      color,
      context.tokenColors.drawerSurface,
    );
    final double dpr = MediaQuery.devicePixelRatioOf(context);
    return CustomPaint(
      painter: _SessionBranchPainter(
        color: solidColor,
        isFirst: isFirst,
        isLast: isLast,
        devicePixelRatio: dpr,
      ),
      child: Padding(
        padding: const EdgeInsets.only(left: AppSpacing.s2_5),
        child: child,
      ),
    );
  }
}

class _SessionBranchPainter extends CustomPainter {
  const _SessionBranchPainter({
    required this.color,
    required this.isFirst,
    required this.isLast,
    required this.devicePixelRatio,
  });

  final Color color;
  final bool isFirst;
  final bool isLast;
  final double devicePixelRatio;

  @override
  void paint(Canvas canvas, Size size) {
    const double strokeW = AppSpacing.hairline;
    final Paint paint = Paint()
      ..color = color
      ..strokeWidth = strokeW
      ..style = PaintingStyle.stroke
      ..strokeCap = (isFirst && isLast) ? StrokeCap.round : StrokeCap.butt;

    // 保持 xs(4dp)：外层 12dp 缩进 + 4dp = 16dp，与父行状态点圆心同一竖线，
    // 与交接虚线轴心 kRemoteDrawerStatusDotCenterInset + AppSpacing.sm 重合。
    final double x = snapRemoteDrawerStrokeCenter(
      AppSpacing.xs,
      strokeW,
      devicePixelRatio,
    );
    final double topY = isFirst ? AppSpacing.s1_5 : 0.0;
    final double bottomY = isLast
        ? math.max(topY, size.height - AppSpacing.s1_5)
        : size.height + strokeW;
    canvas.drawLine(Offset(x, topY), Offset(x, bottomY), paint);
  }

  @override
  bool shouldRepaint(_SessionBranchPainter oldDelegate) =>
      oldDelegate.color != color ||
      oldDelegate.isFirst != isFirst ||
      oldDelegate.isLast != isLast ||
      oldDelegate.devicePixelRatio != devicePixelRatio;
}
