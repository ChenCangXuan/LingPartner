import 'package:flutter/foundation.dart'
    show mapEquals, precisionErrorTolerance;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../../core/accessibility/motion_helper.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_radius.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_top_bar_geometry.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/partner_typography.dart';

part 'app_segmented_control_layout.dart';
part 'app_segmented_control_paper.dart';

const double _paperIndicatorBaseline = AppSpacing.sm;
// Shared tool rows align the first glyph with the page, leaving its hit area intact.
const double _toolTabInset = AppSpacing.md;

/// 分段条的用法位置（闭集）。
///
/// 设计系统有三层：令牌（值）→ 组件（形态）→ **用法**（位置、容器、边距、
/// 组合）。前两层此前都有，第三层缺位——于是每个调用点都要重新做一次视觉
/// 决策，「同一个分段控件全库五种容器」由此而来。把位置做成必填枚举，
/// 调用点就没有「自己套一层 Padding」这个自由度了。
///
/// 需要新位置时**扩这个枚举**（一处改动，全局可见），不要在调用点绕过去。
enum SegmentedPlacement {
  /// 页面工具条：顶栏紧接首排（如伙伴档案），左右沿用页面边距。
  pageToolbar,

  /// 列表页分组条 / 看板分桶条：紧贴顶栏下方。
  ///
  /// 字标贴在纸面上；内容多时横滚，左右沿用页面边距。
  groupToolbar,

  /// 卡片内的一行：四周 [AppSpacing.lg]（如日志上传选项所在行）。
  cardRow,

  /// 表单字段：卡片或弹层里由标签领起的一个字段。
  ///
  /// 组件自身**不施加**任何外边距——上下间距由标签与兄弟元素承担，
  /// 左右由宿主容器（卡片内距 / 弹窗内距）承担。
  formField,

  /// 页面二级切换，强调色短线落在通栏细线上。
  /// 左右沿用页面边距；两项按内容排，不将选择铺到半屏。
  subToolbar,

  /// 与其它工具同行的自然宽分段；通栏细线由外层 [AppSegmentedToolbarRule] 统一绘制。
  sharedToolRow,

  /// 日历五项：按系统字号留全一行，确保紧凑外观也不压缩触区。
  calendarScale,

  /// 顶栏中央：文字并排印在纸面上，选中项仅留短线。
  /// 各段共用同一命中行，容器不绘制胶囊、边框或贯穿基线。
  topBarCenter,

  /// 远控会话抽屉顶行：与同排圆石胶囊等高的一行（筛选四态）。
  ///
  /// 定高 [PartnerTheme.sizeIconContainerLG]、组件自身不施加外边距（左右
  /// 由抽屉顶行自己的排布承担）；宽度再紧也强制等分，不退化为横向滚动，
  /// 段内边距收窄到 [AppSpacing.xs]。
  drawerTopRow,
}

/// 分段控制器：提供一组同级互斥选项，单纯开关仍用开关组件。
///
/// 位置与边距由 [SegmentedPlacement] 承担，调用者只提供选项、选择和动作。
/// 页级两项按实际字宽左起排列；日历五项在放得下时等分；空间不足时
/// 按内容宽度横滚，不缩字，不把一项拆为两行，选中后回到视口。
/// 传了 [insetTrailing] 时不做等分：内容按自身宽度左对齐，尾段排在最后
/// 一段之后（分组少时右侧留白，分组多时随内容滚到尾部）。
class AppSegmentedControl<T> extends StatefulWidget {
  final List<SegmentItem<T>> segments;
  final Set<T> selected;
  final ValueChanged<Set<T>> onSelectionChanged;

  /// 用法位置（闭集）：决定轨道四周的边距与是否定高。
  final SegmentedPlacement placement;

  /// 轨道内尾段的「添加」动作：作为轨道内容流里的**最后一个成员**，
  /// 紧跟在最后一段之后，与普通段同级。
  ///
  /// 不参与等分、不参与选中判定、不触发 [onSelectionChanged]。
  /// 传了它之后控件改走内容宽度布局（不再等分撑满）：分组少时它紧跟
  /// 「全部」，轨道右侧剩余空间留空；分组多到溢出时它随内容一起滚动，
  /// 因此不一定始终可见。
  final Widget? insetTrailing;

