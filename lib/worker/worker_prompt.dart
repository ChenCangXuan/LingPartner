/// Worker 的 system prompt（契约 `02` §2.3.2；RW-3、RW-4）。
///
/// **一条硬规则：Worker 不带人格。**
///
/// 与 DeepSeekBot 的显式分歧：它的 Assignment 照样带人格（persona section 是
/// 全局 section，按 `agent.session.id` 解析归属）。我们不这样做，原因只有一句：
/// **人格是「对谁说话」的事，不是「怎么干活」的事；Worker 不说话，所以不需要人格。**
///
/// 本文件因此提供一个**白名单式**构建器：只允许三段进来（执行角色 / 报告契约 /
/// DSH 工具指引），并且提供一条可执行的反向判据 [WorkerPromptAudit]——
/// 断言生效的 system prompt 里不含任何人格段标记。这条判据不是文档，是测试。
library;

import 'report_tool.dart';

/// Worker 的系统 prompt 里**允许**出现的段（闭集三段）。
enum WorkerPromptSection {
  /// 执行角色段：你是谁（执行体）、你的交付纪律。
  executionRole('执行角色'),

  /// 报告契约段：`update_task_progress` 的用法与五态语义。
  reportContract('报告契约'),

  /// DSH 自己的工具指引段（由 DSH 生成，这里给位置与标题）。
  toolGuidance('工具指引');

  const WorkerPromptSection(this.title);

  final String title;

  /// 三段的固定顺序（顺序本身是判据：报告契约必须在使用工具之后才被读到）。
  static const List<WorkerPromptSection> order = <WorkerPromptSection>[
    executionRole,
    reportContract,
    toolGuidance,
  ];
}

/// **人格段标记**。Worker prompt 里出现任一即违规（RW-3 的 grep 判据）。
///
/// 这些串来自 `PersonaRenderer` 的产出形态（`lib/partner/persona_renderer.dart`
/// 的 `usageHeader`）：`## Soul (...)` 与 `## Core Memory (...)`。它们是**渲染产物
/// 的唯一形态**，所以拿它们做负例断言既准确又不会误伤正常文本。
abstract final class PersonaMarkers {
  /// Soul 段的段头前缀。
  static const String soul = '## Soul (';

  /// Core Memory 段的段头前缀。
  static const String coreMemory = '## Core Memory (';

  /// L1 段落的字段名（出现即说明有人把叙事段塞进来了）。
  static const String selfNarrative = 'self_narrative';

  /// L0 锚点字段名。
  static const String l0Anchor = 'l0_anchor';

  /// 伙伴口吻规范的关键词（Worker 不该有口吻要求）。
  static const List<String> toneWords = <String>[
    '伙伴口吻',
    '人格',
    'persona',
    '口吻规范',
    '说话风格',
  ];

  static const List<String> all = <String>[
    soul,
    coreMemory,
    selfNarrative,
    l0Anchor,
  ];
}

/// 构建 Worker 的 system prompt。
class WorkerPromptBuilder {
  const WorkerPromptBuilder({
    this.roleDescription = defaultRole,
    this.deliverable = '',
    this.toolGuidance = '',
  });

  /// 默认执行角色段（不含人格、不含口吻）。
  static const String defaultRole =
      '你是一个执行体。你的任务是在独立上下文里完成单一有界任务，然后把结论'
      '报告给派活方。你看不到其他执行体，也看不到派活方的对话历史。\n'
      '\n'
      '纪律三条：\n'
      '1. 做完就报，不要反复确认；有阻塞就报 `blocked` 并说明缺什么。\n'
      '2. 你对用户不直接说话：唯一的对外通道是 `update_task_progress`。\n'
      '3. 产物写成文件并给出路径；路径写在 `summary` 里，不要只写在回复里。';

  final String roleDescription;

  /// 本次任务的交付物描述（可为空）。
  final String deliverable;

  /// DSH 自己的工具指引（由调用方从 DSH 侧取得；空则不渲染该段）。
  final String toolGuidance;

