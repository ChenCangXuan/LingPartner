/// 人格渲染与预算（契约 `03` §3.7；G10/G11/G12）。
///
/// **这一段是伙伴"人格完整在场"的唯一出口。** 四个必须同时成立的判据：
/// 1. 三段式 + 用量头（§3.7.1、§3.7.5）：
///    `## Soul (source) [62% — 3,100/5,000 chars]` /
///    `## Core Memory (L3 index) [41% — 1,230/3,000 chars]` /
///    `## Portrait (portrait/2026-11-10.md) [55% — 1,100/2,000 chars]`
/// 2. 超限截断落在段落边界并附明示串（§3.7.2）
/// 3. 计数单位是 Unicode code point，不是字节也不是 token（§3.5.4）
/// 4. 空段整段跳过：没有当日画像就不产出 `## Portrait` 头（§3.7.1）
///
/// 为什么截断而不是拒绝：L1 只有巩固管线一个写入口，本可以拒绝；但拒绝会让
/// 巩固静默失败，而截断明示能让模型下一轮自己知道「人格段太长了该整理」。
/// 这是契约 §3.5.3 明确记录的一处**有意偏离**。
library;

import 'self_state_computer.dart';

/// 渲染预算（§3.6.2 的预算表）。
class PersonaBudget {
  const PersonaBudget({
    this.soulLimit = defaultSoulLimit,
    this.coreMemoryLimit = defaultCoreMemoryLimit,
    this.portraitLimit = defaultPortraitLimit,
    this.personTableLimit = defaultPersonTableLimit,
  });

  /// Soul 段上限（L0 正文 + L1 全部 active 段）。照抄 `soul.ts`。
  static const int defaultSoulLimit = 5000;

  /// Core Memory 段上限（L3 经历索引）。
  static const int defaultCoreMemoryLimit = 3000;

  /// Portrait 段上限（L4 八格画像）。
  ///
  /// 与另两段**各自独立、不共享池子**（§3.7.6）：画像被 Soul 挤掉时
  /// 模型会以为「今天还没有画像」，而事实是「画像有、预算被别处吃了」。
  static const int defaultPortraitLimit = 2000;

  /// 人物表注入上限（条）。
  ///
  /// 只作字段与常量存在，**不进入** [isValidLimit] 与 [isValid]：人物表条数
  /// 与三段文本预算不是同一量纲（300 落在 [500, 50000] 之外，误纳入会让
  /// [isValid] 恒为 false），当前也没有渲染消费点读它。
  static const int defaultPersonTableLimit = 300;

  /// 可配范围的闭区间（§3.7.6：整数且落在 [500, 50000]）。
  static const int minLimit = 500;
  static const int maxLimit = 50000;

  final int soulLimit;
  final int coreMemoryLimit;
  final int portraitLimit;

  /// 人物表注入上限（条），默认 [defaultPersonTableLimit]。
  final int personTableLimit;

  /// 整数校验照抄 `isStandingLimit`（`soul.ts`）。
  static bool isValidLimit(int value) =>
      value >= minLimit && value <= maxLimit;

  bool get isValid =>
      isValidLimit(soulLimit) &&
      isValidLimit(coreMemoryLimit) &&
      isValidLimit(portraitLimit);
}

/// 一个 L1 段（渲染输入）。
class NarrativeSegment {
  const NarrativeSegment({
    required this.sectionKey,
    required this.body,
    this.status = 'active',
  });

  final String sectionKey;

  /// 段正文（已是该段的完整陈述）。截断只在段边界发生，所以这里不需要
  /// 处理"半句话"——那是渲染层的责任，不是数据层的。
  final String body;

  final String status;

  bool get isActive => status == 'active';
}

