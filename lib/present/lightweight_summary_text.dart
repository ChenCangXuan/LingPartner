/// 轻量层「简短确认摘要」的文本生成（契约 `07` §7.4.1 第 4 个成员）。
///
/// ## 这个文件补的是什么
///
/// `PartnerComposer` 的类注释从首版就写着「4. 简短确认摘要（由 Dart 生成）」，
/// 但 **Kotlin 侧一条实现都没有**（`grep -i 'confirm|summary'` 零命中），
/// 而 Dart 侧虽然已有 `ConfirmCardSummary`（七要素、确定性），
/// **也没有任何地方把它变成一句可下发的话**。
///
/// 结果：轻量层永远显示不出「有东西等你确认」，用户只能在完整页看到确认卡。
///
/// ## 三条纪律
///
/// 1. **纯函数**：不读时钟、不读库、不读模型输出。确定性来自
///    `ConfirmCardSummary` 本身就是确定性的（`ConfirmCardBuilder.build` 不读外部状态）。
/// 2. **只输出一句摘要，不渲染完整卡**：契约 §7.4.1 末段「原生不渲染 Markdown、
///    任务结构、完整确认卡或 HTML」。字段级细节归完整页。
/// 3. **不发明需求**：混合提案的差额提示契约 §7.4.1 没有要求，**不加**。
library;

import '../writechain/confirm_card.dart';

/// 把确认摘要压成四段式一句话：动作 / 对象 / 地点 / 影响。
///
/// 四段按存在与否拼接，空段不出现；不写步数、不写引擎步骤、不写内部编号。
/// 结果仍是一句可下发的话，原生侧只负责显示，不再渲染完整确认卡。
abstract final class LightweightSummaryText {
  /// 摘要文本的长度上限（字符，按 `runes` 计）。
  ///
  /// **为什么限长**：轻量层是一句话的地方，不是第二张确认卡。原生侧
  /// `TextView` 限 3 行并省略；这里再给一个硬上限，避免把整段正文塞下去
  /// （那会让「轻量」名存实亡）。
  static const int maxRunes = 60;

  /// 生成摘要文本。**纯函数**。
  static String of(ConfirmCardSummary summary) {
    final String action = _actionOf(summary.targetKind);
    final String title = summary.title.trim();
    final String? place = (summary.where ?? summary.folderOrList)?.trim();
    final String? hierarchy = summary.hierarchyHint?.trim();
    final String location = <String>[
      if (place != null && place.isNotEmpty) place,
      if (hierarchy != null && hierarchy.isNotEmpty) hierarchy,
    ].join('，');
    final String? impact = _impactOf(summary);
    final List<String> parts = <String>[
      '动作：$action',
      if (title.isNotEmpty) '对象：$title',
      if (location.isNotEmpty) '地点：$location',
      if (impact != null && impact.isNotEmpty) '影响：$impact',
    ];
    return _truncate(parts.join('；'));
  }

  /// 影响段：优先用确定性差异，其次用「是否改动已有」；两者皆无则跳过。
  static String? _impactOf(ConfirmCardSummary summary) {
    final String? difference = summary.keyDifference?.trim();
    if (difference != null && difference.isNotEmpty) return difference;
    final String? touches = summary.touchesExisting?.trim();
    if (touches != null && touches.isNotEmpty) return touches;
    return null;
  }

  /// `targetKind` → 动作短语。**闭集外的值不猜**，退回通用动词。
  static String _actionOf(String targetKind) => switch (targetKind) {
    'task' => '新建任务',
    'record' => '新建笔记',
    'file' => '归档文件',
    // 契约只定义这三个 kind（`06` §6.1.2 的 targetKind 闭集）。
    // 出现其它值说明上游给了未声明的 kind —— 用通用动词而不是编一个。
    _ => '确认执行',
  };

  /// 按 `runes` 截断并加省略号。
  ///
  /// **为什么用 `runes` 而不是 `length`**：`String.length` 是 UTF-16 code unit，
  /// emoji 与部分 CJK 扩展字符会被算成 2，按它截断会切碎字符。
  static String _truncate(String text) {
    final List<int> runes = text.runes.toList();
    if (runes.length <= maxRunes) return text;
    // 留一个位置给省略号。
    return '${String.fromCharCodes(runes.take(maxRunes - 1))}…';
  }
}
