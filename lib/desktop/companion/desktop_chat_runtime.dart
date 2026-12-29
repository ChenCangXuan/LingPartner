part of 'desktop_chat_service.dart';

final class DesktopAnswer {
  const DesktopAnswer(this.text, {this.planId, this.delivery})
    : assert(planId == null || delivery == null);

  final DesktopDeliveryDraft? delivery;

  final String text;
  final String? planId;
}