  /// 每段可见部分的实时屏幕矩形上报（值 → 视口内屏幕矩形）。
  ///
  /// 供拖拽「拖到某个分段上松手即归到该段」用（需求 R8.2.4：可以直接把
  /// 任务拖向需要的分组按钮实现挪入）。分段条本身不参与拖拽，只把几何交给
  /// 宿主；布局与滚动变化时重报，完全在视口外的段不参与命中。
  final void Function(Map<T, Rect> rects)? onSegmentRects;

  /// 自定义标签可提供含内边距的实际最小段宽；支持初次打开即定位选中项。
  /// 不提供时保持原有估宽、滚动及定位行为。
  final double? minSegmentWidth;

  const AppSegmentedControl({
    super.key,
    required this.segments,
    required this.selected,
    required this.onSelectionChanged,
    required this.placement,
    this.insetTrailing,
    this.minSegmentWidth,
    this.onSegmentRects,
  });

  /// 单选便捷方法，适用于只需一个选中值的场景。
  /// [selectedValue] 为 null 时表示无选中项。
  /// [onValueChanged] 始终返回非空选中值（仅在用户点击时触发）。
  /// [insetTrailing]：轨道内尾段「添加」动作（透传给底层构造）。
  static AppSegmentedControl<String> single({
    Key? key,
    required List<SegmentItem<String>> segments,
    required String? selectedValue,
    required ValueChanged<String> onValueChanged,
    required SegmentedPlacement placement,
    Widget? insetTrailing,
    double? minSegmentWidth,
    void Function(Map<String, Rect> rects)? onSegmentRects,
  }) {
    return AppSegmentedControl<String>(
      key: key,
      placement: placement,
      segments: segments,
      selected: selectedValue != null ? {selectedValue} : <String>{},
      insetTrailing: insetTrailing,
      minSegmentWidth: minSegmentWidth,
      onSegmentRects: onSegmentRects,
      onSelectionChanged: (values) {
        if (values.isNotEmpty) onValueChanged(values.first);
      },
    );
  }

  /// 泛型版单选便捷方法（v2 新增）：支持非 String 类型（如 bool）的单选场景。
  static AppSegmentedControl<T> singleValue<T>({
    Key? key,
    required List<SegmentItem<T>> segments,
    required T? selectedValue,
    required ValueChanged<T> onValueChanged,
    required SegmentedPlacement placement,
    double? minSegmentWidth,
  }) {
    return AppSegmentedControl<T>(
      key: key,
      placement: placement,
      minSegmentWidth: minSegmentWidth,
      segments: segments,
      selected: selectedValue != null ? {selectedValue} : <T>{},
      onSelectionChanged: (values) {
        if (values.isNotEmpty) onValueChanged(values.first);
      },
    );
  }

  @override
  State<AppSegmentedControl<T>> createState() => _AppSegmentedControlState<T>();
}

