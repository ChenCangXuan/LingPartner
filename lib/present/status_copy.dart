/// 状态短语：把「此刻在干什么」翻成一行中文（SPEC §1.3.9 的 `StatusCopy` 段）。
///
/// ## 这一层的边界
///
/// | 做 | 不做 |
/// |---|---|
/// | 工具名 → 进行时短语 | 不决定动作（那是调度层的事） |
/// | 多 Worker 后缀 `·N` | 不读素材、不读 pack |
/// | 总长截断到 24 码点 | 不读时钟、不读 IO、不用随机 |
///
/// **纯函数**：同一个 [StatusFacts] 调两次，返回逐字相同的字符串。
/// 这条不是风格要求，是「日志能对账、问题能复现」的前提。
///
/// ## 为什么不读工具参数（SPEC §3.3.3）
///
/// [compose] 的入参里**没有放参数的位置**——只有 `toolName`（一个名字）。
/// 「参数泄进气泡」不是靠脱敏规则避免，是靠类型不可能发生。脱敏规则要覆盖
/// 路径、URL、命令正文、文件内容片段，那是一张必须随场景增长的规则表，
/// 漏一条就把私密内容顶上锁屏。
///
/// ## 两条文案层不能混（SPEC §3.3.6 末段）
///
/// 席位那 8 条（`待命` / `在听` / `在想` / `在做` / `等你确认` / `卡住了` /
/// `唤醒中` / `暂时不可用`）是**状态名**，由 `PresentationState` 唯一决定；
/// 本文件的 12 条是**进行时短语**，由工具名决定。前者回答「它在什么状态」，
/// 后者回答「它具体在干什么」。合成一张表会立刻出现「`waiting` 显示什么
/// 工具名」这种无解问题——所以非 `working` 情景一律返回 `null`。
library;

import '../worker/report_tool.dart' show kProgressReportToolName, legacyReportToOrchestratorToolName;

import 'activity_signal.dart';

/// 工具名 → 中文短语（SPEC §3.3.2 逐条抄，12 条）。
///
/// **只按名字映射，不按参数展开**：按参数展开会让条目数随工具 schema 增长，
/// 每版 schema 变更都要回来改文案——那不是维护，是复制。
///
/// 工具名是 DSH `ToolCallEvent.name` 的 wire 值。SPEC §3.3.1 已注明这批名字
/// 是「按常见命名推断」而非实测；真源确认（跑一条 `tool/call` 打出真实
/// `toolName`）留在接线批次做。所以本表**必须**配 [kDefaultToolPhrase]：
/// 工具集会演进，只覆盖已知名字的实现会在下一个新工具出现时显示空串。
const Map<String, String> kToolPhrases = <String, String>{
  'bash': '在跑命令',
  'read': '在看文件',
  'read_image': '在看图',
  'write': '在写文件',
  'edit': '在改文件',
  'glob': '在找文件',
  'grep': '在翻内容',
  'job_output': '在收后台结果',
  'job_list': '在理后台任务',
  'job_kill': '在停后台任务',
  'skill': '在翻技能',
  kProgressReportToolName: '在交结果',
  legacyReportToOrchestratorToolName: '在交结果',
};

/// 未命中映射表时的短语（SPEC §3.3.2 的「未知」行）。
///
/// 与 `PackProjection._textFor` 的 `working` 兜底**同句**
/// （`PackProjection`：`nameLine ?? '在做一件事'`）——
/// SPEC §3.3.2 末段明写「不另造第二种说法」：同一个「它正在做事」的语义
/// 在降级路径与本文件里必须是同一串字，否则同一屏上会出现两种说法。
const String kDefaultToolPhrase = '在做一件事';

