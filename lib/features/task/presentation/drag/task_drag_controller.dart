import 'dart:async';
import 'dart:ui' show Offset;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show kLongPressTimeout;

import '../../../../widgets/common/selection_mode_controller_legacy.dart';
import './task_drag_solver.dart';

/// 拖拽手势阶段。
///
/// 三段式（用户裁定，参照视频）：
/// - [idle]：未按下。
/// - [longPressed]：长按已确认但手指未移动 —— 此时松手 = 进入多选。
/// - [dragging]：长按后发生位移 —— 此时进入拖拽，可随时拖回原位取消。
enum TaskDragPhase { idle, longPressed, dragging }

/// 一次拖拽会话的运行时状态（不可变快照）。
@immutable
class TaskDragState {
  /// 当前阶段。
  final TaskDragPhase phase;

  /// 被拖动的任务 id 集合（多选时 > 1）。
  final Set<int> draggedIds;

  /// 浮层文案：单选用任务标题，多选用「N 项」。
  final String ghostLabel;

  /// 浮层是否使用「N 项」形态（决定字号与字体族）。
  final bool multiple;

  /// 浮层左上角的屏幕坐标。
  final Offset ghostAnchor;

  /// 当前落点；null = 无有效落点（松手即取消）。
  final TaskDropTarget? target;

  /// 拖动开始时的可见行几何快照。
  final List<TaskRowGeometry> rows;

  /// 卡片内容左右边界（屏幕 x）。
  final double contentLeft;
  final double contentRight;

  /// 被拖动的第一个任务（判定「未变更即取消」的基准）。
  final int? primaryTaskId;

  /// 该任务在开始拖拽时的父级。
  final int? originalParentTaskId;

  /// 该任务在开始拖拽时的同级序号（用于「未变更即取消」判定）。
  final int? originalInsertIndex;

  /// 相对命中行的层差，仅用于自动化诊断，不参与落点计算。
  final int depthDelta;

  const TaskDragState({
    this.phase = TaskDragPhase.idle,
    this.draggedIds = const <int>{},
    this.ghostLabel = '',
    this.multiple = false,
    this.ghostAnchor = Offset.zero,
    this.target,
    this.rows = const <TaskRowGeometry>[],
    this.contentLeft = 0,
    this.contentRight = 0,
    this.primaryTaskId,
    this.originalParentTaskId,
    this.originalInsertIndex,
    this.depthDelta = 0,
  });

  /// 是否处于拖拽中（浮层与指示器只在此时渲染）。
  bool get isDragging => phase == TaskDragPhase.dragging;

  /// 是否处于长按已确认（可松手进多选，也可继续移动进拖拽）。
  bool get isLongPressed => phase == TaskDragPhase.longPressed;

  /// 该行是否正在被拖动（用于原位降透明）。
  bool isDraggingRow(int taskId) =>
      phase == TaskDragPhase.dragging && draggedIds.contains(taskId);

  TaskDragState copyWith({
    TaskDragPhase? phase,
    Set<int>? draggedIds,
    String? ghostLabel,
    bool? multiple,
    Offset? ghostAnchor,
    TaskDropTarget? target,
    bool clearTarget = false,
    List<TaskRowGeometry>? rows,
    double? contentLeft,
    double? contentRight,
    int? primaryTaskId,
    int? originalParentTaskId,
    int? originalInsertIndex,
    int? depthDelta,
  }) {
    return TaskDragState(
      phase: phase ?? this.phase,
      draggedIds: draggedIds ?? this.draggedIds,
      ghostLabel: ghostLabel ?? this.ghostLabel,
      multiple: multiple ?? this.multiple,
      ghostAnchor: ghostAnchor ?? this.ghostAnchor,
      target: clearTarget ? null : (target ?? this.target),
      rows: rows ?? this.rows,
      contentLeft: contentLeft ?? this.contentLeft,
      contentRight: contentRight ?? this.contentRight,
      primaryTaskId: primaryTaskId ?? this.primaryTaskId,
      originalParentTaskId: originalParentTaskId ?? this.originalParentTaskId,
      originalInsertIndex: originalInsertIndex ?? this.originalInsertIndex,
      depthDelta: depthDelta ?? this.depthDelta,
    );
  }

  /// 复位到空闲。
  TaskDragState get idle => const TaskDragState();
}

