import '../../core/partner/present_result.dart';
import 'partner_chat_view_models.dart';

/// 同一次请求的多个动作共用一条可见回复。每个子项保留自己的授权和真实消息。
final class PartnerDeliveryMessage extends PartnerMessage {
  PartnerDeliveryMessage(this.group, List<PartnerMessage> messages)
    : parts = List.unmodifiable(messages),
      super(
        text: '本次请求的处理结果',
        fromPartner: true,
        createdAt: messages.firstOrNull?.createdAt,
        collection: messages
            .where((m) => m.collection != null)
            .singleOrNull
            ?.collection,
        todoReceipt: messages
            .where((m) => m.todoReceipt != null)
            .singleOrNull
            ?.todoReceipt,
      ) {
    if (group.isEmpty ||
        parts.length < 2 ||
        parts.length > 3 ||
        parts.any(
          (part) => !part.fromPartner || part is PartnerDeliveryMessage,
        )) {
      throw const FormatException();
    }
  }

  final String group;
  final List<PartnerMessage> parts;
  @override
  Iterable<PartnerMessage> get sourceMessages => parts;

  @override
  String get stableTimestampKey => 'delivery-$group';

  PartnerMessage? forDecision(String planId) => parts
      .where(
        (item) =>
            item.collection?.request.requestId == planId ||
            item.effectiveCards.any((card) => card.planId == planId),
      )
      .singleOrNull;

  PartnerMessage? forResult(PresentResult result) => parts
      .where((item) => item.presented.any((r) => r.identity == result.identity))
      .singleOrNull;

  PartnerMessage? get forCollection =>
      parts.where((m) => m.collection != null).singleOrNull;
}

typedef DeliveryRow = ({
  String id,
  int? first,
  int? count,
  PartnerMessage message,
});

/// 只在完整、连续、同组的真实消息上折叠。翻页只读到一部分时逐条保留。
List<PartnerMessage> displayDeliveries(List<DeliveryRow> rows) {
  final visible = <PartnerMessage>[];
  var start = 0;
  while (start < rows.length) {
    final current = rows[start];
    final first = current.first;
    final count = current.count;
    if (first != null &&
        first > 0 &&
        count != null &&
        (count == 2 || count == 3) &&
        start + count <= rows.length) {
      final parts = <PartnerMessage>[];
      for (var k = 0; k < count; k++) {
        final part = rows[start + k];
        if (part.id != 'chat_${first + k}' ||
            part.first != first ||
            part.count != count ||
            !part.message.fromPartner ||
            part.message is PartnerDeliveryMessage) {
          break;
        }
        parts.add(part.message);
      }
      if (parts.length == count) {
        visible.add(PartnerDeliveryMessage(current.id, parts));
        start += count;
        continue;
      }
    }
    visible.add(current.message);
    start++;
  }
  return List.unmodifiable(visible);
}
