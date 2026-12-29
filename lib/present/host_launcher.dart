/// 伙伴宿主服务的启动点（契约 `07` §7.3.1、§7.11；S1、S7）。
///
/// **为什么需要这个文件**：`PartnerHostService` 写好了但没人启动它，
/// 表现是「伙伴永远不出现」——这是 `11` §11.4.1 第 3 类失败
/// （类写好了、调用点不存在）的又一例。
///
/// 启动点必须满足三条：
/// 1. **App 前台启动时启动**（用户打开 App 就应该看到伙伴）；
/// 2. **失败不抛**（悬浮窗未授权时服务仍要活着，只是窗口不出现——
///    权限是前提不是降级路径，`01` §1.8.1 要求给直达授权入口）；
/// 3. **幂等**（重复调用不重复报错）。
library;

import 'package:flutter/services.dart';

import '../core/logging/app_logger.dart';

/// 伙伴宿主服务的通道（Kotlin 侧在 `PartnerHostService` 的启动辅助里实现）。
///
/// **单独开一条通道而不是塞进 `PresentBridge`**：那条通道的职责是
/// 「应用快照」，启动/停止服务是生命周期动作，两者混在一起会让
/// 「快照应用失败」与「服务没起来」在日志里难以区分。
abstract final class PartnerHostLauncher {
  static const MethodChannel _channel = MethodChannel(
    'dshpartner/partner_host',
  );

  /// 启动伙伴宿主服务（幂等）。
  ///
  /// 返回是否成功启动。**失败不抛**：调用方是启动路径，抛出去会白屏。
  static Future<bool> start() async {
    try {
      final Object? result = await _channel.invokeMethod<Object?>('start');
      final bool ok = result == true;
      if (ok) {
        AppLogger.instance.i('伙伴宿主服务已启动', tag: 'Partner');
      } else {
        // 服务起不来通常是悬浮窗权限缺失。这是「功能要求权限」，
        // 不是「功能坏了」，所以 warn 而不是 error。
        AppLogger.instance.w('伙伴宿主服务未启动（可能缺悬浮窗权限）', tag: 'Partner');
      }
      return ok;
    } on MissingPluginException {
      // 通道没注册（旧包或单测环境）。不当作崩溃。
      AppLogger.instance.w('伙伴宿主通道未注册', tag: 'Partner');
      return false;
    } on PlatformException catch (error) {
      AppLogger.instance.w('伙伴宿主启动失败 code=${error.code}', tag: 'Partner');
      return false;
    }
  }

  /// 停止服务（App 退出时可选调用；服务本身也应能独立存活）。
  static Future<void> stop() async {
    try {
      await _channel.invokeMethod<void>('stop');
    } on MissingPluginException {
      // 同上。
    } on PlatformException {
      // 停止失败不阻断退出——服务会被系统回收。
    }
  }

  /// 设置 `desired` 可见性（**Dart 的决定权**，§7.5.2）。
  ///
  /// 完整对话页可见时传 `false`（§7.3.1 唯一例外：同屏两个伙伴是产品事故）；
  /// 离开时传 `true`。
  static Future<void> setDesiredVisible(bool visible) async {
    try {
      await _channel.invokeMethod<void>('setDesiredVisible', <String, Object?>{
        'visible': visible,
      });
    } on MissingPluginException {
      // 通道没注册（旧包或单测环境）。不当作崩溃。
    } on PlatformException {
      // 设置失败不阻断界面——下一次进入会话会再设一次。
    }
  }

  /// 把应用退到后台（`Activity.moveTaskToBack(true)`），不结束进程。
  ///
  /// 调用点只有一个：一级页根部窗口内的第二次返回（见 `lib/app/app_shell.dart`）。
  /// 用户裁定（2026-11-11）落点是**后台**而不是 finish——伙伴与远程连接挂在
  /// 常驻引擎上（`07` §7.3.1），finish 会把它们一起带走。
  ///
  /// 与 [stop] 的区别：本方法只动任务栈，服务与引擎都继续活着。
  ///
  /// 失败不抛：调用方在返回键处理路径上，抛出去会变成一次未捕获异常。
  static Future<void> moveToBackground() async {
    try {
      await _channel.invokeMethod<void>('moveToBackground');
    } on MissingPluginException {
      // 通道没注册（旧包或单测环境）。不当作崩溃。
    } on PlatformException {
      // 退后台失败不阻断返回键处理——用户仍可用系统手势离开。
    }
  }

  /// 查询服务是否在运行。
  static Future<bool> isRunning() async {
    try {
      final Object? result = await _channel.invokeMethod<Object?>('isRunning');
      return result == true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }
}
