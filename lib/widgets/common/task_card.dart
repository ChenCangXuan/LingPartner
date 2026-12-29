import 'task_completion_mark.dart';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/accessibility/motion_helper.dart';
import '../../features/task/domain/task_checklist.dart';

import 'package:dshpartner/core/domain/task/recurrence.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/compact_task_card_tokens.dart';
import '../../core/theme/identity_tint.dart';
import '../../core/theme/partner_colors.dart';
import '../../core/theme/semantic_colors.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/utils/task_date_utils.dart';
import '../../data/db/databases.dart';

import 'package:dshpartner/features/task/domain/status_aggregation.dart';
import 'package:dshpartner/features/task/domain/task_time_compat.dart';

import '../../features/task/presentation/calendar/utils/calendar_color_utils.dart';
import 'app_card.dart';
import 'app_hero.dart';
import 'app_info_pill.dart';
import 'hierarchy_tree.dart';
import 'min_touch_target.dart';
import 'selection_mode_controller_legacy.dart';
import 'selection_segment.dart';
import 'task_status_badge.dart';
import '../../core/theme/app_spacing.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 任务卡片组件。
///
/// **手势约束**：内部已包含 GestureDetector 处理 onLongPress（含视觉反馈）。
/// 禁止在外层用 GestureDetector 包裹来设置 onLongPress -- 内部 GestureDetector
/// 会赢得手势竞争，导致外层 onLongPress 永远无法触发。长按回调必须通过
/// [onLongPress] 参数传入。
///
/// **两种壳，一套内容**（2026-10-28 用户裁决）：看板与清单视图共用本组件。
/// 看板 = 顶层卡片；清单 = 每个根任务一张卡片，子任务以
/// `embedded: true` + [depth] 复用**同一份内容**嵌在父卡片内部，层级只由
/// 「缩进 + 祖先竖线」表达。不允许为子任务另建第二套行组件——那正是改造前
/// 看板卡片与清单行看起来是两种语法的原因。
class TaskCard extends ConsumerStatefulWidget {
  final TaskRow task;
  final VoidCallback? onToggle;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final bool isInSelectionMode;
  final bool isSelected;
  final VoidCallback? onToggleSelection;
  final VoidCallback? onDelete;
  final Map<int, List<String>>? tagsMap;
  final Map<String, Color>? taskColorMap;
  final String? heroTag;
  final bool enableHero;
  final DateTime? logicalToday;

  /// 临近判据的参照时刻；测试注入固定值，缺省取当前时刻。
  final DateTime? now;
  final bool compact;

  /// 选择模式 key。传非空后，TaskCard 内部 watch selectionModeProvider，
  /// 自动处理长按/单击切换语义、视觉态、语义色。
  /// 旧参数 isInSelectionMode/isSelected/onToggleSelection 保留做兼容
  /// （未传 selectionKey 时仍由外部控制）。
  final String? selectionKey;

  /// 是否启用长按幽灵反馈（haptic + scale + opacity）。
  /// 闹钟场景传 false 关闭，避免与完成按钮的 GestureDetector 手势竞争。
  final bool enableLongPressFeedback;

  /// 是否隐藏完成 checkbox。闹钟场景传 true（完成走底部按钮）。
  final bool hideCheckbox;

  /// 是否展示 content 摘要。TaskCard 默认不展示，闹钟场景传 true。
  final bool showContent;

  /// 任务内容，配合 [showContent] 使用。
  final String? content;

  /// 层级深度（清单视图）：0 = 根，>0 = 子任务。只影响左侧缩进与祖先竖线，
  /// 不改变内容组件——所有深度共用同一份标题 + 胶囊内容。
  final int depth;

  /// 嵌入模式（清单视图子任务）：不画卡片外壳（无填色/描边/圆角），
  /// 只作为父卡片内部的一行。根任务仍走完整卡片。
  final bool embedded;

  /// 是否有子任务（决定标题行右端的展开箭头是否出现）。
  final bool hasChildren;

  /// 子树是否展开（仅 [hasChildren] 为真时有意义）。
  final bool expanded;

  /// 展开/收起回调；null 时箭头不可点（纯展示）。
  final VoidCallback? onToggleExpand;

  /// 直属子任务的完成/总数（0 = 不渲染子进度条）。
  final int childrenDone;
  final int childrenTotal;