/// Portrait 段的渲染输入（**已按八格渲染好的正文 + 来源串**）。
///
/// ## 为什么只带这两样，而不带 `PortraitGrid`
///
/// 八格顺序、每格 250 字符的整条截断、空格保留标题，这些规则在数据层
/// `lib/data/memory/portrait_types.dart::PortraitBody` 里**已经有一份实现**，
/// 而且落盘正文就是按它裁出来的。渲染器再实现一遍，两份规则必然漂移：
/// 漂移的表现是「同一份画像在盘上和在提示词里格子不一样」，没有任何判据能发现。
///
/// 所以这里只接「渲染好的正文」与「它来自哪个文件」，渲染器只负责加段头、
/// 量长度、拼进三段——**不碰八格**。
class PortraitPrompt {
  const PortraitPrompt({required this.source, required this.body});

  /// 来源串，形如 `portrait/2026-11-10.md`（`PortraitSnapshot.relativePath`）。
  ///
  /// 它进段头的括号里，是模型判断「这份画像有多新」的唯一线索，所以必须是
  /// 真实文件路径而不是「今天的画像」这类描述。
  final String source;

  /// 已渲染的八格正文（八格标题都在，每格陈述行已按预算截断）。
  final String body;

  bool get isEmpty => body.trim().isEmpty;
}

/// L2 自我状态只读提示块渲染器（契约 `03` §3.4.7）。
///
/// 位于 `## Soul` 与 `## Core Memory` 之间，代际内冻结、不占 Soul 预算、
/// 只输出关系阶段、信任程度与当下语气基调的行为指引，绝不暴露原始小数。
abstract final class SelfStatePrompt {
  static String render(SelfState? state) {
    if (state == null) return '';
    final double? depth = state.relationshipDepth;
    final double? trust = state.trust;
    final SelfStateTone tone = state.tone;
    if (depth == null && trust == null && tone == SelfStateTone.unknown) {
      return '';
    }

    final List<String> lines = <String>[
      '## Self State (self_state.md)',
    ];
    if (depth != null) {
      final String stageGuide;
      if (depth >= 0.7) {
        stageGuide = '关系阶段：熟稔默契阶段，熟悉彼此表达习惯，可以直接顺着默契接话，不必生分重述前情。';
      } else if (depth >= 0.45) {
        stageGuide = '关系阶段：逐步熟悉阶段，已有稳定相处基准，保持自然温和的熟悉感。';
      } else {
        stageGuide = '关系阶段：初识磨合阶段，注意把背景说清楚，保留礼貌但不过度套近乎。';
      }
      lines.add('- $stageGuide');
    }
    if (trust != null) {
      final String trustGuide;
      if (trust >= 0.7) {
        trustGuide = '信任水平：高信任，对话可以更坦诚直接，有明确判断直接点出，不必绕弯子客套。';
      } else if (trust >= 0.45) {
        trustGuide = '信任水平：稳步建立互信，给出建议时说清依据，关键决定留给对方拍板。';
      } else {
        trustGuide = '信任水平：尚在观察磨合，多用可核对的事实稳住预期，避免轻率承诺。';
      }
      lines.add('- $trustGuide');
    }
    final String toneGuide = switch (tone) {
      SelfStateTone.warm =>
        '当前语气基调：亲近温和，带一点熟人之间的惦记与松弛感，多接住情绪与细节，避免机械公文腔。',
      SelfStateTone.focused =>
        '当前语气基调：专注干练，节奏清晰直奔核心，少寒暄铺垫，优先给出可执行的下一步判断。',
      SelfStateTone.strained =>
        '当前语气基调：沉稳克制，先接住对方的压力与处境，少连续追问施压，留出喘息空间。',
      SelfStateTone.calm =>
        '当前语气基调：平静从容，稳稳陪着梳理与推进，不急不躁。',
      SelfStateTone.unknown =>
        '当前语气基调：保持自然分寸，贴合当下对话语境作答。',
    };
    lines.add('- $toneGuide');
    return lines.join('\n');
  }
}

