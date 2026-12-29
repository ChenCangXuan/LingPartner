/// 分段控制器的布局与绘制：位置边距、三种布局分支、滑块几何与绘制。
///
/// 与主文件同属一个库（part），状态字段与私有类型直接共享，
/// 不额外暴露对外符号。
part of 'app_segmented_control.dart';

/// 绘制共用分段工具行唯一的通栏细线。
///
/// 包裹含尾部工具的完整行，不单独包裹开关；同伴更高时，使分段与整行底边对齐。
class AppSegmentedToolbarRule extends StatelessWidget {
  const AppSegmentedToolbarRule({super.key, required this.child})
    : _inset = AppSpacing.pageMargin;

  const AppSegmentedToolbarRule._inContent({required this.child})
    : _inset = AppSpacing.none;

  final Widget child;
  final double _inset;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    // 比卡片边界更淡，但保留与纸面的可辨对比。
    final color = context.isDarkMode
        ? tokens.dividerSubtle
        : Color.lerp(tokens.dividerLine, tokens.dividerSubtle, 0.7)!;
    return CustomPaint(
      key: const ValueKey('segmented.toolbar.rule'),
      painter: _SegmentedToolbarRulePainter(color, _inset),
      child: child,
    );
  }
}

class _SegmentedToolbarRulePainter extends CustomPainter {
  const _SegmentedToolbarRulePainter(this.color, this.inset);

  final Color color;
  final double inset;

  @override
  void paint(Canvas canvas, Size size) {
    final width = size.width - 2 * inset;
    final y = size.height - AppSpacing.half - _paperIndicatorBaseline;
    if (width <= 0 || y < AppSpacing.hairline / 2) return;
    canvas.drawRect(
      Rect.fromLTWH(
        inset,
        y - AppSpacing.hairline / 2,
        width,
        AppSpacing.hairline,
      ),
      Paint()..color = color,
    );
  }

  @override
  bool hitTest(Offset position) => false;

  @override
  bool shouldRepaint(_SegmentedToolbarRulePainter oldDelegate) =>
      color != oldDelegate.color || inset != oldDelegate.inset;
}

