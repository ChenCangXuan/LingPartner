import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:dshpartner/core/theme/partner_theme.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_spacing.dart';
import 'app_overflow_menu.dart';
import 'app_top_bar.dart';

/// 页面内容的水平留白档位（闭集）。
///
/// 页边距是**页面骨架**的语义，不是调用点的自由参数：调用方只声明「我的
/// 内容要不要骨架给的页边距」，具体像素由 [AppSpacing.pageMargin] 决定。
///
/// 为什么需要 [none]：满宽页面（列表行自带卡外缘、Sliver 分组、时间轴）
/// 的每一行都在自己身上画页边距——卡片外缘必须等于页边距，纵向拖拽几何
/// 也从它算起（清单页的 `_dragContentLeft` 就是 pageMargin + 12）。骨架
/// 再加一层会变成 32，属可见回归。这一档是**显式声明**，不是默认值。
enum PageInset {
  /// 骨架施加左右页边距（[AppSpacing.pageMargin]），内容页用这一档。
  pageMargin,

  /// 骨架不施加任何内距（满宽页面自己按行画页边距）。
  none,
}

/// 一级与下钻页共用的手机页面。普通页只需标题、菜单和正文。
/// 专用顶栏自行处理顶部安全区，正文沿用相同的收键盘和限宽逻辑。
class PrimaryPageScaffold extends StatelessWidget {
  /// AppBar 标题文字。与 [titleWidget] 互斥，优先使用 [titleWidget]。
  final String? title;

  /// AppBar 标题自定义 Widget（如月份选择器）。
  /// 非空时忽略 [title]。
  final Widget? titleWidget;

  /// 无返回动作的一级页可在左侧显示目录。
  final AppTopBarButton? directoryAction;

  /// 标准页头的更多操作，空时右侧只留对称空间。
  final List<AppOverflowMenuItem> menuItems;

  /// 专用顶栏（如日历或模式切换）。传入时不再生成标题和按钮。
  final Widget? topBar;

  /// FAB 插槽。为 null 时不显示 FAB。
  final Widget? fab;

  /// 页面主体内容。
  final Widget body;

  /// 是否自动给 body 添加 SafeArea。
  /// 默认 true。Scaffold 已通过 MediaQuery.removePadding 移除被
  /// AppBar / bottomNavigationBar 消费的 inset，故 SafeArea 仅补足
  /// 未被消费的部分（如左右 edge-to-edge、底部手势条），不会重复 padding。
  final bool useSafeArea;

  /// 底部导航栏插槽（如批量操作栏）。为 null 时不显示。
  final Widget? bottomNavigationBar;

  /// 是否显示左上角返回按钮。默认 false。
  final bool showBack;

  /// 自定义返回行为。仅当 [showBack]=true 时生效。
  /// 为 null 时默认弹出当前路由。
  final VoidCallback? onBack;

  /// 返回按钮 tooltip。为 null 时用「返回」。
  final String? backTooltip;

  /// 键盘弹出时是否收缩 body。默认 true（表单页需要）。
  final bool resizeToAvoidBottomInset;

  /// 点击页面空白处是否收起键盘。默认 true。
  final bool unfocusOnTap;

  /// 是否把 body 约束在 [PartnerTheme.contentMaxWidth]（720）内并水平居中。
  ///
  /// Tab 根页与设置类页面用 true（宽屏下不拉满）；二级页的自绘 Stack /
  /// 全屏覆盖层用 false，避免 `Align` 的松约束让 Stack 收缩到内容尺寸。
  final bool maxContentWidth;

  /// 页面内容的水平留白档位（见 [PageInset]）。
  ///
  /// **必填无默认**：每个页面都必须显式声明自己属于哪一档。满宽页面
  /// （清单页的 Sliver 行、笔记编辑页自带分段的条带、笔记工作台的筛选条与
  /// 列表）的行本身画页边距，骨架再来一层就是双份，它们写 [PageInset.none]
  /// 并说明理由；内容型页面写 [PageInset.pageMargin]，把左右 16 交给骨架，
  /// body 只写纵向节奏（契约 08 §8.12）。
  ///
  /// 不给默认值是有意的：默认值会让新页面「忘了声明」也能编译，于是又一次
  /// 各写一遍——那正是这一层要消灭的东西。
  final PageInset contentPadding;

  const PrimaryPageScaffold({
    super.key,
    this.title,
    this.titleWidget,
    this.directoryAction,
    this.menuItems = const <AppOverflowMenuItem>[],
    this.topBar,
    this.fab,
    required this.body,
    this.useSafeArea = true,
    this.bottomNavigationBar,
    this.showBack = false,
    this.onBack,
    this.backTooltip,
    this.resizeToAvoidBottomInset = true,
    this.unfocusOnTap = true,
    this.maxContentWidth = true,
    required this.contentPadding,
  }) : assert(
         topBar != null || title != null || titleWidget != null,
         '请提供标题或专用顶栏',
       );