  /// 是否已超期（日期早于逻辑今天且未完成/未放弃）。
  final bool overdue;

  /// 本行在连续选中段中的位置（清单视图多选用）。
  ///
  /// 选中行的框与底色由 [SelectionSegmentDecoration] 统一画，且必须覆盖
  /// 缩进区与竖线区；只在外部确认处于多选且本行已选时传非 [none]。
  final SelectionSegmentSlot selectionSlot;

  /// 卡内追加内容（清单视图把整棵子树塞进根卡片）。
  ///
  /// 追加内容在卡片外壳**内部**、内容区下方，宽度铺满：子任务行因此与
  /// 根任务共用同一张卡面，而不是各自再包一层卡。
  final Widget? footer;

  /// 读屏与自动化用的整体标注；null = 由子节点各自发声。
  ///
  /// 清单视图传入「标题，高优先级，已完成…」这类整行摘要：卡片内部由多个
  /// 文本与胶囊组成，不合并成一条会让读屏把一行念成十几个碎片。
  final String? semanticsLabel;

  /// 本行（不含 [footer]）的 key，供拖拽采集行矩形用。
  ///
  /// 为什么不能用 Widget 自身的 key：根卡片的 `BuildContext` 覆盖整张卡，
  /// 含 footer 里的整棵子树，量出来的高度是整棵树的高度。拖拽落点按行矩形
  /// 分上半/下半区，用整棵树的高度会让根任务几乎整段都落在「下半区」，
  /// 指示器与真实落点错位。挂到内容层上才等于「这一行」。
  final Key? rowKey;

  const TaskCard({
    super.key,
    required this.task,
    this.onToggle,
    this.onTap,
    this.onLongPress,
    this.isInSelectionMode = false,
    this.isSelected = false,
    this.onToggleSelection,
    this.onDelete,
    this.tagsMap,
    this.taskColorMap,
    this.heroTag,
    this.enableHero = true,
    this.logicalToday,
    this.now,
    this.compact = false,
    this.selectionKey,
    this.enableLongPressFeedback = true,
    this.hideCheckbox = false,
    this.showContent = false,
    this.content,
    this.depth = 0,
    this.embedded = false,
    this.hasChildren = false,
    this.expanded = false,
    this.onToggleExpand,
    this.childrenDone = 0,
    this.childrenTotal = 0,
    this.overdue = false,
    this.selectionSlot = SelectionSegmentSlot.none,
    this.footer,
    this.semanticsLabel,
    this.rowKey,
  });

  @override
  ConsumerState<TaskCard> createState() => _TaskCardState();
}

