/// 工作区长按拖拽状态机与「工作区总览态」编排（波次 B，方案 §五）。
///
/// 为什么独立成文件：`drawer/` 前缀是 700 行硬顶，拖拽状态机塞回抽屉会立刻顶破。
/// 这里只放三件与列表装配无关的事：纯几何（落点/落位/空槽）、480ms 长按外壳
/// （与清单拖拽同源 [TaskDragController.longPressDelay]）、以及总览态编排器
/// （冻结快照、滚动补偿、超时兜底与落位写回）。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../task/presentation/drag/task_drag_controller.dart'
    show TaskDragController;
import '../models/remote_session_models.dart';
import 'remote_drawer_family_logic.dart';
import 'remote_drawer_workspace_list.dart'
    show RemoteDrawerWorkspaceFolderHeader;

/// 长按工作区行进入总览态的阈值：与清单拖拽同一个 480ms，不是 Flutter 默认的 500ms。
const Duration kRemoteDrawerWorkspaceLongPress =
    TaskDragController.longPressDelay;

/// 长按后允许的最短位移（超过即当作正常滚动，不再进拖拽）。
const double kRemoteDrawerWorkspaceDragSlop = 8.0;

/// 测试探针：最近一次 `_viewportTop()` 的原始取样（[found] 为假表示没拿到滚动体）。
@visibleForTesting
({bool found, double top})? debugRemoteDrawerViewportTop;

/// 一次工作区拖拽的不可变快照。
///
/// [fingerY] 是当前指针的全局 y，[grabDy] 是指针按下时落在行内的 y（进态前量好，
/// 进态后不再读行 RenderBox——那一帧行高突变会让位置失真）。浮层只跟手指走。
@immutable
class RemoteDrawerWorkspaceDragSession {
  const RemoteDrawerWorkspaceDragSession({
    required this.draggedId,
    required this.orderIds,
    required this.insertIndex,
    required this.fingerY,
    required this.grabDy,
    required this.stackTop,
    required this.frozenAt,
  });

  /// 被长按抬起的工作区 id。
  final String draggedId;

  /// 可拖工作区的渲染顺序（含被拖项），落位结果由它算出。
  final List<String> orderIds;

  /// 落点槽位：在「去掉被拖项」的列表里的插入下标。
  final int insertIndex;

  /// 当前指针全局 y。
  final double fingerY;

  /// 指针按下时落在行内的 y。
  final double grabDy;

  /// 浮层宿主 Stack 的全局 y（滚动与布局变化后重新采）。
  final double stackTop;

  /// 进入总览态那一刻的时间：拖拽期间行时间文案用它，跨零点不在手指底下变字。
  final DateTime frozenAt;

  /// 浮层在宿主 Stack 内的 top。
  double get overlayTop => fingerY - grabDy - stackTop;

  RemoteDrawerWorkspaceDragSession copyWith({
    double? fingerY,
    int? insertIndex,
    double? stackTop,
  }) {
    return RemoteDrawerWorkspaceDragSession(
      draggedId: draggedId,
      orderIds: orderIds,
      insertIndex: insertIndex ?? this.insertIndex,
      fingerY: fingerY ?? this.fingerY,
      grabDy: grabDy,
      stackTop: stackTop ?? this.stackTop,
      frozenAt: frozenAt,
    );
  }
}

/// 由指针在内容坐标系里的位置算落点槽位。
///
/// 总览态里屏幕上一律是 44dp 工作区头（会话行全部不渲染），因此槽位就是
/// 「内容位移 ÷ 行高」再减掉可拖区之前的活跃置顶头数量；不依赖逐行 RenderBox，
/// 滚出视口的行也算得对。
int resolveRemoteDrawerWorkspaceInsertIndex({
  required double fingerContentY,
  required int leadingCount,
  required int draggableCount,
  double rowHeight = kRemoteDrawerRowHeightSingleLine,
}) {
  final int others = draggableCount > 0 ? draggableCount - 1 : 0;
  final int slot = (fingerContentY / rowHeight).floor();
  return (slot - leadingCount).clamp(0, others);
}

