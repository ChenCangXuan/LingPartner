part of 'partner_desktop_chat_protocol.dart';

/// 返回电脑透传的成组字段；缺省为空，非法为 null。只允许真实助手范围内的序号。
abstract final class PartnerDesktopDeliveryWire {
  static Map<String, Object?>? group(Map<String, Object?> item) {
    if (!item.containsKey('deliveryFirst') &&
        !item.containsKey('deliveryCount')) {
      return const <String, Object?>{};
    }
    final first = item['deliveryFirst'];
    final count = item['deliveryCount'];
    final seq = PartnerDesktopDraft.sequence(item['id']);
    if (item['role'] != 'assistant' ||
        first is! int ||
        count is! int ||
        (count != 2 && count != 3) ||
        seq == null ||
        first <= 0 ||
        first > seq ||
        seq - first >= count) {
      return null;
    }
    return {'deliveryFirst': first, 'deliveryCount': count};
  }
}
