import '../../../data/database/task_database.dart';

/// Phase 1「清单 + 根分组 + 通用父子层级」的组织规则（纯函数，无 DB 依赖）。
///
/// 语义定义（落库与防环/移动在 TasksRepository，规则真相在本文件，UI 复用）：
/// - 清单 = `task_lists` 记录的 `listId`（R5 起为唯一真源，无文本列）。
///   展示名由清单表提供；`listId == null` = 「未分清单」。
/// - 根分组 = `task_list_groups` 的 `listGroupId`。只对根任务
///   （parentTaskId==null）有显示/筛选意义；子任务不参与根分组。
/// - 层级 = `parentTaskId` 通用父子（多级、防环，不依赖事件）。
///   子级展示挂在所属根的子树下，按 siblingOrder 排序。
class TaskOrganization {
  TaskOrganization._();

  /// 未分组（taskGroup 空）的分组键。
  static const String ungroupedKey = '';

  /// 未分清单（folderPath trim 后为空）的清单键。
  static const String unfiledKey = '';

  /// 清单展示名规范化：仅 trim，保留大小写（不合并 Task/Task）。
  static String normalizeListName(String? raw) => raw?.trim() ?? '';

  /// 根分组名规范化：仅 trim，保留大小写。
  static String normalizeGroupName(String? raw) => raw?.trim() ?? '';

  /// 根任务判定：无父级即根（层级与事件解耦）。
  static bool isRoot(Task task) => task.parentTaskId == null;

  /// 清单展示名（空 = 未分清单）。
  ///
  /// 新库以 `listId` 为唯一真源，展示名必须由调用方提供清单表
  /// （[listNames] 是 `listId -> 名字` 的映射）。缺表时返回空串，
  /// 即「未分清单」——这是刻意的降级：宁可不显示清单名，也不猜。
  static String listNameOf(
    Task task, [
    Map<int, String> listNames = const {},
  ]) {
    final id = task.listId;
    if (id == null) return unfiledKey;
    return normalizeListName(listNames[id]);
  }

  /// 根任务的分组键（子任务返回 [ungroupedKey]，不参与根分组）。
  ///
  /// 与 [listNameOf] 同理：分组名来自 `listGroupId` + 分组表映射。
  static String groupKeyOf(
    Task task, [
    Map<int, String> groupNames = const {},
  ]) {
    if (!isRoot(task)) return ungroupedKey;
    final id = task.listGroupId;
    if (id == null) return ungroupedKey;
    return normalizeGroupName(groupNames[id]);
  }

  /// 防环判定：[candidateParentId] 是否为 [taskId] 自身或其后代。
  ///
  /// [tasks] 必须是全库活跃任务集（祖先链不完整会漏判环）。
  /// 沿 candidateParentId 的父链上溯，遇到 taskId 即成环。
  static bool isSelfOrDescendant(
    Iterable<Task> tasks,
    int taskId,
    int? candidateParentId,
  ) {
    if (candidateParentId == null) return false;
    if (candidateParentId == taskId) return true;
    final byId = {for (final t in tasks) t.id: t};
    int? cursor = candidateParentId;
    final seen = <int>{};
    while (cursor != null && seen.add(cursor)) {
      if (cursor == taskId) return true;
      cursor = byId[cursor]?.parentTaskId;
    }
    return false;
  }

  /// [taskId] 的后代 id 闭包（parentTaskId 传递闭包，不含自身）。
  static Set<int> descendantIds(Iterable<Task> tasks, int taskId) {
    final childrenOf = <int, List<int>>{};
    for (final t in tasks) {
      final p = t.parentTaskId;
      if (p != null) childrenOf.putIfAbsent(p, () => []).add(t.id);
    }
    final out = <int>{};
    void walk(int id) {
      for (final c in childrenOf[id] ?? const <int>[]) {
        if (out.add(c)) walk(c);
      }
    }

    walk(taskId);
    return out;
  }

  /// 根任务按 taskGroup 聚类：分组键（trim 后）→ 根任务列表。
  ///
  /// 每组内按 siblingOrder、id 升序；组间排序由 UI 决定，此处不排。
  /// 传入含子任务时子任务被忽略（不参与根分组）。
  static Map<String, List<Task>> rootsByGroup(
    Iterable<Task> tasks, [
    Map<int, String> groupNames = const {},
  ]) {
    final out = <String, List<Task>>{};
    for (final t in tasks) {
      if (!isRoot(t)) continue;
      out.putIfAbsent(groupKeyOf(t, groupNames), () => []).add(t);
    }
    for (final list in out.values) {
      list.sort(compareSiblings);
    }
    return out;
  }

  /// 同级序：siblingOrder 升序，同序按 id 升序（稳定全序）。
  static int compareSiblings(Task a, Task b) {
    final c = a.siblingOrder.compareTo(b.siblingOrder);
    return c != 0 ? c : a.id.compareTo(b.id);
  }

