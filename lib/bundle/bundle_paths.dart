/// bundle 路径树 —— **唯一常量源**（契约 `10` §10.2.1 的 36 条 + 本波 2 条 = 38 条）。
///
/// ## 为什么这个文件必须存在，且必须是唯一一份
///
/// 契约 `10` §10.2.1 与 `05` §5.8.2 是同一棵树的两份文字，§10.2.1 自述
/// 「清单只写在 manifest 一处，不在别处复制一份」。但**文字树**无法被机器
/// 断言：导出写一套、导入读另一套、manifest 记第三套，三者可以长期互相
/// 自洽而全部错。§10.2.2 的算式是 `24 − 1 + 13 = 36`；本波（布局 v3）又加了
/// 两条——用户共享区的每日画像与可携表——故当前是 `24 − 1 + 13 + 2 = 38`。
/// 这个数必须能被逐条比对，而不是被 `>= 38` 糊过去（那正是漏一条最常见的形式）。
///
/// 所以路径集合**只在这里定义一次**：
/// - 导出（[BundleExporter]）按它遍历；
/// - 导入（[BundleImporter]）按它校验布局，出现未知路径即 fail-closed；
/// - 测试（`test/bundle/bundle_paths_test.dart`）逐条与契约树对照。
///
/// ## 数量口径：38 条「路径」= 38 个**模式**，不是 38 个文件
///
/// 契约的树里有多处 `<占位>`（`<typeKey>`、`<recordId>-<安全标题>.md`、
/// `<id>.md`…）。它们是**路径模式**，一条模式可以对应 0..N 个实际文件。
/// 把「38」理解成「包内恰好 38 个文件」会让有数据的包必然超数——那不是
/// 契约的意思，也解释不了 §10.2.2 的算式（`<recordId>-<安全标题>.md`
/// 在 v1 的 24 项里也只算**一项**）。
///
/// 因此 [BundlePaths.all] 是 38 条模式，`length == 38` 是硬判据，
/// 而「包内实有文件数」是另一件事，由 manifest 的计数逐项约束
/// （§10.2.4 的 `memoryCoverage` 与 `domains`）。
///
/// ## 路径一律相对
///
/// §10.2.5：「包内路径一律相对」。本文件里的字面量**不含**导出根与前导 `/`，
/// 占位段用 `<...>` 保留可读性；拼装与校验由 [BundlePathPattern] 负责。
library;

/// 一个路径模式里的段种类。
enum BundleSegmentKind {
  /// 字面量目录/文件名（`任务`、`manifest.yaml`）。
  literal,

  /// 由数据决定的单个段（`<personaKey>`、`<id>.md` 的文件名部分）。
  placeholder,

  /// 「逐段成目录」的可变深度段（`<folderPath 逐段成目录>`）。
  ///
  /// 只有 `记录/<typeKey>/<folderPath>/…` 一处用它：`folderPath` 是用户可见的
  /// 多级路径（§12.6.1 的 `folderPath`），进包时必须逐段成目录，
  /// 段数在导出前才知道。它是**一个模式**，不是不确定条数。
  variadic,
}

/// 一个路径模式：若干段 + 该模式的导入行为。
///
/// 用类而不是裸字符串：契约对每条路径的规定（进不进、导入怎么做）不同，
/// 把「行为」和「路径」放在同一条记录里，才能让「加一条路径忘了写行为」变成
/// 编译期错误而不是运行期静默。
class BundlePathPattern {
  const BundlePathPattern({
    required this.id,
    required this.segments,
    required this.role,
    required this.importBehavior,
    this.optional = false,
  });

  /// 稳定标识（测试与日志用；**不是**路径）。
  ///
  /// 为什么需要它：路径里有中文与占位符，日志里直接打路径会出现用户可见的
  /// 标题（§10.2.6「不写用户内容」）。用 ID 记日志，路径留在包里。
  final String id;

  /// 段列表（相对路径，无前导 `/`）。
  final List<BundlePathSpec> segments;

  /// 这条路径在包里的角色（[BundlePathRole] 的 `name`）。
  final BundlePathRole role;

  /// 导入时的行为（§10.2.3）。**每条路径都必须写**，没有默认值。
  final BundleImportBehavior importBehavior;

  /// 是否可选段（`引擎/sessions/<id>.zip`、`请求显式勾选的 blobs`）。
  ///
  /// 可选段缺席**不影响校验**；但一旦出现就必须合规（§10.1.2 的
  /// 「不得写『可选进』为『不进』项开后门」）。
  final bool optional;

  /// 模式串（用于日志与测试断言，`<x>` 形式）。
  String get pattern => segments.map((BundlePathSpec s) => s.literal).join('/');

