import 'package:flutter/material.dart';

class MotionHelper {
  MotionHelper._();

  static bool shouldReduceMotion(BuildContext context) {
    return MediaQuery.disableAnimationsOf(context);
  }

  static Duration effectiveDuration(BuildContext context, Duration duration) {
    return shouldReduceMotion(context) ? Duration.zero : duration;
  }

  static Duration functionalDuration(BuildContext context, Duration duration) {
    return shouldReduceMotion(context) ? const Duration(milliseconds: 50) : duration;
  }

  static Curve effectiveCurve(BuildContext context, Curve curve) {
    return shouldReduceMotion(context) ? Curves.linear : curve;
  }

  static double effectiveScale(BuildContext context, double scale) {
    return shouldReduceMotion(context) ? 1.0 : scale;
  }
}