/// 一次渲染的结果：渲染文本 + 计量 + 截断事实。
class PersonaRender {
  const PersonaRender({
    required this.text,
    required this.portraitBoundary,
    required this.soulCount,
    required this.coreMemoryCount,
    required this.portraitCount,
    required this.soulLimit,
    required this.coreMemoryLimit,
    required this.portraitLimit,
    required this.truncatedSoul,
    required this.truncatedCoreMemory,
    required this.truncatedPortrait,
    required this.droppedSections,
  });

  /// 最终文本（非空段以空行连接）。
  final String text;

  /// End of the stable Soul, Self State and Core Memory prefix.
  final int portraitBoundary;

  /// 实际计入的 code point 数。
  final int soulCount;
  final int coreMemoryCount;
  final int portraitCount;

  final int soulLimit;
  final int coreMemoryLimit;
  final int portraitLimit;

  /// 是否发生了截断（G12 的裁减审计依据）。
  final bool truncatedSoul;
  final bool truncatedCoreMemory;
  final bool truncatedPortrait;

  /// 因超出 Soul 预算而整段未纳入的段名（按出现顺序）。
  final List<String> droppedSections;

  bool get wasTruncated =>
      truncatedSoul || truncatedCoreMemory || truncatedPortrait;

  double get soulUsage => soulLimit == 0 ? 0 : soulCount / soulLimit;
  double get coreMemoryUsage =>
      coreMemoryLimit == 0 ? 0 : coreMemoryCount / coreMemoryLimit;
  double get portraitUsage =>
      portraitLimit == 0 ? 0 : portraitCount / portraitLimit;
}

/// 人格渲染器。**无状态**：同一输入两次渲染逐字节相同（G11 / M10）。
class PersonaRenderer {
  const PersonaRenderer({this.budget = const PersonaBudget()});

  final PersonaBudget budget;

  /// 【`soul.ts` 的格式串】：`## <title> (<source>) [<percent>% — <count>/<limit> chars]`
  ///
  /// `percent` 在快照时算一次并固化进头文本；千分位用 `,` 分隔
  /// （照抄 `formatCount` 的 `toLocaleString('en-US')`）。
  static String usageHeader({
    required String title,
    required String source,
    required int count,
    required int limit,
  }) {
    final int percent = limit == 0 ? 0 : (count / limit * 100).round();
    return '## $title ($source) [$percent% — ${formatCount(count)}/${formatCount(limit)} chars]';
  }

  /// 千分位分隔（`formatCount`，`soul.ts`）。
  static String formatCount(int value) {
    final String digits = value.abs().toString();
    final StringBuffer out = StringBuffer(value < 0 ? '-' : '');
    for (int i = 0; i < digits.length; i++) {
      if (i > 0 && (digits.length - i) % 3 == 0) out.write(',');
      out.write(digits[i]);
    }
    return out.toString();
  }

  /// 计数单位：Unicode code point（§3.5.4）。
  ///
  /// `trimTrailing(text).runes.length` —— 与 `soul.ts` 的
  /// `[...body].length` 等价。**不是 `length`**（那是 UTF-16 code unit，
  /// emoji 会算 2），也**不是 bytes**（中文罚三倍，契约明令不采用）。
  static int countChars(String text) => trimTrailing(text).runes.length;

  /// 去掉尾部空白（Dart 的核心 String 没有 `trimEnd`，`trimRight` 只在
  /// `package:characters` 里按字素处理；这里要的是 code point 级）。
  static String trimTrailing(String text) {
    int end = text.length;
    while (end > 0) {
      final String ch = text[end - 1];
      if (ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r') {
        end--;
      } else {
        break;
      }
    }
    return text.substring(0, end);
  }

