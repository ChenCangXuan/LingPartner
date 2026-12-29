import 'package:flutter/widgets.dart';

class ScrollSynchronizer {
  final ScrollController timeAxisScrollController;
  bool _isSyncing = false;

  ScrollSynchronizer({
    required this.timeAxisScrollController,
  });

  void onTaskScrollUpdate(double offset) {
    if (_isSyncing) return;
    if (!timeAxisScrollController.hasClients) return;
    _isSyncing = true;
    for (final pos in timeAxisScrollController.positions) {
      if (!pos.outOfRange) {
        pos.jumpTo(offset.clamp(pos.minScrollExtent, pos.maxScrollExtent));
      }
    }
    _isSyncing = false;
  }
}
