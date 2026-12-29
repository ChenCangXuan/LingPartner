/// 任务树与层级校验（契约 `12` §12.3；验收 T7、T8）。
///
/// ## 核心纪律（§12.3 原文）
///
/// > 任意深度的父子嵌套，**先构造完整图，再查环、查深度、查归属**；
/// > 校验发生在确认之前，纯内存、**零写入**。
///
/// ## 六类错误码闭集（§12.3 表）
///
/// | 错误码 | 含义 |
/// |---|---|
/// | `task_ref_missing` | 引用的 taskRef 在批内不存在 |
/// | `task_ref_duplicate` | taskRef 批内重复 |
/// | `task_parent_missing` | parentTaskRef 指向的任务不存在 |
/// | `task_parent_deleted` | 父任务已删除 |
/// | `task_hierarchy_cycle` | 成环 |
/// | `task_hierarchy_too_deep` | 超过深度上限 |
///
/// ## 错误回执四元组（§12.3）
///
/// `TaskGraphViolation(code, recordIndex, field, value)`：
/// - `code` 稳定错误码**原样透传**；
/// - `recordIndex` 把错误定位回批内具体步骤；
/// - `field` 取 `taskRef` / `parentTaskRef` / `parentTaskId` 之一；
/// - `value` 是**脱敏后的稳定标识**，不含正文。
///
/// ## 三条处置规则（§12.3，逐字）
///
/// 1. **缺父、成环或未解析引用 → 相关计划不进入确认且零写入。**
///    **不是剔除违规行继续写其余行，是整批拦下。**
///    理由（`RecordBatchResolver` 原文）：
///    「环与深度的判定会建立在残缺图上」——图残缺时，环与深度的判定本身就是错的，
///    所以缺父也是整批失败，不是跳过该边。
/// 2. **模型收到字段级结构化原因**，由模型自然解释或提出修正。
/// 3. **落库后不得吞异常、不得静默放平层级。**
///
/// ## 第 3 条的来历（这段历史值得保留）
///
/// SymNex 的 R6.1b 之前，成环与深度只靠**落库后** `setParentTask` 抛异常兜住。
/// 那时任务行**已经写入**，整批标 failed 留下**半截数据**。
/// `RecordBatchCommitter` 的 `hierarchy_cycle_dropped` 日志
/// 就是那条旧路径的残留证据。
///
/// 半截数据比没有数据难清理得多：用户看到「建了一半的任务树」，
/// 无法判断哪些是有效结构。
library;

/// 六类错误码闭集（§12.3 表，`TaskGraphViolation` 原样沿用）。
enum TaskGraphErrorCode {
  taskRefMissing('task_ref_missing'),
  taskRefDuplicate('task_ref_duplicate'),
  taskParentMissing('task_parent_missing'),
  taskParentDeleted('task_parent_deleted'),
  taskHierarchyCycle('task_hierarchy_cycle'),
  taskHierarchyTooDeep('task_hierarchy_too_deep');

  const TaskGraphErrorCode(this.wire);

  final String wire;

  static TaskGraphErrorCode? tryParse(String? value) {
    for (final TaskGraphErrorCode c in values) {
      if (c.wire == value) return c;
    }
    return null;
  }

  static const List<String> allWires = <String>[
    'task_ref_missing',
    'task_ref_duplicate',
    'task_parent_missing',
    'task_parent_deleted',
    'task_hierarchy_cycle',
    'task_hierarchy_too_deep',
  ];
}

/// 违规回执四元组（§12.3）。
class TaskGraphViolation {
  const TaskGraphViolation({
    required this.code,
    required this.recordIndex,
    required this.field,
    required this.value,
  });

  final TaskGraphErrorCode code;

  /// 批内第几步（0-based）。
  final int recordIndex;

  /// `taskRef` / `parentTaskRef` / `parentTaskId` 之一。
  final String field;

  /// **脱敏后的稳定标识**，不含正文。
  final String value;

  static const List<String> allowedFields = <String>[
    'taskRef',
    'parentTaskRef',
    'parentTaskId',
  ];

  /// 四元组是否合法（field 必须落在三值闭集里）。
  bool get isValid => allowedFields.contains(field);