/// 聚合层产出的执行事实（SPEC §1.3.9）。**只含已脱敏字段**。
///
/// [targetLabel] 保留在结构里（SPEC 的接口形状），但 [StatusCopy.compose]
/// **不渲染它**：它的唯一可能来源是工具入参原文，而 SPEC §3.3.3 的红线是
/// 「一个参数都不读」。留着字段是为了上游不必改签名，渲染它就是给红线
/// 开第二个消费点（因此本文件不出现那三个入参字段名——它们是 A15 的判据词）。
class StatusFacts {
  const StatusFacts({
    required this.scene,
    this.toolName,
    this.targetLabel,
    this.runningCount = 0,
  });

  /// 当前情景。只有 [SceneId.working] 有「进行时短语」，其余返回 `null`。
  final SceneId scene;

  /// 工具名（已过滤：只留名字，不留参数原值）。
  final String? toolName;

  /// 安全的目标标签（已过滤：不含路径）。**本版不渲染**，见类文档。
  final String? targetLabel;

  /// 正在干活的 Worker 数（`> 1` 时追加 `·N`）。
  final int runningCount;
}

/// 状态短语的唯一出口。
abstract final class StatusCopy {
  /// 总长上限：**24 个 Unicode code point**（SPEC §1.3.9 `compose` 优先级段）。
  ///
  /// 为什么不是 12：SPEC §3.3.4 按 360dp 排版算出 12，§1.3.9 与 §1.4 的
  /// `statusText` 契约按 24 写。两处冲突时以本章（§1.3.9 / §1.4）为准——
  /// 上限取宽的一侧不会溢出（短文案本来就远小于 24），取窄的一侧会让
  /// 「`·N` 后缀 + 长短语」在本章契约下判红。
  static const int maxCodePoints = 24;

  /// 把事实翻成一行中文。
  ///
  /// 返回 `null` = **没有可说的**，调用方**整行不渲染**（不是填空串、
  /// 不是零宽字符、不是 `'-'`）。填空串会让 UI 留一条空白行，而
  /// 「没有状态」与「状态为空」在渲染上是两件事。
  ///
  /// 优先级（SPEC §1.3.9）：命中映射表 → 映射文案；未命中 → [kDefaultToolPhrase]；
  /// `runningCount > 1` → 追加 `·N`；总长截断到 [maxCodePoints] 码点。
  static String? compose(StatusFacts facts) {
    if (facts.scene != SceneId.working) return null;
    final String phrase = copyFor(facts.toolName);
    final String composed =
        facts.runningCount > 1 ? '$phrase·${facts.runningCount}' : phrase;
    return truncateToCodePoints(composed);
  }

  /// 只按名字取短语（SPEC §3.3.3 钉死的入口形状：`String? copyFor(String toolName)`）。
  ///
  /// 入参形状上就**没有**放入参原文的位置——这比「读了再脱敏」强，
  /// 因为后者是一条会漏的规则表。
  static String copyFor(String? toolName) {
    final String? phrase = toolName == null ? null : kToolPhrases[toolName];
    return phrase ?? kDefaultToolPhrase;
  }

  /// 按 **code point** 截断（不是 `length`、不是字节）。
  ///
  /// 为什么必须用 [String.runes]：Dart 的 `String.length` 是 UTF-16 码元数。
  /// 中文一个字 1 码元（但 3 字节），emoji 与生僻字一个字 **2 码元**
  /// （代理对）。`substring(0, 24)` 会在代理对中间下刀，切出孤立代理项——
  /// 上屏是一个方块，日志里是一串乱码。`runes` 迭代的是真码点，
  /// `String.fromCharCodes` 再把它们还原成完整字符，永远不会切半个字。
  ///
  /// 不做「省略号补齐」：补一个 `…` 就吃掉一个码点额度，24 与 25 的边界
  /// 会变成 23 字 + `…`，与契约「总长 ≤ 24 码点」的判据对不上。
  static String truncateToCodePoints(String value) {
    final List<int> points = value.runes.toList(growable: false);
    if (points.length <= maxCodePoints) return value;
    return String.fromCharCodes(points.take(maxCodePoints));
  }
}
