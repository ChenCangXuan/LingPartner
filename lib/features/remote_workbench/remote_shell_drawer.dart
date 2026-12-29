/// 远控工作台抽屉手势外壳（v1.7-W2，契约依据 docs/spec/08-界面与在场.md §8.17.1 / §8.17.2，任务书 §3 / §4.1）。
///
/// 抽屉是对话主视图上的同层浮层而不是前置页，整屏右滑即可拉出，
/// 因此不使用 Scaffold.drawer（后者只认屏幕左缘的窄条拖拽）。
/// 本文件只负责手势、遮罩、视差与面板位移；抽屉内容由调用方通过 drawer 传入，
/// 面板内不再包裹滚动容器，避免与内容自身的滚动抢手势竞技场。
/// 打开状态以动画真正结束（completed / dismissed）为准，中间态不算打开。
library;

import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../../core/accessibility/motion_helper.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_elevation.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/smooth_corner.dart';
import '../../widgets/common/min_touch_target.dart';

/// 抽屉面板宽度占屏宽比例（契约 docs/spec/08-界面与在场.md §8.17.2「宽度」）。
/// 360dp 屏 309.6dp、遮罩余 50.4dp；412dp 屏 354.3dp、遮罩余 57.7dp。
/// 几何单测锁定面板宽 = 屏宽 × 该系数；仓内禁止另写旧比例作为抽屉宽度。
const double kRemoteShellDrawerWidthFactor = 0.86;

/// 抽屉外壳控制器：供祖先页面与对话区子树统一调用开合。
class RemoteShellDrawerController {
  RemoteShellDrawerController(this._state);

  final RemoteShellDrawerHostState _state;

  Future<void> open() => _state.open();

  Future<void> close() => _state.close();

  bool get isOpen => _state.isOpen;

  double get progress => _state.progress;
}

/// 远控工作台抽屉手势承载组件。
class RemoteShellDrawerHost extends StatefulWidget {
  const RemoteShellDrawerHost({
    super.key,
    required this.child,
    required this.drawer,
    this.blendBackdropIntoPagePaper = false,
    this.widthFactor = kRemoteShellDrawerWidthFactor,
    this.openThresholdFactor = 0.28,
    this.closeVelocity = -700,
    this.onOpened,
    this.onClosed,
  });

  /// 对话区（被遮罩与视差影响）。
  final Widget child;

  /// 抽屉内容。
  final Widget drawer;

  /// 只绘制后景退让，原遮罩仍负责抽屉外点击。
  final bool blendBackdropIntoPagePaper;

  /// 面板宽度占屏宽比例。
  final double widthFactor;

  /// 松手位移阈值占面板宽比例。
  final double openThresholdFactor;

  /// 左滑关闭的横向速度阈值。
  final double closeVelocity;

  final VoidCallback? onOpened;
  final VoidCallback? onClosed;

  /// 供祖先页面用 GlobalKey 直接取状态（顶栏菜单键与硬件返回都走它）。
  @override
  RemoteShellDrawerHostState createState() => RemoteShellDrawerHostState();

  /// 取最近的抽屉承载组件状态；不存在时返回 null。
  static RemoteShellDrawerHostState? maybeStateOf(BuildContext context) {
    return context.findAncestorStateOfType<RemoteShellDrawerHostState>();
  }

  /// 供 child 子树内的组件取控制器；不存在时返回 null。
  static RemoteShellDrawerController? maybeOf(BuildContext context) {
    return maybeStateOf(context)?.controller;
  }
}

/// 单个指针的横纵意图累计与锁存（按 pointerId 分流，第二指落下不重置第一指）。
class _PointerIntent {
  double accumX = 0;
  double accumY = 0;

  /// 是否已经表过态（任一轴超过 slop 即按占优轴锁存）。
  bool decided = false;

  /// 表态结果：true = 纵向让位，false = 横向归抽屉。
  bool vertical = false;

  /// 是否已经用掉唯一一次改判机会。
  bool flipped = false;

  /// 累计位移超过 2× slop 后永久锁死，不再改判。
  bool locked = false;

  /// 指针已抬起或取消：留到下一次落指时统一清掉，保证松手结算还读得到锁存结果。
  bool released = false;
}

