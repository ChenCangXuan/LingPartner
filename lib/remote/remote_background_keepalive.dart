/// 远控在线退后台轻量唤醒保活桥（Android `RemoteBackgroundService`）。
///
/// 仅在远控链路已连接（及同一宿主断线重连恢复期）时通知原生侧开启轻量保活，
/// 首次拨号、失败或主动关闭时立刻撤除。非 Android 平台与测试环境默认静默无操作。
library;

import 'dart:async';
import 'dart:io' show Platform;

import 'package:dsh_remote/dsh_remote.dart' show RemoteConnectionPhase;
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart' show MethodChannel;

typedef RemoteBackgroundReporter = Future<void> Function(bool active);

class RemoteBackgroundKeepalive {
  RemoteBackgroundKeepalive({this.reporter});

  static const MethodChannel _channel = MethodChannel('com.dshpartner.dshpartner/remote_background');

  /// 进程级默认实例，供 [RemoteSessionPort] 上报链路相位变化。
  static final RemoteBackgroundKeepalive instance = RemoteBackgroundKeepalive();

  final RemoteBackgroundReporter? reporter;
  bool _armed = false;
  String? _armedHostId;

  bool get isArmed => _armed;

  /// 根据远控连接相位同步后台保活开关：
  /// - `connected`：开启保活并记录当前宿主；
  /// - `reconnecting`：仅在同一宿主已开启保活时延续（首次拨号不提前唤醒）；
  /// - 其余相位（`connecting` / `failed` / `closed`）：关闭保活。
  void onPhase(RemoteConnectionPhase phase, {String? hostId}) {
    final bool nextArmed = switch (phase) {
      RemoteConnectionPhase.connected => true,
      RemoteConnectionPhase.reconnecting => _armed && _armedHostId == hostId,
      RemoteConnectionPhase.connecting ||
      RemoteConnectionPhase.failed ||
      RemoteConnectionPhase.closed => false,
    };
    if (nextArmed) {
      _armedHostId = hostId;
    } else {
      _armedHostId = null;
    }
    if (_armed == nextArmed) return;
    _armed = nextArmed;
    unawaited(_report(nextArmed));
  }

  /// 主动释放保活（端口关闭或登出时调用）。
  void deactivate() {
    _armedHostId = null;
    if (!_armed) return;
    _armed = false;
    unawaited(_report(false));
  }

  Future<void> _report(bool active) async {
    final RemoteBackgroundReporter? custom = reporter;
    if (custom != null) {
      try {
        await custom(active);
      } on Object {
        // 轻量保活上报失败不得影响主连接链路。
      }
      return;
    }
    if (kIsWeb || !Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('setRemoteActive', active);
    } on Object {
      // 无原生插件宿主、绑定未就绪或平台侧拒绝启动属尽力而为，不打断远控状态机。
    }
  }
}
