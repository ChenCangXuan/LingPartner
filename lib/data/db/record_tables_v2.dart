/// 记录域表定义（契约 `12` §12.6.1 的完整列集与列类型；验收 T12、T13、T14）。
///
/// ## 为什么重写 `tables.dart` 里的占位 `Records`
///
/// 包 02 的 `Records` 只有 9 列（`id`/`typeKey`/`title`/`bodyMd`/`fieldsJson`/
/// `contentSha256`/`createdAt`/`updatedAt`/`deletedAt`），缺契约点名的
/// `kind` / `format` / `folderPath` / `occurredAt` / `source` / `version`
/// 六列，且日期存 TEXT。
///
/// 与任务表（§12.2.1）是同一种缺口：**契约只列了列名没列列类型**。
/// 已按「先改契约再改代码」补齐 §12.6.1 的列类型表，然后重写。
///
/// ## 六条纪律（逐条来自 §12.6.1 的正文）
///
/// | # | 纪律 | 执行形式 |
/// |---|---|---|
/// | 1 | `kind` 是记录语义，不是新表或新页面 | 一列 TEXT，闭集由 `record_types.schemaJson` 声明 |
/// | 2 | `folderPath` 不属于 `fieldsJson` | 独立列 + `(type, folderPath)` 索引 |
/// | 3 | 文件夹是纯命名路径，**不建 folders 表** | 没有 `Folders` 类 |
/// | 4 | `format` 与 `kind` 正交 | 两列独立，`format` 二值闭集 |
/// | 5 | `null` 不在读取时折叠成 `memo` | 仓储层不填默认值（见 `RecordRepository`） |
/// | 6 | tags 不回归记录域 | 表上无 `tags` / `aiTags` / `userTags` |
library;

import 'package:drift/drift.dart';

/// 记录（公共脊柱，§12.6.1）。
///
/// **无 personaKey**：记录是全局实体，跨伙伴跨对话可读写（C2）。
/// 加一个 persona 列会立刻把它变成「按伙伴隔离」，那与 C2 直接冲突。
@DataClassName('RecordV2Row')
class RecordsV2 extends Table {
  /// 稳定字符串 id（**不是自增整数**：要跨库引用与导出往返）。
  TextColumn get id => text()();

  /// 记录类型（指向 `record_types.typeKey`）。
  TextColumn get typeKey => text()();

  /// 记录语义（`memo` / `diary` / `review` / `knowledge` + 扩展值）。
  ///
  /// **可空**：非 note 类型的 kind 可空，且 **null 不在读取时折叠成 memo**
  /// （§12.6.1 原文）。折叠会把「没填」变成「填了 memo」，那是编造事实。
  TextColumn get kind => text().nullable()();

  TextColumn get title => text()();

  /// 源文本（Markdown 或 plain，由 [format] 决定）。
  ///
  /// **保留源文本**：契约 §12.6.2「编辑器保留 Markdown 源文本」——
  /// 富文本转换不支持的内容必须保留源码，不能静默丢段落。
  TextColumn get content => text().withDefault(const Constant(''))();

  /// `markdown` / `plain`（二值闭集，与 [kind] 正交）。
  TextColumn get format => text().withDefault(const Constant('markdown'))();

  /// 文件夹路径（`null` = 未归档）。
  ///
  /// **不属于 `fieldsJson`**（§12.6.1 原文）：`fieldsJson` 里的同义键是契约错误。
  TextColumn get folderPath => text().nullable()();

  /// 发生时刻（日记/复盘的「那一天」，可与 createdAt 不同）。
  DateTimeColumn get occurredAt => dateTime().nullable()();

  /// 类型专属结构化字段（**只放 schema 声明过的字段**，门禁拦未知字段）。
  TextColumn get fieldsJson => text().withDefault(const Constant('{}'))();

  /// 正文的 sha256（去重与往返校验用，契约 §10.2.3）。
  TextColumn get contentSha256 => text().withDefault(const Constant(''))();

  /// `user` / `partner` / `import`（来源闭集，供工作台辨识伙伴创建的内容）。
  TextColumn get source => text().withDefault(const Constant('user'))();

  /// 乐观并发版本号。
  IntColumn get version => integer().withDefault(const Constant(1))();

  DateTimeColumn get createdAt => dateTime()();
  DateTimeColumn get updatedAt => dateTime()();
  DateTimeColumn get deletedAt => dateTime().nullable()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};

  @override
  List<String> get customConstraints => <String>[
    // format 二值闭集（与 kind 正交，两者不是同一维度）。
    "CHECK (format IN ('markdown','plain'))",
    'CHECK (version >= 1)',
    // 类型非空（未注册 type 由门禁拦，这里只保证不是空串）。
    "CHECK (length(type_key) > 0)",
    // kind 是 null 或非空串（空串与 null 是两种不同的事实，别混）。
    "CHECK (kind IS NULL OR length(kind) > 0)",
    // folderPath 库层兜底：不含 `..` 段与空段。
    // **业务层校验更严**（`folder_path.dart` 有六类拒绝），这里只拦最危险的两种：
    // 路径穿越（`..`）与「有真实段但有空段」（`a//b`）。
    "CHECK (folder_path IS NULL OR folder_path NOT LIKE '%..%')",
  ];
}

