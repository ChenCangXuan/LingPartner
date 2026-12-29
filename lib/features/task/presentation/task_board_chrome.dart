/// 清单页壳层装饰与复用子组件：抽屉宿主、底部渐隐条、分桶头、拖拽指示线与骨架屏。
library;

import 'package:flutter/material.dart';

import '../../../core/accessibility/motion_helper.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/providers/repository_providers.dart';
import '../../../core/settings/logical_day_settings_provider.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/folio_tokens.dart';
import '../../../core/theme/partner_theme.dart';
import '../../../data/database/task_database.dart';
import '../../../widgets/common/app_tap_target.dart';
import '../../../widgets/common/app_skeleton.dart';
import '../../../widgets/common/swipe_action_card.dart';
import '../../../widgets/common/task_card.dart';
import '../domain/smart_lists.dart';
import './drag/task_drag_solver.dart';
import './organization/checklist_drawer.dart';
import './organization/checklist_providers.dart';
import './task_board_view_model.dart';
import '../../../core/theme/app_radius.dart';
import '../../../core/theme/smooth_corner.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 落点指示器绘制：主色横线 + 左端圆点，二者同 y 居中。
class TaskBoardDropTargetPainter extends CustomPainter {
  final TaskDropTarget target;
  final Color color;

  const TaskBoardDropTargetPainter(this.target, this.color);

  @override
  void paint(Canvas canvas, Size size) {
    final double cy = target.indicatorY;
    final Offset dot = Offset(target.indicatorLeftX + 5, cy);
    final Paint paint = Paint()
      ..color = color
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(
      Offset(target.indicatorLeftX, cy),
      Offset(target.indicatorRightX, cy),
      paint,
    );
    canvas.drawCircle(dot, 5, Paint()..color = color);
  }

  @override
  bool shouldRepaint(covariant TaskBoardDropTargetPainter old) =>
      old.target != target || old.color != color;
}

/// 任务卡片内容包装（通过 `TaskCard.selectionKey` 统一驱动多选逻辑）。
class TaskBoardTileContent extends ConsumerWidget {
  final Task task;
  final bool isCompleted;
  final VoidCallback? onToggle;
  final VoidCallback onTap;
  final String? heroTag;
  final bool enableHero;
  final bool compact;

  const TaskBoardTileContent({
    super.key,
    required this.task,
    required this.isCompleted,
    this.onToggle,
    required this.onTap,
    this.heroTag,
    this.enableHero = true,
    this.compact = false,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return TaskCard(
      task: task,
      compact: compact,
      onToggle: onToggle,
      onTap: onTap,
      heroTag: heroTag,
      enableHero: enableHero,
      selectionKey: 'task_board',
    );
  }
}

/// 看板分段抬头。整行只承办收展，不能伪装成另一层范围筛选。
class TaskBoardBucketHeader extends StatelessWidget {
  const TaskBoardBucketHeader({
    super.key,
    required this.title,
    required this.count,
    required this.color,
    required this.isCollapsed,
    required this.isCurrentScope,
    required this.onToggle,
  });

  final String title;
  final int count;
  final Color color;
  final bool isCollapsed;
  final bool isCurrentScope;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    final action = isCollapsed
        ? '展开'
        : isCurrentScope
        ? '收起并回全部'
        : '收起';
    final discloseReturn = isCurrentScope && !isCollapsed;
    final arrow = AnimatedRotation(
      turns: isCollapsed ? 0 : 0.5,
      duration: MotionHelper.effectiveDuration(context, PartnerTheme.normal),
      child: Icon(
        AppIcons.chevronDown,
        size: AppIconSize.xs,
        color: ink.textSecondary,
      ),
    );
    return Semantics(
      header: true,
      button: true,
      expanded: !isCollapsed,
      label: '$title，$count 项，$action',
      excludeSemantics: true,
      onTap: onToggle,
      child: Tooltip(
        message: action,
        triggerMode: TooltipTriggerMode.manual,
        excludeFromSemantics: true,
        child: AppTapTarget(
          onTap: onToggle,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: FolioTokens.gutter),
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                minHeight: PartnerTheme.sizeTouchTarget,
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Wrap(
                      spacing: AppSpacing.sm,
                      runSpacing: AppSpacing.half,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          title,
                          style: FolioTokens.heading(ink)
                              .copyWith(color: color),
                        ),
                        Text('$count 项', style: FolioTokens.caption(ink)),
                        if (!discloseReturn) arrow,
                      ],
                    ),
                  ),
                  if (discloseReturn) ...[
                    const SizedBox(width: AppSpacing.sm),
                    Text(action, style: FolioTokens.caption(ink)),
                    const SizedBox(width: AppSpacing.half),
                    arrow,
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 清单/看板加载态骨架列表。
///
/// 与真实页同构：顶部一行筛选胶囊，然后「分组标题 + 任务行」交替；任务行
/// 占位带卡片轮廓，勾选圈用空心描边圆（实心球会被读成「已选中」）；条数
/// 铺满首屏。
class TaskBoardSkeleton extends StatelessWidget {
  const TaskBoardSkeleton({super.key, this.showHeading = true});
  final bool showHeading;

  static const double _subtitleWidth = AppSpacing.space16 + AppSpacing.lg;

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.only(bottom: AppSpacing.xl),
      children: <Widget>[
        if (showHeading) _capsuleRow(),
        for (int group = 0; group < 3; group++) ...<Widget>[
          _groupHeader(),
          for (int row = 0; row < 4; row++) _taskRow(context),
        ],
      ],
    );
  }