class _AppSegmentedControlState<T> extends State<AppSegmentedControl<T>>
    with SingleTickerProviderStateMixin {
  /// 滚动布局的控制器（仅滚动分支挂载；等分/自适应分支为 null）。
  ScrollController? _scrollController;
  bool _scrollSyncScheduled = false;
  Map<T, Rect>? _reportedSegmentRects;

  /// 滑块所在层叠盒（量段矩形时的公共祖先）。
  final GlobalKey _thumbStackKey = GlobalKey();

  /// 滑块几何（起点 / 终点矩形）：三种布局共用同一份。
  final ValueNotifier<_ThumbGeometry?> _thumbGeometry =
      ValueNotifier<_ThumbGeometry?>(null);

  /// 滑块动画：0→1 表示从起点矩形走到终点矩形。
  late final AnimationController _thumbController;

  /// 选中项变化后待播放的滑块过渡（布局回调或帧后回调里消费）。
  bool _thumbAnimatePending = false;

  /// 上一次的选中下标（判断选中项是否变化）。
  int _lastSelectedIndex = -1;

  /// 是否已排队帧后量滑块几何。
  bool _thumbEvaluateScheduled = false;

  /// 视口盒（计算段中心对齐用）。
  final GlobalKey _viewportKey = GlobalKey();

  /// 每段的定位锚点。
  late List<GlobalKey> _segmentKeys;

  bool _showLeftFade = false;
  bool _showRightFade = false;

  /// 选中变化后待执行的居中（addPostFrameCallback 里消费）。
  bool _pendingCenter = false;

  @override
  void initState() {
    super.initState();
    _thumbController = AnimationController(vsync: this);
    _rebuildSegmentKeys();
    _lastSelectedIndex = _selectedIndex();
    _revealInitial = widget.minSegmentWidth != null || _usesPaperIndicator;
    _scheduleScrollSync();
    _scheduleThumbEvaluate();
  }

  @override
  void didUpdateWidget(covariant AppSegmentedControl<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.onSegmentRects != widget.onSegmentRects) {
      _reportedSegmentRects = null;
    }
    if (oldWidget.segments.length != widget.segments.length) {
      _rebuildSegmentKeys();
    }
    if (widget.minSegmentWidth != null &&
        widget.minSegmentWidth != oldWidget.minSegmentWidth) {
      _revealInitial = true;
    }
    final selectionChanged =
        oldWidget.selected.length != widget.selected.length ||
        !oldWidget.selected.containsAll(widget.selected);
    if (selectionChanged) {
      _pendingCenter = true;
    }
    // 滑块：只有选中项变化才播放过渡，段数变化直接落位。标签宽度可能
    // 随选中态变化，因此等这一帧布局完再量目标段矩形。
    final int currentIndex = _selectedIndex();
    final bool segmentCountChanged =
        oldWidget.segments.length != widget.segments.length;
    final bool selectionIndexChanged = currentIndex != _lastSelectedIndex;
    if (selectionIndexChanged || segmentCountChanged) {
      _lastSelectedIndex = currentIndex;
      _thumbAnimatePending = selectionIndexChanged && !segmentCountChanged;
      _scheduleThumbEvaluate();
    }
    _scheduleScrollSync();
  }

  @override
  void dispose() {
    _scrollController?.removeListener(_scheduleScrollSync);
    _scrollController?.dispose();
    _scrollController = null;
    _thumbController.dispose();
    _thumbGeometry.dispose();
    super.dispose();
  }

  void _rebuildSegmentKeys() {
    _segmentKeys = List<GlobalKey>.generate(
      widget.segments.length,
      (_) => GlobalKey(debugLabel: 'AppSegmentedControl.segment'),
    );
  }

  ({
    Size viewport,
    double minExtent,
    double maxExtent,
    AxisDirection axis,
    Rect? selection,
  })?
  _scrollLayout;

  bool _revealInitial = false;
  double? _lastScaledTrackWidth;

  /// 帧后同步滚动衍生状态：渐隐可见性 + 待执行的选中居中 + 段矩形上报。
  void _scheduleScrollSync() {
    if (_scrollSyncScheduled) return;
    _scrollSyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scrollSyncScheduled = false;
      if (!mounted) return;
      final layoutChanged = _scrollLayoutChanged();
      if (_pendingCenter || _revealInitial) {
        _pendingCenter = false;
        _centerOnSelection(immediate: _revealInitial);
        _revealInitial = false;
      } else if (layoutChanged && _selectedIndex() >= 0) {
        // Only relayout may restore a clipped selection. A manual scroll is
        // allowed to move it offscreen without being pulled back.
        _centerOnSelection(immediate: true, onlyIfClipped: true);
      }
      _updateFadeVisibility();
      _reportSegmentRects();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  RenderBox? _laidOutBox(GlobalKey key) {
    final box = key.currentContext?.findRenderObject();
    return box is RenderBox && box.attached && box.hasSize ? box : null;
  }

  bool _scrollLayoutChanged() {
    final controller = _scrollController;
    if (controller == null || !controller.hasClients) {
      _scrollLayout = null;
      return false;
    }
    final position = controller.position;
    final viewport = _laidOutBox(_viewportKey);
    if (!position.hasContentDimensions || viewport == null) return false;

    // Measure the selection in content coordinates so scroll offset alone
    // never looks like new geometry.
    final index = _selectedIndex();
    final stack = _laidOutBox(_thumbStackKey);
    final selected = index < 0 ? null : _laidOutBox(_segmentKeys[index]);
    final layout = (
      viewport: viewport.size,
      minExtent: position.minScrollExtent,
      maxExtent: position.maxScrollExtent,
      axis: position.axisDirection,
      selection: stack == null || selected == null
          ? null
          : MatrixUtils.transformRect(
              selected.getTransformTo(stack),
              Offset.zero & selected.size,
            ),
    );
    final changed = layout != _scrollLayout;
    _scrollLayout = layout;
    return changed;
  }

  Rect? _screenRect(GlobalKey key) {
    final box = _laidOutBox(key);
    if (box == null) return null;
    return MatrixUtils.transformRect(
      box.getTransformTo(null),
      Offset.zero & box.size,
    );
  }

  /// 只把实际可见的段交给宿主。尾部新增项不属于 [segments]。
  void _reportSegmentRects() {
    final report = widget.onSegmentRects;
    if (report == null) return;
    final scrollable = _scrollController?.hasClients ?? false;
    final viewport = scrollable ? _screenRect(_viewportKey) : null;
    if (scrollable && viewport == null) return;
    final rects = <T, Rect>{};
    for (var i = 0; i < widget.segments.length; i++) {
      final segment = _screenRect(_segmentKeys[i]);
      if (segment == null) return;
      final visible = viewport == null ? segment : segment.intersect(viewport);
      if (!visible.isEmpty && visible.isFinite) {
        rects[widget.segments[i].value] = visible;
      }
    }
    if (mapEquals(_reportedSegmentRects, rects)) return;
    _reportedSegmentRects = Map.of(rects);
    report(rects);
  }

  /// 滚动的前后两端按实际水平方向映射到屏幕左右。
  void _updateFadeVisibility() {
    final controller = _scrollController;
    if (controller == null || !controller.hasClients) return;
    final position = controller.position;
    if (!position.hasContentDimensions) return;
    final before = position.extentBefore > 1.0;
    final after = position.extentAfter > 1.0;
    final reversed = position.axisDirection == AxisDirection.left;
    final showLeft = reversed ? after : before;
    final showRight = reversed ? before : after;
    if (showLeft != _showLeftFade || showRight != _showRightFade) {
      setState(() {
        _showLeftFade = showLeft;
        _showRightFade = showRight;
      });
    }
  }

  /// 选中段滚到视口中线，clamp 到 [0, maxScrollExtent]。
  /// [MediaQuery.disableAnimations] 为 true 时退化为 jumpTo。
  void _centerOnSelection({
    bool immediate = false,
    bool onlyIfClipped = false,
  }) {
    final controller = _scrollController;
    if (controller == null || !controller.hasClients) return;
    final position = controller.position;
    if (!position.hasContentDimensions) return;
    final min = position.minScrollExtent;
    final max = position.maxScrollExtent;
    if (max <= min) return;

    int? index;
    for (var i = 0; i < widget.segments.length; i++) {
      if (widget.selected.contains(widget.segments[i].value)) {
        index = i;
        break;
      }
    }
    if (index == null) return;

    final segBox = _laidOutBox(_segmentKeys[index]);
    final viewportBox = _laidOutBox(_viewportKey);
    if (segBox == null || viewportBox == null) return;
    final pos = segBox.localToGlobal(Offset.zero, ancestor: viewportBox);
    if (onlyIfClipped &&
        pos.dx >= -precisionErrorTolerance &&
        pos.dx + segBox.size.width <=
            viewportBox.size.width + precisionErrorTolerance) {
      return;
    }
    final delta = pos.dx + segBox.size.width / 2 - viewportBox.size.width / 2;
    // pos 是视口坐标，滚过之后中心差只是相对位移，反向布局方向也相反。
    final target =
        (controller.offset +
                (position.axisDirection == AxisDirection.left ? -delta : delta))
            .clamp(min, max);
    if ((target - controller.offset).abs() < precisionErrorTolerance) return;
    final disableAnimations =
        MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (immediate || disableAnimations) {
      controller.jumpTo(target);
    } else {
      controller.animateTo(
        target,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      );
    }
  }

  // ---- 尺寸测量（与既有行为一致，测量字号须与实际渲染字号一致）----

  /// 计算单段 intrinsic 宽度。
  double _measureSegmentWidth(SegmentItem<T> segment) {
    final shared = widget.placement == SegmentedPlacement.sharedToolRow;
    final type = Theme.of(context).textTheme;
    final paperStyle = shared
        ? type.bodySmall?.copyWith(fontWeight: FontWeight.w600)
        : type.bodyMedium?.copyWith(fontWeight: FontWeight.w500);
    final textPainter = TextPainter(
      text: TextSpan(
        text: segment.label,
        style:
            (_usesPaperIndicator ? paperStyle : null) ??
            PartnerTypography.segmentLabelUnselected.copyWith(
              fontSize: PartnerTypography.bodyMedium,
            ),
      ),
      maxLines: 1,
      textDirection: Directionality.of(context),
      textScaler: _usesPaperIndicator
          ? MediaQuery.textScalerOf(context)
          : TextScaler.noScaling,
    )..layout();
    double width = _usesPaperIndicator
        ? textPainter.width.ceilToDouble()
        : textPainter.width;
    textPainter.dispose();

    width += (shared ? _toolTabInset : AppSpacing.sm) * 2;

    // icon 仅当两种 builder 都为空时计入（builder 优先级高于 icon）
    if (segment.icon != null &&
        segment.labelBuilder == null &&
        segment.statefulLabelBuilder == null) {
      width += AppIconSize.xs + AppSpacing.xs;
    }

    if (segment.labelBuilder != null || segment.statefulLabelBuilder != null) {
      width += _measureLabelBuilderExtraWidth(segment);
    }

    return _usesPaperIndicator && width < PartnerTheme.sizeTouchTarget
        ? PartnerTheme.sizeTouchTarget
        : width;
  }

  /// 估算 labelBuilder 产出内容的额外宽度
  double _measureLabelBuilderExtraWidth(SegmentItem<T> segment) {
    double extra = 0;

    if (segment.count != null) {
      final countPainter = TextPainter(
        text: TextSpan(
          text: '${segment.count}',
          style: const TextStyle(
            fontSize: PartnerTypography.uiSmall,
            fontWeight: FontWeight.w600,
            fontFamily: PartnerTypography.fontFamilySans,
            fontFamilyFallback: PartnerTypography.fontFamilyFallback,
            letterSpacing: 0.5,
          ),
        ),
        maxLines: 1,
        textDirection: TextDirection.ltr,
      )..layout();
      extra = 2.0 + countPainter.width + 4.0;
      countPainter.dispose();
    } else {
      extra = 8.0;
    }

    return extra;
  }

  // 页级切换和分组筛选印在纸面上；表单和抽屉保留其字段边界及紧凑布局。
  bool get _usesPaperIndicator => switch (widget.placement) {
    SegmentedPlacement.pageToolbar ||
    SegmentedPlacement.subToolbar ||
    SegmentedPlacement.sharedToolRow ||
    SegmentedPlacement.groupToolbar ||
    SegmentedPlacement.calendarScale ||
    SegmentedPlacement.topBarCenter => true,
    _ => false,
  };

  double get _paperIndicatorWidth => switch (widget.placement) {
    SegmentedPlacement.calendarScale ||
    SegmentedPlacement.sharedToolRow => AppSpacing.xl,
    _ => AppSpacing.space5,
  };

  // ---- 布局分派 ----

  /// 尾段与最后一段的间距。
  static const double _insetTrailingGap = AppSpacing.xs;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    if (widget.segments.isEmpty && widget.insetTrailing == null) {
      return const SizedBox.shrink();
    }

    if (widget.placement == SegmentedPlacement.topBarCenter) {
      if (widget.segments.isEmpty) {
        return const SizedBox.shrink();
      }
      return _buildTopBarCenter(context);
    }
    if (widget.placement == SegmentedPlacement.drawerTopRow) {
      return _applyPlacement(
        LayoutBuilder(
          builder: (context, constraints) => constraints.maxWidth.isFinite
              ? _buildExpanded(context, colorScheme)
              : _buildIntrinsic(context, colorScheme),
        ),
      );
    }

    final Widget track = LayoutBuilder(
      builder: (context, constraints) {
        final availableWidth = constraints.maxWidth;

        // 有尾段时不做等分：尾段必须紧跟最后一段（分组少时紧跟在「全部」
        // 之后、轨道右侧留白；分组多时随内容一起滚到尾部）。内容比可用
        // 宽度窄时滚动区不产生位移，等价于左对齐的静态排布。
        if (widget.insetTrailing != null) {
          return availableWidth.isFinite
              ? _buildScrollable(context, colorScheme)
              : _buildIntrinsic(context, colorScheme);
        }

        if (!availableWidth.isFinite) {
          return _buildIntrinsic(context, colorScheme);
        }

        // 等分可行性判断：等分后最宽内容是否溢出。
        //
        // 2026-11-11 用户当面要求去掉段间竖线：段之间不再占固定宽度，
        // 可用宽度全部分给各段（修前 3 段时先扣 2.0 给两条 1px 线）。
        if (widget.placement == SegmentedPlacement.calendarScale) {
          return _calendarTrack(context, colorScheme, availableWidth);
        }
        final naturalTabs =
            widget.placement == SegmentedPlacement.sharedToolRow ||
            (widget.segments.length == 2 &&
                (widget.placement == SegmentedPlacement.subToolbar ||
                    widget.placement == SegmentedPlacement.pageToolbar));
        if (naturalTabs && widget.minSegmentWidth == null) {
          // 两项是纸上章节索引，而不是两块各占半屏的按钮。
          final natural = widget.segments.fold<double>(
            2 * AppSpacing.half,
            (width, item) => width + _measureSegmentWidth(item),
          );
          return natural > availableWidth
              ? _buildScrollable(context, colorScheme)
              : Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: _buildIntrinsic(context, colorScheme),
                );
        }
        final min = widget.minSegmentWidth;
        if (min != null && _lastScaledTrackWidth != availableWidth) {
          if (_lastScaledTrackWidth != null) {
            _revealInitial = true;
            _scheduleScrollSync();
          }
          _lastScaledTrackWidth = availableWidth;
        }
        final equalWidthPerSegment =
            (availableWidth - (min == null ? 0 : 2 * AppSpacing.half)) /
            widget.segments.length;
        final maxIntrinsicWidth =
            min ??
            widget.segments
                .map(_measureSegmentWidth)
                .reduce((a, b) => a > b ? a : b);

        if (maxIntrinsicWidth <= equalWidthPerSegment) {
          return _buildExpanded(context, colorScheme);
        } else {
          return _buildScrollable(context, colorScheme);
        }
      },
    );

    return _applyPlacement(track);
  }

  /// 顶栏中央紧凑分段胶囊（`[ 掌控 | 清单 ]`）。
  ///
  /// 尺寸全部取自 [CockpitCardTokens]，选中滑块以 [AnimatedAlign] +
  /// [FractionallySizedBox] 平滑阻尼滑动，并严格遵循 [MotionHelper]。
  Widget _buildTopBarCenter(BuildContext context) {
    final tokens = context.tokenColors;
    final duration = MotionHelper.effectiveDuration(
      context,
      CockpitCardTokens.modeSwitchDuration,
    );
    final curve = MotionHelper.effectiveCurve(context, Curves.easeOutCubic);
    return SizedBox(
      height: AppTopBarGeometry.buttonDiameter,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final naturalWidth = widget.segments.fold<double>(
            0,
            (total, item) =>
                total +
                _measureSegmentWidth(item)
                    .clamp(PartnerTheme.sizeTouchTarget, double.infinity),
          );
          final width = constraints.constrainWidth(naturalWidth);
          return SizedBox(
            width: width,
            child: Row(
              children: <Widget>[
                for (var i = 0; i < widget.segments.length; i++)
                  Expanded(
                    child: widget.segments[i].withTooltip(
                      _buildTopBarCenterItem(
                        context,
                        widget.segments[i],
                        _segmentKeys[i],
                        tokens,
                        duration,
                        curve,
                      ),
                    ),
                  ),
              ],
            ),
          );
        },
      ),
    );
  }

  /// 等分全宽固定布局（有限宽度时使用）。
  ///
  /// 单选时选中底色由轨道底层滑块提供（与滚动、自适应布局同一套几何）；
  /// 多选或无选中时各段自绘选中底色。
}