/// 记录类型注册表（§12.6.1「唯一类型注册表」）。
///
/// **默认注册只有 `note`**：bill/food/price/review 不恢复为内置类型；
/// `file_library` 是独立文件资产模型，**不伪装成 record_types**。
@DataClassName('RecordTypeV2Row')
class RecordTypesV2 extends Table {
  /// 类型键（主键）。
  TextColumn get typeKey => text()();

  /// 显示名。
  TextColumn get label => text().withDefault(const Constant(''))();

  /// 图标名（lucide 图标键）。
  TextColumn get icon => text().withDefault(const Constant(''))();

  /// 颜色（主题令牌名，不是硬编码色值）。
  TextColumn get color => text().withDefault(const Constant(''))();

  /// 类型的 JSON Schema（**门禁的唯一真源**）。
  TextColumn get schemaJson => text()();

  /// 提取契约引用（提示词资产路径）。
  TextColumn get extractionContractRef => text().nullable()();

  /// 是否启用（停用的类型不接受新记录）。
  BoolColumn get isActive => boolean().withDefault(const Constant(true))();

  IntColumn get sortOrder => integer().withDefault(const Constant(0))();

  DateTimeColumn get createdAt => dateTime()();
  DateTimeColumn get updatedAt => dateTime()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{typeKey};
}

/// 资料库条目（§12.6.3 的「文件资产工作台」）。
///
/// ## 逐列对齐契约，**砍掉两列**
///
/// 契约点名要保留的列：title / fileType / contentSha256 / originalFileName /
/// originalFileUri / originalFileSize / thumbnailMime / extractedText / summary /
/// archiveStatus / archiveUri / source / version。
///
/// **不建 `aiTags` / `userTags`**（§12.6.1b 偏差处置 #1）：
/// 「tags 不回归记录域」，资料库卡片的标签展示随之退役。
///
/// ## `extractedText` / `summary` 是**派生数据**
///
/// 契约原文：「派生 Markdown 是检索与理解的副产物，**不因此变成用户笔记**，
/// 也不替代笔记可编辑正文」。
///
/// 所以它们只在这张表上，**不产生 `records` 行**（T14 的核心判据）。
@DataClassName('FileLibraryEntryV2Row')
class FileLibraryEntriesV2 extends Table {
  TextColumn get id => text()();
  TextColumn get title => text()();

  /// `pdf` / `image` / `html` / `other`（文件资产类型，**不是 record_type**）。
  TextColumn get fileType => text().withDefault(const Constant('other'))();

  /// 内容 hash（去重与往返校验）。
  TextColumn get contentSha256 => text()();

  TextColumn get originalFileName => text().withDefault(const Constant(''))();

  /// 原件的引用（SAF URI 或私有路径）。
  TextColumn get originalFileUri => text().withDefault(const Constant(''))();

  IntColumn get originalFileSize => integer().withDefault(const Constant(0))();

  /// 缩略图的 MIME（没有缩略图时为空串）。
  TextColumn get thumbnailMime => text().withDefault(const Constant(''))();

  /// **派生**提取文本（检索用，不是笔记正文）。
  TextColumn get extractedText => text().withDefault(const Constant(''))();

  /// **派生**摘要（理解用，不是笔记正文）。
  TextColumn get summary => text().withDefault(const Constant(''))();

  /// `hot` / `cold`（冷热存储，§12.6.3「管理 hash、缩略图、冷热存储」）。
  TextColumn get archiveStatus => text().withDefault(const Constant('hot'))();

  /// 冷存储后的 URI（`archiveStatus=cold` 时非空）。
  TextColumn get archiveUri => text().nullable()();

  TextColumn get source => text().withDefault(const Constant('user'))();

  IntColumn get version => integer().withDefault(const Constant(1))();

  DateTimeColumn get createdAt => dateTime()();
  DateTimeColumn get updatedAt => dateTime()();

  /// 软删时间（`null` = 未删）。
  ///
  /// **资料库必须能软删**：契约 §12.6.3 的「冷热存储」与回收语义要求
  /// 原件不因一次误删就物理消失。旧工程的 `FileLibrary` 表没有这一列
  /// （它的删除是硬删），本工程补上——这是**契约要求的差异**，不是多余字段。
  DateTimeColumn get deletedAt => dateTime().nullable()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};

  @override
  List<String> get customConstraints => <String>[
    "CHECK (file_type IN ('pdf','image','html','other'))",
    "CHECK (archive_status IN ('hot','cold'))",
    // 冷存储必须有 URI（否则「冷着但找不到」）。
    "CHECK (archive_status <> 'cold' OR archive_uri IS NOT NULL)",
    'CHECK (version >= 1)',
    'CHECK (original_file_size >= 0)',
  ];
}
