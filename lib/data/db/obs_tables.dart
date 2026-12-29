/// 观察域六张表（契约 `08` §8.9.1–§8.9.6；V31）。
///
/// **库**：`dshpartner_obs`（`PartnerDb.obs`），**persona 中立、不带 `personaKey`**。
/// 它与心智 Markdown 目录分权：心智是正文，观察是事实与索引（§8.9.1）。
///
/// ## 六张表
///
/// | 表 | 存什么 | 保留 |
/// |---|---|---|
/// | `obs_frames` | 单帧元数据 + 节点文本摘要 | 按保留期滚动 |
/// | `obs_blobs` | 图像文件索引 | 按容量滚动 |
/// | `obs_events` | 原子事件流 | 长期（体量小） |
/// | `activity_segments` | 活动段切分与占比 | 长期 |
/// | `plan_alignments` | 活动 × 计划窗口的对齐状态 | 长期 |
/// | `partner_visual_notes` | 模型理解结果与送模审计 | 与 frames 同周期 |
///
/// ## 三条结构纪律
///
/// 1. **图像本体不入库**（§8.9.2）：只存索引，文件按 `sha256` 命名放私有目录，
///    同内容不重复落盘。
/// 2. **`collage` 与 `model_input` 是两种东西**（§8.9.2）：前者是我们合成的网格图，
///    后者是**实际编码后发出去的那份字节**。审计要的是后者。
/// 3. **`outreach_effects` 不在这六张表里**（§8.9.1）：它归伙伴域
///    `dshpartner_partner`，观察侧只读不写。
library;

import 'package:drift/drift.dart';

/// `app_activity_map`：用户别名表（契约 `08` §8.8.3；V16、V30）。
///
/// **它不是观察原始数据，是用户偏好设置。**
///
/// 与六张观察表的三处不同：
/// 1. **保留策略不同**：六表按保留期滚动，本表是用户设置，
///    **不随观察数据清理而删除**——用户改的名字不该因为清理帧数据而消失；
/// 2. **写者不同**：本表由用户（经设置页）写，六表由采集链路写；
/// 3. **用途不同**：本表只参与**显示**，不参与任何「该不该打扰」的判定。
///
/// ## 三条结构禁令（V16 的可执行形式）
///
/// 1. **本表刻意没有 `category` / `kind` / `isLearning` / `isEntertainment`
///    一类列**——有那一列就立刻变成「包名 → 娱乐/学习」的分类映射（§8.5.3）；
/// 2. `activityPattern` 只能参与显示，不得参与「该不该打扰」；
/// 3. 本表在观察库内，写它不触碰任务域与记录域（§8.10.4 的零写边界不放宽）。
class AppActivityMap extends Table {
  TextColumn get id => text()();

  /// 包名字符串。
  ///
  /// **只存字符串，不反查应用信息**（§8.8.2）：包可见性在 `targetSdk ≥ 30` 时
  /// 生效，而 `getApplicationInfo` 未声明 `<queries>` 会抛异常。
  /// 本工程选择「零权限面」——别名本来就是用户视角的名字。
  TextColumn get packageName => text()();

  /// 同 App 内页面区分（如直播 vs 普通）。`null` 表示不区分。
  ///
  /// **不得用于决定「这个页面算不算摸鱼」**（§8.8.3 末段）。
  TextColumn get activityPattern => text().nullable()();

  /// 用户可编辑的显示名。
  TextColumn get alias => text()();

  /// 用户最后一次改名的时刻。
  IntColumn get updatedAt => integer()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};

  @override
  List<String> get customConstraints => <String>[
    // 别名不能为空：空别名会让「显示什么」变成未定义。
    'CHECK (length(alias) > 0)',
    // 包名不能为空。
    'CHECK (length(package_name) > 0)',
  ];
}

/// `obs_frames`：单帧元数据 + 节点文本摘要（§8.9.2）。
///
/// **判同后果**（§8.2.3）：感知哈希判同的帧**不入本表**，只更新 `lastSeenAt`。
/// 所以本表的行数天然等于「画面变化次数」，不是「采样次数」。
class ObsFrames extends Table {
  TextColumn get id => text()();

  /// `getTimestamp()` 换算的墙钟毫秒（§8.3.3：时间取 `getTimestamp()`）。
  IntColumn get capturedAt => integer()();

  TextColumn get packageName => text()();

  /// Activity 名（可为空：部分事件只有包名）。
  TextColumn get activity => text().nullable()();

  /// 64 位十六进制感知哈希（§8.2.3 表）。
  TextColumn get phash => text()();

  /// 脱敏后的文本摘要（§8.7：内容级信息必须过文本层，不过拼图）。
  TextColumn get textDigest => text().nullable()();