  /// 三段式渲染（Soul / Core Memory / Portrait）。
  ///
  /// [l0Body] 是 L0 锚点正文（资产 YAML 的 content 段）。
  /// [narrative] 是 L1 全部段（本方法自己筛 active 并排序）。
  /// [l3Index] 是 Core Memory 段内容（L3 经历索引，由调用方渲染好）。
  /// [portrait] 是当日画像（八格正文由数据层渲染好）；为 null 表示
  /// 「今天没有可渲染的画像」，此时整段跳过、不产出 `## Portrait` 头。
  PersonaRender render({
    required String personaKey,
    required String l0Body,
    required List<NarrativeSegment> narrative,
    required String l3Index,
    SelfState? selfState,
    PortraitPrompt? portrait,
  }) {
    // ---- Soul 段：L0 正文 + L1 全部 active 段（P0 裁定二：正文常驻）----
    final List<NarrativeSegment> active = narrative
        .where((NarrativeSegment s) => s.isActive)
        .toList(growable: false)
      ..sort((NarrativeSegment a, NarrativeSegment b) {
        // 稳定顺序：按契约 §3.2.3 的分段表顺序，而不是按传入顺序——
        // 传入顺序取决于文件系统遍历，那会让同一逻辑状态渲染出不同字节。
        final int ia = _sectionOrder.indexOf(a.sectionKey);
        final int ib = _sectionOrder.indexOf(b.sectionKey);
        if (ia != ib) return (ia < 0 ? 999 : ia).compareTo(ib < 0 ? 999 : ib);
        return a.sectionKey.compareTo(b.sectionKey);
      });

    final List<String> kept = <String>[];
    final List<String> dropped = <String>[];
    int soulCount = countChars(l0Body);
    kept.add(trimTrailing(l0Body));

    for (final NarrativeSegment segment in active) {
      final String piece = trimTrailing(segment.body);
      final int pieceCount = countChars(piece);
      // 段是原子单位：放不下就整段丢弃并记录，绝不在段内切句（§3.5.3）。
      if (soulCount + pieceCount > budget.soulLimit) {
        dropped.add(segment.sectionKey);
        continue;
      }
      kept.add(piece);
      soulCount += pieceCount;
    }

    final String soulBody = kept.where((String s) => s.isNotEmpty).join('\n\n');
    final bool soulTruncated = dropped.isNotEmpty;
    final String soulText = _assembleSection(
      header: usageHeader(
        title: 'Soul',
        source: '$personaKey.yaml + self_narrative/',
        count: soulCount,
        limit: budget.soulLimit,
      ),
      body: soulBody,
      truncated: soulTruncated,
      truncationNotice: soulTruncated
          ? _truncationNotice(
              target: 'self_narrative',
              count: soulCount,
              limit: budget.soulLimit,
              personaKey: personaKey,
              dropped: dropped,
            )
          : null,
    );

    // ---- Core Memory 段：L3 索引 ----
    //
    // 空索引**整段跳过**（§3.5.1「空段跳过」）：只留一个 `[0% — 0/3,000]` 的头
    // 等于告诉模型「这里本该有东西但没有」，而真实语义是「现在还没有索引」。
    // 这条是实测出来的：早先实现无条件渲染头，导致无 L3 时也多出一个空段。
    final String coreBody = trimTrailing(l3Index);
    final bool coreEmpty = coreBody.isEmpty;
    int coreCount = countChars(coreBody);
    final bool coreTruncated =
        !coreEmpty && coreCount > budget.coreMemoryLimit;
    String coreKept = coreBody;
    if (coreTruncated) {
      // 索引是行列表：截断落在行边界，保持每行完整。
      final List<String> lines = coreBody.split('\n');
      final StringBuffer buffer = StringBuffer();
      int used = 0;
      for (final String line in lines) {
        final int n = countChars(line) + (buffer.isEmpty ? 0 : 1);
        if (used + n > budget.coreMemoryLimit) break;
        if (buffer.isNotEmpty) buffer.write('\n');
        buffer.write(line);
        used += n;
      }
      coreKept = buffer.toString();
      coreCount = used;
    }
    final String coreText = coreEmpty
        ? ''
        : _assembleSection(
            header: usageHeader(
              title: 'Core Memory',
              source: 'L3 index',
              count: coreCount,
              limit: budget.coreMemoryLimit,
            ),
            body: coreKept,
            truncated: coreTruncated,
            truncationNotice: coreTruncated
                ? _truncationNotice(
                    target: 'MEMORY.md',
                    count: countChars(coreBody),
                    limit: budget.coreMemoryLimit,
                    personaKey: personaKey,
                  )
                : null,
          );

    // ---- Portrait 段：L4 八格画像（当日 active 快照）----
    //
    // 空段**整段跳过**（§3.7.1）：今天没有可渲染的画像时只留一个
    // `[0% — 0/2,000]` 的头，等于告诉模型「这里本该有东西但没有」；
    // 真实语义是「今天还没有画像」。
    final section = renderPortraitSection(portrait, personaKey: personaKey);

    final String selfStateText = SelfStatePrompt.render(selfState);

    // 非空段按固定顺序以空行连接（`03` §3.4.7：Self State 位于 Soul 与 Core Memory 之间）。
    final String stable = <String>[
      if (soulText.isNotEmpty) soulText,
      if (selfStateText.isNotEmpty) selfStateText,
      if (coreText.isNotEmpty) coreText,
    ].join('\n\n');
    final String text = joinPortraitSection(stable, section.text);

    return PersonaRender(
      text: text,
      portraitBoundary: stable.length,
      soulCount: soulCount,
      coreMemoryCount: coreCount,
      portraitCount: section.count,
      soulLimit: budget.soulLimit,
      coreMemoryLimit: budget.coreMemoryLimit,
      portraitLimit: budget.portraitLimit,
      truncatedSoul: soulTruncated,
      truncatedCoreMemory: coreTruncated,
      truncatedPortrait: section.truncated,
      droppedSections: List<String>.unmodifiable(dropped),
    );
  }