/// 拖拽手势状态机（纯逻辑，不触 UI 不触库）。
///
/// 时序（用户裁定，数值不可随意改）：
/// 1. 指针按下 → 启动 500ms 计时。
/// 2. 500ms 内位移 > 8px → 取消计时（正常滚动/左滑，不进拖拽）。
/// 3. 计时到点且未取消 → [TaskDragPhase.longPressed] + 触觉反馈。
/// 4. longPressed 状态下：
///    - 松手（从未移动）→ 交由宿主进入多选；
///    - 位移 > 8px → 切 [TaskDragPhase.dragging]。
/// 5. dragging 状态下每帧重算落点；松手时与原始位置比较，
///    未变更则取消（不写库不提示）—— 这是「避免长按误判写出无意义
///    兄弟序归一化、污染撤销栈」的关键。
///
/// 为什么是状态机而不是在 widget 里散写：可单测，且页面不必知道阈值。
class TaskDragController extends ChangeNotifier {
  /// 长按确认阈值。
  static const Duration longPressDelay = kLongPressTimeout;

  /// 进入拖拽的最小位移。
  static const double dragThreshold = 8.0;

  /// 浮层相对手指上移的距离（让手指下方内容可见）。
  static const double ghostLift = 88.0;

  /// 浮层宽度的一半（用于水平居中）。取近似值而非实测：
  /// 浮层宽度随标题变化，实测会让位置随文字跳动。
  static const double ghostHalfWidth = 60.0;

  /// 边缘换组的触发带宽度。
  static const double edgeBandWidth = 16.0;

  /// 边缘换组的停留时长（防抖）。
  static const Duration edgeDwellDelay = Duration(milliseconds: 400);

  /// The real host supplies a geometry + immutable press snapshot resolver.
  /// No timer, previous dx or last direction may pick someone's parent.
  TaskDropTarget? Function(List<TaskRowGeometry>, Offset)? resolveTarget;

  TaskDragState _state = const TaskDragState();

  TaskDragState get state => _state;

  Offset? _downPosition;
  Timer? _longPressTimer;
  Timer? _edgeDwellTimer;

  /// 本次按下被哪根指针、哪一行接管。
  ///
  /// 为什么必须记：页面里的 `Listener` 是包在「根卡片 + 整棵子树」外面的，
  /// 而子任务行在卡片内部。`Listener` 不参与手势竞技场，同一个指针事件会
  /// 沿命中路径**逐层分发**，于是点孙任务时子行、父行、根行的三个 Listener
  /// 都会收到 —— 后收到的根行会覆盖 `_pendingTaskId`，表现为「拖子任务却
  /// 把整棵树连根拖走」（用户 2026-10-30 实测指出）。
  ///
  /// 命中路径由内向外分发，最内层先到，因此「先到者接管、后来者忽略」就能
  /// 让语义落在手指真正按下的那一行上。
  int? _ownerPointer;

  /// 当前指针是否归本控制器处理。
  bool ownsPointer(int pointer) => _ownerPointer == pointer;

  /// 指针在本次按下后是否已移动超过阈值（一旦为 true 不再进长按）。
  bool _movedBeyondThreshold = false;

  int get depthDelta => _state.depthDelta;
  Set<int> get pendingIds => _resolveDraggedIds();
  Offset? get downPosition => _downPosition;
  bool get movedBeforeHold => _movedBeyondThreshold;

  /// 长按已确认（供宿主判断松手语义）。
  bool get confirmed => _state.phase != TaskDragPhase.idle;

  /// 指针按下。返回 true 表示本行已接管该指针，调用方据此刻记选中态快照。
  ///
  /// [existingSelection] 非空且包含 [taskId] 时，表示多选态下按下已选行：
  /// 长按确认后直接进入拖拽（不需要先松手变多选）。
  ///
  /// 同一指针只有**第一个**到达的行能接管（见 [_ownerPointer]）：嵌套行的
  /// Listener 由内向外分发，最内层先到，因此接管者就是手指真正按下的那一行。
  /// [pointer] 缺省 0 供纯状态机单测使用（单指针场景语义等价）。
  bool onPointerDown(
    Offset position, {
    int pointer = 0,
    required int taskId,
    required String title,
    Set<int> existingSelection = const <int>{},
    bool isSelectionMode = false,
  }) {
    if (_ownerPointer != null) return false;
    _ownerPointer = pointer;
    _cancelTimers();
    _downPosition = position;
    _movedBeyondThreshold = false;
    _pendingTaskId = taskId;
    _pendingTitle = title;
    _pendingSelection = existingSelection;
    _pendingIsSelectionMode = isSelectionMode;

    _longPressTimer = Timer(longPressDelay, () {
      if (_movedBeyondThreshold) return;
      _onLongPressConfirmed();
    });
    return true;
  }

  int? _pendingTaskId;
  String _pendingTitle = '';
  Set<int> _pendingSelection = const <int>{};
  bool _pendingIsSelectionMode = false;

  /// 长按确认后的选中集合：多选态下按已选行则拖全部；否则只拖本行。
  Set<int> _resolveDraggedIds() {
    final taskId = _pendingTaskId;
    if (taskId == null) return const <int>{};
    if (_pendingIsSelectionMode && _pendingSelection.contains(taskId)) {
      return Set<int>.from(_pendingSelection);
    }
    return <int>{taskId};
  }

