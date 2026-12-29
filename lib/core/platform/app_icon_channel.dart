import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/services.dart';

import '../config/app_icon_settings.dart';

/// 将已保存的应用图标选择交给系统桌面入口。
abstract interface class AppIconPlatform {
  Future<void> apply(AppIconVariant variant);
}

/// Windows 与 Android 共用的应用图标真实切换通道。
class MethodChannelAppIconPlatform implements AppIconPlatform {
  const MethodChannelAppIconPlatform({this.channel});

  static const String channelName = 'dshpartner/app_icon';
  static const String applyMethod = 'setAppIcon';

  final MethodChannel? channel;

  MethodChannel get _effectiveChannel =>
      channel ?? const MethodChannel(channelName);

  @override
  Future<void> apply(AppIconVariant variant) async {
    if (defaultTargetPlatform != TargetPlatform.android &&
        defaultTargetPlatform != TargetPlatform.windows) {
      throw UnsupportedError('当前系统不支持切换应用图标');
    }
    await _effectiveChannel.invokeMethod<void>(applyMethod, <String, Object>{
      'variant': variant.wire,
    });
  }

  /// 冷启动时恢复系统实际图标；平台未实现或测试环境无原生宿主时保持默认且不阻断启动。
  Future<void> reconcile(AppIconVariant variant) async {
    try {
      await apply(variant);
    } on MissingPluginException {
      return;
    } on PlatformException {
      return;
    } on UnsupportedError {
      return;
    }
  }
}
