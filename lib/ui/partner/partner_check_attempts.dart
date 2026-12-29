import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../../remote/partner_link/partner_link_base.dart';

typedef CheckAttemptData = Map<String, Object?>;

/// 每份未确认原稿单独占一项。只持久化摘要与随机号，不保存请求或回执。
abstract final class PartnerCheckAttempts {
  // 页面重建时，先前的提交可能仍在等待回执。
  static final _sending = <String>{};

  static String _digest(Object data) =>
      sha256.convert(utf8.encode(jsonEncode(data))).toString();

  /// send 须核实配对、回执与用户确认的目标。异常及错误回执均保留原号。
  static Future<CheckAttemptData> submit({
    required String sessionId,
    required String persona,
    required CheckAttemptData request,
    required Future<CheckAttemptData> Function(CheckAttemptData params) send,
  }) async {
    if (request.containsKey('operationId') ||
        request.containsKey('personaId') ||
        (request['action'] != 'start' && request['action'] != 'follow') ||
        request.values.any((v) => v is! String && v is! int && v is! bool)) {
      partnerLinkInvalid();
    }
    final draft = <String, Object?>{
      for (final key in request.keys.toList()..sort()) key: request[key],
    };
    // 追加项目本身会更新名册版本。未确认的同一份原稿继续使用原编号。
    final scope = [sessionId, persona, Map.of(draft)..remove('leadVersion')];
    final key = 'partner.check.v1.${_digest(scope)}';
    if (!_sending.add(key)) throw StateError('这份检查正在提交。');
    try {
      final store = SharedPreferencesAsync();
      final saved = await store.getString(key);
      final id = saved == null ? const Uuid().v4() : saved.split('.').first;
      // 绑定原稿和编号，拒绝损坏、换号或从另一项复制来的记录。
      final record = '$id.${_digest([id, ...scope])}';
      if (saved == null) {
        await store.setString(key, record);
        if (await store.getString(key) != record) throw StateError('未能保存检查编号。');
      } else if (partnerLinkSessionId(id) == null || saved != record) {
        throw const FormatException();
      }

      final reply = await send({...draft, 'operationId': id});
      if (!reply.containsKey('error') && await store.getString(key) == record) {
        await store.remove(key);
      }
      return reply;
    } finally {
      _sending.remove(key);
    }
  }
}
