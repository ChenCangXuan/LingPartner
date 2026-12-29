import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import '../../core/theme/partner_theme.dart';

import '../../core/theme/app_icon_size.dart';
import 'package:flutter/services.dart';

import '../../core/theme/palette/palette_slots.dart';
import '../../core/theme/smooth_corner.dart';

class SwipeAction {
  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback onTriggered;

  const SwipeAction({
    required this.icon,
    required this.label,
    required this.color,
    required this.onTriggered,
  });
}

enum _DragDirection { none, horizontal, vertical }

class SwipeActionCard extends StatefulWidget {
  final Widget child;
  final List<SwipeAction> actions;
  final double actionWidth;
  final double threshold;
  final bool enabled;

  /// 宿主是否正在拖拽（长按确认之后到松手之前为 true）。
  ///
  /// 置 true 时本卡立即收起已展开的动作面板，并且本次指针的后续移动
  /// 一律不再累计横移、不再展开。为什么必须由宿主告知：长按拖拽与左滑
  /// 删除都挂在 Listener 上（不进手势竞技场），同一指针会同时喂给两者；
  /// 不显式掐断的话，拖起来那一刻手指的横向位移会被算成左滑，表现为
  /// 「一拖就露出删除」。
  final bool dragActive;

  const SwipeActionCard({
    super.key,
    required this.child,
    required this.actions,
    this.actionWidth = 80.0,
    this.threshold = 0.25,
    this.enabled = true,
    this.dragActive = false,
  });

  @override
  State<SwipeActionCard> createState() => _SwipeActionCardState();

  // ---- 静态协调入口（供宿主页面读取，实现手势仲裁与返回键收口）----
  //
  // 卡片之间的协调状态必须跨实例共享：同一指针会同时喂给父子两层卡片，
  // 谁先认领、谁闭嘴只能靠静态位决定。状态类本身是私有的，故在此开一层
  // 转发，避免页面去摸私有类型。

  /// 当前是否有卡片露着删除按钮。
  static bool get anyExpanded => _SwipeActionCardState.anyExpanded;

  /// 露着删除按钮的卡片数量。
  static int get expandedCount => _SwipeActionCardState.expandedCount;

  /// 本次手势被哪根指针的卡片消费了（抽屉据此让位）。
  static int? get consumedPointer => _SwipeActionCardState.consumedPointer;

  /// 清掉上一次手势残留的消费标记。
  static void resetConsumedPointer() =>
      _SwipeActionCardState.resetConsumedPointer();

  /// 收起所有已展开的卡片（返回键收口用）。
  static void collapseAll() => _SwipeActionCardState.collapseAll();
}

