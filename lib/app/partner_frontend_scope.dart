import 'package:flutter/widgets.dart';

import '../features/task/presentation/task_board_mode.dart';
import '../ui/partner/partner_chat_runner_bridge.dart';

/// 由应用入口提供对话与交办的配套服务，页面和导航仍使用同一个宿主。
class PartnerFrontendScope extends InheritedWidget {
  const PartnerFrontendScope({
    super.key,
    required this.chat,
    required this.cockpit,
    required super.child,
  });

  final PartnerChatServices chat;
  final ControlCockpitBuilder cockpit;

  static PartnerFrontendScope? read(BuildContext context) =>
      context.getInheritedWidgetOfExactType<PartnerFrontendScope>();

  @override
  bool updateShouldNotify(PartnerFrontendScope oldWidget) =>
      oldWidget.chat != chat || oldWidget.cockpit != cockpit;
}