/// 落位后的顺序：把被拖项插回 `orderIds` 的第 [insertIndex] 个空位。
List<String> remoteDrawerWorkspaceDropOrder({
  required List<String> orderIds,
  required String draggedId,
  required int insertIndex,
}) {
  final List<String> others = <String>[
    for (final String id in orderIds)
      if (id != draggedId) id,
  ];
  others.insert(insertIndex.clamp(0, others.length), draggedId);
  return others;
}

/// 总览态的渲染槽位：可拖区整体按落点重排，被拖项让出一个空槽（null），
/// 其余（活跃置顶头、无归属兜底桶）原位不动——它们不参与拖拽也不作为落点。
List<RemoteDrawerWorkspaceBucket?> remoteDrawerWorkspaceSlots({
  required List<RemoteDrawerWorkspaceBucket> buckets,
  required Set<String> draggableIds,
  required String? draggedId,
  required int insertIndex,
}) {
  if (draggedId == null) {
    return List<RemoteDrawerWorkspaceBucket?>.of(buckets);
  }
  final int first = buckets.indexWhere(
    (RemoteDrawerWorkspaceBucket b) => draggableIds.contains(b.rawWorkspaceId),
  );
  if (first < 0) return List<RemoteDrawerWorkspaceBucket?>.of(buckets);
  final int last = buckets.lastIndexWhere(
    (RemoteDrawerWorkspaceBucket b) => draggableIds.contains(b.rawWorkspaceId),
  );
  final List<RemoteDrawerWorkspaceBucket?> middle =
      <RemoteDrawerWorkspaceBucket?>[];
  int seen = 0;
  for (final RemoteDrawerWorkspaceBucket b in buckets) {
    if (!draggableIds.contains(b.rawWorkspaceId)) continue;
    if (b.rawWorkspaceId == draggedId) continue;
    if (seen == insertIndex) middle.add(null);
    seen += 1;
    middle.add(b);
  }
  if (seen == insertIndex) middle.add(null);
  return <RemoteDrawerWorkspaceBucket?>[
    ...buckets.sublist(0, first),
    ...middle,
    ...buckets.sublist(last + 1),
  ];
}

/// 视图侧的拖拽接线：一个对象承载长按回调、头部 GlobalKey 与当前会话，
/// 避免给既有的 `RemoteDrawerSessionList` / `RemoteDrawerWorkspaceTreeView`
/// 各加五六个参数（那两个文件也都在行数棘轮上）。
class RemoteDrawerWorkspaceDragBinding {
  const RemoteDrawerWorkspaceDragBinding({
    required this.session,
    required this.draggableIds,
    required this.headerKeys,
    required this.onStart,
    required this.onUpdate,
    required this.onEnd,
    required this.onCancel,
  });

  /// 当前拖拽会话；null 表示还没起拖。
  final RemoteDrawerWorkspaceDragSession? session;

  /// 可拖工作区（非活跃、非兜底桶）。
  final Set<String> draggableIds;

  /// 每个工作区头一份 GlobalKey：进态/退出时的滚动补偿按 workspaceId 锚定。
  final Map<String, GlobalKey> headerKeys;

  final void Function(String workspaceId, Offset pointerDown, Offset pointerNow)
  onStart;
  final ValueChanged<Offset> onUpdate;
  final VoidCallback onEnd;
  final VoidCallback onCancel;

  bool get overview => session != null;

  /// 拖拽期间行时间文案用的时间基准；退出后回到实时。
  DateTime? get rowTimeNow => session?.frozenAt;
}

/// 工作区头的长按外壳：`Listener + Timer`（不进手势竞技场）。
///
/// 与清单拖拽同款，因此**必须**给工作区行的 `InkWell.onTap` 加守卫——松手时
/// `TapGestureRecognizer` 照样 accept，否则会既退出总览态又折叠一次。
class RemoteDrawerWorkspaceDragHandle extends StatefulWidget {
  const RemoteDrawerWorkspaceDragHandle({
    super.key,
    required this.enabled,
    required this.onStart,
    required this.onUpdate,
    required this.onEnd,
    required this.onCancel,
    required this.child,
  });

  /// 只有可拖工作区（非活跃、非兜底桶、且确实有落点）才响应长按。
  final bool enabled;
  final void Function(Offset pointerDown, Offset pointerNow) onStart;
  final ValueChanged<Offset> onUpdate;
  final VoidCallback onEnd;
  final VoidCallback onCancel;
  final Widget child;