class _SwipeActionCardState extends State<SwipeActionCard>
    with TickerProviderStateMixin {
  late AnimationController _controller;
  double _dragDistance = 0.0;
  bool _isExpanded = false;

  static const double _dragThreshold = 12.0;
  static const double _verticalLockRatio = 1.2;
  static const double _reEvalMultiplier = 1.5;
  static const double _tapThreshold = 8.0;

  Offset? _pointerDownPosition;
  _DragDirection _dragDirection = _DragDirection.none;
  int? _activePointerId;
  bool _globalPointerListenerRegistered = false;
  int? _pressedActionIndex;

  ScrollPosition? _scrollPosition;

  static final Set<_SwipeActionCardState> _expandedCards = {};

  /// 当前横滑被哪张卡接管（同一指针唯一接管者）。
  ///
  /// 父子行是嵌套的：父行卡片包着子行卡片，同一个指针的 down/move 会沿
  /// 命中路径逐层分发给两层卡片，两层各自累计各自的横移量，于是左滑子
  /// 任务时子卡和父卡同时露出删除按钮，而子卡的删除又保持不住（父卡随
  /// 后也被判为展开）。命中路径由内向外、最内层先到，因此「先到者接管、
  /// 后来者忽略」就能让语义落在手指真正按住的那一行上。
  static _SwipeActionCardState? _activeClaim;

  /// 接管者持有的指针 id。
  static int? _claimPointer;

  /// 已被卡片消费掉的指针 id（收起已展开卡 / 累计左滑）。
  ///
  /// 抽屉宿主在横滑起手时拿本次指针 id 来比：被卡片消费过的这个指针
  /// 不能再拿去开抽屉，否则「右滑收起删除」会顺带把清单抽屉拉出来。
  /// 用指针 id 而不是布尔值，是为了不必依赖「谁先复位」——指针 id 天然
  /// 每次按下都不同，过期值不会误伤下一次手势。
  static int? _consumedPointer;

  /// 是否有卡片已展开（返回键与抽屉仲裁用）。
  static bool get anyExpanded => _expandedCards.isNotEmpty;

  /// 当前露着删除按钮的卡片数量（自动化快照用）。
  static int get expandedCount => _expandedCards.length;

  /// 已被卡片消费的指针 id（抽屉仲裁用）。
  static int? get consumedPointer => _consumedPointer;

  /// 新指针按下时清空消费标记（由宿主在外层 Listener 的 down 里调）。
  ///
  /// 不清的话，上一次「左滑删除」的标记会残留，下一次在空白处右滑开
  /// 抽屉就会被这次过期的消费挡住。
  static void resetConsumedPointer() => _consumedPointer = null;

  /// 被拖拽征用、本卡必须闭嘴的指针 id（与上面的消费语义相反：
  /// 消费是「本卡在用手势」，屏蔽是「别人在用，本卡别动」）。
  static int? _blockedPointer;

  /// 收起所有已展开的卡片（返回键收口用）。
  static void collapseAll() {
    for (final card in _expandedCards.toList()) {
      if (card.mounted) {
        card._animateToInitial();
      }
    }
  }

  double get maxDragDistance => widget.actions.length * widget.actionWidth;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: PartnerTheme.normal,
    );
  }

  @override
  void didUpdateWidget(covariant SwipeActionCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.dragActive && !oldWidget.dragActive) {
      collapseForDrag();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final newScrollPosition = Scrollable.maybeOf(context)?.position;
    if (newScrollPosition != _scrollPosition) {
      _scrollPosition?.removeListener(_onParentScroll);
      _scrollPosition = newScrollPosition;
      _scrollPosition?.addListener(_onParentScroll);
    }
  }

  void _onParentScroll() {
    if (_isExpanded) {
      _animateToInitial();
    }
  }

  @override
  void dispose() {
    _scrollPosition?.removeListener(_onParentScroll);
    _scrollPosition = null;
    _unregisterGlobalPointerListener();
    _expandedCards.remove(this);
    _releaseClaim();
    _controller.dispose();
    super.dispose();
  }

  void _registerGlobalPointerListener() {
    if (_globalPointerListenerRegistered) return;
    _globalPointerListenerRegistered = true;
    GestureBinding.instance.pointerRouter.addGlobalRoute(_handleGlobalPointer);
  }

  void _unregisterGlobalPointerListener() {
    if (!_globalPointerListenerRegistered) return;
    _globalPointerListenerRegistered = false;
    GestureBinding.instance.pointerRouter.removeGlobalRoute(_handleGlobalPointer);
  }

  void _handleGlobalPointer(PointerEvent event) {
    if (!_isExpanded || event is! PointerDownEvent) return;
    if (!mounted) return;
    final renderBox = context.findRenderObject() as RenderBox;
    final localPos = renderBox.globalToLocal(event.position);
    if (localPos.dx < 0 ||
        localPos.dx > renderBox.size.width ||
        localPos.dy < 0 ||
        localPos.dy > renderBox.size.height) {
      _animateToInitial();
    }
  }

  void _closeOtherExpandedCards() {
    for (final card in _expandedCards.toList()) {
      if (card != this && card._isExpanded && card.mounted) {
        card._animateToInitial();
      }
    }
  }

  /// 宿主开始拖拽时调用：立即收起已展开的面板，并把本次指针标记为
  /// 已被消费，直到抬起都不再响应横移。
  void collapseForDrag() {
    final pointer = _activePointerId ?? _claimPointer;
    if (pointer != null) {
      _blockedPointer = pointer;
    }
    _dragDirection = _DragDirection.none;
    if (_isExpanded || _dragDistance > 0) {
      _animateToInitial();
    }
  }

  void _releaseClaim() {
    if (identical(_activeClaim, this)) {
      _activeClaim = null;
      _claimPointer = null;
    }
  }

  void _handlePointerDown(PointerDownEvent event) {
    if (_activePointerId != null) return;
    // 同一指针只允许一张卡接管：父子行嵌套时最内层先到，父行让位。
    // 上一个指针的 up 若丢（例如手势被系统吞掉），这里按指针 id 兜底接管。
    final claim = _activeClaim;
    if (claim != null && claim != this && claim.mounted) {
      if (_claimPointer == event.pointer) return;
    }
    _activeClaim = this;
    _claimPointer = event.pointer;
    _activePointerId = event.pointer;
    _pointerDownPosition = event.position;
    _dragDirection = _DragDirection.none;
  }

  void _handlePointerMove(PointerMoveEvent event) {
    if (!widget.enabled || widget.actions.isEmpty) return;
    if (_pointerDownPosition == null || _activePointerId != event.pointer) return;
    // 本次指针已被拖拽接管，或宿主正处于拖拽相位：不再累计横移。
    if (widget.dragActive || _blockedPointer == event.pointer) return;

    final cumulativeDx = (event.position.dx - _pointerDownPosition!.dx).abs();
    final cumulativeDy = (event.position.dy - _pointerDownPosition!.dy).abs();

    if (_dragDirection == _DragDirection.none) {
      if (cumulativeDx < _dragThreshold && cumulativeDy < _dragThreshold) return;

      if (cumulativeDy > cumulativeDx * _verticalLockRatio) {
        _dragDirection = _DragDirection.vertical;
        if (_isExpanded) {
          _animateToInitial();
        }
        return;
      }

      _dragDirection = _DragDirection.horizontal;
      if (_isExpanded) {
        // 已展开：左右滑都归本卡（右滑是收起），抽屉不得再拿它去开抽屉。
        _consumedPointer = event.pointer;
        _animateToInitial();
        return;
      }
    }

    if (_dragDirection == _DragDirection.horizontal && !_isExpanded) {
      if (cumulativeDy > cumulativeDx * _verticalLockRatio * _reEvalMultiplier) {
        _dragDirection = _DragDirection.vertical;
        if (_dragDistance > 0) {
          _animateToInitial();
        }
        return;
      }
    }

    if (_dragDirection == _DragDirection.vertical) {
      return;
    }

    final delta = event.delta.dx;
    if (delta < 0 || _isExpanded) {
      // 只有「左滑」或「已展开」才是本卡真正要处理的手势，此刻才认领；
      // 未展开时的右滑留给抽屉（否则整页右滑开抽屉在卡片区域永远失效）。
      _consumedPointer = event.pointer;
      setState(() {
        _dragDistance = (_dragDistance - delta).clamp(0.0, maxDragDistance);
      });
    }
  }

  void _handlePointerUp(PointerUpEvent event) {
    if (_activePointerId != event.pointer) return;

    // 拖拽征用了本次指针：只清理状态，绝不据此展开删除面板。
    if (_blockedPointer == event.pointer) {
      _blockedPointer = null;
      _resetPointerState();
      return;
    }

    if (!widget.enabled || widget.actions.isEmpty) {
      _resetPointerState();
      return;
    }

    if (_isExpanded &&
        _dragDirection == _DragDirection.none &&
        _pointerDownPosition != null) {
      final dx = (event.position.dx - _pointerDownPosition!.dx).abs();
      final dy = (event.position.dy - _pointerDownPosition!.dy).abs();
      if (dx < _tapThreshold && dy < _tapThreshold) {
        final renderBox = context.findRenderObject() as RenderBox;
        final localX = renderBox.globalToLocal(event.position).dx;
        if (localX < renderBox.size.width - _dragDistance) {
          _resetPointerState();
          _animateToInitial();
          return;
        }
      }
    }

    if (_dragDirection != _DragDirection.horizontal) {
      _resetPointerState();
      return;
    }

    _resetPointerState();

    final expandThreshold = widget.threshold * maxDragDistance;
    if (_dragDistance >= expandThreshold) {
      _closeOtherExpandedCards();
      _expandedCards.add(this);
      _registerGlobalPointerListener();
      HapticFeedback.mediumImpact();
      setState(() {
        _isExpanded = true;
        _dragDistance = maxDragDistance;
      });
    } else {
      _animateToInitial();
    }
  }

  void _handlePointerCancel(PointerCancelEvent event) {
    if (_activePointerId != event.pointer) return;
    if (_blockedPointer == event.pointer) {
      _blockedPointer = null;
    }
    _resetPointerState();
    if (_dragDistance > 0 && !_isExpanded) {
      _animateToInitial();
    }
  }

  void _resetPointerState() {
    _pointerDownPosition = null;
    _dragDirection = _DragDirection.none;
    _activePointerId = null;
    _releaseClaim();
  }

  void _animateToInitial() {
    _unregisterGlobalPointerListener();
    _expandedCards.remove(this);
    if (_dragDistance <= 0) {
      if (mounted) {
        setState(() {
          _isExpanded = false;
        });
      }
      return;
    }
    _controller.reset();
    final start = _dragDistance;
    void listener() {
      if (mounted) {
        setState(() {
          _dragDistance = start * (1.0 - _controller.value);
        });
      }
    }

    _controller.removeListener(listener);
    _controller.addListener(listener);
    _controller.forward().then((_) {
      if (mounted) {
        setState(() {
          _dragDistance = 0.0;
          _isExpanded = false;
        });
      }
      _controller.removeListener(listener);
    });
  }

  void _handleActionTapped(int index) {
    if (index < 0 || index >= widget.actions.length) return;
    final action = widget.actions[index];
    _animateToInitial();
    action.onTriggered();
  }

  Color _getIconColor(Color bgColor) {
    final luminance = bgColor.computeLuminance();
    return luminance > 0.4 ? Colors.black87 : Colors.white;
  }

  @override
  Widget build(BuildContext context) {
    if (widget.actions.isEmpty || !widget.enabled) {
      return widget.child;
    }

    final showActions = _dragDistance > 0 || _isExpanded;

    return Listener(
      onPointerDown: _handlePointerDown,
      onPointerMove: _handlePointerMove,
      onPointerUp: _handlePointerUp,
      onPointerCancel: _handlePointerCancel,
      behavior: HitTestBehavior.translucent,
      child: Stack(
        clipBehavior: Clip.hardEdge,
        children: [
          if (showActions)
            Positioned(
              right: 0,
              top: 0,
              bottom: 0,
              width: _dragDistance.clamp(0.0, maxDragDistance),
              child: _buildActionsPanel(),
            ),
          Transform.translate(
            offset: Offset(-_dragDistance, 0),
            child: widget.child,
          ),
        ],
      ),
    );
  }

  Widget _buildActionsPanel() {
    // 裁剪圆角必须与 AppCard 同源：v2 卡片圆角 16 时若这里仍是 4，
    // 左滑露出的删除面板会与卡片圆角明显错位。
    final cardRadius = PaletteShape.of(context).card;
    return ClipSmoothRect.circular(
      cardRadius,
      child: Row(
        children: widget.actions.asMap().entries.map((entry) {
          final index = entry.key;
          final action = entry.value;
          final fgColor = _getIconColor(action.color);
          final isPressed = _pressedActionIndex == index;
          final bgColor = isPressed
              ? Color.lerp(action.color, Colors.black, 0.15)!
              : action.color;
          return Expanded(
            child: Semantics(
              label: action.label,
              button: true,
              child: GestureDetector(
                onTap: () => _handleActionTapped(index),
                onTapDown: (_) => setState(() => _pressedActionIndex = index),
                onTapUp: (_) => setState(() => _pressedActionIndex = null),
                onTapCancel: () => setState(() => _pressedActionIndex = null),
                behavior: HitTestBehavior.opaque,
                child: AnimatedContainer(
                  duration: PartnerTheme.buttonPressDuration,
                  curve: PartnerTheme.buttonPressCurve,
                  color: bgColor,
                  alignment: Alignment.center,
                  child: Icon(action.icon, size: AppIconSize.sm, color: fgColor),
                ),
              ),
            ),
          );
        }).toList(),
      ),
    );
  }
}