  /// 段数。
  int get depth => segments.length;

  /// 是否含有可变深度段。
  bool get hasVariadic =>
      segments.any((BundlePathSpec s) => s.kind == BundleSegmentKind.variadic);

  @override
  String toString() => pattern;
}

/// 一个段。
class BundlePathSpec {
  const BundlePathSpec.literal(String value)
    : kind = BundleSegmentKind.literal,
      literal = value;

  const BundlePathSpec.placeholder(String label)
    : kind = BundleSegmentKind.placeholder,
      literal = '<$label>';

  /// 可变深度段（`<folderPath 逐段成目录>`）。
  const BundlePathSpec.variadic(String label)
    : kind = BundleSegmentKind.variadic,
      literal = '<$label>';

  final BundleSegmentKind kind;

  /// 段字面（占位段保留 `<...>` 形态，便于人读与比对契约树）。
  final String literal;
}

/// 路径在包里的角色。**按角色分组是 manifest 计数与「进包/不进包」判据的轴**
/// （§10.1.2、§10.2.4）。
enum BundlePathRole {
  /// 包自描述。
  manifest,

  /// 任务域投影。
  task,

  /// 记录域投影与记录正文。
  record,

  /// 文件资产与附件。
  file,

  /// 伙伴域人格快照（只读审计）。
  persona,

  /// 伙伴域心智目录（13 条中的 10 条目录/文件模式 + journal 两条 + 每日画像）
  /// 与用户共享区的每日画像（`用户/portrait/<日期>.md`）。
  memory,

  /// 伙伴域会话长期条目。
  session,

  /// 伙伴域审计（七件 + observations + blobs）。
  audit,

  /// 引擎会话原文（可选段）。
  engine,

  /// 审计日志目录（与 bundle 同级）。
  logs,
}

/// 导入时对一条路径的处理方式（契约 §10.2.3 逐路径行为）。
///
/// **为什么用枚举而不是自由字符串**：这九种行为每一种都对应不同的写入对象与
/// 不同的水位/审计规则（§10.5.2–§10.5.5）。写成字符串会让「导入时把
/// `self_state.md` 当事实写进去」这种错误在代码里看起来完全正常。
enum BundleImportBehavior {
  /// 只读校验，不写任何域（`manifest.yaml`）。
  verifyOnly,

  /// 还原层级与字段（`任务/tasks.md`）。
  restoreTaskTree,

  /// 还原提醒覆盖（`任务/reminders.yaml`）；投递状态不恢复。
  restoreReminders,

  /// 不自动注册类型；包内有本地未注册类型时 inspect 明示（`record_types.yaml`）。
  surfaceRecordTypes,

  /// 按 front-matter 落记录正文（`记录/**`）。
  restoreRecord,

  /// 重写 `storagePath` 与 `inline_md` 链接后复制原件（`文件/**`）。
  restoreFileAsset,

  /// 只读审计：不替换本地人格资产（`persona.md`）。
  auditPersonaOnly,

  /// 只作历史声明：本地按内置 pack 与 hash 校验（`binding.yaml`）。
  auditBindingOnly,

  /// 心智对象按 `(sourceNamespace, sourceId)` 映射落本地，冲突可见不覆盖。
  restoreMemoryObject,

  /// 包内 journal 不并入本地流水；本地只加一条 `import` 事件。
  auditJournalOnly,

  /// `MEMORY.md` 不原样采用：按本地 `active` 集合重建索引，包内 hash 记审计。
  rebuildIndexOnly,

  /// `SOUL.md`（L0）只读审计，不覆盖本地 L0。
  auditL0Only,

  /// `self_state.md`（L2）只作审计，不参与重算。
  auditL2Only,

  /// 会话长期条目导入为历史记录，不重挂活跃引擎会话。
  restoreSessionHistory,

  /// 可携表逐行还原（`伙伴/portable/<tableName>.jsonl`）。
  ///
  /// 与 [restoreSessionHistory] 的差别：那条按条目重写成伙伴会话，这个**原样**
  /// 写进结构化表，按主键覆盖（重复导入不涨行数）。
  restoreTable,

  /// 只写只读审计表：不进启动对账、不自动续办、不重放。
  auditOnly,

  /// 引擎会话 ZIP 不自动回注；注入即引擎动作步骤，须经写链授权。
  engineDeferred,

  /// 日志目录只作审计第二输入，不写入任何域。
  auditLogsOnly,
}

