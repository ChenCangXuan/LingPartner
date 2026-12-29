import 'dart:ui';

import '../../../../business/task_graph.dart' show TaskGraphLimits;
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/checklist_metrics.dart';
import '../../../../data/database/task_database.dart';
import '../../domain/task_organization.dart';
import '../drag/task_drag_solver.dart';

/// The only actions that can become a drop. Neutral/rejected targets never
/// delegate to nearest-row logic. The release must still match this preview.
enum ChecklistAim { none, before, after, inside, root, up, group }

class ChecklistLanding {
  const ChecklistLanding(
    this.note, {
    this.aim = ChecklistAim.none,
    this.target,
    this.rowId,
    this.groupId,
    this.blocked = false,
    this.byDate = false,
  });
  final String note;
  final ChecklistAim aim;
  final TaskDropTarget? target;
  final int? rowId;
  final int? groupId;
  final bool blocked;
  final bool byDate;
  bool get valid => target != null;
  Object get identity => (
    aim,
    rowId,
    groupId,
    target?.parentTaskId,
    target?.beforeSiblingId,
    target?.afterSiblingId,
    target?.depth,
    note,
  );
  static const idle = ChecklistLanding('拖动任务');
  static const original = ChecklistLanding('原位');
  static const changed = ChecklistLanding('位置已变，请重新拖动', blocked: true);
  static const cancel = ChecklistLanding('松手取消');
  static const scrolling = ChecklistLanding('滚动中');
  static const differentList = ChecklistLanding('跨清单，请在详情里移动', blocked: true);
}

/// 清单行与拖动浮签共用的行高倍数。只控制字行，不参与命中矩形计算。
abstract final class ChecklistLineHeight {
  /// 任务名和浮签的落点标题。
  static const double title = 1.32;

  /// 任务日期、进度与上级说明。
  static const double body = 1.36;

  /// 浮签中随行任务的短注。
  static const double caption = 1.3;
}

abstract final class ChecklistGeometry {
  static const double step = AppSpacing.space5;
  static const double indentGesture = AppSpacing.xl;
  static const double rootGesture = AppSpacing.space16;
  static const Duration dockDelay = Duration(milliseconds: 500);
  static double indent(int depth) => step * depth.clamp(0, 3);

  // 上下留出排序带。手指停在分隔线上，松手仍按同级排序。
  static bool inBody(Rect rect, Offset point) {
    final edge = (rect.height / 4).clamp(0.0, AppSpacing.md);
    return rect.contains(point) &&
        point.dy >= rect.top + edge &&
        point.dy < rect.bottom - edge;
  }
}

/// Captured before long press, NOT rebuilt from the possibly filtered rows
/// under the finger. Includes completed, clipped and collapsed descendants.
class ChecklistPress {
  ChecklistPress({
    required this.all,
    required this.order,
    required this.selection,
    required this.buckets,
    required this.groups,
    this.rowInset = ChecklistGeometry.indent,
  }) {
    for (final task in all.values) {
      (children[task.parentTaskId] ??= []).add(task);
      final name = title(task);
      names[name] = (names[name] ?? 0) + 1;
    }
    for (final row in order) {
      if (!selection.contains(row)) continue;
      final path = lineage(row);
      if (path == null) {
        corrupt = true;
        continue;
      }
      if (path.skip(1).any((t) => selection.contains(t.id))) continue;
      roots.add(path.first);
      sourceGroups.add(path.last.listGroupId);
      final stack = [(path.first, 0)];
      while (stack.isNotEmpty) {
        final (task, d) = stack.removeLast();
        if (!movingTree.add(task.id) || task.listId != path.first.listId) {
          corrupt = true;
          continue;
        }
        if (d > height) height = d;
        for (final child in children[task.id] ?? const <Task>[]) {
          stack.add((child, d + 1));
        }
      }
    }
    if (roots.isEmpty || !movingTree.containsAll(selection)) corrupt = true;
  }
  final double Function(int depth) rowInset;
  final Map<int, Task> all;
  final List<int> order;
  final Set<int> selection;
  final Map<int, String> buckets;
  final Map<int, TaskListGroup> groups;
  final children = <int?, List<Task>>{};
  final names = <String, int>{};
  final roots = <Task>[];
  final movingTree = <int>{};
  final sourceGroups = <int?>{};
  int height = 0;
  bool corrupt = false;
  int get attached => movingTree.length - roots.length;
  String title(Task row) => row.title.trim().isEmpty ? '未命名任务' : row.title;
  String name(Task row) {
    final titleText = title(row);
    if ((names[titleText] ?? 0) < 2) return titleText;
    final path = lineage(row.id);
    final via = path != null && path.length > 1 ? ' / ${title(path[1])}' : '';
    return '#${row.id} $titleText$via';
  }

