/// 桌面执行页的 DSH 远控写入授权开关。
///
/// 只有用户在这里明确打开后，桌面来源才会拿到普通排队、队列编辑与停止整个
/// 会话的能力；关闭时立即退回只读。开关只记录用户的选择本身，不代表任何
/// 服务端会话的权限，也不会被默认打开。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

abstract final class DshExecutionWriteGrant {
  static const storageKey = 'desktop.execution.dshWriteGrant';

  /// 后台用已登录的身份、已校验的服务地址与已连接的主机生成稳定来源。
  /// 偏好键与会话引用不写入原始账号或电脑名称。旧的全局选择不迁移。
  static String scope({
    required String channel,
    required String origin,
    required String accountId,
    required String hostId,
  }) {
    final parts = [channel, origin, accountId, hostId];
    if (parts.any((part) => part.trim().isEmpty)) {
      throw ArgumentError('Missing DSH source identity.');
    }
    return 'dsh-${sha256.convert(utf8.encode(jsonEncode(parts)))}';
  }

  static String _key(String? scope) {
    if (scope == null) return storageKey;
    if (!RegExp(r'^dsh-[0-9a-f]{64}$').hasMatch(scope)) {
      throw ArgumentError('Invalid DSH source identity.');
    }
    return '$storageKey.$scope';
  }

  static Future<bool> read({String? scope}) async {
    try {
      return (await SharedPreferences.getInstance()).getBool(_key(scope)) ??
          false;
    } on Object {
      // 读不到用户选择时按未授权处理，界面保持只读。
      return false;
    }
  }

  static Future<void> write(bool granted, {String? scope}) async {
    try {
      final saved = await (await SharedPreferences.getInstance()).setBool(
        _key(scope),
        granted,
      );
      if (!saved) throw StateError('Could not save DSH authorization.');
    } on Object {
      // 老调用方仍按原约定保存偏好。按主机授权时不得把保存失败报告为成功。
      if (scope != null) throw StateError('Could not save DSH authorization.');
    }
  }
}
