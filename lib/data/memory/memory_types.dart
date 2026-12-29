/// 心智对象的 front-matter 与类型定义（契约 `04` §4.1、§4.2.2、§4.2.5）。
///
/// **类型闭集是这套设计的骨架**：六类 L3 + 四个非心智对象值（L1 段、L2 快照、
/// 索引、锚点）。后四个不是第七类，它们是「层与载体」（§4.1.2）——
/// 这条区分决定了六类的写入链不需要为它们开分支。
///
/// 为什么把字段约束写成可执行判据而不是文档：MD 没有 schema 强制，
/// 结构校验只能发生在每次写入时（§4.2.3）。文档写「非空」而代码不查，
/// 就等于没有这条约束。
library;

/// 心智对象的类型。**闭集**，新增要同时改本节、校验器的枚举、
/// 03 章的四层映射，三处同改才算生效（§4.1.1）。
enum MemoryType {
  workContext('work_context', prefix: 'wc', isL3: true),
  environmentFact('environment_fact', prefix: 'ef', isL3: true),
  episode('episode', prefix: 'ep', isL3: true),
  impressionRelation('impression_relation', prefix: 'ir', isL3: true),
  belief('belief', prefix: 'bl', isL3: true),
  actionExperience('action_experience', prefix: 'ax', isL3: true),

  /// L1 自我叙事段。只有巩固管线能写（03 §3.3.1）。
  selfNarrative('self_narrative', prefix: 'sn', isL3: false),

  /// L2 自我状态快照。派生量，不参与召回。
  selfState('self_state', prefix: 'ss', isL3: false),

  /// MEMORY.md 常驻索引。
  memoryIndex('index', prefix: 'index', isL3: false),

  /// L4 用户画像快照（契约 `05` §5.3）。一天一份完整快照，
  /// 只有巩固管线能写，**不是** 第三类 L3 证据（§5.4.1：生成输入只有 L3）。
  portrait('portrait', prefix: 'pt', isL3: false),

  /// SOUL.md 锚点渲染产物。
  anchor('anchor', prefix: 'anchor', isL3: false);

  const MemoryType(this.wire, {required this.prefix, required this.isL3});

  /// front-matter 里 `type` 的字面值。
  final String wire;

  /// ID 前缀（§4.1.3）。
  final String prefix;

  /// 是否属于 §4.1.1 的六类 L3 闭集。
  final bool isL3;

  static MemoryType? tryParse(Object? value) {
    if (value is! String) return null;
    for (final MemoryType type in values) {
      if (type.wire == value) return type;
    }
    return null;
  }

  /// 按 **对象 ID 前缀**反解类型（§4.1.3：`<prefix>-<26 位 Crockford Base32>`）。
  ///
  /// 为什么需要：端口面的 `memory_read` 历史上只认 `area/name.md`，于是
  /// 「我明确知道对象 ID」的调用方反而读不到（D40）。ID 里的前缀是契约规定的
  /// 类型标识，比让调用方自己记住目录名可靠。
  ///
  /// 长前缀优先：`index` 与 `anchor` 都不是单字母，`ep`/`ef` 之间存在
  /// 「`e` 开头」的包含关系风险，取**最长匹配**消除歧义。
  static MemoryType? tryParseIdPrefix(String objectId) {
    MemoryType? matched;
    int matchedLength = 0;
    for (final MemoryType type in values) {
      final String prefix = '${type.prefix}-';
      if (!objectId.startsWith(prefix)) continue;
      if (prefix.length <= matchedLength) continue;
      matched = type;
      matchedLength = prefix.length;
    }
    return matched;
  }

  /// 该类型是否带 `confidence`（belief / impression_relation 必填）。
  bool get requiresConfidence =>
      this == MemoryType.belief || this == MemoryType.impressionRelation;
}

/// `status` 闭集（§4.2.2）。
enum MemoryStatus {
  candidate('candidate'),
  active('active'),
  stale('stale'),
  retracted('retracted'),
  archived('archived');

  const MemoryStatus(this.wire);

  final String wire;

  static MemoryStatus? tryParse(Object? value) {
    if (value is! String) return null;
    for (final MemoryStatus status in values) {
      if (status.wire == value) return status;
    }
    return null;
  }
}

/// `backing_mode` 二值闭集（§4.10）。
enum BackingMode {
  /// 可复核：权威来源是业务域指针（任务/记录/文件），对象只是投影。
  recheckable('recheckable'),

  /// 会自然过期：内容本身是那次判断的产物，无法回原处复核。
  retiring('retiring');

  const BackingMode(this.wire);

  final String wire;

  static BackingMode? tryParse(Object? value) {
    if (value is! String) return null;
    for (final BackingMode mode in values) {
      if (mode.wire == value) return mode;
    }
    return null;
  }
}

/// L1 的十个分段（§4.2.2 与 03 §3.2.3 的分段闭集）。
///
/// 上限 12 段；增删段落属于契约变更。这里只列**当前档**的 10 段，
/// 校验器按 [values] 判白名单，因此新增段落必须同时改这里与契约。
abstract final class NarrativeSection {
  static const String identity = 'identity';
  static const String voice = 'voice';
  static const String relationship = 'relationship';
  static const String workingStyle = 'working_style';
  static const String values = 'values';
  static const String boundaries = 'boundaries';
  static const String currentFocus = 'current_focus';
  static const String recentGrowth = 'recent_growth';
  static const String openQuestions = 'open_questions';
  static const String commitments = 'commitments';

  static const List<String> all = <String>[
    identity,
    voice,
    relationship,
    workingStyle,
    values,
    boundaries,
    currentFocus,
    recentGrowth,
    openQuestions,
    commitments,
  ];

  static bool isKnown(String sectionKey) => all.contains(sectionKey);
}