  /// 统一页边距（16）。新增内容页应传 [PageInset.pageMargin]，不要在
  /// body 里再写一遍 `EdgeInsets.symmetric(horizontal: ...)`。
  static const EdgeInsets pageMargin = EdgeInsets.symmetric(
    horizontal: AppSpacing.pageMargin,
  );

  @override
  Widget build(BuildContext context) {
    assert(topBar == null || (menuItems.isEmpty && directoryAction == null));
    assert(!showBack || directoryAction == null);
    // 自带安全区的顶栏与正文是兄弟节点，正文的嵌套滚动视图也不能再吃一次顶距。
    final safeBody = useSafeArea ? SafeArea(top: false, child: body) : body;
    Widget content = Builder(
      builder: (inner) => MediaQuery.removePadding(
        context: inner,
        removeTop: true,
        child: safeBody,
      ),
    );

    if (contentPadding == PageInset.pageMargin) {
      content = Padding(padding: pageMargin, child: content);
    }

    if (maxContentWidth) {
      // 顶对齐：保留水平居中（用于 maxWidth 约束），去掉垂直居中。
      // 原 Center 会把内容稀疏的页面（如板块/我的）整体推到屏幕几何中心，
      // 违反 Material Design 3 顶级 Tab 页顶对齐的惯例。
      content = Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            maxWidth: PartnerTheme.contentMaxWidth,
          ),
          child: content,
        ),
      );
    }

    return Scaffold(
      resizeToAvoidBottomInset: resizeToAvoidBottomInset,
      body: Column(
        children: [
          topBar ??
              AppTopBar(
                title: title,
                titleWidget: titleWidget,
                centerTitleWhenPossible: true,
                liftMenuSurface: true,
                leading: showBack
                    ? AppTopBarButton.back(
                        context,
                        tooltip: backTooltip ?? '返回',
                        onPressed: onBack ?? () => Navigator.of(context).pop(),
                        liftSurface: true,
                      )
                    : directoryAction,
                menuItems: menuItems,
              ),
          Expanded(
            child: unfocusOnTap
                ? GestureDetector(
                    behavior: HitTestBehavior.translucent,
                    onTap: () => FocusScope.of(context).unfocus(),
                    child: content,
                  )
                : content,
          ),
        ],
      ),
      floatingActionButton: fab,
      bottomNavigationBar: bottomNavigationBar,
    );
  }
}

/// 在有界列表与底栏之间保留一小段纸色渐隐。列表仍持有自己的滚动与手势。
/// 仅包裹列表区域，不包裹固定工具栏。末行完整可见时自动移除渐隐。
class PageListEdge extends StatefulWidget {
  const PageListEdge({super.key, required this.child});

  final Widget child;

  @override
  State<PageListEdge> createState() => _PageListEdgeState();
}

class _PageListEdgeState extends State<PageListEdge> {
  bool _hasMore = false;
  bool? _pending;

  bool _observe(int depth, ScrollMetrics metrics) {
    if (depth != 0 || metrics.axisDirection != AxisDirection.down) return false;
    final more =
        metrics.extentAfter > 0 &&
        metrics.viewportDimension >= PartnerTheme.sizeTouchTarget * 3;
    // Viewport corrections can dispatch during layout. Apply only the final
    // scroll extent for the frame so a resize cannot schedule a nested build.
    if (_pending != null ||
        SchedulerBinding.instance.schedulerPhase ==
            SchedulerPhase.persistentCallbacks) {
      if (_pending == null) {
        if (more == _hasMore) return false;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          final next = _pending;
          _pending = null;
          if (mounted && next != null && next != _hasMore) {
            setState(() => _hasMore = next);
          }
        });
      }
      _pending = more;
    } else if (more != _hasMore) {
      setState(() => _hasMore = more);
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final paper = context.tokenColors.surfaceBase;
    return NotificationListener<ScrollMetricsNotification>(
      onNotification: (event) => _observe(event.depth, event.metrics),
      child: NotificationListener<ScrollNotification>(
        onNotification: (event) => _observe(event.depth, event.metrics),
        child: Stack(
          fit: StackFit.expand,
          children: [
            widget.child,
            if (_hasMore)
              Positioned(
                bottom: 0,
                left: 0,
                right: 0,
                height: AppSpacing.lg,
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [paper.withValues(alpha: 0), paper],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