  List<Task>? lineage(int id) {
    final path = <Task>[];
    final seen = <int>{};
    int? cursor = id;
    while (cursor != null) {
      final row = all[cursor];
      if (row == null ||
          !seen.add(cursor) ||
          (path.isNotEmpty && row.listId != path.first.listId)) {
        return null;
      }
      path.add(row);
      cursor = row.parentTaskId;
    }
    return path;
  }

  ChecklistLanding destination(
    ChecklistAim aim, {
    int? rowId,
    int? groupId,
    bool acrossGroup = false,
    double y = 0,
    double left = 0,
    double right = 0,
  }) {
    const reject = ChecklistLanding.changed;
    if (aim == ChecklistAim.none || corrupt) return reject;
    if (roots.any((t) => t.listId != roots.first.listId)) {
      return ChecklistLanding.differentList;
    }
    final row = all[rowId];
    if (row != null && row.listId != roots.first.listId) {
      return ChecklistLanding.differentList;
    }
    int? parent, before, after;
    String label = '';
    switch (aim) {
      case ChecklistAim.none:
        return reject;
      case ChecklistAim.group:
        final group = groups[groupId];
        if (group == null || group.listId != roots.first.listId) return reject;
        if (!acrossGroup && roots.any((t) => t.parentTaskId != null)) {
          return const ChecklistLanding('先升为独立，或在详情移动', blocked: true);
        }
        if (sourceGroups.length == 1 && sourceGroups.contains(group.id)) {
          return const ChecklistLanding('已在这个分组');
        }
        label = '移到「${group.name}」末尾';
      case ChecklistAim.root:
        if (sourceGroups.length != 1) {
          return const ChecklistLanding('请先选择同组任务', blocked: true);
        }
        if (roots.every((r) => r.parentTaskId == null)) {
          return const ChecklistLanding('已经是独立任务');
        }
        // 横向移出时跟在原枝之后。键盘的独立操作仍按原规则追加。
        if (rowId != null) {
          final anchor = lineage(rowId)?.lastOrNull;
          if (anchor == null || movingTree.contains(anchor.id)) return reject;
          after = anchor.id;
        }
        label = '第 1 层 · 独立任务';
      case ChecklistAim.up:
        final path = lineage(roots.first.id);
        if (path == null) return reject;
        if (path.length < 2) return const ChecklistLanding('已经是独立任务');
        if (roots.any((t) => t.parentTaskId != roots.first.parentTaskId)) {
          return const ChecklistLanding('请先选择同一上级的任务', blocked: true);
        }
        parent = path[1].parentTaskId;
        after = path[1].id;
        label = parent == null
            ? '第 1 层 · 独立任务'
            : '第 ${path.length - 1} 层 · 上级 ${name(path[2])}';
      case ChecklistAim.inside:
      case ChecklistAim.before:
      case ChecklistAim.after:
        if (row == null) return reject;
        final path = lineage(row.id);
        if (path == null) return reject;
        if (path.any((v) => movingTree.contains(v.id))) {
          return selection.contains(row.id)
              ? ChecklistLanding.original
              : const ChecklistLanding('不能放进自己的下级', blocked: true);
        }
        if (acrossGroup) {
          if (groupId == null ||
              groups[groupId]?.listId != roots.first.listId ||
              path.last.listGroupId != groupId) {
            return reject;
          }
        } else if (sourceGroups.length != 1 ||
            !sourceGroups.contains(path.last.listGroupId)) {
          return const ChecklistLanding('换组请拖到上方分组名', blocked: true);
        }
        if (aim == ChecklistAim.inside) {
          parent = row.id;
          final kids =
              (children[parent] ?? const <Task>[])
                  .where((v) => !movingTree.contains(v.id))
                  .toList()
                ..sort(TaskOrganization.compareSiblings);
          after = kids.lastOrNull?.id;
          label = '第 ${path.length + 1} 层 · 放进${name(row)}';
        } else {
          parent = row.parentTaskId;
          if (aim == ChecklistAim.before) {
            before = row.id;
          } else {
            after = row.id;
          }
          if (acrossGroup) {
            final siblings =
                (children[parent] ?? const <Task>[])
                    .where(
                      (task) =>
                          !movingTree.contains(task.id) &&
                          task.listId == row.listId &&
                          (parent != null || task.listGroupId == groupId),
                    )
                    .toList()
                  ..sort(TaskOrganization.compareSiblings);
            final index = siblings.indexWhere((task) => task.id == row.id);
            if (index < 0) return reject;
            if (before != null && index > 0) after = siblings[index - 1].id;
            if (before == null && index + 1 < siblings.length) {
              before = siblings[index + 1].id;
            }
          }
          if (parent == null &&
              roots.any((t) => buckets[t.id] != buckets[row.id])) {
            // Different date sections cannot share a display position. An
            // explicit child drop is still possible, without rescheduling.
            if (height + 1 <= TaskGraphLimits.standard.maxDepth) {
              return ChecklistLanding(
                '日期不同，不能并排 · 放进不改期',
                rowId: row.id,
                blocked: true,
              );
            }
            return const ChecklistLanding('日期不同，不能排在这里', blocked: true);
          }
          final relation = parent == null ? '独立' : '上级 ${name(path[1])}';
          final direction = aim == ChecklistAim.before ? '排前' : '排后';
          if (acrossGroup) {
            final words = aim == ChecklistAim.before ? '之前' : '之后';
            label = '放在「${name(row)}」$words\n$relation · 第 ${path.length} 层';
          } else {
            label = relation.runes.length > 7
                ? '第 ${path.length} 层 · $direction · $relation'
                : '第 ${path.length} 层 · $relation · $direction';
          }
        }
    }
    final depth = parent == null ? 0 : lineage(parent)?.length;
    if (depth == null) return reject;
    if (depth + height > TaskGraphLimits.standard.maxDepth) {
      return const ChecklistLanding('连同下级会超过 9 层', blocked: true);
    }
    // 子项平时跟随主事项，独立后回到自己的日期区段。原枝之后只决定
    // 手动顺序，不能把该位置画成另一个日期区段中的实际落点。
    final byDate =
        (aim == ChecklistAim.up || aim == ChecklistAim.root) &&
        parent == null &&
        after != null &&
        roots.any((task) => buckets[task.id] != buckets[after]);
    if (byDate) label = '主事项 · 按日期排序';
    final t = TaskDropTarget(
      parentTaskId: parent,
      insertIndex: -1,
      beforeSiblingId: before,
      afterSiblingId: after,
      depth: depth,
      indicatorY: y,
      indicatorLeftX: left + ChecklistMetrics.inset + rowInset(depth),
      indicatorRightX: right,
      depthLabel: label,
    );
    return ChecklistLanding(
      label,
      aim: aim,
      target: t,
      byDate: byDate,
      rowId: rowId,
      groupId: groupId,
    );
  }