  Widget _capsuleRow() {
    return const Padding(
      padding: EdgeInsets.fromLTRB(
        AppSpacing.lg,
        AppSpacing.md,
        AppSpacing.lg,
        AppSpacing.xs,
      ),
      child: Row(
        children: <Widget>[
          AppSkeleton(
            shape: SkeletonShape.box,
            width: SkeletonMetrics.capsuleLg,
            height: AppSpacing.xxl,
            borderRadius: BorderRadius.all(Radius.circular(AppRadius.overlay)),
          ),
          SizedBox(width: AppSpacing.sm),
          AppSkeleton(
            shape: SkeletonShape.box,
            width: SkeletonMetrics.capsuleMd,
            height: AppSpacing.xxl,
            borderRadius: BorderRadius.all(Radius.circular(AppRadius.overlay)),
          ),
          SizedBox(width: AppSpacing.sm),
          AppSkeleton(
            shape: SkeletonShape.box,
            width: AppSpacing.space12,
            height: AppSpacing.xxl,
            borderRadius: BorderRadius.all(Radius.circular(AppRadius.overlay)),
          ),
        ],
      ),
    );
  }

  Widget _groupHeader() {
    return const Padding(
      padding: EdgeInsets.fromLTRB(
        AppSpacing.lg,
        AppSpacing.lg,
        AppSpacing.lg,
        AppSpacing.xs,
      ),
      child: AppSkeleton(
        shape: SkeletonShape.text,
        width: SkeletonMetrics.groupTitle,
        height: AppSpacing.lg,
      ),
    );
  }

