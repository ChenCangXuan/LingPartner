import 'package:flutter/services.dart';

/// 调用方只在用户已启用桌面提醒时调用。只允许公开短句进入系统通知。
final class DesktopTrayAlert {
  const DesktopTrayAlert();

  static const _shell = MethodChannel('dshpartner/desktop_shell');

  static const general = '有新提醒，点击查看。';
  static const reply = '伙伴有新回复。';
  static const confirmation = '有事项等你确认。';
  static const completed = '有任务已完成。';
  static const _publicMessages = {general, reply, confirmation, completed};

  /// true 仅表示系统接受了请求。系统的免打扰设置仍可能阻止展示。
  Future<bool> show(String message) async {
    final text = message.trim();
    if (text.isEmpty) return false;

    // 不截取未识别内容的开头，短文本也可能含有隐私。
    final safeMessage = _publicMessages.contains(text) ? text : general;
    try {
      final result = await _shell.invokeMethod<Object>(
        'showTrayAlert',
        safeMessage,
      );
      return result == true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }
}
