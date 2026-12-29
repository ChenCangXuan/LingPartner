import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../present/bridge_protocol.dart';

/// 核对或扫码期间给正文让位。离开前台或切页时释放，不改变用户的常驻偏好。
class OverlayReadingGuard extends StatefulWidget {
  const OverlayReadingGuard({super.key, required this.child});
  final Widget child;
  @override
  State<OverlayReadingGuard> createState() => _ReadingState();
}

class _ReadingState extends State<OverlayReadingGuard>
    with WidgetsBindingObserver {
  static final _owners = <_ReadingState>{};
  static const _channel = MethodChannel(PresentBridgeProtocol.channel);
  bool _shown = false;

  void _sync() {
    final state = WidgetsBinding.instance.lifecycleState;
    final hold =
        _shown && (state == null || state == AppLifecycleState.resumed);
    final before = _owners.isNotEmpty;
    if (hold) {
      _owners.add(this);
    } else {
      _owners.remove(this);
    }
    if (before != _owners.isNotEmpty) {
      unawaited(_publish(_owners.isNotEmpty));
    }
  }

  Future<void> _publish(bool value) async {
    try {
      await _channel.invokeMethod<void>(
        PresentBridgeProtocol.setReadingSurface,
        value,
      );
    } on MissingPluginException {
      // 桌面窗口没有屏边伙伴服务。
    } on PlatformException {
      // 服务尚未启动时没有需要让位的浮窗。
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _shown = TickerMode.valuesOf(context).enabled;
    _sync();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => _sync();
  @override
  void dispose() {
    _shown = false;
    _sync();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
