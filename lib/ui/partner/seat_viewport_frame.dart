import 'package:flutter/widgets.dart';

import '../../core/theme/app_spacing.dart';
import '../../present/pack_validator.dart' show SeatViewport;

/// 圆形席位与行内表情共享的归一化裁切视口容器（`08` §8.13）。
///
/// 将正方形原始素材的 `[0..1] x [0..1]` 空间内固定锚点 `(anchorX, anchorY)`
/// 放大 `scale` 倍后精准映射到直径为 `size` 的正方形容器中点 `(0.5*size, 0.5*size)`。
/// 变换公式与 Android 原生端矩阵变换保持亚像素级一致，且纯粹按 `size` 等比例缩放，
/// 不随大中小外框切换改变人物裁切比例。
class SeatViewportFrame extends StatelessWidget {
  const SeatViewportFrame({
    super.key,
    required this.size,
    required this.scale,
    required this.anchorX,
    required this.anchorY,
    required this.child,
    this.oval = false,
  });

  /// pack 未声明 `seatViewport`（`hasSeatViewport == false`）时的安全兜底。
  ///
  /// 整帧素材按 [BoxFit.cover] 均匀缩放后水平居中放进圆盘：上半身与脸落在
  /// 盘内，底部名牌被裁在盘外，不会盖住脸。[child] 应是**不自带固定宽高**的
  /// 整帧素材（例如不传 `width`/`height` 的 `Image`），否则 cover 无从缩放。
  ///
  /// 既有非恒等变换构造保持不变；本构造只是给「没有视口声明」的角色一个
  /// 可预期的居中裁切，而不是让整帧缩小成盘中央的一枚小图。
  SeatViewportFrame.centered({
    super.key,
    required this.size,
    required Widget child,
  }) : scale = 1.0,
       anchorX = 0.5,
       anchorY = 0.5,
       oval = false,
       child = ClipOval(
         child: SizedBox(
           width: size,
           height: size,
           child: FittedBox(
             fit: BoxFit.cover,
             alignment: Alignment.topCenter,
             child: child,
           ),
         ),
       );

  /// 任意直径圆形头像统一视口裁切：声明了非恒等 `seatViewport` 时按锚点缩放并圆形裁剪；
  /// 未声明或恒等时退回居中 `cover` 圆形裁切。
  SeatViewportFrame.circle({
    super.key,
    required this.size,
    SeatViewport? viewport,
    required Widget child,
  }) : scale = viewport?.scale ?? 1.0,
       anchorX = viewport?.anchorX ?? 0.5,
       anchorY = viewport?.anchorY ?? 0.5,
       oval = viewport != null && !viewport.isIdentity,
       child = (viewport == null || viewport.isIdentity)
           ? ClipOval(
               child: SizedBox(
                 width: size,
                 height: size,
                 child: FittedBox(
                   fit: BoxFit.cover,
                   alignment: Alignment.topCenter,
                   child: child,
                 ),
               ),
             )
           : child;

  /// 设置默认 48。目录和电脑席位使用原图同一锚点、各自的实际直径。
  SeatViewportFrame.avatar({
    super.key,
    SeatViewport? viewport,
    this.size = AppSpacing.space12,
    required Widget child,
  }) : scale = viewport?.scale ?? 1.0,
       anchorX = viewport?.anchorX ?? 0.5,
       anchorY = viewport?.anchorY ?? 0.5,
       oval = viewport != null && !viewport.isIdentity,
       child = (viewport == null || viewport.isIdentity)
           ? ClipOval(
               child: SizedBox(
                 width: size,
                 height: size,
                 child: FittedBox(
                   fit: BoxFit.cover,
                   alignment: Alignment.topCenter,
                   child: child,
                 ),
               ),
             )
           : child;

  final double size;
  final double scale;
  final double anchorX;
  final double anchorY;
  final Widget child;
  final bool oval;

  bool get isIdentity =>
      (scale - 1.0).abs() < 1e-4 &&
      (anchorX - 0.5).abs() < 1e-4 &&
      (anchorY - 0.5).abs() < 1e-4;

  @override
  Widget build(BuildContext context) {
    if (isIdentity) return child;
    final double dx = size * (0.5 - anchorX * scale);
    final double dy = size * (0.5 - anchorY * scale);
    final Matrix4 matrix = Matrix4.identity()
      ..translateByDouble(dx, dy, 0.0, 1.0)
      ..scaleByDouble(scale, scale, 1.0, 1.0);
    final Widget transformed = ClipRect(
      child: Transform(
        alignment: Alignment.topLeft,
        transform: matrix,
        child: SizedBox(width: size, height: size, child: child),
      ),
    );
    return oval ? ClipOval(child: transformed) : transformed;
  }
}