  /// 完整文本 blob 引用（可选，按保留期滚动）。
  TextColumn get textBlobRef => text().nullable()();

  /// 原始帧 blob 引用（可选，按容量滚动）。
  TextColumn get screenshotRef => text().nullable()();

  /// 脱敏标记（位掩码，§8.7.4）。
  IntColumn get redactionFlags => integer().withDefault(const Constant(0))();

  /// 被丢弃的节点数（§8.7.1「被丢弃节点无 digest」）。
  IntColumn get redactedNodeCount => integer().withDefault(const Constant(0))();

  /// 屏幕状态：`interactive` / `off`（**值集来自 §8.6.4**）。
  TextColumn get screenState => text()();

  /// 锁屏状态：`locked` / `unlocked`（§8.6.4）。
  TextColumn get keyguardState => text()();

  /// secure 状态：`clear` / `secure` / `unknown`（**值集来自 §8.6.4**）。
  TextColumn get secureState => text()();

  /// 同画面再次看到的最后时刻（判同时只更新这一列）。
  IntColumn get lastSeenAt => integer().nullable()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};

  @override
  List<String> get customConstraints => <String>[
    // 感知哈希的形式约束：16 位十六进制（§8.2.3 位宽规定）。
    // 用 CHECK 而不是应用层校验——哈希形态错会让「判同」永久失效，
    // 而那种失效在应用层是静默的。
    "CHECK (length(phash) = 16)",
    // **必须写列名（snake_case），不是 Dart 属性名**：
    // `customConstraints` 是原样拼进 DDL 的裸 SQL，Drift 不做命名映射。
    // 写成 `screenState` 会在建表时报 `no such column`。
    //
    // 三条的值集**逐字取自契约 §8.6.4**：
    // `screenState ∈ {interactive, off}`、`keyguardState ∈ {unlocked, locked}`、
    // `secureState ∈ {clear, secure, unknown}`。
    // 早先写成 `('on','off')` 与 `('none','secure','unknown')`——与契约不符。
    // 那种错不会报错，只会让写进去的行永远查不出来（下游表现为「没有观察数据」）。
    "CHECK (screen_state IN ('interactive','off'))",
    "CHECK (keyguard_state IN ('locked','unlocked'))",
    "CHECK (secure_state IN ('clear','secure','unknown'))",
  ];
}

/// `obs_blobs`：图像文件索引（§8.9.2）。
///
/// **图像本体不入库**，只存索引；文件放壳侧私有目录，按 `sha256` 命名。
class ObsBlobs extends Table {
  TextColumn get id => text()();

  /// 内容寻址（**唯一**）——同内容不重复落盘。
  TextColumn get sha256 => text()();

  /// `collage` / `frame` / `model_input` / `text`。
  ///
  /// **`model_input` 是审计凭据**（§8.9.5 必存）：它是实际编码后发出去的
  /// 那份字节，不可重建（重建得到不同字节）。
  TextColumn get kind => text()();

  /// 相对私有目录的路径。
  TextColumn get relPath => text()();

  IntColumn get bytes => integer()();

  IntColumn get width => integer().nullable()();
  IntColumn get height => integer().nullable()();

  IntColumn get createdAt => integer()();

  /// `1` 表示审计凭据，**不受容量滚动删除**（§8.9.6）。
  IntColumn get pinned => integer().withDefault(const Constant(0))();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};

  @override
  List<String> get customConstraints => <String>[
    "CHECK (kind IN ('collage','frame','model_input','text'))",
    'CHECK (pinned IN (0,1))',
  ];
}

/// `obs_events`：原子事件流（§8.9.3）。
///
/// **它是「活动持续时长」的唯一权威来源**（§8.3.4）：
/// 段引擎算时长只读它，不读模型输出。
class ObsEvents extends Table {
  TextColumn get id => text()();

  IntColumn get occurredAt => integer()();

  /// `window` / `screen` / `rotation` / `input_pulse` / `input_settle` /
  /// `interaction` / `dropped` / `throttled` / `failed`。
  TextColumn get kind => text()();

  TextColumn get packageName => text().nullable()();
  TextColumn get activity => text().nullable()();

  /// 事件值（`off` / `keyguard` / `portrait` / `dropped` …）。
  TextColumn get value => text().nullable()();

  /// 关联的帧 ID（JSON 数组，可为空）。
  TextColumn get frameIds => text().nullable()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};

  @override
  List<String> get customConstraints => <String>[
    // 九类事件是闭集（§8.9.3 列的九种）。加第十类必须改这里——
    // 那在 diff 里一眼可见。
    "CHECK (kind IN ('window','screen','rotation','input_pulse',"
        "'input_settle','interaction','dropped','throttled','failed'))",
  ];
}

/// `activity_segments`：活动段切分与占比（§8.9.3）。
class ActivitySegments extends Table {
  TextColumn get id => text()();

