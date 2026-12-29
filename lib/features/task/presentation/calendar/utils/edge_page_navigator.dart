import 'dart:async';
import 'package:flutter/material.dart';

class EdgePageNavigator {
  Timer? _edgeTimer;
  bool _isInEdgeZone = false;

  static const double edgeZoneRatio = 0.1;
  static const Duration pageInterval = Duration(milliseconds: 400);

  bool get isInEdgeZone => _isInEdgeZone;

  void checkEdgeZone(
    Offset globalPosition,
    Size screenSize,
    VoidCallback onPageChange,
  ) {
    final edgeLeft = screenSize.width * edgeZoneRatio;
    final edgeRight = screenSize.width * (1 - edgeZoneRatio);

    _isInEdgeZone =
        globalPosition.dx < edgeLeft || globalPosition.dx > edgeRight;

    if (_isInEdgeZone) {
      _edgeTimer ??= Timer.periodic(pageInterval, (_) => onPageChange());
    } else {
      _edgeTimer?.cancel();
      _edgeTimer = null;
    }
  }

  void leaveEdgeZone() {
    _isInEdgeZone = false;
    _edgeTimer?.cancel();
    _edgeTimer = null;
  }

  void dispose() {
    _edgeTimer?.cancel();
  }
}
