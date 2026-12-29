/// 聊天页席位占用的标记与占席流程。
///
/// 从 lib/ui/partner/partner_seat_badge.dart 与
/// lib/ui/partner_conversation_page.dart 各移出一部分：分层门禁要求
/// 对话页薄壳只做装配，不得直接依赖视图文件，也不该把整段占席流程
/// 写在壳里。徽标只读取 [PartnerSeatCover] 决定是否绘制，占席状态
/// 由 [PartnerHomeSeatClaim] 持有，两者都不含绘制代码。
library;

import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/widgets.dart';

import '../ui/partner/partner_chat_view_models.dart' show PartnerSeatVm;
import 'partner_home_route.dart';

/// 聊天页仍保留原席位所占尺寸及事件生命周期，只将绘制交接给详情路由。
class PartnerSeatCover extends InheritedWidget {
  const PartnerSeatCover({
    super.key,
    required this.occupied,
    required super.child,
  });

  final bool occupied;

  @override
  bool updateShouldNotify(PartnerSeatCover oldWidget) =>
      oldWidget.occupied != occupied;
}

/// 完整对话页打开伙伴详情时的占席状态。
///
/// 占席期间聊天页仍留在树上（尺寸与事件生命周期不中断），只是不再绘制
/// 席位；详情页退场动画结束才交还。这里只记状态并转发，不碰界面。
class PartnerHomeSeatClaim {
  PartnerHomeSeatClaim({required this.onClaimChanged});

  /// 占席状态变化（含交还）时回调，由页面负责重建与可见性同步。
  final ValueChanged<bool> onClaimChanged;

  bool _claimed = false;

  /// 详情页此刻是否占着聊天页的席位。
  bool get claimed => _claimed;

  /// 打开伙伴详情；[quick] 为真时快聊只借素材，不占席也不隐藏自己。
  void open(
    BuildContext context, {
    required ValueListenable<PartnerSeatVm> seat,
    required ValueListenable<String?> phase,
    required bool quick,
  }) {
    if (_claimed || !context.mounted) return;
    if (quick) {
      unawaited(
        openPartnerHome(context, source: PartnerHomeSeatSource.quick(seat)),
      );
      return;
    }
    unawaited(
      openPartnerHome(
        context,
        source: PartnerHomeSeatSource(
          seat: seat,
          phase: phase,
          onClaimed: (bool claimed) {
            _claimed = claimed;
            onClaimChanged(claimed);
          },
        ),
      ),
    );
  }
}
