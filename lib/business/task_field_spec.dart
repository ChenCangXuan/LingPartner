/// 任务域字段真源（契约 `12` §12.2.7；验收 T1）。
///
/// ## 为什么这个文件存在
///
/// §12.2.7 原文：
///
/// > 字段契约是模型、Normalizer、seed、schema、导出五方共享的接口；
/// > 五方各写一份必然漂移，SymNex 时代靠人工对齐已经付过学费，
/// > 门禁把它变成机器检查。
///
/// 本工程的做法：把 **Normalizer 键映射**与**导出字段定义**收进这一个文件，
/// 让「字段真源」在代码里**只有一处**。门禁
/// `scripts/check_task_fields.py` 再把它与 Drift 表、提示词 YAML 比对。
///
/// 这样比「五方各一个文件」更严：契约禁止「在五处消费方之外再手写一份字段清单」，
/// 而 2–4 三方物理上已经是同一份，漂移的可能性被结构性消除。
library;

/// 一个字段的定义（列名 + 归一键 + 导出名 + 是否必填）。
class TaskField {
  const TaskField({
    required this.column,
    required this.normalizerKey,
    required this.exportName,
    this.required = false,
    this.nullable = true,
  });

  /// Drift 列名（snake_case）。
  final String column;

  /// Normalizer 的归一键（camelCase，模型可能输出这个形态）。
  final String normalizerKey;

  /// 导出时的字段名（bundle 里的键）。
  final String exportName;

  /// 是否必填（缺了即拒绝，不是补默认值）。
  final bool required;

  /// 是否可空。
  final bool nullable;

  Map<String, Object?> toJson() => <String, Object?>{
    'column': column,
    'normalizerKey': normalizerKey,
    'exportName': exportName,
    'required': required,
    'nullable': nullable,
  };
}

/// 任务域字段真源（§12.2.1 列集 + §12.2.4 引用字段）。
///
/// **加列必须同时改这里与 Drift 表**：门禁会拦下不一致。
abstract final class TaskFieldSpec {
  /// 全部字段（顺序与 §12.2.1 的列组顺序一致）。
  static const List<TaskField> fields = <TaskField>[
    // ---- 脊柱 ----
    TaskField(column: 'id', normalizerKey: 'id', exportName: 'id',
        required: true, nullable: false),
    TaskField(column: 'title', normalizerKey: 'title', exportName: 'title',
        required: true, nullable: false),
    TaskField(column: 'content', normalizerKey: 'content',
        exportName: 'content', nullable: false),
    TaskField(column: 'created_at', normalizerKey: 'createdAt',
        exportName: 'createdAt', nullable: false),
    TaskField(column: 'updated_at', normalizerKey: 'updatedAt',
        exportName: 'updatedAt', nullable: false),
    TaskField(column: 'deleted_at', normalizerKey: 'deletedAt',
        exportName: 'deletedAt'),
    TaskField(column: 'source', normalizerKey: 'source', exportName: 'source',
        nullable: false),
    TaskField(column: 'version', normalizerKey: 'version',
        exportName: 'version', nullable: false),

    // ---- 状态（三值闭集，§12.2.1）----
    TaskField(column: 'status', normalizerKey: 'status', exportName: 'status',
        nullable: false),
    TaskField(column: 'completed_at', normalizerKey: 'completedAt',
        exportName: 'completedAt'),
    TaskField(column: 'priority', normalizerKey: 'priority',
        exportName: 'priority', nullable: false),
    TaskField(column: 'sort_order', normalizerKey: 'sortOrder',
        exportName: 'sortOrder', nullable: false),

    // ---- 时间（持续时间由两者推导，不单列）----
    TaskField(column: 'planned_start', normalizerKey: 'plannedStart',
        exportName: 'plannedStart'),
    TaskField(column: 'planned_end', normalizerKey: 'plannedEnd',
        exportName: 'plannedEnd'),

    // ---- 组织 ----
    TaskField(column: 'list_id', normalizerKey: 'listId', exportName: 'listId'),
    TaskField(column: 'list_group_id', normalizerKey: 'listGroupId',
        exportName: 'listGroupId'),
    TaskField(column: 'parent_task_id', normalizerKey: 'parentTaskId',
        exportName: 'parentTaskId'),
    TaskField(column: 'sibling_order', normalizerKey: 'siblingOrder',
        exportName: 'siblingOrder', nullable: false),
    TaskField(column: 'checklist', normalizerKey: 'checklist',
        exportName: 'checklist'),

    // ---- 循环 ----
    TaskField(column: 'recurrence', normalizerKey: 'recurrence',
        exportName: 'recurrence'),

    // ---- 专注累计（运行态只归伙伴域，§12.5）----
    TaskField(column: 'focus_seconds', normalizerKey: 'focusSeconds',
        exportName: 'focusSeconds', nullable: false),
    TaskField(column: 'focus_sessions', normalizerKey: 'focusSessions',
        exportName: 'focusSessions', nullable: false),
    TaskField(column: 'last_focus_session_id',
        normalizerKey: 'lastFocusSessionId',
        exportName: 'lastFocusSessionId'),
  ];