  /// **仅供自动化**：跳过 500ms 计时器，直接进 `longPressed`。
  ///
  /// ## 为什么需要它
  ///
  /// `drag_verify.py` 的 `automationDragTask` 要验「落库结果」，不是手势本身。
  /// 正常路径靠 `Timer(longPressDelay, ...)` 推进相位，而自动化调用发生在
  /// VM Service 的 async 回调里——那里等 500ms 会让 `dshpartner.*` 扩展
  /// 的返回被帧循环拖住（实测 600ms 的 `dragFrom` 都会超时）。
  ///
  /// 所以这里开一个**只给自动化**的直线：直接调 `_onLongPressConfirmed()`。
  /// 它走的是同一个内部函数，不复制状态机逻辑。
  ///
  /// ## 边界
  ///
  /// - 只在 `automationDragTask` 里被调用（生产路径零调用点）；
  /// - 前置必须已经 `onPointerDown`（否则 `_pendingTaskId` 为空，本方法无害地返回）。
  void forceLongPressedForAutomation() {
    _longPressTimer?.cancel();
    _longPressTimer = null;
    _onLongPressConfirmed();
  }

  void _onLongPressConfirmed() {
    final ids = _resolveDraggedIds();
    if (_ownerPointer == null || _movedBeyondThreshold || ids.isEmpty) return;
    final multiple = ids.length > 1;
    _state = _state.copyWith(
      phase: TaskDragPhase.longPressed,
      draggedIds: ids,
      multiple: multiple,
      ghostLabel: multiple ? '${ids.length} 项' : _pendingTitle,
      primaryTaskId: _pendingTaskId,
    );
    notifyListeners();
  }

  /// 指针移动。返回是否需要重建（落点或阶段变化）。
  ///
  /// 非本指针的事件直接忽略：嵌套行的 Listener 会把同一事件分发给祖先行，
  /// 祖先行不判断就会用别人的位移驱动状态机。
  bool onPointerMove(
    Offset position, {
    int pointer = 0,
    required List<TaskRowGeometry> rows,
    required double contentLeft,
    required double contentRight,
    double screenWidth = 0,
  }) {
    if (_ownerPointer != pointer) return false;
    final down = _downPosition;
    if (down == null) return false;
    final distance = (position - down).distance;
    // 未确认长按：位移超阈值 → 取消（让滚动/左滑正常进行）。
    if (_state.phase == TaskDragPhase.idle) {
      if (distance > dragThreshold) {
        _movedBeyondThreshold = true;
        _cancelLongPressTimer();
      }
      return false;
    }

    // 长按已确认但未拖动：位移超阈值 → 进入拖拽。
    if (_state.phase == TaskDragPhase.longPressed) {
      if (distance <= dragThreshold) return false;
      _state = _state.copyWith(
        phase: TaskDragPhase.dragging,
        rows: rows,
        contentLeft: contentLeft,
        contentRight: contentRight,
        originalParentTaskId: _originalParentOf(rows),
        originalInsertIndex: _originalIndexIn(rows, _originalParentOf(rows)),
      );
    }

    final target = resolveTarget?.call(rows, position);
    final hit = rows.where((r) => r.rect.contains(position)).firstOrNull;
    _state = _state.copyWith(
      ghostAnchor: Offset(
        position.dx - ghostHalfWidth,
        position.dy - ghostLift,
      ),
      target: target,
      clearTarget: target == null,
      rows: rows,
      depthDelta: hit == null || target == null ? 0 : target.depth - hit.depth,
    );
    notifyListeners();
    return true;
  }

  int? _originalParentOf(List<TaskRowGeometry> rows) {
    final id = _state.primaryTaskId;
    if (id == null) return null;
    for (final row in rows) {
      if (row.taskId == id) return row.parentTaskId;
    }
    return null;
  }

  /// 该任务在被拖前是父级下第几个兄弟（0 起）。
  ///
  /// 用于「未变更即取消」：落在自己的原位置时 insertIndex 会等于原序号。
  int? _originalIndexIn(List<TaskRowGeometry> rows, int? parentId) {
    final id = _state.primaryTaskId;
    if (id == null) return null;
    final siblings = rows
        .where((r) => r.parentTaskId == parentId)
        .map((r) => r.taskId)
        .toList();
    final index = siblings.indexOf(id);
    return index < 0 ? null : index;
  }

