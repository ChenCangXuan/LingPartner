import 'package:flutter/material.dart';

import '../../core/theme/smooth_corner.dart';
import 'min_touch_target.dart';

class AppTapTarget extends StatelessWidget {
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final Widget child;
  final BorderRadius borderRadius;
  final bool showRipple;

  const AppTapTarget({
    super.key,
    this.onTap,
    this.onLongPress,
    required this.child,
    this.borderRadius = BorderRadius.zero,
    this.showRipple = true,
  });

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      child: MinTouchTarget(
        child: InkWell(
          onTap: onTap,
          onLongPress: onLongPress,
          customBorder: SmoothRectangleBorder(borderRadius: borderRadius),
          splashFactory: showRipple ? null : NoSplash.splashFactory,
          child: child,
        ),
      ),
    );
  }
}

class AppInlineTapTarget extends StatelessWidget {
  final VoidCallback? onTap;
  final Widget child;
  final double? minTouchWidth;
  final double? minTouchHeight;

  const AppInlineTapTarget({
    super.key,
    this.onTap,
    required this.child,
    this.minTouchWidth,
    this.minTouchHeight,
  });

  @override
  Widget build(BuildContext context) {
    Widget result = Semantics(
      button: true,
      child: MouseRegion(
        cursor: onTap != null ? SystemMouseCursors.click : MouseCursor.defer,
        child: GestureDetector(
          onTap: onTap,
          behavior: HitTestBehavior.opaque,
          child: child,
        ),
      ),
    );

    if (minTouchWidth != null || minTouchHeight != null) {
      result = MinTouchTarget(
        minWidth: minTouchWidth,
        minHeight: minTouchHeight,
        child: result,
      );
    }

    return result;
  }
}
