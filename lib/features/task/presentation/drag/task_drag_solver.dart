// 清单视图拖拽落点纯几何求解器。
//
// 页面在拖拽开始时采集可见行的几何元信息（TaskRowGeometry），拖拽过程中把
// 指针位置交给 [TaskDragSolver.resolve] 求落点（TaskDropTarget）。求解器
// 只依赖几何与 id/depth/parentTaskId，不触库不触 UI，全部规则可单测。
//
// 术语约定：
// - 可参与行：可见顺序（前序展平 + 折叠过滤）里除「被拖动行及其后代」
//   以外的行。被拖动的行不作为落点参照，否则会算出「拖到自己下面」。
// - 插入位置：可参与行序列中的一个缝隙（第 k 个缝隙 = 第 k-1 行之后、
//   第 k 行之前，k 从 0 起）。
// - insertIndex：目标父级下、插入缝隙之前的同级行数（0 起）。
import 'dart:ui' show Offset, Rect;

/// 一个可见行的几何元信息（由页面在拖拽开始时采集）。
class TaskRowGeometry {
  /// 任务 id。
  final int taskId;

  /// 层级（0 = 根）。
  final int depth;

  /// 父任务 id（null = 根）。
  final int? parentTaskId;

  /// 该行在屏幕坐标里的矩形（只用到 top/bottom；left 用于算缩进梯度）。
  final Rect rect;

  const TaskRowGeometry({
    required this.taskId,
    required this.depth,
    required this.parentTaskId,
    required this.rect,
  });
}

/// 拖拽落点。
class TaskDropTarget {
  /// 松手后该任务的父任务（null = 成为根）。
  final int? parentTaskId;

  /// 在目标父级下的插入序号（0 起）。
  final int insertIndex;
  /// 跨窗口重排靠真实同级任务标识，不把屏幕下标当数据库下标。
  final int? beforeSiblingId;
  final int? afterSiblingId;

  /// 指示器应画在第几层（0 起），用于圆点水平位置与线段缩进。
  final int depth;

  /// 指示器纵坐标（屏幕 y，线段中心）。
  final double indicatorY;

  /// 指示器左端 x（屏幕 x），
  /// = 卡片内容左缘 + depth*16 + 7 - 5（圆点半径 5，圆心对齐层级线）。
  final double indicatorLeftX;

  /// 指示器右端 x（屏幕 x），= 卡片内容右缘。
  final double indicatorRightX;

  /// 层级的中文文案（「根任务」/「1 级子任务」/「2 级子任务」…）。
  ///
  /// 拖拽浮层第二行与插入线左端小标签都直接显示它：拖拽时手指盖住了
  /// 缩进，用户只能靠这行字确认「松手会落到第几层」。
  final String depthLabel;

  const TaskDropTarget({
    required this.parentTaskId,
    required this.insertIndex,
    this.beforeSiblingId,
    this.afterSiblingId,
    required this.depth,
    required this.indicatorY,
    required this.indicatorLeftX,
    required this.indicatorRightX,
    required this.depthLabel,
  });

  /// 由层级推导文案：0 是根任务，n 是 n 级子任务。
  static String labelForDepth(int depth) =>
      depth <= 0 ? '根任务' : '$depth 级子任务';

  @override
  String toString() =>
      'TaskDropTarget(parent=$parentTaskId, index=$insertIndex, '
      'depth=$depth, label=$depthLabel, y=$indicatorY, '
      'left=$indicatorLeftX, right=$indicatorRightX)';
}

class TaskDragSolver {
  TaskDragSolver._();

  /// 每层缩进格宽，与 `HierarchyGeometry.indentPerDepth` 保持一致
  /// （不直接 import 组件层，保持本模块纯几何）。
  static const double indentPerDepth = 16.0;

  /// 勾选圈中心相对卡片内容左缘的偏移（圈心对齐层级线；行左缘还要再
  /// 加卡片内边距 12，本求解器只消费内容左缘）。
  static const double _circleCenterInset = 7.0;

  /// 圆点半径（指示器左端 = 圆心 x - 半径，让圆心落在层级线上）。
  static const double _dotRadius = 5.0;

