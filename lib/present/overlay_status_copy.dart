import 'presentation_state.dart';

/// Public, intentionally content-free copy for an overlay that is visible over
/// other apps. Never pass a task title, tool argument or internal explanation.
String overlayStatusCopy({
  required PresentationState state,
  UnavailableReason? reason,
  bool streaming = false,
  bool readingPartnerReply = false,
  bool waitingForAnswer = false,
  bool reconnecting = false,
}) => switch (state) {
  PresentationState.unavailable =>
    reason == UnavailableReason.networkUnreachable ? '连接暂不可用' : '暂时不可用',
  PresentationState.waking => reconnecting ? '正在重连' : '正在唤醒',
  PresentationState.blocked => '遇到阻碍',
  PresentationState.waiting => waitingForAnswer ? '等你回答' : '等你确认',
  PresentationState.working => streaming ? '在回复' : '在处理',
  PresentationState.thinking => streaming ? '在回复' : '在想',
  PresentationState.listening => '在听你说',
  PresentationState.idle => readingPartnerReply ? '在朗读' : '在这里',
};
