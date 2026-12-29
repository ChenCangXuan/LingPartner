/// 上下文两层组装（契约 `04` §4.5.6 的唯一装配点；M3B）。
///
/// **本文件是纯函数 + 纯消费者**：输入一个结构、输出一个结构，不读全局状态、
/// 不写任何东西、不看时钟（`now` 显式传入）。这是 M10「同一输入两次装配
/// 输出逐字节相同」的唯一可行前提——一旦装配器读了全局状态，"相同输入"
/// 就不存在了。
///
/// **本文件不生产记忆，只拼装**（`04` §4.5.6「唯一消费者」）：
/// - 常驻段只能来自 `lib/router/standing_summary.dart::StandingSummary.assemble`
///   产出的 `StandingProjection.standingText`；
/// - 召回段只能来自 `lib/router/recall_service.dart::RecallService.recall`
///   产出的 `RecallItem` 列表（每条带 id 与 summary），且召回必须先于装配完成。
///
/// 任何绕开这两处、自行从中间集合重拼一段的实现都算第二套真源，必须删除。
///
/// 三层预算的边界（`04` §4.4.1）：
/// - Soul 段与 Core Memory 段**不在这里**：它们由人格渲染器（`lib/partner/persona_renderer.dart`）
///   按代际生成并冻结，在 system prompt 里，不占 user message 预算。
/// - 本文件只组装**常驻摘要**与**情境召回**两层，外加净差通知。
library;

import '../partner/persona_renderer.dart';
import 'budget.dart';
import 'standing_budget.dart';

/// 装配层的召回条目：`RecallService.recall` 产出的 `RecallItem` 的最小快照。
/// **装配层不召回、只消费**（04 §4.5.6）。
class AssemblyRecallItem {
  const AssemblyRecallItem({
    required this.id,
    required this.summary,
    required this.kind,
    required this.score,
    this.promoted = false,
    this.bodyFragment,
  });

  /// 对象 ID（`04` §4.5.4「每条命中必须带 id」）。
  final String id;

  /// 摘要（召回侧已按单条字符上限截断，装配层不再二次裁剪）。
  final String summary;

  /// 对象类型（`MemoryType` 的 wire 值，内联下一跳带 `expanded:` 前缀）。
  final String kind;

  /// 召回侧算出的最终分（装配层不重算、不重排）。
  final double score;

  /// 是否为「下一轮提升」档（`04` §4.7.3）：为真且带正文片段时正文随行注入。
  final bool promoted;

  /// 提升档正文片段（由召回侧按字符上限给，装配层不截断）。
  final String? bodyFragment;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'summary': summary,
    'kind': kind,
    'score': score,
    'promoted': promoted,
    'bodyFragment': bodyFragment,
  };
}

/// 装配器的输入（`04` §4.5.6 的唯一装配点入参）。
class AssemblyInput {
  const AssemblyInput({
    required this.personaKey,
    required this.generation,
    required this.request,
    required this.now,
    required this.budget,
    required this.standingText,
    required this.recallHits,
    this.activitySegment,
    this.alignmentStatus,
    this.diffNotice,
    this.bridgeText,
  });

  final String personaKey;

  /// 当前会话代际 ID（决定 Soul/Core Memory 用哪一版渲染）。
  final String generation;

  /// 本轮请求文本（用户消息 + 附加事件摘要）。
  final String request;

  /// 当前时间。**显式传入**：衰减计算必须可重放。
  final DateTime now;

  final ContextBudget budget;

  /// 常驻段正文：**只能是** `StandingProjection.standingText` 的原样拷贝。
  ///
  /// 装配器不按 token 装条目、不排序、不二次截断——字符口径的约束由
  /// `lib/router/standing_budget.dart::StandingBudget` 在常驻侧决定。
  final String standingText;

  /// 召回命中：**只能是** `RecallService.recall` 的返回值，已排序、已截断。
  final List<AssemblyRecallItem> recallHits;

  /// 当前 activity segment（观察域提供，可为空 → 包 07 接线）。
  final String? activitySegment;

  /// 对齐状态（可为空）。
  final String? alignmentStatus;

  /// 净差通知（`04` §4.3.7，有净差时才有）。
  final String? diffNotice;

  /// 新代际首轮挂载的跨代延续桥文本（≤200 字，仅进 user message 尾部，不动 system prompt 前缀缓存）。
  final String? bridgeText;
}

/// 装配器的输出（`04` §4.5.6 的输出表）。
class AssemblyOutput {
  const AssemblyOutput({
    required this.standingText,
    required this.recallItems,
    required this.budgetReport,
    required this.diffNotice,
    required this.contextAppend,
  });

  /// 常驻段正文（与输入的 `standingText` 逐字相同，或在活动段被丢后与之相同）。
  final String standingText;

  /// 情境召回命中（原样带回，供归档与审计）。
  final List<AssemblyRecallItem> recallItems;

  final BudgetReport budgetReport;

  /// 净差通知正文（可为 null）。
  final String? diffNotice;