  /// 报告契约段（**每条指令都带，防止长时间后忘记**，§2.7.2）。
  static String reportContractText() {
    final StringBuffer out = StringBuffer()
      ..writeln('## ${WorkerPromptSection.reportContract.title}')
      ..writeln()
      ..writeln('完成、阻塞或需要决定时，调用 `update_task_progress`。三个参数：')
      ..writeln();
    for (final ReportState state in ReportState.values) {
      out.writeln('- `state: "${state.wire}"` —— ${_stateHint(state)}');
    }
    out
      ..writeln()
      ..writeln('`summary` 是唯一的内容通道：写结果、阻塞点或要问的问题。')
      ..writeln('`expects_reply: true` 表示「不回答我就继续不了了」，报完结束本 turn。')
      ..writeln()
      ..writeln('纪律：可以报多次 `progress`，但终态只报一次。');
    return out.toString().trimRight();
  }

  static String _stateHint(ReportState state) => switch (state) {
    ReportState.progress => '阶段性产出，任务还在跑',
    ReportState.completed => '任务完成，交付物已就位',
    ReportState.blocked => '缺条件，需要派活方决策才能继续',
    ReportState.waitingHuman => '需要人类决定（不是派活方能定的）',
    ReportState.failed => '任务失败，带原因',
  };

  /// 组装完整 prompt。**只允许三段**。
  String build() {
    final List<String> sections = <String>[];
    sections.add(
      '## ${WorkerPromptSection.executionRole.title}\n\n$roleDescription',
    );
    if (deliverable.trim().isNotEmpty) {
      sections.add(
        '## ${WorkerPromptSection.executionRole.title} · 本次交付物\n\n'
        '${deliverable.trim()}',
      );
    }
    sections.add(reportContractText());
    if (toolGuidance.trim().isNotEmpty) {
      sections.add(
        '## ${WorkerPromptSection.toolGuidance.title}\n\n${toolGuidance.trim()}',
      );
    }
    return sections.join('\n\n');
  }
}

/// Worker prompt 的反向判据（RW-3 的可执行形式）。
///
/// 判据原文：「Worker 生效的 system prompt 全文不含人格段」。
/// 检查手段：提示词导出与人格段 `grep`（零命中）。
abstract final class WorkerPromptAudit {
  /// 返回命中的违规标记（空 = 通过）。
  static List<String> violations(String prompt) {
    final List<String> hits = <String>[];
    for (final String marker in PersonaMarkers.all) {
      if (prompt.contains(marker)) hits.add(marker);
    }
    for (final String word in PersonaMarkers.toneWords) {
      if (prompt.contains(word)) hits.add(word);
    }
    hits.sort();
    return hits;
  }

  /// 是否通过。
  static bool passes(String prompt) => violations(prompt).isEmpty;
}

/// Worker 行的文案与错误码（RW-4 的「只输出文本的 Worker」形态）。
///
/// RW-4 判据：「构造一个只输出文本的 Worker，对话页无新消息，Worker 行状态为 `error`」。
/// 本文件提供那条判定：**Worker 的任何产出都必须经由报告通道**；只产出自由文本
/// 而没有调用 `update_task_progress` 的 turn，是违反 W4（不直接对用户说话）。
abstract final class WorkerOutputGuard {
  /// 判定一个 Worker turn 的产出是否合法。
  ///
  /// [reportCalls] 是该 turn 里 `update_task_progress` 的调用次数。
  /// [freeText] 是 Worker 产出的自由文本（模型最后一条 assistant 消息）。
  ///
  /// 返回 null 表示合法；否则返回稳定错误码。
  static String? check({
    required int reportCalls,
    required String freeText,
  }) {
    if (reportCalls > 0) return null;
    if (freeText.trim().isEmpty) {
      // 既没报告也没文本：空 turn，算作失败但不是 RW-4 的形态。
      return 'empty_turn';
    }
    // 只输出文本 = 违反了「Worker 不直接对用户说话」（W4）。
    return 'text_without_report';
  }
}