  Widget _taskRow(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.lg,
        vertical: AppSpacing.xs,
      ),
      child: Container(
        padding: const EdgeInsets.all(AppSpacing.md),
        decoration: smoothDecoration(
          color: context.tokenColors.surfaceCard,
          borderRadius: BorderRadius.circular(context.shape.card),
          borderColor: context.tokenColors.dividerLine,
          borderWidth: PartnerTheme.borderWidthThin,
        ),
        child: const Row(
          children: <Widget>[
            AppSkeleton(
              shape: SkeletonShape.ring,
              width: AppIconSize.xl,
              height: AppIconSize.xl,
            ),
            SizedBox(width: AppSpacing.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  AppSkeleton(
                    shape: SkeletonShape.text,
                    height: AppSpacing.lg,
                    width: double.infinity,
                  ),
                  SizedBox(height: AppSpacing.xs),
                  AppSkeleton(
                    shape: SkeletonShape.text,
                    height: AppSpacing.md,
                    width: _subtitleWidth,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 清单抽屉宿主：全屏右滑打开左侧清单面板，并与左滑删除卡做手势仲裁。
class ChecklistDrawerHost extends ConsumerStatefulWidget {
  final Widget child;

  /// 是否启用全屏右滑手势（日历视图与掌控模式关闭，传统清单开启）。
  final bool swipeEnabled;
  final VoidCallback? onSelect;

  const ChecklistDrawerHost({
    super.key,
    required this.child,
    this.swipeEnabled = true,
    this.onSelect,
  });

  @override
  ConsumerState<ChecklistDrawerHost> createState() =>
      ChecklistDrawerHostState();
}

class ChecklistDrawerHostState extends ConsumerState<ChecklistDrawerHost>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  static const double _panelFraction = 0.78;
  static const double _openThreshold = 0.12;
  static const double _closeThreshold = 0.28;
  static const double _fling = 700;

  bool _targetOpen = false;
  bool _hadExpandedAtDown = false;
  bool _dragStartedOpen = false;
  bool _dragRejected = false;
  double _dragAccum = 0;
  double _dragStartValue = 0;
  FocusNode? _returnFocus;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  // 即使动画未走完也要先处理本层返回，不能误退主页面。
  bool get isOpenForAutomation => _targetOpen || _controller.value > 0;

  Future<void> _settle(bool open) async {
    if (!mounted) return;
    if (open && !_targetOpen) {
      _returnFocus ??= FocusManager.instance.primaryFocus;
    }
    setState(() => _targetOpen = open);
    final duration = MotionHelper.effectiveDuration(
      context,
      PartnerTheme.medium,
    );
    try {
      await _controller.animateTo(
        open ? 1 : 0,
        duration: duration,
        curve: open ? Curves.easeOutCubic : Curves.easeInCubic,
      ).orCancel;
      if (!open && mounted && !_targetOpen) {
        final focus = _returnFocus;
        _returnFocus = null;
        if (focus?.context != null) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted && !_targetOpen && focus?.context != null &&
                focus!.canRequestFocus) {
              focus.requestFocus();
            }
          });
        }
      }
    } on TickerCanceled {
      // Another input, a layout switch, or disposal replaced this transition.
    }
  }

  Future<void> open() => _targetOpen ? Future<void>.value() : _settle(true);

  Future<void> close() => !_targetOpen && (_controller.isAnimating || _controller.value == 0)
      ? Future<void>.value()
      : _settle(false);

  void _onDragDown(DragDownDetails _) {
    _dragStartedOpen = false;
    _dragRejected = true;
    _hadExpandedAtDown = SwipeActionCard.anyExpanded;
    SwipeActionCard.resetConsumedPointer();
  }

  void _onDragStart(DragStartDetails _) {
    _dragAccum = 0;
    _dragStartValue = _controller.value;
    _dragStartedOpen = _targetOpen || _dragStartValue > 0;
    _dragRejected = !_dragStartedOpen &&
        (!widget.swipeEnabled ||
         _hadExpandedAtDown ||
         SwipeActionCard.consumedPointer != null);
    if (_dragStartedOpen) _controller.stop(canceled: true);
  }

  void _onDragUpdate(DragUpdateDetails d, double panelWidth) {
    if (_dragRejected || panelWidth <= 0) return;
    _dragAccum += d.primaryDelta ?? 0;
    if (_dragStartedOpen) {
      _controller.value = (_dragStartValue + _dragAccum / panelWidth)
          .clamp(0.0, 1.0);
    }
  }

  void _onDragEnd(DragEndDetails d, double width) {
    if (_dragRejected) return;
    final vx = d.velocity.pixelsPerSecond.dx;
    if (_dragStartedOpen) {
      final moved = -_dragAccum;
      final shouldClose = moved > width * _panelFraction * _closeThreshold ||
          (moved > 0 && vx < -_fling);
      _settle(!shouldClose);
    } else if (_dragAccum > width * _openThreshold ||
        (_dragAccum >= 0 && vx > _fling)) {
      open();
    }
    _dragAccum = 0;
  }

  void _onDragCancel() {
    if (_dragStartedOpen && !_dragRejected) _settle(_targetOpen);
    _dragAccum = 0;
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final panelWidth = width * _panelFraction;
        return AnimatedBuilder(
          animation: _controller,
          // Build the panel contents only when the overlay starts, not on every
          // animation frame. The child drag recognizer (Dismissible / reorder)
          // owns its gesture before this host can react.
          child: isOpenForAutomation
              ? _ChecklistDrawerContent(
                  onClose: close,
                  canSelect: () => _targetOpen,
                  onSelect: widget.onSelect,
                )
              : null,
          builder: (context, panel) {
            final blocking = isOpenForAutomation;
            final stack = Stack(
              children: <Widget>[
                ExcludeFocus(
                  excluding: blocking,
                  child: ExcludeSemantics(
                    excluding: blocking,
                    child: IgnorePointer(
                      ignoring: blocking,
                      child: widget.child,
                    ),
                  ),
                ),
                if (blocking && panel != null) ...<Widget>[
                  Positioned.fill(
                    child: GestureDetector(
                      excludeFromSemantics: true,
                      onTap: close,
                      child: ColoredBox(
                        color: context.colorScheme.scrim.withValues(
                          alpha: .32 * _controller.value,
                        ),
                      ),
                    ),
                  ),
                  Positioned(
                    top: AppSpacing.none,
                    bottom: AppSpacing.none,
                    left: AppSpacing.none,
                    width: panelWidth,
                    child: Transform.translate(
                      offset: Offset((_controller.value - 1) * panelWidth, 0),
                      child: FocusScope(
                        autofocus: true,
                        child: panel,
                      ),
                    ),
                  ),
                ],
              ],
            );
            // Keep the child mounted while the management panel animates.
            final listen = widget.swipeEnabled || blocking;
            return GestureDetector(
              behavior: HitTestBehavior.translucent,
              onHorizontalDragDown: listen ? _onDragDown : null,
              onHorizontalDragStart: listen ? _onDragStart : null,
              onHorizontalDragUpdate: listen ? (d) => _onDragUpdate(d, panelWidth) : null,
              onHorizontalDragEnd: listen ? (d) => _onDragEnd(d, width) : null,
              onHorizontalDragCancel: listen ? _onDragCancel : null,
              child: stack,
            );
          },
        );
      },
    );
  }
}

