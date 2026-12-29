/// 报告收件箱富摘要的唯一组装点（契约 `02` §2.12.1）。
///
/// ## 为什么单独成文件
///
/// 往收件箱投同一种报告现在有两条路：实时回收链（本拍投），以及 A 态过去之后
/// 按 seq 区间从库补读的补读链。两条路各自拼一份摘要，迟早会拼出两种口吻——
/// 模型看到的「报告已到」一会儿带状态词一会儿不带，排障时也分不清是哪条路拼的。
/// 所以拼装只留在这里：**谁投都调同一个函数**，正文一律交给 [buildDigest]。
///
/// ## 三条硬口径
///
/// - **只进模型上下文，绝不直出气泡**：这条 text 只走 [AttentionItem.text] →
///   `AttentionBatcher` 的 `contextText`；上屏走的是运行器回复，两码事。
/// - **正文交给三分类生成器**：先把这条汇报判成「要你定 / 出问题 / 纯完成」，
///   再把待拍板事项提到前面带编号列出，最后才拿剩下的额度讲进展。修前这里只是
///   把正文按头 2/3 + 尾 1/3 裁一刀——「实际发布待你发话」被埋在第三行以后，
///   伙伴读完仍不知道该不该开口。
/// - **上限是硬的，按字符（runes）算**：这条文本进的是单轮 24000 字符的预算。
///   中文正文里 `String.length` 与字符数一致，但 emoji 之类会占两格，混着算
///   就会把上限算松；预算按 runes 扣、截断按 runes 截，两头同一把尺子。
library;

import '../worker/report_tool.dart' show ReportState;
import 'report_digest.dart';

/// 富摘要的组装与状态词翻译。
abstract final class ReportInboxDigest {
  /// 富摘要的总字数上限（契约 `02` §2.12.1：上下文摘要 ≤700 字符（runes））。
  ///
  /// **硬上限，不许超**：这条文本进的是单轮 24000 字符的预算，也是一次
  /// turn 的上下文；超了不是「多给点信息」，是把别人的额度挤掉。
  ///
  /// 400 → 700 的理由：400 字时每条事项只剩约 50 字，只能说「要你定 3 件」
  /// 说不清是哪三件；700 相对单条 1000 留 30% 余量防二次截断，满批 20 条
  /// 也只占单轮 24000 的 58.3%。
  static const int maxChars = 700;

  /// 生成器段的最小额度：剩余额度低于它就**整段留空**。
  ///
  /// 修前是 `room < 40 ? 40 : room`——剩余额度不足时反而把正文放大到 40 字，
  /// 整条必然顶穿上限。40 是「够写一行结论加一句摘录」的最小额度，低于它
  /// 写出来的那段对模型没有信息量，不如不写。
  static const int minChars = 40;

  /// 状态词的人话（`wire（人话）`）。认不出的状态原样给模型，不猜。
  static String? stateLabel(String? wire) {
    if (wire == null || wire.isEmpty) return null;
    final ReportState? parsed = ReportState.tryParse(wire);
    if (parsed == null) return wire;
    final String human = switch (parsed) {
      ReportState.progress => '在推进',
      ReportState.completed => '已完成',
      ReportState.blocked => '卡住了',
      ReportState.waitingHuman => '等用户答复',
      ReportState.failed => '失败了',
    };
    return '$wire（$human）';
  }

  /// 组装一条**只进收件箱上下文**的富摘要（契约 `02` §2.12.1）。
  ///
  /// 布局：报告已到（首行逐字保留）/ 报告状态 / 生成器产出的三分类摘要 /
  /// 来源与原报时间。生成器拿到的额度已经扣掉首行、状态行与尾段，所以整条
  /// 恒不超 [maxChars]。
  ///
  /// [fact] 为空时按正文现造一条：调用方只给了正文（本地 Worker 报告）也能
  /// 走同一套三分类判定，不退回旧截断。
  static String build({
    required String head,
    required String? stateLabel,
    required String? body,
    required String? sourceLabel,
    required DateTime? reportedAt,
    DigestFact? fact,
  }) {
    final StringBuffer tail = StringBuffer();
    if (sourceLabel != null) tail.write('来自$sourceLabel');
    if (reportedAt != null) {
      if (tail.isNotEmpty) tail.write('；');
      tail.write('原报 ${stamp(reportedAt)}');
    }
    final String tailText = tail.toString();
    final StringBuffer text = StringBuffer()..writeln(head);
    if (stateLabel != null) text.writeln('报告状态：$stateLabel');
    final String trimmed = body?.trim() ?? '';
    final bool hasContent =
        trimmed.isNotEmpty ||
        (fact?.blocker ?? '').trim().isNotEmpty ||
        (fact?.nextText ?? '').trim().isNotEmpty ||
        (fact?.planJson ?? '').trim().isNotEmpty ||
        (fact?.expectsReply ?? false) ||
        (fact?.askCreated ?? false);
    if (!hasContent) {
      // 没有正文（老数据、纯状态上报）就不立「无待你定的事」这个空结论：
      // 对一份什么都没说的报告，任何判定都是编的。
      // 尾段同样按 runes 计：放不下就整段不拼，上限是硬的。
      if (tailText.isNotEmpty &&
          _runes(text.toString()) + _runes(tailText) <= maxChars) {
        text.write(tailText);
      }
      return text.toString().trimRight();
    }
    // 留给生成器的额度 = 上限 − 已写的头/状态 − 末尾来源与时间**连同它前面那个换行**。
    // 换行不计入的话，摘要恰好填满时整条就是 701 字。全部按 runes 计。
    final int headCost = _runes(text.toString());
    final int tailCost = tailText.isEmpty ? 0 : _runes(tailText) + 1;
    final int room = maxChars - headCost - tailCost;
    // 额度不够就整段留空：硬凑一个最小额度只会把上限顶穿。
    final bool hasDigest = room >= minChars;
    if (hasDigest) {
      final ReportDigest digest = buildDigest(<DigestFact>[
        fact ??
            DigestFact(
              summary: trimmed,
              state: 'progress',
              originKey: '',
            ),
      ], maxChars: room);
      text.write(digest.text);
    }
    if (tailText.isNotEmpty) {
      if (hasDigest) {
        text
          ..writeln()
          ..write(tailText);
      } else if (headCost + _runes(tailText) <= maxChars) {
        // 头段已经以换行收尾，尾段直接接上，不再多占一个字符。
        text.write(tailText);
      }
      // 再放不下就整段不拼：来源标签没有长度上限，宁可不写也不顶穿上限。
    }
    return text.toString();
  }

  /// 字符数（runes），与生成器内部收口同一把尺子。
  static int _runes(String value) => value.runes.length;

  /// 原文时间的展示形态：转本机时区，精确到分钟。
  ///
  /// 只做这一种格式，不做本地化：它是给模型和排障看的时间戳，不是给人读的日期。
  static String stamp(DateTime at) {
    final DateTime local = at.toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)} '
        '${two(local.hour)}:${two(local.minute)}';
  }
}