  static String joinPortraitSection(String stable, String portrait) =>
      portrait.isEmpty ? stable : (stable.isEmpty ? portrait : '$stable\n\n$portrait');

  ({String text, int count, bool truncated}) renderPortraitSection(
    PortraitPrompt? portrait, {
    required String personaKey,
  }) {
    final PortraitPrompt? portraitInput = portrait;
    final String portraitBody = portraitInput == null
        ? ''
        : trimTrailing(portraitInput.body);
    final bool portraitEmpty = portraitBody.isEmpty;
    int portraitCount = countChars(portraitBody);
    bool portraitTruncated = false;
    String portraitKept = portraitBody;
    if (!portraitEmpty && portraitCount > budget.portraitLimit) {
      // 数据层已按 2,000 裁过一遍，所以这条路径只在把 portraitLimit
      // 调到 2,000 以下时可达。按行边界丢，不切半句；被丢掉的尾部里
      // 若还有格标题，只把标题接回来——「标题永不丢」是八格渲染的
      // 既有语义（§3.7.4），预算更小时也不许让某格凭空消失。
      portraitTruncated = true;
      final ({String text, int count}) clipped = _clipPortraitLines(
        portraitBody,
        budget.portraitLimit,
      );
      portraitKept = clipped.text;
      portraitCount = clipped.count;
    }
    final String portraitText = portraitEmpty
        ? ''
        : _assembleSection(
            header: usageHeader(
              title: 'Portrait',
              source: portraitInput!.source,
              count: portraitCount,
              limit: budget.portraitLimit,
            ),
            body: portraitKept,
            truncated: portraitTruncated,
            truncationNotice: portraitTruncated
                ? _truncationNotice(
                    target: 'portrait',
                    count: countChars(portraitBody),
                    limit: budget.portraitLimit,
                    personaKey: personaKey,
                  )
                : null,
          );

    return (text: portraitText, count: portraitCount, truncated: portraitTruncated);
  }