/// bundle 的 36 条路径（契约 `10` §10.2.1 逐字）。
///
/// ## 逐条来源
///
/// 顺序**按契约树的书写顺序**，不按字母序：这样审查者能把本文件与
/// §10.2.1 的树并排看下来（顺序变了会让人逐条核对时错位，而错位是
/// 「漏一条」最常见的成因）。
///
/// ## 13 条心智路径是哪 13 条
///
/// §10.2.2：v1 的 24 项中 23 项保留，第 10 项
/// `伙伴/personas/<personaKey>/profile.md` 替换为 `memory/**` 的 13 条。
/// 那 13 条就是：`SOUL.md`、`MEMORY.md`、`self_state.md`、
/// `self_narrative/<sectionKey>.md`、`episodes/<id>.md`、`impressions/<id>.md`、
/// `beliefs/<id>.md`、`work_context/<id>.md`、`environment_facts/<id>.md`、
/// `action_experience/<id>.md`、`journal/events.md`、`journal/revisions/<objectId>/<revision>.md`、
/// `portrait/<YYYY-MM-DD>.md`（`24 − 1 + 13 = 36`）。
abstract final class BundlePaths {
  // ---- 顶层 ----

  /// 包自描述（§10.2.4 的字段集）。
  static const BundlePathPattern manifest = BundlePathPattern(
    id: 'manifest',
    segments: <BundlePathSpec>[BundlePathSpec.literal('manifest.yaml')],
    role: BundlePathRole.manifest,
    importBehavior: BundleImportBehavior.verifyOnly,
  );

  // ---- 任务（2）----