  Map<String, Object?> toJson() => <String, Object?>{
    'code': code.wire,
    'recordIndex': recordIndex,
    'field': field,
    'value': value,
  };

  @override
  String toString() => '${code.wire}@#$recordIndex($field=$value)';
}

/// 批内一条任务的引用形态（校验器的输入）。
class BatchTaskRef {
  const BatchTaskRef({
    required this.recordIndex,
    required this.taskRef,
    this.parentTaskRef,
    this.parentTaskId,
    this.isDeleted = false,
  });

  final int recordIndex;

  /// 批内唯一引用值。
  final String taskRef;

  /// 批内父引用（**不落库**，批内解析后换算）。
  final String? parentTaskRef;

  /// 已存在的父任务 id（跨批引用）。
  final String? parentTaskId;

  /// 该任务是否已删除。
  final bool isDeleted;
}

/// 校验配置。
class TaskGraphLimits {
  const TaskGraphLimits({this.maxDepth = 8});

  /// 深度上限。
  ///
  /// §12.3 说「沿用 SymNex 校验器中的现有常量，迁移时不重新取值」。
  /// 8 是待核实值：SymNex 的具体常量未在本仓确认，
  /// 这里给一个**显式可配**的值而不是散落的魔数。
  final int maxDepth;

  static const TaskGraphLimits standard = TaskGraphLimits();
}

/// 校验结果。
class TaskGraphCheck {
  const TaskGraphCheck({required this.violations});

  final List<TaskGraphViolation> violations;

  /// **违规非空即整批不可提交**（§12.3 处置规则 1）。
  bool get blocksWholeBatch => violations.isNotEmpty;

  bool get isClean => violations.isEmpty;

  /// 错误码集合（逐项列出）。
  List<String> get codes => <String>[
    for (final TaskGraphViolation v in violations) v.code.wire,
  ];

  /// 按 recordIndex 分组（供模型逐条修正）。
  Map<int, List<TaskGraphViolation>> byRecord() {
    final Map<int, List<TaskGraphViolation>> out =
        <int, List<TaskGraphViolation>>{};
    for (final TaskGraphViolation v in violations) {
      out.putIfAbsent(v.recordIndex, () => <TaskGraphViolation>[]).add(v);
    }
    return out;
  }
}