  /// 按行边界把画像正文裁到 [limit] 以内，并保住八格标题。
  ///
  /// 顺序是「先给标题占位、再给陈述行花预算」：标题永不丢是八格渲染的
  /// 既有语义（§3.7.4），若先放正文再补标题，预算刚好在第三格用完时后
  /// 五格的标题就一个都放不下了——那等于凭空删掉五格。返回裁后的正文与
  /// 它实际占用的 code point 数（不含段头）。
  static ({String text, int count}) _clipPortraitLines(
    String body,
    int limit,
  ) {
    // 按「格」切：一行 `## <cell>` 起头，其后跟着陈述行，格间空行。
    final List<List<String>> cells = <List<String>>[];
    List<String>? current;
    for (final String line in body.split('\n')) {
      if (line.startsWith('## ') || current == null) {
        current = <String>[];
        cells.add(current);
      }
      current.add(line);
    }
    // 两遍：先把八格标题的总开销扣掉（标题是骨架，不能因为陈述行
    // 花光了预算就整格消失），剩下的预算才按格顺序分给陈述行。
    int titleBudget = 0;
    for (int i = 0; i < cells.length; i++) {
      titleBudget += countChars(cells[i].first) + (i == 0 ? 0 : 2);
    }
    final bool titlesFit = titleBudget <= limit;
    int statementBudget = titlesFit ? limit - titleBudget : 0;

    final StringBuffer buffer = StringBuffer();
    int used = 0;
    for (final List<String> cell in cells) {
      final String title = cell.first;
      // 格与格之间空一行，首格不带。
      final int titleCost = countChars(title) + (buffer.isEmpty ? 0 : 2);
      if (used + titleCost > limit) break;
      if (buffer.isNotEmpty) buffer.write('\n\n');
      buffer.write(title);
      used += titleCost;
      for (final String line in cell.skip(1)) {
        if (line.trim().isEmpty) continue;
        final int n = countChars(line) + 1;
        if (n > statementBudget) break;
        buffer.write('\n');
        buffer.write(line);
        used += n;
        statementBudget -= n;
      }
    }
    final String text = buffer.toString();
    return (text: text, count: countChars(text));
  }

  /// 构造一个段：头 + 空行 + 正文 [+ 空行 + 截断明示]。
  ///
  /// 截断明示放在段尾而不是段首：模型的阅读习惯是从上往下，
  /// 放在段尾时它读到的是"内容 + 这条警告"，比"警告 + 内容"更不容易被当成正文。
  String _assembleSection({
    required String header,
    required String body,
    required bool truncated,
    String? truncationNotice,
  }) {
    final List<String> parts = <String>[header];
    if (body.isNotEmpty) parts.add(body);
    if (truncated && truncationNotice != null) parts.add(truncationNotice);
    return parts.join('\n\n');
  }

  /// 截断明示串（§3.5.3，模板照 `soul.ts`，只替换存储指称）。
  String _truncationNotice({
    required String target,
    required int count,
    required int limit,
    required String personaKey,
    List<String>? dropped,
  }) {
    final StringBuffer out = StringBuffer()
      ..write(
        '[Truncated: $target has ${formatCount(count)} characters, '
        'over its ${formatCount(limit)}-character limit. ',
      )
      ..write('Consolidate it below the limit; ');
    if (target == 'self_narrative') {
      out.write(
        'the full narrative is still in personas/$personaKey/self_narrative/.',
      );
    } else {
      out.write('the full file is still on disk.');
    }
    out.write(']');
    if (dropped != null && dropped.isNotEmpty) {
      // 明确列出被整段丢弃的段名：模型据此知道「哪几段还没进来」，
      // 而不是笼统地以为人格只有这些。这一句不属于照抄模板，是本工程的增补。
      out.write('\n[Dropped sections: ${dropped.join(', ')}]');
    }
    return out.toString();
  }

  /// 分段表顺序（§3.2.3 的十段，按契约给出顺序）。
  static const List<String> _sectionOrder = <String>[
    'identity',
    'voice',
    'relationship',
    'working_style',
    'values',
    'boundaries',
    'current_focus',
    'recent_growth',
    'open_questions',
    'commitments',
  ];
}