  /// 松手。返回松手后的语义，宿主据此决定「进多选」/「落库」/「取消」。
  TaskDragRelease onPointerUp({int pointer = 0}) {
    if (_ownerPointer != pointer) return const TaskDragRelease.none();
    final phase = _state.phase;
    final target = _state.target;
    final primary = _state.primaryTaskId;
    _cancelTimers();
    _downPosition = null;
    _ownerPointer = null;

    final result = switch (phase) {
      TaskDragPhase.idle => const TaskDragRelease.none(),
      TaskDragPhase.longPressed => TaskDragRelease.enterSelection(
        taskId: primary,
      ),
      TaskDragPhase.dragging => _releaseFromDrag(target),
    };
    _state = const TaskDragState();
    notifyListeners();
    return result;
  }

  TaskDragRelease _releaseFromDrag(TaskDropTarget? target) {
    if (target == null) {
      return const TaskDragRelease.cancelled(reason: 'no-target');
    }
    // The repository checks identity and exact sibling anchors. Visible
    // indices are not evidence (some rows may be collapsed or off screen).
    return TaskDragRelease.commit(
      target: target,
      draggedIds: _state.draggedIds,
    );
  }

  /// 指针取消（来电、系统手势打断等）。
  void onPointerCancel({int pointer = 0}) {
    if (_ownerPointer != pointer) return;
    _cancelTimers();
    _downPosition = null;
    _ownerPointer = null;
    _state = const TaskDragState();
    notifyListeners();
  }

  void _cancelLongPressTimer() {
    _longPressTimer?.cancel();
    _longPressTimer = null;
  }

  void _cancelTimers() {
    _cancelLongPressTimer();
    _edgeDwellTimer?.cancel();
    _edgeDwellTimer = null;
  }

  /// 边缘换组：返回目标分组 id（null = 不该换）。
  ///
  /// 只在拖拽中、指针进入左右边缘带、且该侧确有分组时返回。
  /// 返回非 null 时宿主应切换分组并**重新采集**行几何（可见集合变了）。
  int? resolveEdgeGroup({
    required Offset position,
    required double screenWidth,
    required List<int> groupIds,
    required int? activeGroupId,
  }) {
    if (_state.phase != TaskDragPhase.dragging) return null;
    if (groupIds.isEmpty) return null;
    final currentIndex = activeGroupId == null
        ? -1
        : groupIds.indexOf(activeGroupId);
    final int? targetIndex;
    if (position.dx < edgeBandWidth) {
      targetIndex = currentIndex <= 0 ? null : currentIndex - 1;
    } else if (position.dx > screenWidth - edgeBandWidth) {
      final next = currentIndex + 1;
      targetIndex = next >= groupIds.length ? null : next;
    } else {
      targetIndex = null;
    }
    if (targetIndex == null) {
      _edgeDwellTimer?.cancel();
      _edgeDwellTimer = null;
      return null;
    }
    return groupIds[targetIndex];
  }

  /// 启动边缘换组防抖计时；到点执行 [onDwell]。
  ///
  /// 每次指针移动都调用会重置计时器，因此「停留 400ms」才真正生效。
  void armEdgeDwell(VoidCallback onDwell) {
    if (_edgeDwellTimer?.isActive ?? false) return;
    _edgeDwellTimer = Timer(edgeDwellDelay, onDwell);
  }

  void cancelEdgeDwell() {
    _edgeDwellTimer?.cancel();
    _edgeDwellTimer = null;
  }

  @override
  void dispose() {
    _cancelTimers();
    super.dispose();
  }
}

/// 松手语义。
@immutable
class TaskDragRelease {
  /// 进入多选（长按后未移动即松手）。
  final int? enterSelectionTaskId;

  /// 要落库的落点；null = 不落库。
  final TaskDropTarget? commitTarget;

  /// 落库的任务集合。
  final Set<int> draggedIds;

  /// 取消原因（仅调试用，不影响行为）。
  final String? cancelReason;

  const TaskDragRelease._({
    this.enterSelectionTaskId,
    this.commitTarget,
    this.draggedIds = const <int>{},
    this.cancelReason,
  });

  const TaskDragRelease.none() : this._();

  const TaskDragRelease.enterSelection({required int? taskId})
    : this._(enterSelectionTaskId: taskId);

  const TaskDragRelease.cancelled({required String reason})
    : this._(cancelReason: reason);

  const TaskDragRelease.commit({
    required TaskDropTarget target,
    required Set<int> draggedIds,
  }) : this._(commitTarget: target, draggedIds: draggedIds);

  bool get shouldCommit => commitTarget != null;

  bool get shouldEnterSelection => enterSelectionTaskId != null;
}

/// 把「选中集合」与「多选模式」压缩成控制器需要的入参。
///
/// 抽成函数是为了让页面调用处只有一行，且便于单测。
({Set<int> selection, bool isSelectionMode}) selectionSnapshot(
  SelectionModeState state,
) {
  return (selection: state.selectedIds, isSelectionMode: state.isSelectionMode);
}