  /// 同父兄弟序归一化为 0..n-1（移动/插入后消空洞，与 MatterStructure
  /// 同语义但输入为任意兄弟集合）。
  static Map<int, double> normalizedSiblingOrders(Iterable<Task> siblings) {
    final sorted = [...siblings]..sort(compareSiblings);
    final out = <int, double>{};
    for (var i = 0; i < sorted.length; i++) {
      out[sorted[i].id] = i.toDouble();
    }
    return out;
  }

  /// 同级末尾序：当前最大 siblingOrder + 1（无兄弟时为 0）。
  /// 缺省落点用，避免取 0 挤到首位破坏同级顺序语义。
  static double appendOrder(Iterable<Task> siblings) {
    double max = 0;
    var any = false;
    for (final t in siblings) {
      if (!any || t.siblingOrder > max) max = t.siblingOrder;
      any = true;
    }
    return any ? max + 1 : 0;
  }

  /// 构建展示森林：根任务（含父级缺失于集合内的展示根）为顶层，
  /// 子级按 parentTaskId 递归挂到所属父下，同级按 [compareSiblings]。
  ///
  /// [tasks] 为参与展示的（已筛选）任务集。父级缺失于该集合的子任务
  /// 视为独立展示根（筛选子集的常见形态；完整集合语义不受影响）。
  static List<TaskDisplayNode> buildDisplayForest(Iterable<Task> tasks) {
    final active = tasks.where((t) => t.deletedAt == null).toList();
    final byId = {for (final t in active) t.id: t};
    final childrenOf = <int, List<Task>>{};
    for (final t in active) {
      final p = t.parentTaskId;
      if (p != null && byId.containsKey(p)) {
        childrenOf.putIfAbsent(p, () => []).add(t);
      }
    }
    final descendantCount = <int, int>{};
    for (final t in active) {
      final kids = childrenOf[t.id];
      if (kids != null && kids.isNotEmpty) {
        descendantCount[t.id] = descendantIds(active, t.id).length;
      }
    }

    TaskDisplayNode buildNode(
      Task task,
      int depth,
      Set<int> visiting,
      Set<int> emitted,
    ) {
      // 数据异常成环时（迁移/外部写入产物），第二次遇到同一 id 不再下钻，
      // 渲染层兜底不崩（与 MatterStructure.buildTree 的 visited 同范式）。
      emitted.add(task.id);
      final kids = [...?childrenOf[task.id]]..sort(compareSiblings);
      final expanded = <TaskDisplayNode>[];
      for (final k in kids) {
        if (!visiting.add(k.id)) continue;
        if (!emitted.add(k.id)) {
          visiting.remove(k.id);
          continue;
        }
        expanded.add(buildNode(k, depth + 1, visiting, emitted));
        visiting.remove(k.id);
      }
      return TaskDisplayNode(
        task: task,
        depth: depth,
        childCount: descendantCount[task.id] ?? 0,
        children: expanded,
      );
    }

    final rootCandidates =
        active
            .where(
              (t) =>
                  t.parentTaskId == null || !byId.containsKey(t.parentTaskId),
            )
            .toList()
          ..sort(compareSiblings);
    final forest = <TaskDisplayNode>[];
    final emitted = <int>{};
    for (final r in rootCandidates) {
      final node = buildNode(r, 0, {r.id}, emitted);
      forest.add(node);
    }
    // 存量脏数据（父互指成环）没有任何 null 根可达：把这些游离节点
    // 也提为展示根，保证任务不凭空消失（渲染兜底，不静默丢行）。
    final leftovers = active.where((t) => !emitted.contains(t.id)).toList()
      ..sort(compareSiblings);
    for (final t in leftovers) {
      forest.add(buildNode(t, 0, {t.id}, emitted));
    }
    return forest;
  }
}

/// 层级成环/自指错误。
class TaskHierarchyCycleError implements Exception {
  final String kind; // 'self' | 'descendant'
  const TaskHierarchyCycleError(this.kind);

  @override
  String toString() => 'TaskHierarchyCycleError($kind)';
}

/// 层级展示节点：任务 + 深度 + 整棵下级数量 + 子节点（递归）。
///
/// 仅承载展示结构，不改写任务本身；[childCount] 用于 UI 的「子项数量」
/// 徽标与默认收起判定（>0 即可收起）。
class TaskDisplayNode {
  final Task task;
  final int depth;

  /// 整棵下级的任务数（0 = 叶子）。
  final int childCount;
  final List<TaskDisplayNode> children;

  const TaskDisplayNode({
    required this.task,
    required this.depth,
    required this.childCount,
    required this.children,
  });

  bool get isLeaf => children.isEmpty;
}

/// 前序展平森林（父先于子，同级按 siblingOrder），供列表渲染。
List<TaskDisplayNode> flattenTaskForest(List<TaskDisplayNode> forest) {
  final out = <TaskDisplayNode>[];
  void walk(TaskDisplayNode node) {
    out.add(node);
    for (final c in node.children) {
      walk(c);
    }
  }

  for (final r in forest) {
    walk(r);
  }
  return out;
}