  /// **批内引用字段**（§12.2.4）：它们**不落库**，只在批内解析。
  ///
  /// 列在真源里是为了让 Normalizer 知道要接住它们——
  /// 不接住的话模型输出的 `taskRef` 会被当成未知字段静默丢弃。
  static const List<TaskField> batchRefFields = <TaskField>[
    TaskField(
      column: 'task_ref',
      normalizerKey: 'taskRef',
      exportName: 'taskRef',
      required: false,
    ),
    TaskField(
      column: 'parent_task_ref',
      normalizerKey: 'parentTaskRef',
      exportName: 'parentTaskRef',
      required: false,
    ),
  ];

  /// 全部落库列名（**门禁的比对基准**）。
  static const List<String> allColumnNames = <String>[
    'id',
    'title',
    'content',
    'created_at',
    'updated_at',
    'deleted_at',
    'source',
    'version',
    'status',
    'completed_at',
    'priority',
    'sort_order',
    'planned_start',
    'planned_end',
    'list_id',
    'list_group_id',
    'parent_task_id',
    'sibling_order',
    'checklist',
    'recurrence',
    'focus_seconds',
    'focus_sessions',
    'last_focus_session_id',
  ];

  /// Normalizer 键映射（**归一键 → 列名**）。
  ///
  /// 模型可能输出 camelCase、snake_case 或中文键；Normalizer 把它们
  /// 归一到列名。这张表就是「哪些键会被接住」的闭集。
  static const Map<String, String> normalizerKeys = <String, String>{
    'id': 'id',
    'title': 'title',
    'content': 'content',
    'createdAt': 'created_at',
    'updatedAt': 'updated_at',
    'deletedAt': 'deleted_at',
    'source': 'source',
    'version': 'version',
    'status': 'status',
    'completedAt': 'completed_at',
    'priority': 'priority',
    'sortOrder': 'sort_order',
    'plannedStart': 'planned_start',
    'plannedEnd': 'planned_end',
    'listId': 'list_id',
    'listGroupId': 'list_group_id',
    'parentTaskId': 'parent_task_id',
    'siblingOrder': 'sibling_order',
    'checklist': 'checklist',
    'recurrence': 'recurrence',
    'focusSeconds': 'focus_seconds',
    'focusSessions': 'focus_sessions',
    'lastFocusSessionId': 'last_focus_session_id',
    // 批内引用（**不落库**，见 `batchRefFields`）。
    'taskRef': 'task_ref',
    'parentTaskRef': 'parent_task_ref',
    // 组织按名解析（§12.2.6：模型只输出名字，冻结时解析为 ID）。
    'listName': 'list_id',
    'groupName': 'list_group_id',
  };

  /// 导出字段定义（**列名 → 导出名**）。
  static const Map<String, String> exportFields = <String, String>{
    'id': 'id',
    'title': 'title',
    'content': 'content',
    'created_at': 'createdAt',
    'updated_at': 'updatedAt',
    'deleted_at': 'deletedAt',
    'source': 'source',
    'version': 'version',
    'status': 'status',
    'completed_at': 'completedAt',
    'priority': 'priority',
    'sort_order': 'sortOrder',
    'planned_start': 'plannedStart',
    'planned_end': 'plannedEnd',
    'list_id': 'listId',
    'list_group_id': 'listGroupId',
    'parent_task_id': 'parentTaskId',
    'sibling_order': 'siblingOrder',
    'checklist': 'checklist',
    'recurrence': 'recurrence',
    'focus_seconds': 'focusSeconds',
    'focus_sessions': 'focusSessions',
    'last_focus_session_id': 'lastFocusSessionId',
  };

  /// 必填列（缺了即拒绝，**不补默认值**）。
  static List<String> get requiredColumns => <String>[
    for (final TaskField f in fields)
      if (f.required) f.column,
  ];

  /// 按列名查字段定义。
  static TaskField? byColumn(String column) {
    for (final TaskField f in fields) {
      if (f.column == column) return f;
    }
    return null;
  }

  /// 按归一键查列名（Normalizer 的入口）。
  ///
  /// 返回 null 表示**未知键**——调用方应当记录并丢弃，
  /// 不能静默塞进别的列。
  static String? columnForNormalizerKey(String key) =>
      normalizerKeys[key];

  /// 该键是否是批内引用字段（**不落库**）。
  static bool isBatchRefKey(String key) =>
      key == 'taskRef' || key == 'parentTaskRef';

  /// 状态闭集（§12.2.1，**2026-11-05 修订为二值**）。
  ///
  /// 用户裁定：任务只有完成和待办两种状态。「放弃」不是状态，是删除。
  static const List<String> statusValues = <String>[
    'pending',
    'completed',
  ];

  /// 来源闭集。
  static const List<String> sourceValues = <String>[
    'user',
    'ai',
    'import',
  ];

  /// 优先级范围（0 无 / 1 低 / 2 中 / 3 高）。
  static const int minPriority = 0;
  static const int maxPriority = 3;
}