/// 抽屉承载组件状态：手势、动画与进度都在这里收敛。
class RemoteShellDrawerHostState extends State<RemoteShellDrawerHost>
    with SingleTickerProviderStateMixin {
  /// 对话区侧移视差，取间距令牌（12dp）。
  static const double _parallaxDp = AppSpacing.md;

  static const Duration _animationDuration = Duration(milliseconds: 240);
  static const double _flingOpenVelocity = 700;
  static const double _scrimMaxAlpha = 0.4;
  static const String _panelKey = 'remote.shell.drawer.panel';
  static const String _scrimKey = 'remote.shell.drawer.scrim';
  static const String _contentKey = 'remote.shell.drawer.content';

  late final AnimationController _animation;
  late final RemoteShellDrawerController _drawerController;

  ThemeData? _lightPanelThemeSource;
  ThemeData? _lightPanelTheme;

  bool _settledOpen = false;
  bool _outerDragRejected = false;
  int? _panelPointerId;
  double _dragStartValue = 0;
  double _dragAccum = 0;
  double _panelStartValue = 0;
  double _panelAccum = 0;
  bool _childDragActive = false;
  double _lastDrawerWidth = 0;

  /// 面板内纵向拖拽中（抽屉里长按工作区排序时置位）。
  ///
  /// 为真时面板既不跟手位移也不按横向结算：否则长按后纵向拖拽会顺带把抽屉推开，
  /// 与横向开合抢同一次手势。解除由使用方在 PointerUp 之后一帧调用。
  bool _panelVerticalDragLocked = false;

  /// 每个 pointerId 一份累计与锁存，互不干扰。
  final Map<int, _PointerIntent> _pointerIntents = <int, _PointerIntent>{};

  /// 外层横向拖拽与选区转交手势取用的主指针。
  int? _primaryPointerId;

  /// 系统手势设置：didChangeDependencies 缓存一次，指针回调里不再逐帧查 MediaQuery。
  DeviceGestureSettings _gestureSettings = const DeviceGestureSettings();

  RemoteShellDrawerController get controller => _drawerController;

  bool get isOpen => _settledOpen;

  /// 置/解除「面板内纵向拖拽中」。
  void lockPanelVerticalDrag(bool locked) {
    if (_panelVerticalDragLocked == locked) return;
    _panelVerticalDragLocked = locked;
    if (!locked) return;
    // 置位时立刻把面板指针接管放下，回到手势前的位置。
    _panelPointerId = null;
    _panelAccum = 0;
    _animation.value = _settledOpen ? 1 : 0;
  }

  double get progress => _animation.value;

  @override
  void initState() {
    super.initState();
    _animation = AnimationController(
      vsync: this,
      duration: _animationDuration,
      value: 0,
    );
    _animation.addStatusListener(_handleAnimationStatus);
    _drawerController = RemoteShellDrawerController(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _gestureSettings = MediaQuery.gestureSettingsOf(context);
    _animation.duration = MotionHelper.effectiveDuration(
      context,
      _animationDuration,
    );
  }

  @override
  void dispose() {
    _animation.removeStatusListener(_handleAnimationStatus);
    _animation.dispose();
    super.dispose();
  }

  void _handleAnimationStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed && !_settledOpen) {
      _settledOpen = true;
      widget.onOpened?.call();
    } else if (status == AnimationStatus.dismissed && _settledOpen) {
      _settledOpen = false;
      widget.onClosed?.call();
    }
  }

  Future<void> open() {
    unawaited(_animation.forward());
    return Future<void>.value();
  }

  Future<void> close() {
    unawaited(_animation.reverse());
    return Future<void>.value();
  }

  Future<void> toggle() => _settledOpen ? close() : open();

  /// 打开态松手结算：位移超过阈值或快速左甩即关闭。
  @visibleForTesting
  static bool shouldCloseOnRelease({
    required double movedLeft,
    required double drawerWidth,
    required double velocityX,
    required double openThresholdFactor,
    required double closeVelocity,
  }) {
    return movedLeft > drawerWidth * openThresholdFactor ||
        velocityX < closeVelocity;
  }

  /// 关闭态松手结算：位移超过阈值或快速右甩即打开。
  @visibleForTesting
  static bool shouldOpenOnRelease({
    required double movedRight,
    required double drawerWidth,
    required double velocityX,
    required double openThresholdFactor,
  }) {
    return movedRight > drawerWidth * openThresholdFactor ||
        velocityX > _flingOpenVelocity;
  }

  _PointerIntent _intentFor(int pointerId) =>
      _pointerIntents.putIfAbsent(pointerId, () => _PointerIntent());

  _PointerIntent? get _primaryIntent =>
      _primaryPointerId == null ? null : _pointerIntents[_primaryPointerId!];

  double _hitSlopFor(PointerDeviceKind kind) =>
      computeHitSlop(kind, _gestureSettings);

  /// 横纵表态：任一轴累计超过系统 slop 即按占优轴锁存（不是两轴都超才表态）。
  ///
  /// 首次表态之后、累计位移未超过 2× slop 之前允许翻转一次；超过 2× slop 永久锁死。
  /// [pendingDelta] 是当前事件尚未累进 [_PointerIntent] 的位移（面板指针先于根监听器收到事件）。
  void _decideVerticalIntent(
    _PointerIntent intent,
    PointerDeviceKind kind, {
    Offset pendingDelta = Offset.zero,
  }) {
    if (intent.locked) return;
    final double slop = _hitSlopFor(kind);
    final double ax = (intent.accumX + pendingDelta.dx).abs();
    final double ay = (intent.accumY + pendingDelta.dy).abs();
    if (ax <= slop && ay <= slop) return;
    final bool vertical = ay > ax;
    final double dominant = ax > ay ? ax : ay;
    final bool beyondWindow = dominant > slop * 2;
    if (!intent.decided) {
      intent.decided = true;
      intent.vertical = vertical;
    } else if (!beyondWindow && !intent.flipped && vertical != intent.vertical) {
      intent.vertical = vertical;
      intent.flipped = true;
    }
    if (beyondWindow) intent.locked = true;
  }

  void _handleRootPointerDown(PointerDownEvent event) {
    _pointerIntents.removeWhere((int _, _PointerIntent i) => i.released);
    _pointerIntents[event.pointer] = _PointerIntent();
    final _PointerIntent? current = _primaryIntent;
    if (current == null || current.released) {
      _primaryPointerId = event.pointer;
    }
  }

  void _handleRootPointerMove(PointerMoveEvent event) {
    final _PointerIntent intent = _intentFor(event.pointer);
    intent.accumX += event.delta.dx;
    intent.accumY += event.delta.dy;
  }

  void _handleRootPointerUp(PointerUpEvent event) {
    _pointerIntents[event.pointer]?.released = true;
  }

  void _handleRootPointerCancel(PointerCancelEvent event) {
    _pointerIntents[event.pointer]?.released = true;
  }

  void _handleDragDown(DragDownDetails details) {
    // 面板内的水平手势交给面板旁路处理，避免与面板内的列表重复结算。
    _outerDragRejected =
        _settledOpen && details.globalPosition.dx < _lastDrawerWidth;
  }

  void _handleDragStart(DragStartDetails details) {
    if (_outerDragRejected) return;
    _dragStartValue = _animation.value;
    _dragAccum = 0;
  }

  void _handleDragUpdate(DragUpdateDetails details, double drawerWidth) {
    if (_outerDragRejected) return;
    final _PointerIntent? intent = _primaryIntent;
    if (intent != null) {
      _decideVerticalIntent(
        intent,
        details.kind ?? PointerDeviceKind.touch,
      );
      if (intent.vertical) return;
    }
    final double dx = details.delta.dx;
    if (!_settledOpen && dx <= 0) return;
    _dragAccum += dx;
    _animation.value =
        (_dragStartValue + _dragAccum / drawerWidth).clamp(0.0, 1.0);
  }

  void _handleDragEnd(DragEndDetails details, double drawerWidth) {
    if (_outerDragRejected) return;
    _settleDrag(
      moved: _dragAccum,
      velocityX: details.primaryVelocity ?? 0,
      drawerWidth: drawerWidth,
      verticalRejected: _primaryIntent?.vertical ?? false,
    );
  }

  void _handlePanelPointerDown(PointerDownEvent event) {
    // 第二指落下不抢第一指的面板拖拽，也不重置它的累计与锁存。
    if (_panelPointerId != null) return;
    _panelPointerId = event.pointer;
    _panelAccum = 0;
    _panelStartValue = _animation.value;
  }

  void _handlePanelPointerMove(PointerMoveEvent event) {
    if (_panelVerticalDragLocked) return;
    if (_panelPointerId != event.pointer) return;
    final _PointerIntent intent = _intentFor(event.pointer);
    _decideVerticalIntent(intent, event.kind, pendingDelta: event.delta);
    if (intent.vertical) return;
    final double dx = event.delta.dx;
    if (!_settledOpen && dx <= 0) return;
    _panelAccum += dx;
    _animation.value =
        (_panelStartValue + _panelAccum / _lastDrawerWidth).clamp(0.0, 1.0);
  }

  void _handlePanelPointerUp(PointerUpEvent event) {
    if (_panelPointerId != event.pointer) return;
    _settlePanelDrag();
  }

  void _handlePanelPointerCancel(PointerCancelEvent event) {
    if (_panelPointerId != event.pointer) return;
    _settlePanelDrag();
  }

  void _settlePanelDrag() {
    final int? pointerId = _panelPointerId;
    if (pointerId == null) return;
    if (_panelVerticalDragLocked) {
      // 纵向拖拽锁着：不按横向结算，也不动抽屉。
      _panelPointerId = null;
      return;
    }
    _panelPointerId = null;
    _settleDrag(
      moved: _panelAccum,
      velocityX: 0,
      drawerWidth: _lastDrawerWidth,
      verticalRejected: _pointerIntents[pointerId]?.vertical ?? false,
    );
  }

  void _settleDrag({
    required double moved,
    required double velocityX,
    required double drawerWidth,
    required bool verticalRejected,
  }) {
    if (verticalRejected) {
      // 竖向手势让位，回到手势前的状态，不按横向结算。
      if (_settledOpen) {
        open();
      } else {
        close();
      }
      return;
    }
    if (_settledOpen) {
      final bool shouldClose = shouldCloseOnRelease(
        movedLeft: -moved,
        drawerWidth: drawerWidth,
        velocityX: velocityX,
        openThresholdFactor: widget.openThresholdFactor,
        closeVelocity: widget.closeVelocity,
      );
      if (shouldClose) {
        close();
      } else {
        open();
      }
      return;
    }
    final bool shouldOpen = shouldOpenOnRelease(
      movedRight: moved,
      drawerWidth: drawerWidth,
      velocityX: velocityX,
      openThresholdFactor: widget.openThresholdFactor,
    );
    if (shouldOpen) {
      open();
    } else {
      close();
    }
  }

  /// 划词选区内的横向拖拽由 [RemoteMessageSelection] 经指针层转交进来。
  ///
  /// 选区自带的横向识别器在竞技场里抢先取胜，抽屉拿不到拖拽更新；
  /// 只有把同一段位移显式交回抽屉，消息区整列右滑才拉得开抽屉。
  void beginChildHorizontalDrag() {
    _childDragActive = true;
    _dragStartValue = _animation.value;
    _dragAccum = 0;
  }

  /// 只接受已经起手的那次拖拽：被竞技场判负的横向拖拽会走取消回调，
  /// 不能让上一段残留位移替它结算成打开。
  void updateChildHorizontalDrag(double deltaX) {
    if (!_childDragActive) return;
    _dragAccum += deltaX;
    _animation.value =
        (_dragStartValue + _dragAccum / _lastDrawerWidth).clamp(0.0, 1.0);
  }

  void endChildHorizontalDrag(double velocityX) {
    if (!_childDragActive) return;
    _childDragActive = false;
    _settleDrag(
      moved: _dragAccum,
      velocityX: velocityX,
      drawerWidth: _lastDrawerWidth,
      verticalRejected: _primaryIntent?.vertical ?? false,
    );
  }

  Widget _buildScrim(BuildContext context) {
    final double progress = _animation.value;
    if (progress == 0) return const SizedBox.shrink();
    return ColoredBox(
      key: const ValueKey<String>(_scrimKey),
      color: context.colorScheme.scrim.withValues(
        alpha: _scrimMaxAlpha * progress,
      ),
      child: MinTouchTarget(
        tooltip: '关闭抽屉',
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: close,
        ),
      ),
    );
  }

  Widget _buildBackdropPaper(BuildContext context, double height) {
    final double progress = _animation.value;
    if (progress == 0 || !height.isFinite || height <= AppSpacing.half) {
      return const SizedBox.shrink();
    }
    final Color paper = context.tokenColors.surfaceBase;
    final Color veil = paper.withValues(alpha: 0.46 * progress);
    final Color edge = paper.withValues(alpha: progress);
    final double fadeStart =
        (height - AppSpacing.space16 - AppSpacing.xl).clamp(0.0, height) /
        height;
    final double fadeEnd = (height - AppSpacing.half) / height;
    return IgnorePointer(
      child: ExcludeSemantics(
        child: ClipRect(
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: <Color>[veil, veil, edge, edge],
                stops: <double>[0, fadeStart, fadeEnd, 1],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPanelBody(BuildContext context) {
    final tokens = context.tokenColors;
    final ThemeData theme = Theme.of(context);
    final bool usePagePaper = theme.brightness == Brightness.light;
    final Color panelSurface = usePagePaper
        ? tokens.surfaceBase
        : tokens.drawerSurface;
    // A fresh extension would notify Scrollable and replace its position even
    // when only the recovery banner or drawer animation changed.
    ThemeData panelTheme = theme;
    if (usePagePaper) {
      final ThemeData? cached = _lightPanelTheme;
      final ThemeData? source = _lightPanelThemeSource;
      if (cached != null && (identical(source, theme) || source == theme)) {
        panelTheme = cached;
      } else {
        final Iterable<ThemeExtension<dynamic>> extensions =
            theme.extensions.values
                .where((extension) => extension.type != PartnerTokenColors)
                .followedBy(<PartnerTokenColors>[
                  tokens.copyWith(drawerSurface: tokens.surfaceBase),
                ]);
        panelTheme = theme.copyWith(extensions: extensions);
        _lightPanelThemeSource = theme;
        _lightPanelTheme = panelTheme;
      }
    }
    final BorderRadius radius = BorderRadius.only(
      topRight: Radius.circular(context.shape.radius2xl),
      bottomRight: Radius.circular(context.shape.radius2xl),
    );
    final SmoothRectangleBorder drawerShape = SmoothRectangleBorder(
      borderRadius: radius,
      side: BorderSide(
        color: usePagePaper ? tokens.dividerSubtle : tokens.dividerLine,
        width: AppSpacing.dividerWidth,
      ),
    );
    return DecoratedBox(
      decoration: smoothDecoration(
        borderRadius: radius,
        shadows: AppElevation.shadowMd(context),
      ),
      child: Material(
        key: const ValueKey<String>(_panelKey),
        color: panelSurface,
        elevation: 0,
        shape: drawerShape,
        clipBehavior: Clip.antiAlias,
        child: Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: _handlePanelPointerDown,
          onPointerMove: _handlePanelPointerMove,
          onPointerUp: _handlePanelPointerUp,
          onPointerCancel: _handlePanelPointerCancel,
          child: Theme(data: panelTheme, child: widget.drawer),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final double hostWidth = constraints.hasBoundedWidth
            ? constraints.maxWidth
            : MediaQuery.sizeOf(context).width;
        final double drawerWidth = hostWidth * widget.widthFactor;
        _lastDrawerWidth = drawerWidth;

        return Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: _handleRootPointerDown,
          onPointerMove: _handleRootPointerMove,
          onPointerUp: _handleRootPointerUp,
          onPointerCancel: _handleRootPointerCancel,
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onHorizontalDragDown: _handleDragDown,
            onHorizontalDragStart: _handleDragStart,
            onHorizontalDragUpdate: (DragUpdateDetails details) =>
                _handleDragUpdate(details, drawerWidth),
            onHorizontalDragEnd: (DragEndDetails details) =>
                _handleDragEnd(details, drawerWidth),
            child: Stack(
              fit: StackFit.expand,
              children: <Widget>[
                AnimatedBuilder(
                  animation: _animation,
                  builder: (BuildContext context, Widget? child) {
                    return Transform.translate(
                      key: const ValueKey<String>(_contentKey),
                      offset: Offset(_parallaxDp * _animation.value, 0),
                      child: widget.child,
                    );
                  },
                ),
                Positioned.fill(
                  child: AnimatedBuilder(
                    animation: _animation,
                    builder: (BuildContext context, Widget? child) =>
                        _buildScrim(context),
                  ),
                ),
                if (widget.blendBackdropIntoPagePaper)
                  Positioned.fill(
                    child: AnimatedBuilder(
                      animation: _animation,
                      builder: (BuildContext context, Widget? child) =>
                          _buildBackdropPaper(context, constraints.maxHeight),
                    ),
                  ),
                Positioned(
                  top: AppSpacing.none,
                  bottom: AppSpacing.none,
                  left: AppSpacing.none,
                  width: drawerWidth,
                  child: AnimatedBuilder(
                    animation: _animation,
                    builder: (BuildContext context, Widget? child) {
                      return Transform.translate(
                        offset: Offset(
                          -drawerWidth * (1 - _animation.value),
                          0,
                        ),
                        child: _buildPanelBody(context),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
