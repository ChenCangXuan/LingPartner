/// 报告来源的人话短语（契约 `02` §2.8.4）。
///
/// ## 它解决什么
///
/// 自建会话归档后它的 Worker **不中止**，报告照旧回主对话。可报告投到收件箱时
/// 只有一句「工作线 `<id>` 报告已到（终态）」，用户与模型都看不出这份报告是
/// 主对话自己派的活，还是某条**已经归档**的会话留下的。契约要求这类报告标注
/// 来源，本文件就是那个来源的唯一算法。
///
/// ## 三条判定
///
/// - **主对话派的不算来源**：`ownerSessionId == PartnerSessionIds.mainConversation`
///   时直接返回 null，**不查库**——主对话永远在场，给它标一句「来自主对话」
///   只是噪音，而且每拍都多一次全表读。
/// - **未归档不算来源**：`archived_at` 为空说明会话还活着，用户随时能切过去看，
///   不需要在报告里提示「它来自哪儿」。
/// - **标题缺失也不编**：`title` 为空时给「已归档会话（标题没记下来）」，
///   **不写空书名号**——`《》` 会让人以为标题是空串而不是没记下来。
///
/// ## 为什么返回 null 而不是空串
///
/// 调用方（`lib/present/report_inbox_feed.dart`）用 `null` 表示「没有来源，
/// 原句照旧」，用非空串表示「往句尾追加」。空串是第三种状态，没有意义。
///
/// ## 为什么不在这里 catch
///
/// 读库异常**向上抛**：由 feed 层统一 catch 成一行 WARN 后按无来源处理。
/// 在这里吞掉会让「库挂了」与「这条会话没归档」变成同一个结果，
/// 排障时分不清是数据问题还是故障。
library;

import '../data/db/databases.dart';
import '../data/db/tables.dart';
import '../router/session_registry.dart';

/// 造一个「按 ownerSessionId 取来源短语」的闭包，供 `ReportInboxFeed` 注入。
///
/// 返回值的含义（逐字见契约 `02` §2.8.4）：
///
/// | 情形 | 返回 |
/// |---|---|
/// | 主对话 / 空 id | `null`（不查库） |
/// | 库里没有这一行 | `null` |
/// | 行在但 `archived_at` 为空 | `null` |
/// | 已归档且标题非空 | `已归档会话《标题》` |
/// | 已归档但标题为空 | `已归档会话（标题没记下来）` |
Future<String?> Function(String ownerSessionId) reportSourceLabelFrom(
  PartnerDatabase db, {
  DateTime Function()? clock,
}) {
  return (String ownerSessionId) async {
    if (ownerSessionId.isEmpty) return null;
    if (PartnerSessionIds.isMainConversation(ownerSessionId)) return null;
    final PartnerSessionRow? row =
        await (db.select(db.partnerSessions)
              ..where((PartnerSessions t) => t.id.equals(ownerSessionId)))
            .getSingleOrNull();
    if (row == null) return null;
    if ((row.archivedAt ?? '').isEmpty) return null;
    final String title = row.title.trim();
    if (title.isEmpty) return '已归档会话（标题没记下来）';
    return '已归档会话《$title》';
  };
}