  @override
  State<RemoteDrawerWorkspaceDragHandle> createState() =>
      _RemoteDrawerWorkspaceDragHandleState();
}

class _RemoteDrawerWorkspaceDragHandleState
    extends State<RemoteDrawerWorkspaceDragHandle> {
  Timer? _timer;
  Offset? _down;
  Offset _current = Offset.zero;
  int? _pointer;
  bool _dragging = false;

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  void _reset() {
    _timer?.cancel();
    _timer = null;
    _down = null;
    _pointer = null;
    _dragging = false;
  }

  void _handleDown(PointerDownEvent event) {
    if (!widget.enabled || _pointer != null) return;
    _pointer = event.pointer;
    // PointerEvent.position 即全局坐标（localPosition 才是接收者局部坐标）。
    _down = event.position;
    _current = event.position;
    _dragging = false;
    _timer = Timer(kRemoteDrawerWorkspaceLongPress, () {
      final Offset? down = _down;
      if (down == null) return;
      _dragging = true;
      unawaited(HapticFeedback.mediumImpact());
      widget.onStart(down, _current);
    });
  }

  void _handleMove(PointerMoveEvent event) {
    if (_pointer != event.pointer) return;
    _current = event.position;
    if (_dragging) {
      widget.onUpdate(_current);
      return;
    }
    final Offset? down = _down;
    if (down == null) return;
    if ((_current - down).distance > kRemoteDrawerWorkspaceDragSlop) {
      // 位移超过 slop 即当作正常滚动，不再等待长按。
      _reset();
    }
  }

  void _handleUp(PointerUpEvent event) {
    if (_pointer != event.pointer) return;
    final bool dragging = _dragging;
    _reset();
    if (dragging) widget.onEnd();
  }

  void _handleCancel(PointerCancelEvent event) {
    if (_pointer != event.pointer) return;
    final bool dragging = _dragging;
    _reset();
    if (dragging) widget.onCancel();
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: _handleDown,
      onPointerMove: _handleMove,
      onPointerUp: _handleUp,
      onPointerCancel: _handleCancel,
      child: widget.child,
    );
  }
}

/// 跟手浮层：只抬工作区头本身（会话行带 GlobalKey，绝不复用），
/// 由外层 Stack 压在交接弧线层之上，避免被 `Clip.hardEdge` 裁掉。
class RemoteDrawerWorkspaceDragOverlay extends StatelessWidget {
  const RemoteDrawerWorkspaceDragOverlay({
    super.key,
    required this.session,
    required this.bucket,
  });

  final RemoteDrawerWorkspaceDragSession session;
  final RemoteDrawerWorkspaceBucket bucket;

  static void _noop() {}

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Positioned(
      top: session.overlayTop,
      left: AppSpacing.sm,
      right: AppSpacing.sm,
      child: IgnorePointer(
        child: DecoratedBox(
          // 抬起只靠「换一层底色 + 描边」：投影属于瞬态浮层白名单（门禁 R4），
          // 这里不新增投影，避免常规列表态与浮层态混在一条纪律里。
          decoration: BoxDecoration(
            color: tokens.surfaceRaised,
            borderRadius: BorderRadius.circular(context.shape.listItemRadius),
            border: Border.all(color: tokens.borderHairline),
          ),
          child: RemoteDrawerWorkspaceFolderHeader(
            workspaceId: bucket.workspaceId,
            label: bucket.label,
            count: bucket.totalCount,
            collapsed: false,
            hasActive: false,
            onTap: _noop,
          ),
        ),
      ),
    );
  }
}

/// 总览态编排器：进态冻结排序输入与时间基准、补偿滚动、落位写回、取消复位。
///
/// 三份集合严格隔离（方案 §5.2 ①）：持久收起集合由抽屉读写，本编排器只认
/// 「总览态是否在飞」；退出后渲染集合自动回到持久集合，各工作区恢复原展开态。
class RemoteDrawerWorkspaceOverviewController {
  RemoteDrawerWorkspaceOverviewController({
    required this.scrollController,
    required this.headerKeys,
    required this.stackKey,
    required this.onSetState,
    required this.onPanelVerticalLock,
    required this.onOrderDropped,
  });

  /// 会话列表的滚动控制器：进态/退出的位置补偿都落在这里。
  final ScrollController scrollController;