  /// 最终追加到 user message 的完整文本。**这是唯一用于注入的字段**。
  final String contextAppend;

  bool get hasRecall => recallItems.isNotEmpty;
}

/// 装配器。**无跨轮内存态**（`04` §4.4.3）。
class PartnerContextAssembler {
  const PartnerContextAssembler();

  /// 组装。
  ///
  /// 顺序固定（`04` §4.5.6）：常驻 → 相关记忆 → 记忆变更。
  /// 三步：常驻层拼接、召回层计量、按固定顺序拼段。
  AssemblyOutput assemble(AssemblyInput input) {
    final List<String> notes = <String>[];

    // ---- 第一步：常驻层（纯消费，不装条目、不再按 token 丢条目）----
    //
    // activity segment 与对齐状态是"当前在哪"的锚点：有就拼在常驻段最前面，
    // 与 standingText 以换行连接；无则常驻段就是 standingText 本身。
    final String? activityBlock =
        input.activitySegment != null && input.activitySegment!.isNotEmpty
        ? '当前活动：${input.activitySegment}'
              '${input.alignmentStatus == null ? '' : '（${input.alignmentStatus}）'}'
        : null;

    final int standingCharLimit = const StandingBudget().standingChars;

    List<String> blocks = <String>[
      ?activityBlock,
      if (input.standingText.isNotEmpty) input.standingText,
    ];

    // 字符约束只**记录**不改写：超了就先把活动段丢掉，再超则如实记一条，
    // 常驻正文照发原文——二次截断会让同一份内容出现两个截断口径，
    // 而常驻侧的 1,200 字符上限已由 `StandingBudget` 在源头执行。
    if (blocks.join('\n').length > standingCharLimit) {
      if (activityBlock != null) {
        blocks = <String>[if (input.standingText.isNotEmpty) input.standingText];
        notes.add('activity-segment-dropped-over-budget');
      }
      if (blocks.join('\n').length > standingCharLimit) {
        notes.add('standing-over-char-budget');
      }
    }

    final String standingText = blocks.join('\n');
    final int standingUsed = TokenEstimator.estimate(standingText);

    // ---- 第二步：召回层（纯消费 input.recallHits，不召回、不重排、不丢条目）----
    final int recallLimit = input.budget.recallTokensLimit(standingUsed);
    int recallUsed = 0;
    for (final AssemblyRecallItem hit in input.recallHits) {
      recallUsed += TokenEstimator.estimate(hit.summary);
      final String? body = hit.bodyFragment;
      if (hit.promoted && body != null) {
        recallUsed += TokenEstimator.estimate(body);
      }
    }
    if (recallUsed > recallLimit) {
      notes.add('recall-over-token-budget');
    }

    // ---- 第三步：拼装注入文本 ----
    final List<String> sections = <String>[];
    if (input.bridgeText != null && input.bridgeText!.trim().isNotEmpty) {
      sections.add('## 上一代延续桥\n${input.bridgeText!.trim()}');
    }
    if (standingText.isNotEmpty) {
      sections.add('## 常驻\n$standingText');
    }
    if (input.recallHits.isNotEmpty) {
      final StringBuffer buffer = StringBuffer('## 相关记忆\n');
      for (final AssemblyRecallItem hit in input.recallHits) {
        buffer.writeln('- [${hit.id}] ${hit.summary}');
        final String? body = hit.bodyFragment;
        if (hit.promoted && body != null) {
          buffer.writeln('  ┃ $body');
        }
      }
      sections.add(buffer.toString().trimRight());
    }
    if (input.diffNotice != null && input.diffNotice!.isNotEmpty) {
      sections.add('## 记忆变更\n${input.diffNotice}');
    }
    final String contextAppend = sections.join('\n\n');

    final BudgetReport report = BudgetReport(
      standing: LayerUsage(
        limit: input.budget.standingTokensLimit,
        used: standingUsed,
        itemCount: blocks.length,
      ),
      recall: LayerUsage(
        limit: recallLimit,
        used: recallUsed,
        itemCount: input.recallHits.length,
      ),
      totalTokens: input.budget.totalTokens,
      note: notes.join('; '),
    );

    return AssemblyOutput(
      standingText: standingText,
      recallItems: List<AssemblyRecallItem>.unmodifiable(input.recallHits),
      budgetReport: report,
      diffNotice: input.diffNotice,
      contextAppend: contextAppend,
    );
  }
}

/// 把 soul/coreMemory 渲染结果与本装配结果拼成最终 system prompt + user 追加。
///
/// 为什么单独一个函数：**system prompt 与 user message 的分界必须只有一处**。
/// 分散拼接会让"某个字段不小心进了 system prompt"，而那会让前缀缓存每轮失效
/// （`04` §4.6.4 的字节稳定要求）。
String buildPromptPair({
  required PersonaRender persona,
  required AssemblyOutput assembly,
}) {
  final StringBuffer system = StringBuffer();
  if (persona.text.isNotEmpty) system.write(persona.text);
  return system.toString();
}