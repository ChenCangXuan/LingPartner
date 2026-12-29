/// 宿主会话报告总账的增量查询（A 态未投递区间的库补读入口）。
///
/// ## 为什么单独一个文件
///
/// `host_session_mirror_store.dart` 已经压在存量行数棘轮上（只降不升），
/// 再往里塞一段查询就会顶破天花板。而这条查询本身是**独立的一件事**：按
/// `seq` 取「游标之后的那一截新增量」，与镜像写入、看板聚合无关。
///
/// ## 为什么是「seq 升序 + 大于」而不是「最新 N 条」
///
/// 契约 `02` §2.5.8 与方案 2134 §1.4 要的都是「只报 `seq > uptoReportSeq`
/// 的新增量」。按时间倒序取最新几条会把中间那批漏掉——断网补回、A 态跨窗
/// 这些场景里，丢的恰好就是中间那批。
library;

import 'package:drift/drift.dart';

import 'databases.dart';
import 'host_session_mirror_store.dart';

/// `HostSessionMirrorStore` 的报告增量查询扩展。
extension HostSessionReportQuery on HostSessionMirrorStore {
  /// 按 `seq` 增量取某个会话的报告行：`seq > sinceSeq`、按 seq 升序、
  /// 至多 [limit] 条。
  ///
  /// [limit] 是硬上限：断开很久时一次只补这一截，剩下的下一拍接着补，不让
  /// 一拍把上千条历史报告全拉进上下文。返回条数达到上限时，调用方按最后一
  /// 条的 seq 推进下界即可，不必猜。
  Future<List<HostSessionReportRow>> listReportsSince(
    String sessionId, {
    required int sinceSeq,
    int limit = 20,
  }) async {
    final String sid = sessionId.trim();
    if (sid.isEmpty) return const <HostSessionReportRow>[];
    final int cap = limit < 1 ? 1 : limit;
    return (db.select(db.hostSessionReports)
          ..where(
            (t) => t.sessionId.equals(sid) & t.seq.isBiggerThanValue(sinceSeq),
          )
          ..orderBy(<OrderClauseGenerator<$HostSessionReportsTable>>[
            ($HostSessionReportsTable t) => OrderingTerm.asc(t.seq),
          ])
          ..limit(cap))
        .get();
  }
}