class _TaskCardState extends ConsumerState<TaskCard>
    with SingleTickerProviderStateMixin {
  late AnimationController _controller;
  late Animation<double> _opacityAnim;
  bool _isLongPressing = false;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: PartnerTheme.medium,
    );
    _opacityAnim = Tween<double>(begin: 1.0, end: 0.45).animate(_controller);
    if (widget.task.status == 'completed') {
      _controller.value = 1.0;
    }
  }

  @override
  void didUpdateWidget(covariant TaskCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    final wasCompleted = oldWidget.task.status == 'completed';
    final isCompleted = widget.task.status == 'completed';
    if (isCompleted != wasCompleted) {
      if (isCompleted) {
        _controller.forward();
      } else {
        _controller.reverse();
      }
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  bool get _inChecklist => widget.selectionKey == 'task_board';

  bool get _isCompleted => widget.task.status == 'completed';

  // 选择模式感知的视觉态与手势：selectionKey 模式下走 Riverpod，
  // 否则保持旧字段透传行为。
  bool get _isInSelectionMode {
    if (widget.selectionKey != null) {
      return ref
          .watch(selectionModeProvider(widget.selectionKey!))
          .isSelectionMode;
    }
    return widget.isInSelectionMode;
  }

  bool get _isSelected {
    if (widget.selectionKey != null) {
      return ref
          .watch(selectionModeProvider(widget.selectionKey!))
          .isSelected(widget.task.id);
    }
    return widget.isSelected;
  }

  /// 生效的选中段位置：仅多选且本行选中时非 none；none 退化为 only。
  /// 看板/日程/日历/嵌入行无段位计算，不退化会让选中与未选中视觉相同。
  SelectionSegmentSlot get _activeSelectionSlot {
    if (!_isInSelectionMode || !_isSelected) {
      return SelectionSegmentSlot.none;
    }
    if (widget.selectionSlot == SelectionSegmentSlot.none) {
      return SelectionSegmentSlot.only;
    }
    return widget.selectionSlot;
  }

  // 长按/单击的统一处理
  void _handleLongPress() {
    // haptic 移至 onLongPressStart 统一触发，避免 double-haptic
    if (widget.selectionKey != null) {
      final notifier = ref.read(
        selectionModeProvider(widget.selectionKey!).notifier,
      );
      final selState = ref.read(selectionModeProvider(widget.selectionKey!));
      if (selState.isSelectionMode) {
        notifier.toggleSelection(widget.task.id);
      } else {
        // 旧工程此处的单参方法是 `enterSelectionMode(int)`；本工程的同名
        // 方法签名收 `Iterable<int>?`，等价的带参入口是 `enterSelectionModeWith`。
        notifier.enterSelectionModeWith(widget.task.id);
      }
    } else {
      widget.onLongPress?.call();
    }
  }

  /// 嵌入壳专用长按回调：内层壳挂手势，外层收不到 start/end，
  /// 故把「反馈 + 选中」收进同一回调，保证与根任务手感一致。
  void _handleLongPressWithFeedback() {
    HapticFeedback.mediumImpact();
    setState(() => _isLongPressing = true);
    // 反馈窗口与根任务的 480ms 长按阈值接近，让缩放回落自然。
    Future<void>.delayed(const Duration(milliseconds: 180), () {
      if (mounted) setState(() => _isLongPressing = false);
    });
    _handleLongPress();
  }

  void _handleTap() {
    if (widget.selectionKey != null) {
      final selState = ref.read(selectionModeProvider(widget.selectionKey!));
      if (selState.isSelectionMode) {
        ref
            .read(selectionModeProvider(widget.selectionKey!).notifier)
            .toggleSelection(widget.task.id);
        return;
      }
      widget.onTap?.call();
    } else {
      if (widget.isInSelectionMode) {
        widget.onToggleSelection?.call();
      } else {
        widget.onTap?.call();
      }
    }
  }

  Widget _buildHeroWrapped(Widget child) {
    if (widget.heroTag == null || !widget.enableHero) {
      return child;
    }
    return AppHero(tag: widget.heroTag!, child: child);
  }

  @override
  Widget build(BuildContext context) {
    final task = widget.task;
    final colorScheme = context.colorScheme;
    final t = CardTokens.resolve(widget.compact);
    // 三态进度（D8）：卡片只消费视觉后果（删除线/降透明），
    // blocked/waiting 属性由胶囊行表达（04 篇 4.4）。
    final progress = StatusAggregation.progressStatusOf(task.status);

    final content = Column(
      // [rowKey] 挂在这里而不是卡片外壳：外壳（根卡）含 footer 里的整棵
      // 子树，量出来的高度不是「这一行」。见 [rowKey] 的说明。
      key: widget.rowKey,
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Stack(
          clipBehavior: Clip.none,
          children: [
            Padding(
              padding: EdgeInsets.symmetric(
                horizontal: t.paddingH,
                vertical: t.paddingV,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      _buildLeading(context, t),
                      SizedBox(width: _leadingGap(t)),
                      Expanded(
                        child: _buildHeroWrapped(
                          Text(
                            task.title.isEmpty ? '未命名任务' : task.title,
                            style:
                                (context.textTheme.titleSmall ??
                                        const TextStyle())
                                    .copyWith(
                                      fontSize: t.titleFontSize,
                                      height: t.titleLineHeight,
                                      decoration:
                                          TaskStatusTextStyle.decorationOf(
                                            progress,
                                          ),
                                      color: task.title.isEmpty
                                          ? colorScheme.onSurfaceVariant
                                                .withValues(alpha: 0.5)
                                          : TaskStatusTextStyle.colorOf(
                                              context,
                                              progress,
                                            ),
                                    ),
                          ),
                        ),
                      ),
                      // 展开箭头：只有清单视图的父任务会出现，位置固定在
                      // 标题行右端（与胶囊行右缘同一列）。
                      if (widget.hasChildren)
                        _CardExpandChevron(
                          expanded: widget.expanded,
                          onTap: widget.onToggleExpand,
                          automationKey: 'task.hierarchy.toggle.${task.id}',
                        ),
                      if (widget.onDelete != null)
                        _DeleteButton(onPressed: widget.onDelete!),
                    ],
                  ),
                  SizedBox(height: t.titlePillGap),
                  Padding(
                    padding: EdgeInsets.only(left: _leadingWidth(t)),
                    child: _PillRow(
                      task: task,
                      tagsMap: widget.tagsMap,
                      taskColorMap: widget.taskColorMap,
                      logicalToday: widget.logicalToday,
                      now: widget.now,
                      compact: widget.compact,
                      legibleText: _inChecklist,
                      childrenDone: widget.childrenDone,
                      childrenTotal: widget.childrenTotal,
                      overdue: widget.overdue,
                    ),
                  ),
                  if (widget.showContent &&
                      widget.content != null &&
                      widget.content!.isNotEmpty) ...[
                    SizedBox(height: t.titlePillGap),
                    Padding(
                      padding: EdgeInsets.only(left: _leadingWidth(t)),
                      child: Text(
                        widget.content!,
                        style:
                            (context.textTheme.bodySmall ?? const TextStyle())
                                .copyWith(color: colorScheme.onSurfaceVariant),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (widget.onToggle != null)
              Positioned(
                left: 0,
                top: 0,
                bottom: 0,
                // 热区宽度必须覆盖本层勾选框：缩进随 depth 增长，固定宽度会让
                // 深层子项的勾选框落在热区之外（看得见、点不到）。
                width: _leadingWidth(t) + 24,
                child: GestureDetector(
                  onTap: widget.onToggle,
                  behavior: HitTestBehavior.opaque,
                  child: const SizedBox.expand(),
                ),
              ),
          ],
        ),
      ],
    );

    // 外壳二选一：根任务一张填色卡，子任务嵌在父卡里（无壳，仅缩进）。
    // 嵌入模式无 AppCard 的 InkWell，点击与长按入口须自己挂：内层长按赢手势
    // 竞争（hit test 自内向外），否则选中的是外层父任务。两分支内部都交给
    // [_withRails] 统一收口完成态降透明与选中段装饰。
    Widget rootCard() => AppCard(
      // 选中段由 [_withRails] 统一上色；普通清单根项以纸面而非描边分层。
      selection: _isInSelectionMode
          ? (_isSelected ? AppCardSelection.bare : AppCardSelection.soft)
          : (_isSelected
                ? AppCardSelection.active
                : _inChecklist
                ? AppCardSelection.bare
                : AppCardSelection.none),
      onTap:
          (widget.onTap == null &&
              widget.onLongPress == null &&
              widget.selectionKey == null)
          ? null
          : _handleTap,
      inset: AppCardInset.none,
      semanticsLabel: widget.semanticsLabel,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 只选中本行，不自动选中后代。
          _withRails(context, content),
          if (widget.footer != null)
            Padding(
              padding: const EdgeInsets.only(bottom: AppSpacing.xs),
              child: widget.footer!,
            ),
        ],
      ),
    );
    final shell = widget.embedded
        ? Semantics(
            container: true,
            button: true,
            label: widget.semanticsLabel,
            selected: _isInSelectionMode ? _isSelected : null,
            child: GestureDetector(
              onTap: _handleTap,
              onLongPress: widget.enableLongPressFeedback
                  ? _handleLongPressWithFeedback
                  : null,
              behavior: HitTestBehavior.opaque,
              child: _withRails(context, content),
            ),
          )
        : _inChecklist
        ? Semantics(
            selected: _isInSelectionMode ? _isSelected : null,
            child: rootCard(),
          )
        : _withRails(context, rootCard());

    // 长按只挂根卡片这一层；嵌入行已在 shell 内挂好，此处让位避免冒泡误选。
    // 视觉反馈两态共用；完成态降透明收口在 [_withRails]，不在这层。
    final longPressEnabled = widget.enableLongPressFeedback && !widget.embedded;

    return GestureDetector(
      onLongPress: longPressEnabled ? _handleLongPress : null,
      onLongPressStart: longPressEnabled
          ? (_) {
              setState(() => _isLongPressing = true);
              HapticFeedback.mediumImpact();
            }
          : null,
      onLongPressEnd: longPressEnabled
          ? (_) {
              setState(() => _isLongPressing = false);
            }
          : null,
      child: AnimatedScale(
        scale: _isLongPressing
            ? MotionHelper.effectiveScale(context, 1.03)
            : 1.0,
        duration: MotionHelper.effectiveDuration(context, PartnerTheme.fast),
        child: AnimatedOpacity(
          opacity: _isLongPressing && !MotionHelper.shouldReduceMotion(context)
              ? 0.85
              : 1.0,
          duration: MotionHelper.effectiveDuration(context, PartnerTheme.fast),
          child: shell,
        ),
      ),
    );
  }

  /// 行首控件：普通卡片 = 勾选框；清单视图 = 按 depth 缩进的勾选框。
  ///
  /// 缩进只作用在勾选框之前，不整体右移内容：这样各层勾选框圆心相差正好
  /// [HierarchyGeometry.indentPerDepth]，竖线才能逐层穿过上一级圆心。
  Widget _buildLeading(BuildContext context, CardTokens t) {
    if (widget.hideCheckbox) return const SizedBox.shrink();
    final box = _buildCheckbox(context);
    if (widget.depth <= 0) return box;
    return Padding(
      padding: EdgeInsets.only(
        left: widget.depth * HierarchyGeometry.indentPerDepth,
      ),
      child: box,
    );
  }

  /// 行首到标题/胶囊的左偏移。
  double _leadingWidth(CardTokens t) {
    if (widget.hideCheckbox) return 0;
    final indent = widget.depth * HierarchyGeometry.indentPerDepth;
    return indent + t.checkboxSize + t.titleCheckboxGap;
  }

  double _leadingGap(CardTokens t) =>
      widget.hideCheckbox ? 0 : t.titleCheckboxGap;

  /// 祖先竖线（仅 depth>0）+ 完成态降透明 + 选中段装饰的统一收口。
  ///
  /// 勾选框与祖先线同轴；内容透明度不降低祖先线或选中标记的可读性。
  Widget _withRails(BuildContext context, Widget child) {
    Widget wrapCompletionOpacity(Widget inner) => AnimatedBuilder(
      animation: _opacityAnim,
      builder: (context, inner) =>
          Opacity(opacity: _inChecklist ? 1 : _opacityAnim.value, child: inner),
      child: inner,
    );

    final slot = _activeSelectionSlot;
    if (widget.depth <= 0) {
      final inner = wrapCompletionOpacity(child);
      if (slot == SelectionSegmentSlot.none) return inner;
      return SelectionSegmentDecoration(
        slot: slot,
        fillAboveChild: true,
        child: inner,
      );
    }

    final t = CardTokens.resolve(widget.compact);
    final rails = _railColors(context);
    // 圆心相对内容左缘的 x：与 _buildLeading 的缩进同源。
    final centerInset = t.paddingH + t.checkboxSize / 2;
    return SelectionSegmentDecoration(
      slot: slot,
      child: Stack(
        children: [
          // 竖线层：不带任何 Opacity，完成态不改变竖线的可见度与取色。
          Positioned(
            left: 0,
            top: 0,
            bottom: 0,
            width:
                centerInset +
                (widget.depth - 1) * HierarchyGeometry.indentPerDepth +
                1,
            child: CustomPaint(
              painter: HierarchyRailsPainter(
                depth: widget.depth,
                slot: HierarchyGeometry.indentPerDepth,
                inset: centerInset,
                colors: rails,
                width: PartnerTheme.guideLineWidth,
              ),
            ),
          ),
          // 内容层：完成态降透明只作用到这里。
          wrapCompletionOpacity(child),
        ],
      ),
    );
  }

  /// 竖线逐层取色（depth 1..N）。完成态不得改变竖线取色——本方法只读
  /// 主题与几何深度，禁止引用任务状态或本组件任何动画/选中态。
  List<Color> _railColors(BuildContext context) => [
    for (var d = 1; d <= widget.depth; d++)
      SemanticColors.guideLine(context, d),
  ];

  Widget _buildCheckbox(BuildContext context) {
    final t = CardTokens.resolve(widget.compact);
    final size = t.checkboxSize;
    final bool checked = _inChecklist && _isInSelectionMode
        ? _isSelected
        : _isCompleted;

    return TaskCompletionMark(
      checked: checked,
      size: size,
      outline: _inChecklist
          ? context.tokenColors.textSecondary
          : context.colorScheme.onSurfaceVariant,
    );
  }
}

class _PillRow extends StatelessWidget {
  final TaskRow task;
  final Map<int, List<String>>? tagsMap;
  final Map<String, Color>? taskColorMap;
  final DateTime? logicalToday;
  final DateTime? now;
  final bool compact;
  final bool legibleText;

  /// 直属子任务完成/总数（0 = 不渲染）。
  final int childrenDone;
  final int childrenTotal;

  /// 日期已超期（警示胶囊）。
  final bool overdue;

  const _PillRow({
    required this.task,
    this.tagsMap,
    this.taskColorMap,
    this.logicalToday,
    this.now,
    this.compact = false,
    this.legibleText = false,
    this.childrenDone = 0,
    this.childrenTotal = 0,
    this.overdue = false,
  });

  @override
  Widget build(BuildContext context) {
    final pills = <Widget>[];
    final isDark = context.isDarkMode;
    final taskColor = CalendarColorUtils.taskColorFromList(
      listGroupId: task.listGroupId,
      listId: task.listId,
      colorMap: taskColorMap ?? const <String, Color>{},
      isDark: isDark,
    );

    // 超期与日期同格：超期是「这个日期已经过了」的加强说法，拆成两个胶囊
    // 会让同一件事说两遍；清单视图改造前正是把超期放左簇、日期放右簇。
    if (overdue) {
      pills.add(
        AppInfoPill(
          icon: AppIcons.calendarOff,
          label: '超期',
          tone: AppInfoPillTone.error,
          compact: compact,
          legibleText: legibleText,
        ),
      );
    }
    if (task.dueDate != null) {
      // 「今天」是日期事实，不是任务归属：走次色档（一般信息），不跟清单色走
      // （§8.12c.4）。原先与其它日期胶囊一样用 IdentityTint(taskColor)，同屏
      // 五张卡上的「今天」于是呈现五个分类色相，读成「这个日期属于这个清单」。
      final dueLabel = _formatDueDate(task.dueDate!);
      pills.add(
        dueLabel == '今天'
            ? AppInfoPill(
                label: dueLabel,
                icon: AppIcons.calendar,
                tone: AppInfoPillTone.secondary,
                compact: compact,
                legibleText: legibleText,
              )
            : AppInfoPill.identity(
                label: dueLabel,
                icon: AppIcons.calendar,
                identity: IdentityTint(taskColor),
                compact: compact,
                legibleText: legibleText,
              ),
      );
    }

    if (task.startTime != null) {
      final timeLabel =
          task.effectiveTimeMode == 'range' &&
              task.endTime != null &&
              task.plannedStart != task.plannedEnd
          ? '${task.startTime!}-${task.endTime!}'
          : task.startTime!;
      // 临近白框已删，formatUpcomingStripTime 随之删除；按小时临近改由本胶囊语义档承载。
      pills.add(
        _isWithinNext12Hours(task, now)
            ? AppInfoPill(
                key: const ValueKey<String>('task.time.pill'),
                label: timeLabel,
                icon: AppIcons.clock,
                tone: AppInfoPillTone.warning,
                compact: compact,
                legibleText: legibleText,
              )
            : AppInfoPill.identity(
                key: const ValueKey<String>('task.time.pill'),
                label: timeLabel,
                icon: AppIcons.clock,
                identity: IdentityTint(taskColor),
                compact: compact,
                legibleText: legibleText,
              ),
      );
    }

    // 仅显示频率；无有效循环规则不画胶囊。
    final Recurrence? recurrence = Recurrence.tryParse(task.recurrence);
    if (recurrence != null) {
      pills.add(
        AppInfoPill.identity(
          label: recurrence.frequencyLabel,
          icon: AppIcons.repeat,
          identity: IdentityTint(taskColor),
          compact: compact,
          legibleText: legibleText,
        ),
      );
    }

    // 子任务进度 d/t：清单视图的父任务需要它（改造前在清单行左簇）。
    // 与步骤清单计数（listChecks）刻意用不同图标，两者不是一回事。
    if (childrenTotal > 0) {
      pills.add(
        AppInfoPill.identity(
          label: '$childrenDone/$childrenTotal',
          icon: AppIcons.gitBranch,
          identity: IdentityTint(taskColor),
          compact: compact,
          legibleText: legibleText,
        ),
      );
    }

    // 子任务清单进度 d/t（v2 设计：TaskCard 胶囊含子任务进度）。
    final checklist = TaskChecklist.parse(task.checklist);
    if (checklist.isNotEmpty) {
      final done = checklist.where((i) => i.d).length;
      pills.add(
        AppInfoPill.identity(
          label: '$done/${checklist.length}',
          icon: AppIcons.listChecks,
          identity: IdentityTint(taskColor),
          compact: compact,
          legibleText: legibleText,
        ),
      );
    }

    if (task.priority == 'high') {
      pills.add(
        AppInfoPill(
          label: '高',
          tone: AppInfoPillTone.error,
          compact: compact,
          legibleText: legibleText,
        ),
      );
    }

    final t = CardTokens.resolve(compact);
    return Wrap(
      spacing: t.pillSpacing,
      runSpacing: t.pillRunSpacing,
      children: pills,
    );
  }

  /// 同源判据（lib/features/task/domain/task_board_grouping.dart::extractUpcomingWithin12Hours）：未来 12 小时内到点；UI 层复制避免跨层 import。
  bool _isWithinNext12Hours(TaskRow task, DateTime? now) {
    final DateTime? due = task.plannedStart;
    if (due == null) return false;
    if (task.status == 'completed' || task.status == 'dropped') return false;
    final DateTime localDue = due.toLocal();
    if (localDue.hour == 0 &&
        localDue.minute == 0 &&
        localDue.second == 0 &&
        localDue.millisecond == 0) {
      return false;
    }
    final DateTime refNow = (now ?? DateTime.now()).toLocal();
    final DateTime cutoff = refNow.add(const Duration(hours: 12));
    return localDue.isAfter(refNow) && !localDue.isAfter(cutoff);
  }

  String _formatDueDate(DateTime date) {
    final DateTime today;
    if (task.effectiveTimeMode == 'allday' && logicalToday != null) {
      today = logicalToday!;
    } else {
      final now = DateTime.now();
      today = DateTime(now.year, now.month, now.day);
    }
    final target = DateTime(date.year, date.month, date.day);
    if (target == today) return '今天';
    return date.toMonthDay();
  }
}

/// 展开/收起箭头（清单视图父任务标题行右端）。
///
/// 与 `TaskTreeRow` 的 `_ExpandChevron` 同一套语义与动效：文案给读屏，
/// 触控区由 [MinTouchTarget] 撑到最小可点尺寸，箭头 90° 旋转。
class _CardExpandChevron extends StatelessWidget {
  final bool expanded;
  final VoidCallback? onTap;
  final String? automationKey;

  const _CardExpandChevron({
    required this.expanded,
    this.onTap,
    this.automationKey,
  });

  @override
  Widget build(BuildContext context) {
    return MinTouchTarget(
      minWidth: 28,
      minHeight: 28,
      child: Semantics(
        button: true,
        label: expanded ? '收起子任务' : '展开子任务',
        child: InkWell(
          key: automationKey == null ? null : ValueKey<String>(automationKey!),
          borderRadius: BorderRadius.circular(context.shape.radiusXs),
          onTap: onTap,
          child: AnimatedRotation(
            turns: expanded ? 0 : -0.25,
            duration: const Duration(milliseconds: 160),
            curve: Curves.easeOutCubic,
            child: Icon(
              AppIcons.chevronDown,
              size: AppIconSize.sm,
              color: PartnerColors.textTertiaryOf(context),
            ),
          ),
        ),
      ),
    );
  }
}

class _DeleteButton extends StatefulWidget {
  final VoidCallback onPressed;

  const _DeleteButton({required this.onPressed});
  @override
  State<_DeleteButton> createState() => _DeleteButtonState();
}

class _DeleteButtonState extends State<_DeleteButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final colorScheme = context.colorScheme;

    return MinTouchTarget(
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: widget.onPressed,
        onHover: (value) => setState(() => _hovered = value),
        child: AnimatedContainer(
          duration: PartnerTheme.fast,
          curve: Curves.easeOutCubic,
          width: 28,
          height: 28,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: _hovered
                ? colorScheme.error.withValues(
                    alpha: PartnerTheme.opacitySubtleBg,
                  )
                : Colors.transparent,
          ),
          child: Icon(
            AppIcons.delete,
            size: AppIconSize.xs,
            color: _hovered
                ? colorScheme.error.withValues(alpha: 0.6)
                : colorScheme.onSurfaceVariant.withValues(
                    alpha: PartnerTheme.opacityHint,
                  ),
          ),
        ),
      ),
    );
  }
}