  /// 每个工作区头的 GlobalKey（按 workspaceId）。
  final Map<String, GlobalKey> headerKeys;

  /// 列表 Stack 的 GlobalKey：浮层按它的全局 top 换算坐标。
  final GlobalKey stackKey;

  final void Function(VoidCallback fn) onSetState;

  /// 面板内纵向拖拽中开关：压住抽屉横向开合。
  final void Function(bool locked) onPanelVerticalLock;

  /// 落位写回（抽屉负责持久化）。
  final Future<void> Function(List<String> order) onOrderDropped;

  bool _active = false;
  RemoteDrawerWorkspaceDragSession? _session;
  List<RemoteDrawerWorkspaceBucket> _frozenBuckets =
      const <RemoteDrawerWorkspaceBucket>[];
  DateTime? _frozenAt;
  RemoteDrawerSnapshot? _pending;
  Timer? _timeout;
  Timer? _autoScroll;
  double _autoScrollStep = 0;
  Offset? _lastPointer;
  int _leadingCount = 0;

  bool get active => _active;

  /// 活的滚动位置：总览态把列表从裸 `ListView` 换成 `Stack` 包一层，滚动体元素
  /// 随之重建，进态时抓到的 ScrollableState / ScrollPosition 立即失效（RenderBox
  /// 取不到 → 视口顶算成 0，落点与滚动补偿全错），所以每次都从控制器现取。
  ScrollPosition? get _position =>
      scrollController.hasClients ? scrollController.position : null;

  RemoteDrawerWorkspaceDragSession? get session => _session;

  List<RemoteDrawerWorkspaceBucket> get frozenBuckets => _frozenBuckets;

  DateTime? get frozenAt => _frozenAt;

  /// 冻结期间的排序输入：进态那一刻的工作区块，不随 15 秒刷新换序。
  RemoteDrawerWorkspaceBucket? bucketOf(String workspaceId) {
    for (final RemoteDrawerWorkspaceBucket b in _frozenBuckets) {
      if (b.workspaceId == workspaceId) return b;
    }
    return null;
  }

  /// 冻结期间 `_load` 到达的新快照排队在这里，落位/取消之后再应用。
  void stash(RemoteDrawerSnapshot snapshot) {
    _pending = snapshot;
  }

  /// 取出排队快照。
  RemoteDrawerSnapshot? takePending() {
    final RemoteDrawerSnapshot? snapshot = _pending;
    _pending = null;
    return snapshot;
  }

  /// 能否进入总览态：筛选态、树形以外、可拖工作区不足两个都不进。
  bool canEnter({
    required bool treeMode,
    required bool hasActiveFilter,
    required int draggableCount,
  }) {
    return !_active && treeMode && !hasActiveFilter && draggableCount >= 2;
  }