  IntColumn get startAt => integer()();
  IntColumn get endAt => integer()();

  TextColumn get primaryLabel => text()();

  /// 混合标签 JSON（一段里可能既有工作又有娱乐）。
  TextColumn get mixJson => text().nullable()();

  /// `rule` / `model` / `user_corrected`（§8.9.3 纠正规则）。
  TextColumn get labelSource => text()();

  /// 置信度（毫表示，避免浮点）。
  IntColumn get confidenceMilli => integer()();

  /// 是否多任务交替（`1` 时抑制候选，§8.9.4）。
  IntColumn get interleaved => integer().withDefault(const Constant(0))();

  /// wellbeing 风险信号（§8.4.4：只出信号，不出情绪事实断言）。
  TextColumn get wellbeingFlags => text().nullable()();

  /// `fromEventId..toEventId`（段的事件区间）。
  TextColumn get obsRange => text()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};

  @override
  List<String> get customConstraints => <String>[
    "CHECK (label_source IN ('rule','model','user_corrected'))",
    'CHECK (interleaved IN (0,1))',
    'CHECK (end_at >= start_at)',
    'CHECK (confidence_milli BETWEEN 0 AND 1000)',
  ];
}

/// `plan_alignments`：活动 × 计划窗口的对齐状态（§8.9.4）。
///
/// **只存引用，不复制业务正文**：`taskIdRef` / `matterIdRef` 是外部引用，
/// 本表不存任务标题。
class PlanAlignments extends Table {
  TextColumn get id => text()();

  /// 外部引用（不复制标题正文）。
  TextColumn get taskIdRef => text().nullable()();
  TextColumn get matterIdRef => text().nullable()();

  /// 判定时该业务对象的指纹，用于发现「计划被改了」。
  TextColumn get entityFingerprint => text().nullable()();

  /// 计划时间窗快照（数值不是内容）。
  IntColumn get windowStart => integer()();
  IntColumn get windowEnd => integer()();

  TextColumn get segmentId => text().nullable()();

  /// 八态闭集（§8.9.4）。
  TextColumn get state => text()();

  /// 支撑判定的 `obs_events` ID 列表（JSON 数组）。
  TextColumn get evidenceEventIds => text()();

  IntColumn get judgedAt => integer()();

  /// 被本行取代的上一行 ID（修订链，§8.9.3）。
  TextColumn get supersedes => text().nullable()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};

  @override
  List<String> get customConstraints => <String>[
    // **八态闭集**（§8.9.4）。这条 CHECK 是「不许加第九个状态」的
    // 数据库层保障——应用层加状态而忘了改这里，写入会直接失败。
    "CHECK (state IN ('planned','on_track','deviating','recovered',"
        "'behind_schedule','ahead_done','missed','paused'))",
    'CHECK (window_end >= window_start)',
    // 引用完整性：taskIdRef 与 matterIdRef 至少要有一个。
    'CHECK (task_id_ref IS NOT NULL OR matter_id_ref IS NOT NULL)',
  ];
}

/// `partner_visual_notes`：模型理解结果与送模审计（§8.9.5）。
///
/// **这一行是审计凭据的最小单位**：拿 `modelInputBlobId` 能取回当时发出去的
/// 那张图，拿 `frameTimestamps` 能核对模型有没有编时间，拿 `rawOutputRef`
/// 能复核校验器判得对不对。
class PartnerVisualNotes extends Table {
  TextColumn get id => text()();

  IntColumn get createdAt => integer()();

  /// 实际使用的模型 id。
  TextColumn get modelId => text()();

  /// 指向 `obs_blobs(kind=model_input)` —— **「模型当时到底看到了什么」**。
  TextColumn get modelInputBlobId => text()();

  /// 本次拼图用到的帧 ID 列表（JSON 数组）。
  TextColumn get frameIds => text()();

  IntColumn get windowStart => integer()();
  IntColumn get windowEnd => integer()();

  /// 与图片同时发送的时间戳数组（JSON）。
  TextColumn get frameTimestamps => text()();

  /// 模型原始输出的 blob 引用（含无效条目）。
  TextColumn get rawOutputRef => text().nullable()();

  /// 通过引用校验的条目数。
  IntColumn get validCount => integer().withDefault(const Constant(0))();

  /// 未通过校验的条目数。
  IntColumn get invalidCount => integer().withDefault(const Constant(0))();

  /// 通过校验的结构化输出（JSON 数组，逐帧）。
  TextColumn get note => text().nullable()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};

  @override
  List<String> get customConstraints => <String>[
    'CHECK (window_end >= window_start)',
    'CHECK (valid_count >= 0)',
    'CHECK (invalid_count >= 0)',
  ];
}
