import '../../present/presentation_state.dart';
import '../partner_write_flow.dart' show ConfirmCardPhase;
import 'partner_chat_view_models.dart';

/// 两端只从当前可见的对话回执取状态。草稿、焦点和键盘不参与。
enum PartnerConversationActivity {
  idle(PresentationState.idle, null),
  thinking(PresentationState.thinking, '在想'),
  working(PresentationState.working, '在做'),
  verifying(PresentationState.working, '正在核对'),
  waiting(PresentationState.waiting, '等你确认'),
  preview(PresentationState.waiting, '待核对');

  const PartnerConversationActivity(this.state, this.label);
  final PresentationState state;
  final String? label;

  static PartnerConversationActivity read(
    List<PartnerMessage> messages, {
    required bool pending,
    bool running = false,
    bool connected = true,
  }) {
    if (!connected) return idle;
    if (pending) return thinking;
    // 不用翻页读到的旧卡片推断此刻的状态。
    final latest = messages.lastOrNull;
    if (latest != null && latest.fromPartner) {
      final cards = latest.effectiveCards;
      if (cards.any((c) => c.phase == ConfirmCardPhase.confirming)) {
        return verifying;
      }
      final open = cards.where((c) => c.phase == ConfirmCardPhase.pending);
      if (open.any((c) => c.todoBatch == null)) return waiting;
      // 成批待办可能由已授权的倒计时提交，不提示必须手动确认。
      if (open.isNotEmpty) return preview;
    }
    return running ? working : idle;
  }
}
