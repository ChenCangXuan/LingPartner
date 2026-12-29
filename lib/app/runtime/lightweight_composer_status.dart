import 'package:flutter/services.dart' show MissingPluginException, PlatformException;

import '../../present/bridge_impl.dart' show MethodChannelPresentBridge;

/// 原生输入框不存在或已关闭时，阶段提示不影响回复。
Future<void> safeSetComposerPhaseStatus(
  MethodChannelPresentBridge? bridge,
  String? phrase,
) async {
  if (bridge == null) return;
  try {
    await bridge.setComposerPhaseStatus(phrase);
  } on PlatformException {
    // 悬浮窗未展开或已被回收。
  } on MissingPluginException {
    // 无原生通道的环境。
  }
}
