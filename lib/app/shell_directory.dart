import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../core/extensions/context_extension.dart';
import '../core/shell/shell_chrome_signal.dart';
import '../widgets/common/partner_directory.dart';
import '../widgets/common/swipe_action_card.dart';

/// 正文右划不拉出目录的一级页。
///
/// 日历整页横向翻页与「右划出目录」同向，任何位置都不抢；顶栏按钮仍走同一个
/// 目录入口，只禁用正文手势。
const Set<String> kDirectoryBodySwipeBlockedWires = <String>{'calendar'};

class ShellDirectory extends StatefulWidget {
  const ShellDirectory({
    super.key,
    required this.wire,
    required this.canOpen,
    required this.slots,
    required this.body,
    required this.bar,
  });
  final String wire;
  final bool Function() canOpen;
  final Map<String, DirectorySlot> slots;
  final Widget body, bar;
  @override
  State<ShellDirectory> createState() => ShellDirectoryState();
}

class ShellDirectoryState extends State<ShellDirectory>
    with SingleTickerProviderStateMixin {
  late final _motion = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 260),
  );
  static const _travel = .82;

  Widget? _panel;
  final _panelFocus = FocusNode(debugLabel: 'directory');
  int? _pointer;
  Offset _origin = Offset.zero;
  double _initial = 0;
  bool _claimed = false;
  bool _closing = false;
  VelocityTracker? _velocity;
  Duration _downAt = Duration.zero;

  @override
  void didUpdateWidget(ShellDirectory oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.wire != oldWidget.wire) {
      _resetPointer();
      _motion.reset();
      _panel = null;
    }
  }

  @override
  void dispose() {
    _panelFocus.dispose();
    _motion.dispose();
    super.dispose();
  }

  DirectoryBuilder? get _builder => widget.slots[widget.wire]?.builder;

  bool get _enabled =>
      _builder != null &&
      widget.canOpen() &&
      !shellNavHidden.value &&
      ModalRoute.isCurrentOf(context) != false;

  /// 正文右划是否归本页目录：二级页压栈、按钮未注册、该页整页横滑时都不归。
  bool get _bodySwipeAllowed =>
      _enabled && !kDirectoryBodySwipeBlockedWires.contains(widget.wire);

  void _prepare() {
    if (_panel != null) return;
    FocusScope.of(context).unfocus();
    _panel = _builder?.call(close);
    if (_panel != null) _panelFocus.requestFocus();
  }

  void _settle(bool show) {
    final target = show ? 1.0 : 0.0;
    if (MediaQuery.disableAnimationsOf(context)) {
      _motion.value = target;
    } else {
      _motion.animateTo(target, curve: Curves.easeOutCubic);
    }
  }

  void open() {
    if (!_enabled) return;
    _prepare();
    _settle(true);
  }

  bool close() {
    if (!mounted || (_motion.value == 0 && !_motion.isAnimating)) return false;
    FocusScope.of(context).unfocus();
    _settle(false);
    return true;
  }

  // 开合使用同一条指针轨迹。交办卡片可以继续响应左划，目录不等
  // Dismissible 放弃手势，也不接管系统返回、文字选区和横向列表。
  bool _reserved(PointerDownEvent event) {
    final result = HitTestResult();
    GestureBinding.instance.hitTestInView(result, event.position, event.viewId);
    for (final entry in result.path) {
      final target = entry.target;
      if (target is RenderEditable) return true;
      if (target is RenderViewportBase && target.axis == Axis.horizontal) {
        return true;
      }
    }
    return false;
  }

  void _down(PointerDownEvent event) {
    if (_pointer != null || event.buttons != kPrimaryButton) return;
    _closing = _motion.value > .5;
    if (!_closing && (!_bodySwipeAllowed || SwipeActionCard.anyExpanded)) {
      return;
    }
    if (_closing && ModalRoute.isCurrentOf(context) == false) return;
    final edges = MediaQuery.systemGestureInsetsOf(context);
    if (event.localPosition.dx < edges.left ||
        event.localPosition.dx > context.size!.width - edges.right ||
        _reserved(event)) {
      return;
    }
    _pointer = event.pointer;
    _origin = event.position;
    _initial = _motion.value;
    _downAt = event.timeStamp;
    _velocity = VelocityTracker.withKind(event.kind)
      ..addPosition(event.timeStamp, event.position);
  }

  void _move(PointerMoveEvent event) {
    if (_pointer != event.pointer) return;
    final offset = event.position - _origin;
    _velocity?.addPosition(event.timeStamp, event.position);
    if (!_claimed) {
      if (event.timeStamp - _downAt > kLongPressTimeout ||
          SwipeActionCard.consumedPointer == event.pointer) {
        _resetPointer();
        return;
      }
      final dx = _closing ? -offset.dx : offset.dx;
      final dy = offset.dy.abs();
      if (dx < -kTouchSlop || dy >= kTouchSlop * 1.5 && dy > dx.abs() * 1.35) {
        _resetPointer();
        return;
      }
      if (dx < kTouchSlop || dx < dy * .95) return;
      if (!_closing && !_bodySwipeAllowed) {
        _resetPointer();
        return;
      }
      _motion.stop();
      _prepare();
      if (_panel == null) {
        _resetPointer();
        return;
      }
      _claimed = true;
    }
    _motion.value = (_initial + offset.dx / (context.size!.width * _travel))
        .clamp(0.0, 1.0);
  }

  void _up(PointerEvent event) {
    if (_pointer != event.pointer) return;
    if (_claimed) {
      final velocity =
          (_velocity?.getVelocity().pixelsPerSecond.dx ?? 0) *
          (_closing ? -1 : 1);
      final distance = (event.position.dx - _origin.dx) * (_closing ? -1 : 1);
      final threshold = (context.size!.width * .16).clamp(56.0, 76.0);
      final change =
          event is PointerUpEvent &&
          velocity > -400 &&
          (distance >= threshold || velocity >= 360 && distance >= kTouchSlop);
      _settle(_closing ? !change : change);
    }
    _resetPointer();
  }

  void _resetPointer() {
    _pointer = null;
    _velocity = null;
    _claimed = false;
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    // Preserve the page's palette and layout, including the navigation safe area.
    // The directory owns only the exposed background, outside the moving page.
    final content = Scaffold(
      body: widget.body,
      bottomNavigationBar: AnimatedBuilder(
        animation: _motion,
        child: widget.bar,
        builder: (_, child) => Opacity(
          opacity: (1 - _motion.value * 2).clamp(0.0, 1.0),
          child: child,
        ),
      ),
    );
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: _down,
      onPointerMove: _move,
      onPointerUp: _up,
      onPointerCancel: _up,
      child: AnimatedBuilder(
        animation: _motion,
        child: content,
        builder: (context, child) {
          final t = _motion.value;
          final active = t > 0;
          final radius = BorderRadius.circular(
            context.shape.radius2xl * 1.5 * t,
          );
          final width = MediaQuery.sizeOf(context).width;
          if (!active && !_motion.isAnimating) _panel = null;
          return ColoredBox(
            color: colors.surfaceRaised,
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (active)
                  Positioned(
                    left: 0,
                    top: 0,
                    bottom: 0,
                    width: width * _travel,
                    child: CallbackShortcuts(
                      bindings: {
                        const SingleActivator(LogicalKeyboardKey.escape): close,
                      },
                      child: Focus(
                        focusNode: _panelFocus,
                        child: _panel ?? const SizedBox.shrink(),
                      ),
                    ),
                  ),
                ExcludeFocus(
                  key: const ValueKey('shell.foreground'),
                  excluding: active,
                  child: ExcludeSemantics(
                    excluding: active,
                    child: IgnorePointer(
                      ignoring: active,
                      child: Transform.translate(
                        offset: Offset(width * _travel * t, 0),
                        child: Transform.scale(
                          alignment: Alignment.centerLeft,
                          scale: 1 - t * .06,
                          child: ClipRRect(
                            borderRadius: radius,
                            clipBehavior: active ? Clip.antiAlias : Clip.none,
                            // 独立重绘层：抽屉位移与圆角裁切每帧都在变，
                            // 不加这一层会连带整页（事项数据多时尤其重）重绘，
                            // 表现为目录滑出后文字迟迟不出现。
                            child: RepaintBoundary(
                              key: const ValueKey<String>(
                                'shell.foreground.paint',
                              ),
                              child: child,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                if (active)
                  Positioned(
                    left: width * _travel * t,
                    top: 0,
                    bottom: 0,
                    right: 0,
                    child: Semantics(
                      button: true,
                      label: '关闭目录',
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: close,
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
}
