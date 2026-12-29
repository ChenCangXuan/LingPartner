import 'partner_work_editor_store.dart';

/// 电脑返回的手机发起交办阶段。手机不根据本地回执推断已完成。
enum PartnerPhoneWorkPhase { active, completed }

/// 只包含当前配对下、由这台手机已同意的新交办回执派生的编号。
final class PartnerPhoneWorkQuery {
  PartnerPhoneWorkQuery({required this.pair, required Iterable<String> workIds})
    : workIds = List.unmodifiable(workIds);

  final String pair;
  final List<String> workIds;
}

/// 一件手机发起交办的电脑侧现状。
final class PartnerPhoneWorkStatus {
  const PartnerPhoneWorkStatus({
    required this.workId,
    required this.title,
    required this.phase,
    required this.rev,
    required this.status,
    required this.updatedAt,
    this.hasPendingResult = false,
  });

  final String workId;
  final String title;
  final PartnerPhoneWorkPhase phase;
  final String status;

  /// 电脑侧最近更新时间，用于排列最近完成与当前进度。
  final int updatedAt, rev;

  /// 仅电脑已完成时使用：电脑上已有可接收成品，手机仍须进入原接收页逐件确认。
  final bool hasPendingResult;
}

/// 可选挂载点：只查询 [query.workIds] 内的当前配对请求。
/// 实现方不得用空列表或电脑全部历史替代核对失败；失败应抛错。
typedef PartnerPhoneWorkStatusReader =
    Future<List<PartnerPhoneWorkStatus>> Function(
      PartnerWorkEdits edits,
      PartnerPhoneWorkQuery query,
    );
