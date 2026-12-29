import 'dart:convert';

import 'desktop_todo_preferences.dart';

/// 由已认证入口在受理消息时创建。配对的来源和设备证明只能由电脑填写，
/// 手机报文里的任何同名字段都不能代替这份授权。
final class DesktopTodoAdmission {
  const DesktopTodoAdmission({required this.origin, this.pairing, this.guard});

  final DesktopTodoOrigin origin;
  final String? pairing;
  final Future<void> Function()? guard;

  bool get paired => pairing != null;
}

/// 一次手机待办请求在当前连接上经电脑核实的来源和草稿位置。
final class DesktopTodoAccess {
  const DesktopTodoAccess({
    required this.pairing,
    this.messageId,
    this.utteranceId,
  });

  final String pairing;
  final String? messageId;
  final String? utteranceId;
}

const String desktopTodoMessageField = '_desktopTodoMessageId';
const String desktopTodoUtteranceField = '_desktopTodoUtteranceId';

String desktopTodoPairingKey(String sessionId, String peerDeviceId) =>
    jsonEncode([sessionId, peerDeviceId]);
