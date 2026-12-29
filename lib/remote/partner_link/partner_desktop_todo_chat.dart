part of 'partner_desktop_chat.dart';

extension PartnerDesktopTodoChat on PartnerDesktopChat {
  /// 与 send 使用同一份受理回执，并保留电脑生成的原始用户消息编号，
  /// 让手机把后续完整预告与本机这一条新发话对应起来。
  Future<Map<String, Object?>> sendTodoEligible(
    String personaId, {
    required String text,
    required int version,
    required String operationId,
    required bool quick,
  }) async {
    if (todoSettings == null) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.scopeNotGranted,
        '请重新配对并允许“伙伴代建待办”。',
      );
    }
    return send(
      personaId,
      text: text,
      version: version,
      operationId: operationId,
      quick: quick,
    );
  }
}