  /// 横向量始终相对于本次按下的位置。停靠只认当前行，抬指再用同一规则复核。
  ChecklistLanding atRow(
    List<TaskRowGeometry> rows,
    Offset point,
    Rect viewport, {
    double horizontal = 0,
    int? dockedRow,
  }) {
    if (!viewport.contains(point)) return ChecklistLanding.cancel;
    final index = rows.indexWhere((r) => r.rect.contains(point));
    if (index < 0) return ChecklistLanding.cancel;
    final hit = rows[index];
    final inBody = ChecklistGeometry.inBody(hit.rect, point);
    final right = horizontal >= ChecklistGeometry.indentGesture;
    final left = horizontal <= -ChecklistGeometry.indentGesture;
    final toRoot = horizontal <= -ChecklistGeometry.rootGesture;
    final own = selection.contains(hit.taskId);
    if (!own && movingTree.contains(hit.taskId)) {
      return const ChecklistLanding('不能放进自己的下级', blocked: true);
    }

    var anchor = index;
    ChecklistAim aim;
    if (own) {
      if (!inBody || !roots.any((r) => r.id == hit.taskId)) {
        return ChecklistLanding.original;
      }
      if (left) {
        aim = toRoot ? ChecklistAim.root : ChecklistAim.up;
        final path = lineage(hit.taskId);
        if (path == null) return ChecklistLanding.changed;
        if (path.length < 2) return ChecklistLanding.original;
        final ancestor = toRoot ? path.last : path[1];
        anchor = rows.indexWhere((row) => row.taskId == ancestor.id);
        // 可能已滚过父行。用当前可见的后代找整支的末尾。
        if (anchor < 0) anchor = index;
      } else if (right) {
        // 在原行右移只可缩进到上一个可见的同级项，跳过它的整支。
        anchor = rows.lastIndexWhere(
          (r) =>
              r.depth == hit.depth &&
              r.parentTaskId == hit.parentTaskId &&
              !movingTree.contains(r.taskId),
          index - 1,
        );
        if (anchor < 0) return ChecklistLanding.original;
        if (hit.parentTaskId == null &&
            buckets[hit.taskId] != buckets[rows[anchor].taskId]) {
          return ChecklistLanding.original;
        }
        aim = ChecklistAim.inside;
      } else {
        return ChecklistLanding.original;
      }
    } else if (inBody && !left && (right || dockedRow == hit.taskId)) {
      aim = ChecklistAim.inside;
    } else {
      aim = point.dy < hit.rect.center.dy
          ? ChecklistAim.before
          : ChecklistAim.after;
      // 在另一支的间隙左移，按该支的实际祖先确定新的同级参照。
      if (left && hit.parentTaskId != null) {
        final path = lineage(hit.taskId);
        if (path == null || path.length < 2) return ChecklistLanding.changed;
        final ancestor = toRoot ? path.last : path[1];
        anchor = rows.indexWhere((row) => row.taskId == ancestor.id);
        if (anchor < 0) return ChecklistLanding.cancel;
      }
    }

    final row = rows[anchor];
    final lifting = aim == ChecklistAim.up || aim == ChecklistAim.root;
    var y = row.rect.top;
    if (aim != ChecklistAim.before) {
      y = row.rect.bottom;
      final level = lifting && anchor == index
          ? (toRoot ? 0 : hit.depth - 1).clamp(0, hit.depth)
          : row.depth;
      for (var i = anchor + 1; i < rows.length && rows[i].depth > level; i++) {
        y = rows[i].rect.bottom;
      }
    }
    final result = destination(
      aim,
      rowId: lifting ? hit.taskId : row.taskId,
      y: y,
      left: row.rect.left,
      right: row.rect.right,
    );
    if (!result.byDate && (y < viewport.top - 1 || y > viewport.bottom + 1)) {
      return const ChecklistLanding('请滚到这段任务的边界', blocked: true);
    }
    return result;
  }
}