/// 任务图校验器（§12.3）。
///
/// **纯内存、零写入**：本类不碰数据库，只接受一个批内任务的列表，
/// 返回违规列表。这让「校验发生在确认之前」成为结构事实——
/// 调用方拿不到写库句柄。
abstract final class TaskGraphValidator {
  /// 校验一批任务。
  ///
  /// 顺序（不可换）：
  /// 1. **ref 唯一性与非空**（`task_ref_duplicate` / `task_ref_missing`）；
  /// 2. **父引用可解析**（`task_parent_missing` / `task_parent_deleted`）；
  /// 3. **成环**（`task_hierarchy_cycle`）；
  /// 4. **深度**（`task_hierarchy_too_deep`）。
  ///
  /// 顺序的理由：环与深度的判定依赖「图已完整」。
  /// 若 ref 缺失或父引用解析不了，图就是残缺的，
  /// 在残缺图上判环会得到错的结论（§12.3 原文「环与深度的判定会建立在残缺图上」）。
  ///
  /// [existingIds] 是批外已存在的任务 id（用于 `parentTaskId` 解析）。
  /// [deletedIds] 是已删除的任务 id。
  static TaskGraphCheck check({
    required List<BatchTaskRef> tasks,
    Set<String> existingIds = const <String>{},
    Set<String> deletedIds = const <String>{},
    TaskGraphLimits limits = TaskGraphLimits.standard,
  }) {
    final List<TaskGraphViolation> violations = <TaskGraphViolation>[];

    // ---- 1. ref 非空与唯一 ----
    final Map<String, int> refFirstIndex = <String, int>{};
    for (final BatchTaskRef t in tasks) {
      final String ref = t.taskRef.trim();
      if (ref.isEmpty) {
        violations.add(
          TaskGraphViolation(
            code: TaskGraphErrorCode.taskRefMissing,
            recordIndex: t.recordIndex,
            field: 'taskRef',
            value: '',
          ),
        );
        continue;
      }
      if (refFirstIndex.containsKey(ref)) {
        violations.add(
          TaskGraphViolation(
            code: TaskGraphErrorCode.taskRefDuplicate,
            recordIndex: t.recordIndex,
            field: 'taskRef',
            value: ref,
          ),
        );
      } else {
        refFirstIndex[ref] = t.recordIndex;
      }
    }

    // ---- 2. 父引用可解析 ----
    final Set<String> batchRefs = refFirstIndex.keys.toSet();
    for (final BatchTaskRef t in tasks) {
      final String? parentRef = t.parentTaskRef;
      if (parentRef != null && parentRef.isNotEmpty) {
        if (!batchRefs.contains(parentRef)) {
          violations.add(
            TaskGraphViolation(
              code: TaskGraphErrorCode.taskParentMissing,
              recordIndex: t.recordIndex,
              field: 'parentTaskRef',
              value: parentRef,
            ),
          );
        }
        continue;
      }
      final String? parentId = t.parentTaskId;
      if (parentId != null && parentId.isNotEmpty) {
        if (deletedIds.contains(parentId)) {
          violations.add(
            TaskGraphViolation(
              code: TaskGraphErrorCode.taskParentDeleted,
              recordIndex: t.recordIndex,
              field: 'parentTaskId',
              value: parentId,
            ),
          );
        } else if (!existingIds.contains(parentId)) {
          violations.add(
            TaskGraphViolation(
              code: TaskGraphErrorCode.taskParentMissing,
              recordIndex: t.recordIndex,
              field: 'parentTaskId',
              value: parentId,
            ),
          );
        }
      }
    }

    // **图不完整时不再判环与深度**：在残缺图上判会得到错的结论。
    if (violations.isNotEmpty) {
      return TaskGraphCheck(violations: violations);
    }

    // ---- 3. 成环 ----
    // 构造 ref → parentRef 的边。
    final Map<String, String> parentOf = <String, String>{};
    for (final BatchTaskRef t in tasks) {
      final String? p = t.parentTaskRef;
      if (p != null && p.isNotEmpty) {
        parentOf[t.taskRef] = p;
      }
    }

    final Set<String> cycleNodes = <String>{};
    for (final String ref in batchRefs) {
      if (cycleNodes.contains(ref)) continue;
      final List<String> path = <String>[];
      final Set<String> seen = <String>{};
      String? cursor = ref;
      while (cursor != null) {
        if (seen.contains(cursor)) {
          // 找到环：从 cursor 开始的一段都是环上的节点。
          final int start = path.indexOf(cursor);
          for (int i = start; i < path.length; i++) {
            cycleNodes.add(path[i]);
          }
          break;
        }
        seen.add(cursor);
        path.add(cursor);
        cursor = parentOf[cursor];
      }
    }
    for (final BatchTaskRef t in tasks) {
      if (cycleNodes.contains(t.taskRef)) {
        violations.add(
          TaskGraphViolation(
            code: TaskGraphErrorCode.taskHierarchyCycle,
            recordIndex: t.recordIndex,
            field: 'parentTaskRef',
            value: t.parentTaskRef ?? '',
          ),
        );
      }
    }

    if (violations.isNotEmpty) {
      return TaskGraphCheck(violations: violations);
    }

    // ---- 4. 深度 ----
    for (final BatchTaskRef t in tasks) {
      final int depth = _depthOf(t.taskRef, parentOf);
      if (depth > limits.maxDepth) {
        violations.add(
          TaskGraphViolation(
            code: TaskGraphErrorCode.taskHierarchyTooDeep,
            recordIndex: t.recordIndex,
            field: 'parentTaskRef',
            value: t.parentTaskRef ?? '',
          ),
        );
      }
    }

    return TaskGraphCheck(violations: violations);
  }

  /// 某个 ref 的深度（根为 1）。
  ///
  /// **调用前必须已确认无环**，否则这里会死循环。
  static int _depthOf(String ref, Map<String, String> parentOf) {
    int depth = 1;
    String? cursor = parentOf[ref];
    while (cursor != null) {
      depth++;
      cursor = parentOf[cursor];
    }
    return depth;
  }
}