  /// 进入总览态：记锚点与行内偏移、冻结桶与时间、补偿滚动、起 30 秒超时兜底。
  void enter({
    required String workspaceId,
    required Offset pointerDown,
    required Offset pointerNow,
    required List<RemoteDrawerWorkspaceBucket> buckets,
    required List<String> draggableIds,
    DateTime? now,
  }) {
    if (_active || draggableIds.length < 2) return;
    final BuildContext? context = headerKeys[workspaceId]?.currentContext;
    final RenderBox? box =
        context?.findRenderObject() as RenderBox?;
    final double rowHeight = kRemoteDrawerRowHeightSingleLine;
    final double grabDy = box == null
        ? rowHeight / 2
        : (pointerDown.dy - box.localToGlobal(Offset.zero).dy)
              .clamp(0.0, rowHeight);
    final double? preY = box == null ? null : _rowTopInViewport(box);
    _leadingCount = buckets.indexWhere(
      (RemoteDrawerWorkspaceBucket b) => draggableIds.contains(b.rawWorkspaceId),
    );
    if (_leadingCount < 0) _leadingCount = 0;
    _lastPointer = pointerNow;
    onPanelVerticalLock(true);
    onSetState(() {
      _active = true;
      _frozenAt = now ?? DateTime.now();
      _frozenBuckets = List<RemoteDrawerWorkspaceBucket>.unmodifiable(buckets);
      _session = RemoteDrawerWorkspaceDragSession(
        draggedId: workspaceId,
        orderIds: List<String>.unmodifiable(draggableIds),
        insertIndex: draggableIds.indexOf(workspaceId).clamp(
          0,
          draggableIds.length - 1,
        ),
        fingerY: pointerNow.dy,
        grabDy: grabDy,
        stackTop: _stackTop(),
        frozenAt: _frozenAt!,
      );
    });
    _timeout?.cancel();
    // 拖拽超时兜底：2×刷新节拍（30 秒）后强制取消，避免冻结态与真实态差距无限拉大。
    _timeout = Timer(kRemoteDrawerRefreshInterval * 2, cancel);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_active) return;
      _restoreAnchor(workspaceId, preY);
      _syncStackTop();
    });
  }

  /// 指针移动：重算落点槽位与浮层位置，靠近边缘时自滚。
  void updatePointer(Offset global) {
    final RemoteDrawerWorkspaceDragSession? current = _session;
    if (!_active || current == null) return;
    _lastPointer = global;
    final double stackTop = _stackTop();
    final int insert = resolveRemoteDrawerWorkspaceInsertIndex(
      fingerContentY: _contentYOf(global.dy),
      leadingCount: _leadingCount,
      draggableCount: current.orderIds.length,
    );
    onSetState(() {
      _session = current.copyWith(
        fingerY: global.dy,
        insertIndex: insert,
        stackTop: stackTop,
      );
    });
    _autoScrollNearEdge(global.dy);
  }

  /// 松手落位：顺序真的变了才写回，然后退出总览态。
  Future<void> finish() async {
    final RemoteDrawerWorkspaceDragSession? current = _session;
    if (!_active || current == null) return;
    final List<String> next = remoteDrawerWorkspaceDropOrder(
      orderIds: current.orderIds,
      draggedId: current.draggedId,
      insertIndex: current.insertIndex,
    );
    final bool changed = !listEquals(next, current.orderIds);
    _exit(current.draggedId);
    if (changed) await onOrderDropped(next);
  }

  /// 取消（返回键、遮罩、指针取消、抽屉被关、退到后台、超时）：不写顺序。
  void cancel() {
    final RemoteDrawerWorkspaceDragSession? current = _session;
    if (!_active || current == null) return;
    _exit(current.draggedId);
  }

  void dispose() {
    _timeout?.cancel();
    _timeout = null;
    _stopAutoScroll();
    _active = false;
    _session = null;
    _frozenBuckets = const <RemoteDrawerWorkspaceBucket>[];
    _pending = null;
  }

  void _exit(String workspaceId) {
    final double? preY = _rowTopInViewportNullable(workspaceId);
    _timeout?.cancel();
    _timeout = null;
    _stopAutoScroll();
    onSetState(() {
      _active = false;
      _session = null;
      _frozenBuckets = const <RemoteDrawerWorkspaceBucket>[];
      _frozenAt = null;
    });
    // 解除面板抑制放在 PointerUp 之后一帧：面板指针回调可能还在同一次派发里。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      onPanelVerticalLock(false);
      _restoreAnchor(workspaceId, preY);
    });
  }

  RenderBox? _renderBoxOf(String workspaceId) =>
      headerKeys[workspaceId]?.currentContext?.findRenderObject() as RenderBox?;

  double _viewportTop() {
    final BuildContext? context = _position?.context.notificationContext;
    final RenderBox? box = context?.findRenderObject() as RenderBox?;
    final double top = box == null ? 0 : box.localToGlobal(Offset.zero).dy;
    debugRemoteDrawerViewportTop = (found: box != null, top: top);
    return top;
  }

  double? _rowTopInViewport(RenderBox box) {
    if (_position == null) return null;
    return box.localToGlobal(Offset.zero).dy - _viewportTop();
  }

  double? _rowTopInViewportNullable(String workspaceId) {
    final RenderBox? box = _renderBoxOf(workspaceId);
    if (box == null) return null;
    return _rowTopInViewport(box);
  }

  double _contentYOf(double globalY) {
    final ScrollPosition? position = _position;
    final double offset = position == null ? 0 : position.pixels;
    return globalY - _viewportTop() + offset;
  }

  double _stackTop() {
    final RenderBox? box =
        stackKey.currentContext?.findRenderObject() as RenderBox?;
    return box == null ? 0 : box.localToGlobal(Offset.zero).dy;
  }

  void _syncStackTop() {
    final RemoteDrawerWorkspaceDragSession? current = _session;
    if (!_active || current == null) return;
    final double stackTop = _stackTop();
    if (stackTop == current.stackTop) return;
    onSetState(() {
      _session = current.copyWith(stackTop: stackTop);
    });
  }

  /// 按「被拖工作区头位置不变」补偿滚动：进态行高突变、退出会话行回填都靠它。
  void _restoreAnchor(String workspaceId, double? preY) {
    final ScrollPosition? position = _position;
    final RenderBox? box = _renderBoxOf(workspaceId);
    if (preY == null || position == null || box == null) return;
    final double postY = box.localToGlobal(Offset.zero).dy - _viewportTop();
    final double delta = postY - preY;
    if (delta.abs() < 0.5) return;
    final double target = (position.pixels + delta).clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    if ((target - position.pixels).abs() < 0.5) return;
    position.jumpTo(target);
  }

  /// 边缘自滚。
  ///
  /// 为什么不用 `EdgeDraggingAutoScroller`：它在起滚前会检查
  /// `resolvedPhysics.shouldAcceptUserOffset`，而总览态必须把列表物理换成
  /// `NeverScrollableScrollPhysics`（否则长按后纵向识别器照样滚列表），两者互斥。
  /// 这里按行高的四分之一作步长自滚，语义与它一致。
  void _autoScrollNearEdge(double globalY) {
    final ScrollPosition? position = _position;
    if (position == null) return;
    final double viewportTop = _viewportTop();
    final double viewportBottom = viewportTop + position.viewportDimension;
    const double band = kRemoteDrawerRowHeightSingleLine;
    final double step = kRemoteDrawerRowHeightSingleLine / 4;
    if (globalY < viewportTop + band) {
      _startAutoScroll(-step);
    } else if (globalY > viewportBottom - band) {
      _startAutoScroll(step);
    } else {
      _stopAutoScroll();
    }
  }

  void _startAutoScroll(double step) {
    _autoScrollStep = step;
    if (_autoScroll != null) return;
    _autoScroll = Timer.periodic(const Duration(milliseconds: 16), (_) {
      final ScrollPosition? position = _position;
      if (position == null || !_active) {
        _stopAutoScroll();
        return;
      }
      final double target = (position.pixels + _autoScrollStep).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      );
      if ((target - position.pixels).abs() < 0.5) return;
      position.jumpTo(target);
      final Offset? pointer = _lastPointer;
      if (pointer != null) {
        final RemoteDrawerWorkspaceDragSession? current = _session;
        if (current == null) return;
        final int insert = resolveRemoteDrawerWorkspaceInsertIndex(
          fingerContentY: _contentYOf(pointer.dy),
          leadingCount: _leadingCount,
          draggableCount: current.orderIds.length,
        );
        onSetState(() {
          _session = current.copyWith(insertIndex: insert);
        });
      }
    });
  }

  void _stopAutoScroll() {
    _autoScroll?.cancel();
    _autoScroll = null;
  }
}
/// 可拖工作区：非活跃、非无归属兜底桶，且当前确实存在。
List<String> draggableRemoteWorkspaceIds(
  List<RemoteDrawerWorkspaceBucket> buckets,
) {
  return <String>[
    for (final RemoteDrawerWorkspaceBucket b in buckets)
      if (b.rawWorkspaceId.isNotEmpty && !b.hasActive) b.rawWorkspaceId,
  ];
}

/// 装配视图侧拖拽接线：可拖集合、头部 GlobalKey、当前会话与四条回调。
RemoteDrawerWorkspaceDragBinding remoteDrawerWorkspaceDragBinding({
  required RemoteDrawerWorkspaceOverviewController overview,
  required Map<String, GlobalKey> headerKeys,
  required List<RemoteDrawerWorkspaceBucket> buckets,
  required void Function(String workspaceId, Offset pointerDown, Offset pointerNow)
  onStart,
}) {
  return RemoteDrawerWorkspaceDragBinding(
    session: overview.session,
    draggableIds: draggableRemoteWorkspaceIds(buckets).toSet(),
    headerKeys: headerKeys,
    onStart: onStart,
    onUpdate: overview.updatePointer,
    onEnd: () => unawaited(overview.finish()),
    onCancel: overview.cancel,
  );
}