class _ChecklistDrawerContent extends ConsumerWidget {
  final VoidCallback onClose;

  final bool Function() canSelect;
  final VoidCallback? onSelect;

  const _ChecklistDrawerContent({
    required this.onClose,
    required this.canSelect,
    this.onSelect,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final String activeKey = ref.watch(activeChecklistProvider);
    final List<SmartListDef> smartLists = ref.watch(visibleSmartListsProvider);
    final AsyncValue<List<TaskList>> listsAsync = ref.watch(taskListsProvider);
    final AsyncValue<List<TaskListGroup>> groupsAsync = ref.watch(
      activeListGroupsProvider,
    );
    final Map<String, List<Task>> allTasks =
        ref.watch(taskBoardBucketedProvider).value ??
        const <String, List<Task>>{};
    final List<Task> flatTasks = <Task>[
      for (final MapEntry<String, List<Task>> entry in allTasks.entries)
        if (entry.key != 'completed' && entry.key != 'completedThisWeek')
          ...entry.value,
    ];
    final DateTime logicalToday = ref.read(logicalTodayProvider);

    return ChecklistDrawerPanel(
      selectedKey: activeKey,
      onSelect: (String key) {
        ref.read(activeChecklistProvider.notifier).select(key);
        onClose();
        onSelect?.call();
      },
      smartLists: smartLists,
      smartCounts: SmartLists.countsOf(smartLists, flatTasks, logicalToday),
      listCounts: ref.watch(listTaskCountsProvider),
      lists: listsAsync.value ?? const <TaskList>[],
      groups: groupsAsync.value ?? const <TaskListGroup>[],
      activeListId: ChecklistSelection.listIdOf(activeKey),
      onClose: onClose,
      canSelect: canSelect,
      loadingLists: listsAsync.isLoading,
      listsUnavailable: listsAsync.hasError,
      onCreateList: (String name) async {
        final created = await ref.read(taskListsRepositoryProvider).createList(name);
        if (created == null) throw StateError('list-create-rejected');
      },
      onDeleteList: (int listId) async {
        final deleted = await ref.read(taskListsRepositoryProvider).deleteList(listId);
        if (!deleted) throw StateError('list-delete-rejected');
        if (!context.mounted) return;
        if (ref.read(activeChecklistProvider) ==
            ChecklistSelection.list(listId)) {
          ref
              .read(activeChecklistProvider.notifier)
              .select(ChecklistSelection.defaultKey);
        }
      },
      onReorderLists: (List<int> ids) async {
        if (!await ref.read(taskListsRepositoryProvider).reorderLists(ids)) {
          throw StateError('list-reorder-rejected');
        }
      },
    );
  }
}

/// 清单页底栏上沿渐隐条。
///
/// 独立成组件便于组件单测直接验证六组主题下均取 `surfaceBase` 渐隐（>= 8dp）
/// 且带 `IgnorePointer` 不拦截列表点击。
class ChecklistBottomFade extends StatelessWidget {
  const ChecklistBottomFade({super.key});

  @override
  Widget build(BuildContext context) {
    final Color surfaceBase = context.tokenColors.surfaceBase;
    return Positioned(
      key: const ValueKey<String>('checklist_bottom_fade'),
      left: AppSpacing.none,
      right: AppSpacing.none,
      bottom: AppSpacing.none,
      height: AppSpacing.lg,
      child: IgnorePointer(
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.bottomCenter,
              end: Alignment.topCenter,
              colors: <Color>[surfaceBase, surfaceBase.withValues(alpha: 0.0)],
            ),
          ),
        ),
      ),
    );
  }
}