  /// 求解落点。
  ///
  /// - [rows] 必须是**可见顺序**（前序展平 + 折叠过滤后）。
  /// - [pointer] 当前指针位置。
  /// - [draggedIds] 被拖动的任务 id 集合（可能多选）。
  /// - [contentLeft]/[contentRight] 卡片内容的左右边界（屏幕 x）。
  /// - [depthDelta] 相对基准层级的增量（正数更深、负数更浅），由
  ///   控制器的横向跳变节拍给出，本求解器只负责 clamp 到结构允许范围。
  ///
  /// 层级**不再**由指针的绝对横坐标决定。绝对位置模型下，四个层级判定
  /// 带只能全挤在屏幕左缘几十像素内（基准层级越浅，判定带越靠左），
  /// 手指要精确落到某条带上才切得动，想变成根任务几乎要把手指挪出屏幕。
  /// 现在纵向位置只决定「插到哪一行之后」（即基准层级），横向只贡献
  /// 相对增量，判定与手指离屏幕左缘多远无关。
  ///
  /// 返回 null 表示没有有效落点（例如排除后没有可参与行）。
  static TaskDropTarget? resolve({
    required List<TaskRowGeometry> rows,
    required Offset pointer,
    required Set<int> draggedIds,
    required double contentLeft,
    required double contentRight,
    int depthDelta = 0,
  }) {
    // 1. 排除集 = 被拖动行 ∪ 它们的后代（沿 parentTaskId 在 rows 内上溯
    //    判定：某行的祖先链命中任一被拖 id，即为后代）。
    final byId = {for (final r in rows) r.taskId: r};
    final excluded = Set<int>.of(draggedIds);
    for (final r in rows) {
      if (excluded.contains(r.taskId)) continue;
      int? cursor = r.parentTaskId;
      final seen = <int>{};
      var hit = false;
      while (cursor != null && seen.add(cursor)) {
        if (draggedIds.contains(cursor)) {
          hit = true;
          break;
        }
        cursor = byId[cursor]?.parentTaskId;
      }
      if (hit) excluded.add(r.taskId);
    }
    final participating =
        rows.where((r) => !excluded.contains(r.taskId)).toList();
    // 2. 排除后为空：没有可参照行，无有效落点。
    if (participating.isEmpty) return null;

    // 3. 参照行：dy 命中 [top, bottom) 的行按上半/下半分区；命中所有行
    //    之上取第一行之前、之下取最后一行之后；命中被排除行留下的空隙
    //    （dy 落在某可参与行 bottom 之后、下一可参与行 top 之前）按
    //    「该行之后」处理。
    final dy = pointer.dy;
    int refIdx;
    var after = false;
    if (dy < participating.first.rect.top) {
      refIdx = 0;
    } else if (dy >= participating.last.rect.bottom) {
      refIdx = participating.length - 1;
      after = true;
    } else {
      refIdx = participating.lastIndexWhere((r) => r.rect.top <= dy);
      if (refIdx < 0) {
        refIdx = 0;
      } else if (dy >= participating[refIdx].rect.bottom) {
        after = true;
      } else {
        final band = participating[refIdx].rect;
        after = dy >= (band.top + band.bottom) / 2;
      }
    }
    final insertPos = refIdx + (after ? 1 : 0);

    // 4. 层级判定：基准 = 参照行 depth，加相对增量，再用 maxAllowed 硬约束。
    final baseDepth = participating[refIdx].depth;
    // maxAllowed = 插入缝隙上一行（可参与行序列里 insertPos-1 处）的
    // depth + 1；缝隙为 0（列表最前）时只能是 0。插入到某行「之后」时
    // 上一行即该行本身，故上限天然是 参照行.depth + 1。
    final maxAllowed =
        insertPos == 0 ? 0 : participating[insertPos - 1].depth + 1;
    // clamp 下限 0（不能比根更浅）；上限 maxAllowed（不能比现有结构允许
    // 的更深：只有根任务时最深一级，有二级时最深三级）。
    final depth = (baseDepth + depthDelta).clamp(0, maxAllowed).toInt();

    // 5. parentTaskId 推导：depth == 0 即根；depth > 0 从插入缝隙向上找
    //    最近的 depth == depth-1 行。理论上 maxAllowed 已保证找得到，
    //    找不到就降一级重找，兜底到 0（成为根）。
    int? parentTaskId;
    var resolvedDepth = depth;
    while (resolvedDepth > 0) {
      int? found;
      for (var k = insertPos - 1; k >= 0; k--) {
        if (participating[k].depth == resolvedDepth - 1) {
          found = participating[k].taskId;
          break;
        }
      }
      if (found != null) {
        parentTaskId = found;
        break;
      }
      resolvedDepth--;
    }

    // 6. insertIndex：目标父级下、插入缝隙之前的同级行数
    //    （只数 parentTaskId == 该父 且 depth == 该 depth 的行）。
    var insertIndex = 0;
    int? beforeSiblingId;
    int? afterSiblingId;
    for (var k = 0; k < participating.length; k++) {
      final r = participating[k];
      if (r.depth != resolvedDepth || r.parentTaskId != parentTaskId) continue;
      if (k < insertPos) {
        insertIndex++;
        afterSiblingId = r.taskId;
      } else {
        beforeSiblingId = r.taskId;
        break;
      }
    }

    // 7. 指示器几何：缝隙在最前取第一行 top、最后取最后一行 bottom；
    //    「某行之后」取该行 bottom（该行有未折叠子任务时即视觉上落在它
    //    与第一个子任务之间）；「某行之前」取该行 top。圆点与线段同一
    //    纵坐标居中。
    final double indicatorY;
    if (insertPos == 0) {
      indicatorY = participating.first.rect.top;
    } else if (insertPos >= participating.length) {
      indicatorY = participating.last.rect.bottom;
    } else if (after) {
      indicatorY = participating[insertPos - 1].rect.bottom;
    } else {
      indicatorY = participating[insertPos].rect.top;
    }
    final indicatorLeftX =
        contentLeft + resolvedDepth * indentPerDepth + _circleCenterInset -
            _dotRadius;

    return TaskDropTarget(
      parentTaskId: parentTaskId,
      insertIndex: insertIndex,
      beforeSiblingId: beforeSiblingId,
      afterSiblingId: afterSiblingId,
      depth: resolvedDepth,
      indicatorY: indicatorY,
      indicatorLeftX: indicatorLeftX,
      indicatorRightX: contentRight,
      depthLabel: TaskDropTarget.labelForDepth(resolvedDepth),
    );
  }
}