class SegmentItem<T> {
  /// 业务定位标识独立于组件内部的测量键。文字或图文组合都使用同一个入口。
  final Key? labelKey;
  final String? tooltip;
  final T value;
  final String label;
  final IconData? icon;
  final int? count;
  final Widget Function(BuildContext context, String label, int? count)?
  labelBuilder;

  /// 带选中态的标签构造器：优先级高于 [labelBuilder] 与 icon。
  ///
  /// 选中态配色由调用点按 `isSelected` 自行决定，组件不新增颜色参数。
  final Widget Function(
    BuildContext context,
    String label,
    int? count,
    bool isSelected,
  )?
  statefulLabelBuilder;

  /// 段的长按回调（如分组长按操作浮卡）。
  ///
  /// 入参是该段在**屏幕坐标**里的矩形：长按浮卡必须锚定在被长按的那一段
  /// 上，而不是页面某个固定位置。历史实现传 `VoidCallback` 时调用方只能
  /// 退化成 `Rect.zero`，浮卡会固定弹在屏幕左上角（真机已复现）。
  final void Function(Rect segmentRect)? onLongPress;

  Widget withTooltip(Widget child) =>
      tooltip == null ? child : Tooltip(message: tooltip!, child: child);

  const SegmentItem({
    this.labelKey,
    this.tooltip,
    required this.value,
    required this.label,
    this.icon,
    this.count,
    this.labelBuilder,
    this.statefulLabelBuilder,
    this.onLongPress,
  });
}