/// 布局与绘制方法：挂在状态类上的扩展，保持与主文件同一份状态。
extension _SegmentedLayout<T> on _AppSegmentedControlState<T> {
  /// 按 [SegmentedPlacement] 施加位置与边距——**唯一**允许的定位入口。
  ///
  /// 调用点不再自己套 Padding：否则「同一组件多站点多容器」会随调用点
  /// 增长而复发，而每多一个容器就多一次视觉决策。
  Widget _applyPlacement(Widget track) {
    switch (widget.placement) {
      case SegmentedPlacement.pageToolbar:
        return AppSegmentedToolbarRule(
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.pageMargin,
            ),
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: track,
            ),
          ),
        );
      case SegmentedPlacement.groupToolbar:
      case SegmentedPlacement.subToolbar:
        return AppSegmentedToolbarRule(
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.pageMargin,
            ),
            child: track,
          ),
        );
      case SegmentedPlacement.cardRow:
        return Padding(
          padding: const EdgeInsets.all(AppSpacing.lg),
          child: track,
        );
      case SegmentedPlacement.formField:
        return track;
      case SegmentedPlacement.calendarScale:
        return Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.pageMargin,
          ),
          child: track,
        );
      case SegmentedPlacement.sharedToolRow:
        return Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.pageMargin - AppSpacing.half - _toolTabInset,
          ),
          child: track,
        );
      case SegmentedPlacement.topBarCenter:
        return track;
      case SegmentedPlacement.drawerTopRow:
        return SizedBox(height: PartnerTheme.sizeIconContainerLG, child: track);
    }
  }

  /// 日历选五视图，按实际文字和系统缩放量可否平分。
  Widget _calendarTrack(
    BuildContext context,
    ColorScheme scheme,
    double width,
  ) {
    final segmentWidth = (width - 2 * AppSpacing.half) / widget.segments.length;
    final inherited = DefaultTextStyle.of(context);
    final style = Theme.of(context).textTheme.bodyMedium;
    final painter = TextPainter(
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      textHeightBehavior: inherited.textHeightBehavior,
      locale: Localizations.maybeLocaleOf(context),
      maxLines: 1,
    );
    try {
      var widest = 0.0;
      var tallest = 0.0;
      for (final item in widget.segments) {
        painter.text = TextSpan(
          text: item.label,
          style: inherited.style.merge(
            style?.copyWith(fontWeight: FontWeight.w500),
          ),
        );
        painter.layout();
        if (painter.width > widest) widest = painter.width;
        if (painter.height > tallest) tallest = painter.height;
      }
      // 把为了触区留出的高度留给纸面空白，周格内容起点保持原节奏。
      final naturalHeight = tallest + 2 * AppSpacing.xs;
      final missing = PartnerTheme.sizeTouchTarget - naturalHeight;
      final visualInset = missing > 0 ? missing / 2 : AppSpacing.none;
      final space = AppSpacing.sm - visualInset;
      final track =
          segmentWidth < PartnerTheme.sizeTouchTarget ||
              widest.ceil() + 2 * AppSpacing.xs > segmentWidth
          ? _buildScrollable(context, scheme, visualInset: visualInset)
          : _buildExpanded(context, scheme, visualInset: visualInset);
      return Padding(
        padding: EdgeInsets.symmetric(
          vertical: space > 0 ? space : AppSpacing.none,
        ),
        child: AppSegmentedToolbarRule._inContent(child: track),
      );
    } finally {
      painter.dispose();
    }
  }

  Widget _buildExpanded(
    BuildContext context,
    ColorScheme colorScheme, {
    double? visualInset,
  }) {
    final bool fillHeight = widget.placement == SegmentedPlacement.drawerTopRow;
    final bool thumbActive = _selectedIndex() >= 0;
    return _buildTrack(
      context,
      _buildThumbStack(
        context,
        visualInset: visualInset ?? AppSpacing.none,
        fit: fillHeight ? StackFit.expand : StackFit.loose,
        row: Row(
          crossAxisAlignment: fillHeight
              ? CrossAxisAlignment.stretch
              : CrossAxisAlignment.center,
          children: _buildSegmentWidgets(
            context,
            colorScheme,
            expand: true,
            showSelectedDecoration: !thumbActive,
          ),
        ),
      ),
    );
  }

  /// IntrinsicWidth 自适应布局（无限宽度时使用，避免 Expanded 崩溃）
  Widget _buildIntrinsic(BuildContext context, ColorScheme colorScheme) {
    return _buildTrack(
      context,
      IntrinsicWidth(
        child: _buildThumbStack(
          context,
          row: Row(
            children: _buildSegmentWidgets(
              context,
              colorScheme,
              expand: false,
              showSelectedDecoration: _selectedIndex() < 0,
            ),
          ),
        ),
      ),
    );
  }

  /// 轨道外壳：**胶囊形**（圆角恒等于轨道高度一半）。
  ///
  /// ## 为什么不再是 `radiusLg`(8)（2026-11-09 第二轮，用户实测反馈）
  ///
  /// 用户拿参考工程的真机截图（图 1 浅色 / 图 2 深色）与我们的截图（图 3）
  /// 并排看，判「抄错地方了」。逐像素复测参考图（屏宽 1264px / 360dp，
  /// 3.511 px per dp）：
  ///
  /// | 量 | 参考图实测 |
  /// |---|---|
  /// | 轨道可见区 | 328 × 30 dp |
  /// | 轨道圆角 | ≈52px = **半高** → 胶囊 |
  /// | 选中段 | 42 × 27.6 dp，四角 r≈半高，**无描边** |
  ///
  /// 修前这里是 `radiusLg`(8) 的圆角矩形轨道 + 选中段 `dividerLine` 描边。
  /// 两个都错：轨道该是胶囊，选中段该无描边（边界只由明度差承担）。
  ///
  /// **用 `StadiumBorder` 而不是 `BorderRadius.circular(height/2)`**：轨道高度由
  /// 内容（字高 + padding）决定，写死半径会在字号变化时变成「圆角矩形」；
  /// `StadiumBorder` 由几何自身保证恒为半高。
  Widget _buildTrack(BuildContext context, Widget child) {
    final tokens = context.tokenColors;
    if (_usesPaperIndicator) {
      return Material(
        key: const ValueKey('segmented-paper-track'),
        type: MaterialType.transparency,
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.half),
          child: child,
        ),
      );
    }
    final bool isDark = context.isDarkMode;
    final shape = StadiumBorder(
      side: BorderSide(
        color: isDark ? tokens.dividerSubtle : tokens.dividerLine,
        width: AppSpacing.dividerWidth,
      ),
    );
    final color = isDark ? tokens.groupTabSurface : tokens.pillFilterBg;
    final content = Padding(
      padding: const EdgeInsets.all(AppSpacing.half),
      child: child,
    );
    return Material(
      shape: shape,
      color: color,
      clipBehavior: Clip.antiAlias,
      child: content,
    );
  }

  /// 横向滚动布局（带首尾渐隐；渐隐叠加层不拦截点击）。
  ///
  /// 尾段（`insetTrailing`）在滚动内容里，是行末最后一个成员：
  /// 它紧跟最后一段，分组多时随内容滚到尾部，因此不保证始终可见。
  Widget _buildScrollable(
    BuildContext context,
    ColorScheme colorScheme, {
    double? visualInset,
  }) {
    final tokens = context.tokenColors;
    // 滚动分支独占控制器；等分/自适应分支不需要。
    _scrollController ??= ScrollController()..addListener(_scheduleScrollSync);
    final controller = _scrollController!;
    // 布局改变视口大小时，即使滚动位置未变也更新可见交集。
    _scheduleScrollSync();
    return _buildTrack(
      context,
      LayoutBuilder(
        builder: (context, constraints) {
          // 轨道保持整条宽度（分组少时右侧留白仍然属于轨道）；内容按自身
          // 宽度左对齐排在轨道里，尾段紧跟最后一段。
          final trackWidth = constraints.maxWidth.isFinite
              ? constraints.maxWidth
              : 0.0;
          return Stack(
            children: [
              // 滚动区必须是 Stack 的**非定位**子项：它承担 Stack 的尺寸计算。
              // 若改成 Positioned.fill，Stack 只剩定位子项，在没有紧约束的
              // 父级（如 Column 里的分段条，高度无界）就会抛
              // 'size.isFinite' 断言，整屏白。
              SingleChildScrollView(
                key: _viewportKey,
                controller: controller,
                scrollDirection: Axis.horizontal,
                child: ConstrainedBox(
                  constraints: BoxConstraints(minWidth: trackWidth),
                  child: _buildThumbStack(
                    context,
                    visualInset: visualInset ?? AppSpacing.none,
                    row: Row(
                      children: [
                        ..._buildSegmentWidgets(
                          context,
                          colorScheme,
                          expand: false,
                          showSelectedDecoration: _selectedIndex() < 0,
                        ),
                        const SizedBox(width: AppSpacing.xs),
                      ],
                    ),
                  ),
                ),
              ),
              // 渐隐恒开：哪一侧确实还有内容就在哪一侧出现，不给开关。
              Positioned.fill(
                child: IgnorePointer(
                  child: Stack(
                    children: [
                      _buildFadeOverlay(
                        isLeft: true,
                        tokens: tokens,
                        inset: visualInset ?? AppSpacing.none,
                      ),
                      _buildFadeOverlay(
                        isLeft: false,
                        tokens: tokens,
                        inset: visualInset ?? AppSpacing.none,
                      ),
                    ],
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  /// 首尾渐隐宽度：左右两侧共用。
  static const double _fadeWidth = 28;

  /// 首尾渐隐覆盖层：条件渲染（无动画，天然满足 disableAnimations 退化），
  /// [IgnorePointer] 保证不拦截段点击。宽 28，从轨道底色渐变到透明。
  Widget _buildFadeOverlay({
    required bool isLeft,
    required PartnerTokenColors tokens,
    required double inset,
  }) {
    final visible = isLeft ? _showLeftFade : _showRightFade;
    if (!visible) return const SizedBox.shrink();
    final base = _usesPaperIndicator
        ? tokens.surfaceBase
        : context.isDarkMode
        ? tokens.groupTabSurface
        : tokens.pillFilterBg;
    return Positioned(
      left: isLeft ? 0 : null,
      right: isLeft ? null : 0,
      top: inset,
      bottom: inset,
      width: _usesPaperIndicator ? AppSpacing.lg : _fadeWidth,
      child: IgnorePointer(
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: isLeft ? Alignment.centerLeft : Alignment.centerRight,
              end: isLeft ? Alignment.centerRight : Alignment.centerLeft,
              colors: [base, base.withValues(alpha: 0)],
            ),
          ),
        ),
      ),
    );
  }

  /// 段圆角：**胶囊**（与轨道同一几何族）。
  ///
  /// 参考图实测（图 1/2）：选中段 42 × 27.6 dp，四角半径约等于段高一半，
  /// 读起来是胶囊而不是圆角矩形。旧值是 `radiusLg`(8)，在 28dp 高的段上
  /// 只剩「有点圆」的观感，与参考图并排一眼能看出不同。
  ///
  /// 用 [AppRadius.borderFull]（999）而不是写死「段高/2」：`RRect` 会把半径
  /// 自动夹到短边的一半，因此任何字号/行高下都恒为胶囊——写死数值会在
  /// 字号变化时退化成圆角矩形。
  BorderRadius _segmentRadius(BuildContext context) => AppRadius.borderFull;

  Color _paperIndicatorColor(PartnerTokenColors tokens) => tokens.primaryText;

  List<Widget> _buildSegmentWidgets(
    BuildContext context,
    ColorScheme colorScheme, {
    bool expand = true,
    bool showSelectedDecoration = true,
  }) {
    final List<Widget> widgets = [];
    final tokens = context.tokenColors;
    final paper = _usesPaperIndicator;
    for (int i = 0; i < widget.segments.length; i++) {
      final segment = widget.segments[i];
      final isSelected = widget.selected.contains(segment.value);
      void onTap() => widget.onSelectionChanged({segment.value});
      final onLongPress = segment.onLongPress == null
          ? null
          : () {
              // 段矩形：用该段的 GlobalKey 取实际布局盒，供浮卡锚定。
              final ctx = _segmentKeys[i].currentContext;
              final box = ctx?.findRenderObject() as RenderBox?;
              if (box == null || !box.attached) return;
              segment.onLongPress!(box.localToGlobal(Offset.zero) & box.size);
            };
      final padding = widget.placement == SegmentedPlacement.sharedToolRow
          ? const EdgeInsets.symmetric(
              horizontal: _toolTabInset,
              vertical: AppSpacing.xs,
            )
          : widget.placement == SegmentedPlacement.drawerTopRow ||
                widget.placement == SegmentedPlacement.calendarScale
          ? const EdgeInsets.symmetric(
              horizontal: AppSpacing.xs,
              vertical: AppSpacing.xs,
            )
          : const EdgeInsets.symmetric(
              horizontal: AppSpacing.sm,
              vertical: AppSpacing.xs,
            );

      // 段间不画竖线（2026-11-11 用户当面要求）。
      final Widget ink = paper
          ? _PaperSegmentInk(
              onTap: onTap,
              onLongPress: onLongPress,
              builder: (context, hovered, focused) => Container(
                constraints: const BoxConstraints(
                  minWidth: PartnerTheme.sizeTouchTarget,
                  minHeight: PartnerTheme.sizeTouchTarget,
                ),
                padding: padding,
                child: Center(
                  child: _PaperFocusRing(
                    focused: focused,
                    child: _buildSegmentLabel(
                      context,
                      segment,
                      isSelected,
                      tokens,
                      hovered: hovered,
                    ),
                  ),
                ),
              ),
            )
          : InkWell(
              customBorder: const StadiumBorder(),
              splashFactory: NoSplash.splashFactory,
              highlightColor: tokens.iconHoverBg,
              onLongPress: onLongPress,
              onTap: onTap,
              child: Container(
                padding: padding,
                child: Center(
                  child: _buildSegmentLabel(
                    context,
                    segment,
                    isSelected,
                    tokens,
                    hovered: false,
                  ),
                ),
              ),
            );

      Widget segmentWidget = Semantics(
        button: true,
        label: segment.label,
        selected: isSelected,
        inMutuallyExclusiveGroup: true,
        child: DecoratedBox(
          decoration: isSelected && showSelectedDecoration && !paper
              ? BoxDecoration(
                  color: tokens.surfaceCard,
                  borderRadius: _segmentRadius(context),
                )
              : const BoxDecoration(),
          child: Material(
            color: Colors.transparent,
            shape: paper ? null : const StadiumBorder(),
            clipBehavior: Clip.antiAlias,
            child: ink,
          ),
        ),
      );

      if (paper && isSelected && showSelectedDecoration) {
        segmentWidget = Stack(
          children: [
            segmentWidget,
            Positioned(
              bottom: _paperIndicatorBaseline - AppSpacing.half / 2,
              left: 0,
              right: 0,
              child: IgnorePointer(
                child: Center(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: _paperIndicatorColor(tokens),
                      borderRadius: AppRadius.borderFull,
                    ),
                    child: SizedBox(
                      width: _paperIndicatorWidth,
                      height: AppSpacing.half,
                    ),
                  ),
                ),
              ),
            ),
          ],
        );
      }
      segmentWidget = segment.withTooltip(segmentWidget);
      if (expand) {
        segmentWidget = Expanded(child: segmentWidget);
      } else {
        segmentWidget = IntrinsicWidth(child: segmentWidget);
      }

      // 滚动定位锚点：包在最外层（IntrinsicWidth 之外也成立，
      // Expanded 分支用不到但包一层无害）。
      segmentWidget = KeyedSubtree(key: _segmentKeys[i], child: segmentWidget);

      widgets.add(segmentWidget);
    }

    // 轨道内尾段（「添加」）：排在最后一段之后，与普通段同级。
    // 它属于内容流而不是固定锚点：分组少时紧跟「全部」，分组多到溢出时
    // 随内容一起滚到尾部，因此不保证始终可见。
    if (widget.insetTrailing != null) {
      widgets.add(_buildInsetTrailing(context));
    }
    return widgets;
  }

  /// 轨道内尾段：无描边无底色，与普通段同级，只放调用方传入的图标。
  ///
  /// 不做虚线框的理由：线框会读作「一个可选中的空位」，而它与分组同级
  /// 之后，唯一需要表达的就是「这里能新建分组」——一个主题色加号即可。
  ///
  /// 不给固定宽度、也不在此叠 [MinTouchTarget]：48 的最小触控区会向左右
  /// 各溢出 8，抢走相邻分组胶囊边缘的点击。尺寸与命中区由调用方决定，
  /// 这里只补「与最后一段的间距」。
  Widget _buildInsetTrailing(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(
        left: _AppSegmentedControlState._insetTrailingGap,
      ),
      child: Semantics(
        label: '添加分组',
        button: true,
        child: widget.insetTrailing,
      ),
    );
  }

  /// 单选且至少两段时的选中下标；多选或无选中返回 -1（此时不画滑块）。
  int _selectedIndex() {
    if (widget.selected.length != 1 || widget.segments.length < 2) return -1;
    for (int i = 0; i < widget.segments.length; i++) {
      if (widget.selected.contains(widget.segments[i].value)) return i;
    }
    return -1;
  }

  /// 轨道底层滑块 + 段行：等分、横向滚动、自适应三种布局共用。
  ///
  /// 滑块几何来自段矩形实测（[_evaluateThumb]），因此三种布局的选中底色
  /// 走同一条路径，不会出现有的布局滑动、有的布局瞬切。滑块画在内容
  /// 坐标系里，横向滚动时随内容一起移动。
  Widget _buildThumbStack(
    BuildContext context, {
    required Widget row,
    StackFit fit = StackFit.loose,
    double visualInset = AppSpacing.none,
  }) {
    if (_selectedIndex() < 0) return row;
    return _ThumbStack(
      key: _thumbStackKey,
      fit: fit,
      onGeometry: () {
        _scheduleThumbEvaluate();
        _scheduleScrollSync();
      },
      children: <Widget>[
        Positioned.fill(
          child: IgnorePointer(
            child: RepaintBoundary(
              key: const ValueKey<String>('segmented_thumb'),
              child: CustomPaint(
                painter: _ThumbPainter(
                  geometry: _thumbGeometry,
                  animation: _thumbController,
                  curve: MotionHelper.effectiveCurve(
                    context,
                    Curves.easeOutCubic,
                  ),
                  color: _usesPaperIndicator
                      ? _paperIndicatorColor(context.tokenColors)
                      : context.tokenColors.surfaceCard,
                  visualInset: visualInset,
                  paperIndicator: _usesPaperIndicator,
                  paperIndicatorWidth: _paperIndicatorWidth,
                ),
              ),
            ),
          ),
        ),
        row,
      ],
    );
  }

  /// 排队在帧后量滑块几何（布局期间不允许读非子节点的尺寸）。
  void _scheduleThumbEvaluate() {
    if (_thumbEvaluateScheduled) return;
    _thumbEvaluateScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _thumbEvaluateScheduled = false;
      if (!mounted) return;
      _evaluateThumb(_thumbStackKey.currentContext?.findRenderObject());
    });
  }

  /// 量目标段在滑块层里的矩形并推进滑块（帧后调用）。
  ///
  /// - 首次或纯重排：直接落位，不补间；
  /// - 选中项变化，或动画进行中目标又变了：从当前可见位置续接到新目标，
  ///   中途换目标不跳；
  /// - 多选或无选中：撤掉滑块，各段回到自绘选中底色。
  void _evaluateThumb(RenderObject? stackObject) {
    final int index = _selectedIndex();
    if (index < 0) {
      _thumbAnimatePending = false;
      if (_thumbGeometry.value != null) _thumbGeometry.value = null;
      return;
    }
    final RenderBox? stack = stackObject as RenderBox?;
    final RenderBox? segment =
        _segmentKeys[index].currentContext?.findRenderObject() as RenderBox?;
    if (stack == null ||
        segment == null ||
        !stack.attached ||
        !segment.attached ||
        !stack.hasSize ||
        !segment.hasSize) {
      return;
    }
    final bool animate = _thumbAnimatePending;
    _thumbAnimatePending = false;
    final Rect target =
        segment.localToGlobal(Offset.zero, ancestor: stack) & segment.size;
    final _ThumbGeometry? current = _thumbGeometry.value;
    if (current == null) {
      _thumbGeometry.value = _ThumbGeometry(from: target, to: target);
      return;
    }
    if (current.to == target) return;
    if (animate || _thumbController.isAnimating) {
      final double t = MotionHelper.effectiveCurve(
        context,
        Curves.easeOutCubic,
      ).transform(_thumbController.value.clamp(0.0, 1.0));
      _thumbGeometry.value = _ThumbGeometry(from: current.at(t), to: target);
      _thumbController.duration = MotionHelper.effectiveDuration(
        context,
        CockpitCardTokens.modeSwitchDuration,
      );
      _thumbController.forward(from: 0);
    } else {
      _thumbGeometry.value = _ThumbGeometry(from: target, to: target);
    }
  }
}
