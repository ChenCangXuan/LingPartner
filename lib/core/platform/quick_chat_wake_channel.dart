import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 设置与试按共用一条本机通道。普通快聊不依赖原生服务。
abstract final class QuickChatWakeChannel {
  static const channel = MethodChannel('dshpartner/quick_chat_wake');

  static bool get supported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  static Future<Map<String, Object?>> settings(
    String command, [
    bool? enabled,
  ]) async {
    final status = await channel.invokeMapMethod<String, Object?>(
      command,
      enabled,
    );
    if (status == null ||
        status['verified'] is! bool ||
        status['connected'] is! bool ||
        status['enabled'] is! bool ||
        status['step'] is! String ||
        status['remainingMs'] is! int ||
        status['enabled'] == true && status['verified'] != true ||
        enabled != null &&
            status[command == 'setLocked' ? 'allowLocked' : 'enabled'] !=
                enabled) {
      throw const FormatException();
    }
    return status;
  }

  static Future<T?> _note<T>(String method, [Object? value]) async {
    if (!supported) return null;
    try {
      return await channel.invokeMethod<T>(method, value);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  static Future<void> chatReady() => _note<void>('chatReady');
  static Future<bool> unlockForExpansion() async =>
      !supported || await _note<bool>('unlockForExpansion') == true;
  static Future<void> inAppOpen(bool open) => _note<void>('inAppOpen', open);
  static Future<int?> focused() => _note<int>('focused');
  static Future<bool?> keyboard(int ticket) => _note<bool>('keyboard', ticket);
  static Future<bool?> edited(int ticket) => _note<bool>('edited', ticket);
}