/// 滑块几何：起点与终点矩形（层叠盒坐标系）。
class _ThumbGeometry {
  const _ThumbGeometry({required this.from, required this.to});

  final Rect from;
  final Rect to;

  Rect at(double t) => Rect.lerp(from, to, t)!;
}

/// 滑块绘制：按动画值在 [_ThumbGeometry] 的两个矩形之间插值，尺寸与位置
/// 一起过渡（各段宽度不等时滑块平滑变形）。
class _ThumbPainter extends CustomPainter {
  _ThumbPainter({
    required this.geometry,
    required this.animation,
    required this.curve,
    required this.color,
    required this.visualInset,
    required this.paperIndicator,
    required this.paperIndicatorWidth,
  }) : super(repaint: Listenable.merge(<Listenable>[geometry, animation]));

  final ValueNotifier<_ThumbGeometry?> geometry;
  final Animation<double> animation;
  final Curve curve;
  final Color color;
  final double visualInset;
  final bool paperIndicator;
  final double paperIndicatorWidth;

  @override
  void paint(Canvas canvas, Size size) {
    final _ThumbGeometry? g = geometry.value;
    if (g == null) return;
    final touch = g.at(curve.transform(animation.value.clamp(0.0, 1.0)));
    final rect = paperIndicator
        ? Rect.fromCenter(
            center: Offset(
              touch.center.dx,
              touch.bottom - _paperIndicatorBaseline,
            ),
            width: paperIndicatorWidth,
            height: AppSpacing.half,
          )
        : Rect.fromLTRB(
            touch.left,
            touch.top + visualInset,
            touch.right,
            touch.bottom - visualInset,
          );
    if (rect.isEmpty) return;
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, Radius.circular(rect.shortestSide / 2)),
      Paint()..color = color,
    );
  }

  @override
  bool shouldRepaint(_ThumbPainter oldDelegate) =>
      oldDelegate.geometry != geometry ||
      oldDelegate.animation != animation ||
      oldDelegate.curve != curve ||
      oldDelegate.color != color ||
      oldDelegate.visualInset != visualInset ||
      oldDelegate.paperIndicator != paperIndicator ||
      oldDelegate.paperIndicatorWidth != paperIndicatorWidth;
}

/// 带布局回调的层叠盒：每次重排后把自身交给宿主重新量滑块几何。
class _ThumbStack extends Stack {
  const _ThumbStack({
    super.key,
    required this.onGeometry,
    super.fit,
    super.children,
  });

  final VoidCallback onGeometry;

  @override
  RenderStack createRenderObject(BuildContext context) => _RenderThumbStack(
    onGeometry: onGeometry,
    // 滑块层里唯一的非定位子项是段行（撑满或与层同大），对齐不影响观感；
    // 用非方向性对齐，测试里没有 Directionality 祖先也能布局。
    alignment: Alignment.topLeft,
    textDirection: null,
    fit: fit,
    clipBehavior: Clip.hardEdge,
  );

  @override
  void updateRenderObject(BuildContext context, RenderStack renderObject) {
    super.updateRenderObject(context, renderObject);
    (renderObject as _RenderThumbStack).onGeometry = onGeometry;
  }
}

class _RenderThumbStack extends RenderStack {
  _RenderThumbStack({
    required this.onGeometry,
    required super.alignment,
    required super.textDirection,
    required super.fit,
    required super.clipBehavior,
  });

  VoidCallback onGeometry;

  @override
  void performLayout() {
    super.performLayout();
    onGeometry();
  }
}