  static const BundlePathPattern tasks = BundlePathPattern(
    id: 'tasks',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('任务'),
      BundlePathSpec.literal('tasks.md'),
    ],
    role: BundlePathRole.task,
    importBehavior: BundleImportBehavior.restoreTaskTree,
  );

  static const BundlePathPattern reminders = BundlePathPattern(
    id: 'reminders',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('任务'),
      BundlePathSpec.literal('reminders.yaml'),
    ],
    role: BundlePathRole.task,
    importBehavior: BundleImportBehavior.restoreReminders,
  );

  // ---- 记录（2）----

  static const BundlePathPattern recordTypes = BundlePathPattern(
    id: 'record_types',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('记录'),
      BundlePathSpec.literal('record_types.yaml'),
    ],
    role: BundlePathRole.record,
    importBehavior: BundleImportBehavior.surfaceRecordTypes,
  );

  /// 归档记录（`<folderPath 逐段成目录>`，可变深度）。
  static const BundlePathPattern recordArchived = BundlePathPattern(
    id: 'record_archived',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('记录'),
      BundlePathSpec.placeholder('typeKey'),
      BundlePathSpec.variadic('folderPath 逐段成目录'),
      BundlePathSpec.placeholder('recordId-安全标题.md'),
    ],
    role: BundlePathRole.record,
    importBehavior: BundleImportBehavior.restoreRecord,
  );

  /// 未归档记录（`folderPath` 为空的落点，§10.2.1 原文定死层级）。
  static const BundlePathPattern recordUnfiled = BundlePathPattern(
    id: 'record_unfiled',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('记录'),
      BundlePathSpec.placeholder('typeKey'),
      BundlePathSpec.literal('未归档'),
      BundlePathSpec.placeholder('recordId-安全标题.md'),
    ],
    role: BundlePathRole.record,
    importBehavior: BundleImportBehavior.restoreRecord,
  );

  // ---- 文件（3）----

  static const BundlePathPattern fileIndex = BundlePathPattern(
    id: 'file_index',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('文件'),
      BundlePathSpec.literal('index.yaml'),
    ],
    role: BundlePathRole.file,
    importBehavior: BundleImportBehavior.restoreFileAsset,
  );

  static const BundlePathPattern fileBlobs = BundlePathPattern(
    id: 'file_blobs',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('文件'),
      BundlePathSpec.literal('files'),
      BundlePathSpec.placeholder('fileId-安全名.ext'),
    ],
    role: BundlePathRole.file,
    importBehavior: BundleImportBehavior.restoreFileAsset,
  );

  static const BundlePathPattern attachmentBlobs = BundlePathPattern(
    id: 'attachment_blobs',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('文件'),
      BundlePathSpec.literal('attachments'),
      BundlePathSpec.placeholder('attachmentId-安全名.ext'),
    ],
    role: BundlePathRole.file,
    importBehavior: BundleImportBehavior.restoreFileAsset,
  );

  // ---- 伙伴 / personas（2 + 13）----

  static const BundlePathPattern personaPrompt = BundlePathPattern(
    id: 'persona_prompt',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('伙伴'),
      BundlePathSpec.literal('personas'),
      BundlePathSpec.placeholder('personaKey'),
      BundlePathSpec.literal('persona.md'),
    ],
    role: BundlePathRole.persona,
    importBehavior: BundleImportBehavior.auditPersonaOnly,
  );

  static const BundlePathPattern personaBinding = BundlePathPattern(
    id: 'persona_binding',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('伙伴'),
      BundlePathSpec.literal('personas'),
      BundlePathSpec.placeholder('personaKey'),
      BundlePathSpec.literal('binding.yaml'),
    ],
    role: BundlePathRole.persona,
    importBehavior: BundleImportBehavior.auditBindingOnly,
  );

  /// 1/13：`SOUL.md`（L0 渲染产物，只读审计）。
  static const BundlePathPattern memorySoul = BundlePathPattern(
    id: 'memory_soul',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('伙伴'),
      BundlePathSpec.literal('personas'),
      BundlePathSpec.placeholder('personaKey'),
      BundlePathSpec.literal('memory'),
      BundlePathSpec.literal('SOUL.md'),
    ],
    role: BundlePathRole.memory,
    importBehavior: BundleImportBehavior.auditL0Only,
  );

  /// 2/13：`MEMORY.md`（派生索引，不原样采用）。
  static const BundlePathPattern memoryIndex = BundlePathPattern(
    id: 'memory_index',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('伙伴'),
      BundlePathSpec.literal('personas'),
      BundlePathSpec.placeholder('personaKey'),
      BundlePathSpec.literal('memory'),
      BundlePathSpec.literal('MEMORY.md'),
    ],
    role: BundlePathRole.memory,
    importBehavior: BundleImportBehavior.rebuildIndexOnly,
  );

  /// 3/13：`self_state.md`（L2，不参与重算）。
  static const BundlePathPattern memorySelfState = BundlePathPattern(
    id: 'memory_self_state',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('伙伴'),
      BundlePathSpec.literal('personas'),
      BundlePathSpec.placeholder('personaKey'),
      BundlePathSpec.literal('memory'),
      BundlePathSpec.literal('self_state.md'),
    ],
    role: BundlePathRole.memory,
    importBehavior: BundleImportBehavior.auditL2Only,
  );

  /// 4/13：L1 叙事段。
  static const BundlePathPattern memorySelfNarrative = BundlePathPattern(
    id: 'memory_self_narrative',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('伙伴'),
      BundlePathSpec.literal('personas'),
      BundlePathSpec.placeholder('personaKey'),
      BundlePathSpec.literal('memory'),
      BundlePathSpec.literal('self_narrative'),
      BundlePathSpec.placeholder('sectionKey.md'),
    ],
    role: BundlePathRole.memory,
    importBehavior: BundleImportBehavior.restoreMemoryObject,
  );

  /// 5/13：L3 经历。
  static const BundlePathPattern memoryEpisodes = BundlePathPattern(
    id: 'memory_episodes',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('伙伴'),
      BundlePathSpec.literal('personas'),
      BundlePathSpec.placeholder('personaKey'),
      BundlePathSpec.literal('memory'),
      BundlePathSpec.literal('episodes'),
      BundlePathSpec.placeholder('id.md'),
    ],
    role: BundlePathRole.memory,
    importBehavior: BundleImportBehavior.restoreMemoryObject,
  );

  /// 6/13：L3 印象-关系。
  static const BundlePathPattern memoryImpressions = BundlePathPattern(
    id: 'memory_impressions',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('伙伴'),
      BundlePathSpec.literal('personas'),
      BundlePathSpec.placeholder('personaKey'),
      BundlePathSpec.literal('memory'),
      BundlePathSpec.literal('impressions'),
      BundlePathSpec.placeholder('id.md'),
    ],
    role: BundlePathRole.memory,
    importBehavior: BundleImportBehavior.restoreMemoryObject,
  );

  /// 7/13：L3 信念。
  static const BundlePathPattern memoryBeliefs = BundlePathPattern(
    id: 'memory_beliefs',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('伙伴'),
      BundlePathSpec.literal('personas'),
      BundlePathSpec.placeholder('personaKey'),
      BundlePathSpec.literal('memory'),
      BundlePathSpec.literal('beliefs'),
      BundlePathSpec.placeholder('id.md'),
    ],
    role: BundlePathRole.memory,
    importBehavior: BundleImportBehavior.restoreMemoryObject,
  );

  /// 8/13：L3 工作上下文。
  static const BundlePathPattern memoryWorkContext = BundlePathPattern(
    id: 'memory_work_context',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('伙伴'),
      BundlePathSpec.literal('personas'),
      BundlePathSpec.placeholder('personaKey'),
      BundlePathSpec.literal('memory'),
      BundlePathSpec.literal('work_context'),
      BundlePathSpec.placeholder('id.md'),
    ],
    role: BundlePathRole.memory,
    importBehavior: BundleImportBehavior.restoreMemoryObject,
  );

  /// 9/13：L3 环境事实。
  static const BundlePathPattern memoryEnvironmentFacts = BundlePathPattern(
    id: 'memory_environment_facts',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('伙伴'),
      BundlePathSpec.literal('personas'),
      BundlePathSpec.placeholder('personaKey'),
      BundlePathSpec.literal('memory'),
      BundlePathSpec.literal('environment_facts'),
      BundlePathSpec.placeholder('id.md'),
    ],
    role: BundlePathRole.memory,
    importBehavior: BundleImportBehavior.restoreMemoryObject,
  );

  /// 10/13：L3 行动经验。
  static const BundlePathPattern memoryActionExperience = BundlePathPattern(
    id: 'memory_action_experience',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('伙伴'),
      BundlePathSpec.literal('personas'),
      BundlePathSpec.placeholder('personaKey'),
      BundlePathSpec.literal('memory'),
      BundlePathSpec.literal('action_experience'),
      BundlePathSpec.placeholder('id.md'),
    ],
    role: BundlePathRole.memory,
    importBehavior: BundleImportBehavior.restoreMemoryObject,
  );

  /// 11/13：`journal/events.md`（**不并入本地流水**）。
  static const BundlePathPattern memoryJournalEvents = BundlePathPattern(
    id: 'memory_journal_events',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('伙伴'),
      BundlePathSpec.literal('personas'),
      BundlePathSpec.placeholder('personaKey'),
      BundlePathSpec.literal('memory'),
      BundlePathSpec.literal('journal'),
      BundlePathSpec.literal('events.md'),
    ],
    role: BundlePathRole.memory,
    importBehavior: BundleImportBehavior.auditJournalOnly,
  );

  /// 12/13：`journal/revisions/<objectId>/<revision>.md`（**必须带**，§10.1.3）。
  static const BundlePathPattern memoryJournalRevisions = BundlePathPattern(
    id: 'memory_journal_revisions',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('伙伴'),
      BundlePathSpec.literal('personas'),
      BundlePathSpec.placeholder('personaKey'),
      BundlePathSpec.literal('memory'),
      BundlePathSpec.literal('journal'),
      BundlePathSpec.literal('revisions'),
      BundlePathSpec.placeholder('objectId'),
      BundlePathSpec.placeholder('revision.md'),
    ],
    role: BundlePathRole.memory,
    importBehavior: BundleImportBehavior.auditJournalOnly,
  );

  /// 13/13：`portrait/<YYYY-MM-DD>.md`（L4 用户画像快照，§5.3.1 的落点）。
  ///
  /// 目录型、**恰好两段**：`portrait/<日期>.md`。[MemoryArea] 里这条的
  /// 注释已写明「不需要新增 allowsNesting」——多开一个嵌套白名单就等于给
  /// `portrait/任意/更深` 开门（§4.3.5 第 3 条只放行 journal）。
  ///
  /// 画像不是 L3 证据（§5.4.1 禁止把 L4 快照喂回巩固），导入时按心智对象
  /// 原样恢复，与经历/信念同一条行为。
  static const BundlePathPattern memoryPortrait = BundlePathPattern(
    id: 'memory_portrait',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('伙伴'),
      BundlePathSpec.literal('personas'),
      BundlePathSpec.placeholder('personaKey'),
      BundlePathSpec.literal('memory'),
      BundlePathSpec.literal('portrait'),
      BundlePathSpec.placeholder('YYYY-MM-DD.md'),
    ],
    role: BundlePathRole.memory,
    importBehavior: BundleImportBehavior.restoreMemoryObject,
  );

  // ---- 伙伴 / sessions（2）----

  static const BundlePathPattern sessionEntry = BundlePathPattern(
    id: 'session_entry',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('伙伴'),
      BundlePathSpec.literal('sessions'),
      BundlePathSpec.placeholder('personaKey'),
      BundlePathSpec.placeholder('sessionId.md'),
    ],
    role: BundlePathRole.session,
    importBehavior: BundleImportBehavior.restoreSessionHistory,
  );

  static const BundlePathPattern sessionBlobs = BundlePathPattern(
    id: 'session_blobs',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('伙伴'),
      BundlePathSpec.literal('sessions'),
      BundlePathSpec.placeholder('personaKey'),
      BundlePathSpec.literal('blobs'),
      BundlePathSpec.placeholder('blobId.ext'),
    ],
    role: BundlePathRole.session,
    importBehavior: BundleImportBehavior.restoreSessionHistory,
  );

  // ---- 伙伴 / audit（8）----

  static const BundlePathPattern auditPlans = BundlePathPattern(
    id: 'audit_plans',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('伙伴'),
      BundlePathSpec.literal('audit'),
      BundlePathSpec.placeholder('personaKey'),
      BundlePathSpec.literal('plans.yaml'),
    ],
    role: BundlePathRole.audit,
    importBehavior: BundleImportBehavior.auditOnly,
  );

  static const BundlePathPattern auditOutreach = BundlePathPattern(
    id: 'audit_outreach',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('伙伴'),
      BundlePathSpec.literal('audit'),
      BundlePathSpec.placeholder('personaKey'),
      BundlePathSpec.literal('outreach.yaml'),
    ],
    role: BundlePathRole.audit,
    importBehavior: BundleImportBehavior.auditOnly,
  );

  static const BundlePathPattern auditObservations = BundlePathPattern(
    id: 'audit_observations',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('伙伴'),
      BundlePathSpec.literal('audit'),
      BundlePathSpec.literal('observations.yaml'),
    ],
    role: BundlePathRole.audit,
    importBehavior: BundleImportBehavior.auditOnly,
  );

  /// 观察原始帧（**默认不含，显式勾选**，§10.2.1）。
  static const BundlePathPattern auditObservationBlobs = BundlePathPattern(
    id: 'audit_observation_blobs',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('伙伴'),
      BundlePathSpec.literal('audit'),
      BundlePathSpec.literal('blobs'),
      BundlePathSpec.placeholder('obsId.ext'),
    ],
    role: BundlePathRole.audit,
    importBehavior: BundleImportBehavior.auditOnly,
    optional: true,
  );

  static const BundlePathPattern auditCapabilities = BundlePathPattern(
    id: 'audit_capabilities',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('伙伴'),
      BundlePathSpec.literal('audit'),
      BundlePathSpec.literal('capabilities.yaml'),
    ],
    role: BundlePathRole.audit,
    importBehavior: BundleImportBehavior.auditOnly,
  );

  static const BundlePathPattern auditEngineActions = BundlePathPattern(
    id: 'audit_engine_actions',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('伙伴'),
      BundlePathSpec.literal('audit'),
      BundlePathSpec.literal('engine_actions.yaml'),
    ],
    role: BundlePathRole.audit,
    importBehavior: BundleImportBehavior.auditOnly,
  );

  static const BundlePathPattern auditSkillInstallations = BundlePathPattern(
    id: 'audit_skill_installations',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('伙伴'),
      BundlePathSpec.literal('audit'),
      BundlePathSpec.literal('skill_installations.yaml'),
    ],
    role: BundlePathRole.audit,
    importBehavior: BundleImportBehavior.auditOnly,
  );

  static const BundlePathPattern auditFocus = BundlePathPattern(
    id: 'audit_focus',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('伙伴'),
      BundlePathSpec.literal('audit'),
      BundlePathSpec.literal('focus.yaml'),
    ],
    role: BundlePathRole.audit,
    importBehavior: BundleImportBehavior.auditOnly,
  );

  // ---- 引擎（1，可选段）----

  static const BundlePathPattern engineSessionZip = BundlePathPattern(
    id: 'engine_session_zip',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('引擎'),
      BundlePathSpec.literal('sessions'),
      BundlePathSpec.placeholder('sessionId.zip'),
    ],
    role: BundlePathRole.engine,
    importBehavior: BundleImportBehavior.engineDeferred,
    optional: true,
  );

  // ---- 日志目录（5，与 bundle 同级）----

  /// 提醒求值与投递日志（「提醒为何触发或沉默」的唯一答案来源）。
  static const BundlePathPattern logReminders = BundlePathPattern(
    id: 'log_reminders',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('日志'),
      BundlePathSpec.placeholder('reminders-date.log'),
    ],
    role: BundlePathRole.logs,
    importBehavior: BundleImportBehavior.auditLogsOnly,
  );

  static const BundlePathPattern logApp = BundlePathPattern(
    id: 'log_app',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('日志'),
      BundlePathSpec.placeholder('app-date.log'),
    ],
    role: BundlePathRole.logs,
    importBehavior: BundleImportBehavior.auditLogsOnly,
  );

  static const BundlePathPattern logEngineActions = BundlePathPattern(
    id: 'log_engine_actions',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('日志'),
      BundlePathSpec.placeholder('engine-actions-date.log'),
    ],
    role: BundlePathRole.logs,
    importBehavior: BundleImportBehavior.auditLogsOnly,
  );

  /// 引擎原始日志（**默认不含**；显式勾选时 manifest 必须标
  /// `containsRawEngineLogs: true`，§10.2.6）。
  static const BundlePathPattern logRuntime = BundlePathPattern(
    id: 'log_runtime',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('日志'),
      BundlePathSpec.placeholder('runtime-date.log'),
    ],
    role: BundlePathRole.logs,
    importBehavior: BundleImportBehavior.auditLogsOnly,
    optional: true,
  );

  static const BundlePathPattern logIndex = BundlePathPattern(
    id: 'log_index',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('日志'),
      BundlePathSpec.literal('index.yaml'),
    ],
    role: BundlePathRole.logs,
    importBehavior: BundleImportBehavior.auditLogsOnly,
  );

  /// **38 条路径（契约 §10.2.1 的 36 条 + 本波新增的两条）**。
  ///
  /// 顺序即契约树的书写顺序；新增的两条追加在末位（见下）。`length == 38`
  /// 是硬判据（§10.2.2 的算式 `24 − 1 + 13 = 36` 加上本波的两条），测试逐条
  /// 与契约树比对，不用 `>=`。
  static const List<BundlePathPattern> all = <BundlePathPattern>[
    // 1
    manifest,
    // 2–3 任务
    tasks,
    reminders,
    // 4–6 记录（类型注册表 + 归档 + 未归档）
    recordTypes,
    recordArchived,
    recordUnfiled,
    // 7–9 文件
    fileIndex,
    fileBlobs,
    attachmentBlobs,
    // 10–11 人格快照（只读审计）
    personaPrompt,
    personaBinding,
    // 12–24 心智目录 13 条（§10.1.3 / §10.2.2 的替换项 + 画像）
    memorySoul,
    memoryIndex,
    memorySelfState,
    memorySelfNarrative,
    memoryEpisodes,
    memoryImpressions,
    memoryBeliefs,
    memoryWorkContext,
    memoryEnvironmentFacts,
    memoryActionExperience,
    memoryJournalEvents,
    memoryJournalRevisions,
    memoryPortrait,
    // 25–26 会话
    sessionEntry,
    sessionBlobs,
    // 27–34 审计八件
    auditPlans,
    auditOutreach,
    auditObservations,
    auditObservationBlobs,
    auditCapabilities,
    auditEngineActions,
    auditSkillInstallations,
    auditFocus,
    // 35 引擎段（可选）
    engineSessionZip,
    // 36–40 日志目录五件
    //
    // **这里的计数口径**：第 36 条是 `日志/index.yaml` 之前的那一组的
    // 「路径模式」计数。契约 §10.2.1 明写「36 个路径」，而 §10.2.2 的算式
    // 是 24 − 1 + 13 = 36，其中 v1 的 24 项**已含**日志目录的入口
    // （`日志/` 作为一个路径计一项）。故日志根只计 **1** 条模式，
    // 其下五个文件是该模式的内容清单（§10.2.6 表），不各计一条。
    logRoot,
    // 37–38 本波（布局 v3）新增：用户共享区每日画像、可携表
    //
    // 追加在末位是为了让既有的 1–36 与契约树的序号保持一一对应（并排
    // 核对时不错位）；它们不属于 §10.2.2 的 `24 − 1 + 13` 算式，单独计 2。
    userPortrait,
    portableTable,
  ];

  /// 日志目录根（契约树里 `└─ 日志/` 那一个节点）。
  ///
  /// **为什么它是 1 条而不是 5 条**：§10.2.2 的算式 `24 − 1 + 13 = 36` 里，
  /// v1 的 24 项已把「日志目录」整体计为一项（旧契约的判据是
  /// 「导出包 + 日志目录」，两者缺一不可）。§10.2.6 的五张表是**该目录的
  /// 内容清单**（文件命名、纪律），不是五个新的路径项——
  /// 把内容清单当路径清单会让算式变成 `24 − 1 + 13 + 4 = 40`，与契约
  /// 自己的 36 冲突。
  ///
  /// 五类日志文件（reminders / app / engine-actions / runtime / index）
  /// 由 [BundlePaths.logFiles] 单独声明，导出与校验都用它，**不重复计数**。
  static const BundlePathPattern logRoot = BundlePathPattern(
    id: 'log_root',
    segments: <BundlePathSpec>[BundlePathSpec.literal('日志')],
    role: BundlePathRole.logs,
    importBehavior: BundleImportBehavior.auditLogsOnly,
  );

  // ---- 用户共享区与可携表（2，布局 v3 新增）----

  /// 用户共享区的每日画像（`用户/portrait/<YYYY-MM-DD>.md`）。
  ///
  /// **为什么它不是 [memoryPortrait] 的重复**：生产装配下画像的真实落点是
  /// 用户共享区（`lib/data/partner_data_layer.dart::bootstrapPartnerDataLayer`
  /// 建 `user/portrait/` 并传 `sharedUserRoot`），persona 根下的那份只在旧设备
  /// 或测试装置里存在。旧包的 `伙伴/personas/<key>/memory/portrait/` 照旧可读，
  /// 两条模式共存、互不覆盖。
  ///
  /// 角色沿用 `memory`：它是心智对象（L4 画像快照），导入行为也沿用
  /// `restoreMemoryObject`——落点变了，语义没变。
  static const BundlePathPattern userPortrait = BundlePathPattern(
    id: 'user_portrait',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('用户'),
      BundlePathSpec.literal('portrait'),
      BundlePathSpec.placeholder('YYYY-MM-DD.md'),
    ],
    role: BundlePathRole.memory,
    importBehavior: BundleImportBehavior.restoreMemoryObject,
  );

  /// 可携表（`伙伴/portable/<tableName>.jsonl`），一行一条 CanonicalJson。
  ///
  /// **为什么是 jsonl 而不是 yaml**：五张表是结构化行数据，逐行 diff 与逐行
  /// 还原都需要「一行一个完整对象」；yaml 的缩进块在行数为零时无法表达「表
  /// 存在但为空」，而空表与「表没进包」必须能区分（manifest 的
  /// `portableTables` 记的正是行数）。
  static const BundlePathPattern portableTable = BundlePathPattern(
    id: 'portable_table',
    segments: <BundlePathSpec>[
      BundlePathSpec.literal('伙伴'),
      BundlePathSpec.literal('portable'),
      BundlePathSpec.placeholder('tableName.jsonl'),
    ],
    role: BundlePathRole.audit,
    importBehavior: BundleImportBehavior.restoreTable,
  );

  /// 日志目录内的五类文件（§10.2.6 的内容清单，**不计入 36**）。
  static const List<BundlePathPattern> logFiles = <BundlePathPattern>[
    logReminders,
    logApp,
    logEngineActions,
    logRuntime,
    logIndex,
  ];

  /// 必须存在的路径（去掉 [BundlePathPattern.optional] 的那些）。
  ///
  /// 这就是「包内出现任一『不进』项即导出失败」的**另一半**：
  /// 缺席的必选项同样失败（§10.2.1 的清单是包的自描述，不是建议）。
  static List<BundlePathPattern> get required =>
      all.where((BundlePathPattern p) => !p.optional).toList(growable: false);

  /// 导出必须写出的固定文件，顺序决定缺件报告顺序。目录和动态条目另验。
  static const List<BundlePathPattern> requiredFiles = <BundlePathPattern>[
    manifest,
    tasks,
    reminders,
    recordTypes,
    fileIndex,
    auditObservations,
    auditCapabilities,
    auditEngineActions,
    auditSkillInstallations,
    auditFocus,
  ];

  /// 只核对包内布局，文件访问仍由各自的路径安全检查负责。
  static bool containsPath(String path) {
    final List<String> parts = path.split('/');
    return all.any((BundlePathPattern pattern) => _matches(pattern, parts));
  }

  /// 一条实际路径是否匹配某条路径模式。
  static bool _matches(BundlePathPattern pattern, List<String> parts) {
    final List<BundlePathSpec> specs = pattern.segments;
    int i = 0;
    for (int s = 0; s < specs.length; s++) {
      final BundlePathSpec spec = specs[s];
      final bool last = s == specs.length - 1;
      switch (spec.kind) {
        case BundleSegmentKind.literal:
          // 日志根（`日志`）是整棵目录的承载者：任何以它开头的路径都算命中。
          if (pattern.id == 'log_root') {
            return parts.isNotEmpty && parts.first == '日志';
          }
          if (i >= parts.length) return false;
          if (parts[i] != spec.literal) return false;
          i += 1;
          if (last && i != parts.length) return false;
        case BundleSegmentKind.placeholder:
          if (i >= parts.length) return false;
          if (last) {
            // 末尾占位段：必须是最后一段。
            if (i != parts.length - 1) return false;
          }
          i += 1;
        case BundleSegmentKind.variadic:
          // 可变深度：吃掉中间所有段，直到剩最后一段给末尾占位符。
          if (i >= parts.length - 1) return false;
          i = parts.length - 1;
      }
    }
    return i == parts.length;
  }

  static BundlePathPattern? byId(String id) {
    for (final BundlePathPattern p in all) {
      if (p.id == id) return p;
    }
    return null;
  }

  /// 某个角色下的路径条数（manifest 的 `domains` 计数口径之一）。
  static int countByRole(BundlePathRole role) =>
      all.where((BundlePathPattern p) => p.role == role).length;
}
