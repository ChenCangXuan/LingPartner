import 'dart:async';
import 'dart:developer' as developer;
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_elevation.dart';
import '../../core/theme/palette/palette_slots.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/smooth_corner.dart';
import '../../core/accessibility/motion_helper.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/semantic_colors.dart';
import '../../services/error/user_facing_error.dart';
import '../../core/logging/app_logger.dart';
import 'min_touch_target.dart';
import '../../core/theme/app_spacing.dart';
import 'package:dshpartner/core/theme/app_icons.dart';

part 'app_toast_record.dart';

class AppToast {
  AppToast._();
  static const int _maxConcurrentToasts = 3;
  static final List<_ToastEntry> _activeEntries = [];
  static GlobalKey<NavigatorState>? _navigatorKey;
  static bool _initialized = false;

  // v3 5.7: recordId 唯一性，自增 counter + 时间戳
  static int _counter = 0;

  // -- 持久化队列 --
  static final List<ToastRecord> _history = [];
  static const int _maxHistory = 50;
  static final ValueNotifier<List<ToastRecord>> historyNotifier =
      ValueNotifier<List<ToastRecord>>([]);

  // -- 动作注册表 --
  static final Map<String, VoidCallback> _actionRegistry = {};

  // -- Fallback toast 跟踪 --
  static String? _lastFallbackId;

  // -- 高度注册表（方案 A'：recordId → 实际高度） --
  static final Map<String, double> _heightMap = {};

  // 高度变化通知（版本号递增触发 ValueListenableBuilder 重建）
  static final ValueNotifier<int> _layoutVersionNotifier =
      ValueNotifier(0);

  /// 由 _ToastWidgetState 调用：上报自身高度
  static void _reportHeight(String recordId, double height) {
    final old = _heightMap[recordId];
    if (old == null || (old - height).abs() > 0.5) {
      _heightMap[recordId] = height;
      _layoutVersionNotifier.value++;
    }
  }

  /// 计算 recordId 对应 toast 的累计偏移（遍历 _activeEntries）
  static double _computeStackOffset(String recordId) {
    double sum = 0;
    for (final entry in _activeEntries) {
      if (entry.recordId == recordId) break;
      final h = _heightMap[entry.recordId] ?? entry._estimatedHeight;
      sum += h + AppSpacing.sm;
    }
    return sum;
  }

  /// 测试辅助：重置布局状态
  @visibleForTesting
  static void resetLayoutStateForTest() {
    _heightMap.clear();
    _layoutVersionNotifier.value = 0;
  }

  /// 测试辅助：计算偏移
  @visibleForTesting
  static double computeStackOffsetForTest(String recordId) {
    return _computeStackOffset(recordId);
  }

  /// 测试辅助：直接设置高度
  @visibleForTesting
  static void setHeightForTest(String recordId, double height) {
    _heightMap[recordId] = height;
  }

  // v3 5.12: 全局拖动标记，拖动 A 时其他 toast IgnorePointer
  static _ToastEntry? _draggingEntry;

  static void init(GlobalKey<NavigatorState> key) {
    if (_initialized && _navigatorKey == key) return;
    _navigatorKey = key;
    _initialized = true;
  }

  static void dismiss() {
    for (final entry in List.of(_activeEntries)) {
      entry.forceRemove();
    }
  }

  static String? show(
    BuildContext? context, {
    required String message,
    ToastType type = ToastType.success,
    bool persistent = false,
    Object? replaceVisibleFor,
    String? actionLabel,
    VoidCallback? onAction,
    Duration? autoDismissDuration,
  }) {
    // P2-39: error 类型 Toast 自动提供默认 actionLabel，确保用户有明确的关闭入口
    if (type == ToastType.error && actionLabel == null) {
      actionLabel = '知道了';
    }

    // 诊断日志：记录所有toast消息，便于追踪异常toast来源
    if (message.contains('{') && message.contains(':')) {
      AppLogger.instance.w(
        '[AppToast] suspicious Map-like toast: type=$type, message=$message',
        tag: LogTag.ui,
      );
    }

    // 生成 recordId 和 actionKey
    final recordId =
        'toast_${DateTime.now().millisecondsSinceEpoch}_${_counter++}';
    final actionKey = actionLabel != null ? 'action_$recordId' : null;

    // 创建 ToastRecord 入队
    final record = ToastRecord(
      id: recordId,
      message: message,
      type: type,
      timestamp: DateTime.now(),
      actionLabel: actionLabel,
      actionKey: actionKey,
    );

    // 注册动作回调
    if (onAction != null && actionKey != null) {
      registerAction(actionKey, onAction);
    }

    // 去重检查：warning/error 不去重，其他类型相同消息去重
    if (replaceVisibleFor == null &&
        type != ToastType.warning && type != ToastType.error) {
      final duplicate = _activeEntries.any(
        (e) => e.recordId != recordId && e._hasSameMessage(message),
      );
      if (duplicate) return null;
    }

    final effectivePersistent = persistent || (actionLabel != null);

    // 按类型消失时间：仅对 persistent=false 且无 actionLabel 的 toast
    Duration? effectiveAutoDismiss;
    if (autoDismissDuration != null) {
      effectiveAutoDismiss = autoDismissDuration;
    } else if (!effectivePersistent) {
      switch (type) {
        case ToastType.success:
        case ToastType.hint:
        case ToastType.info:
          effectiveAutoDismiss = const Duration(seconds: 3);
        case ToastType.warning:
          effectiveAutoDismiss = const Duration(seconds: 8);
        case ToastType.error:
          // error 不自动消失，视为 persistent
          effectiveAutoDismiss = null;
      }
    } else if (actionLabel != null && !persistent && type != ToastType.error) {
      effectiveAutoDismiss = const Duration(seconds: 20);
    }

    // error 类型无 actionLabel 且无显式 autoDismiss 时，视为 persistent 以阻止自动消失
    var widgetPersistent = effectivePersistent;
    if (type == ToastType.error &&
        effectiveAutoDismiss == null &&
        !effectivePersistent) {
      widgetPersistent = true;
    }

    final overlay = _getOverlay(context);
    if (overlay == null) {
      AppLogger.instance.e(
        '[AppToast] no overlay available',
        tag: LogTag.update,
      );
      return null;
    }

    // v3 5.6: _addToHistory 移到所有过滤检查后，确保实际显示的才入历史
    // An undo stack has one current action, even if two operations had
    // identical labels. Replace the old visible shortcut, not its history.
    if (replaceVisibleFor != null) {
      for (final old in List.of(_activeEntries)) {
        if (identical(old.replaceVisibleFor, replaceVisibleFor)) {
          old.forceRemove();
        }
      }
    }
    _addToHistory(record);
    final themeContext = _navigatorKey?.currentContext ?? context;
    final isDark = themeContext != null && themeContext.isDarkMode;
    final colorScheme =
        themeContext?.colorScheme ?? _fallbackColorScheme(isDark);
    // 状态色进调色板后按令牌取值；无上下文时回落到默认预设的浅/深令牌
    // （与 _fallbackColorScheme 同一条降级路径）。
    final statusTokens =
        themeContext?.tokenColors ??
        (isDark ? PartnerTokenColors.dark : PartnerTokenColors.light);

    final bgColor = colorScheme.inverseSurface;
    final fgColor = colorScheme.onInverseSurface;

    late final Color iconColor;
    late final IconData icon;

    switch (type) {
      case ToastType.success:
        iconColor = statusTokens.statusSuccess;
        icon = AppIcons.checkCircle;
      case ToastType.warning:
        iconColor = statusTokens.statusWarning;
        icon = AppIcons.warning;
      case ToastType.error:
        iconColor = colorScheme.error;
        icon = AppIcons.error;
      case ToastType.hint:
        iconColor = SemanticColors.categoryColor(9, isDark);
        icon = AppIcons.lightbulb;
      case ToastType.info:
        iconColor = statusTokens.statusInfo;
        icon = AppIcons.info;
    }

    while (_activeEntries.length >= _maxConcurrentToasts) {
      final oldest = _activeEntries.removeAt(0);
      oldest.animatedRemove(evicted: true); // v3 4.3.3: 被淘汰走动画
    }
    _reindexActiveToasts();

    final stackIndex = _activeEntries.length;

    final entry = _ToastEntry._create(
      overlay: overlay,
      message: message,
      bgColor: bgColor,
      fgColor: fgColor,
      iconColor: iconColor,
      icon: icon,
      stackIndex: stackIndex,
      persistent: widgetPersistent,
      type: type,
      autoDismissDuration: effectiveAutoDismiss,
      actionLabel: actionLabel,
      onAction: onAction,
      recordId: recordId,
      actionKey: actionKey,
    );

    entry.replaceVisibleFor = replaceVisibleFor;
    _activeEntries.add(entry);
    entry.onDisposed = () {
      if (!entry._evicted) {
        // v3 5.5: 被淘汰的已在外部 remove，跳过
        _activeEntries.remove(entry);
      }
      _reindexActiveToasts();
    };

    return recordId;
  }

  static void showDegradation(
    BuildContext? context, {
    required String message,
  }) {
    developer.log('[DEGRADE] $message', name: 'AppToast');
    show(context, message: message, type: ToastType.warning, persistent: true);
  }

  /// 包装 [UserFacingError] 显示错误 toast。
  ///
  /// 将 [PartnerErrorReporter] 产出的 [UserFacingError] 转为 toast 展示，
  /// 自动映射 severity -> ToastType，并透传 actionLabel/onAction。
  static String? showErrorFromReporter(
    UserFacingError error, {
    VoidCallback? onAction,
  }) {
    final toastType = switch (error.severity) {
      ErrorSeverity.info => ToastType.info,
      ErrorSeverity.warning => ToastType.warning,
      ErrorSeverity.error => ToastType.error,
      ErrorSeverity.critical => ToastType.error,
    };

    final message = error.description;
    return show(
      null,
      message: message,
      type: toastType,
      persistent: toastType == ToastType.error,
      actionLabel: error.actionLabel,
      onAction: onAction,
    );
  }

  static OverlayState? _getOverlay(BuildContext? context) {
    final navOverlay = _navigatorKey?.currentState?.overlay;
    if (navOverlay != null) return navOverlay;

    if (context != null && context.mounted) {
      try {
        return Overlay.of(context, rootOverlay: true);
      } catch (_) {}
    }

    return null;
  }

  static ColorScheme _fallbackColorScheme(bool isDark) {
    return isDark ? const ColorScheme.dark() : const ColorScheme.light();
  }

  // -- 持久化队列 API --

  static List<ToastRecord> get history => List.unmodifiable(_history);

  static int get unreadCount => _history.where((r) => !r.isRead).length;

  static void markAllRead() {
    for (final r in _history) {
      r.isRead = true;
    }
    historyNotifier.value = List.of(_history);
  }

  static void clearHistory() {
    _history.clear();
    historyNotifier.value = List.of(_history);
  }

  static void removeHistoryItem(String id) {
    _history.removeWhere((r) => r.id == id);
    historyNotifier.value = List.of(_history);
  }

  static void _addToHistory(ToastRecord record) {
    _history.insert(0, record);
    if (_history.length > _maxHistory) {
      _history.removeRange(_maxHistory, _history.length);
    }
    historyNotifier.value = List.of(_history);
  }

  // -- 动作注册表 API --

  static void registerAction(String key, VoidCallback action) {
    _actionRegistry[key] = action;
  }

  static void unregisterAction(String key) {
    _actionRegistry.remove(key);
    notifyHistoryChanged();
  }

  static void executeAction(String key) {
    _actionRegistry[key]?.call();
  }

  static bool isActionRegistered(String key) =>
      _actionRegistry.containsKey(key);

  static void notifyHistoryChanged() {
    historyNotifier.value = List.of(_history);
  }

  // -- Fallback toast --

  static void showFallbackWarning(
    BuildContext? context, {
    required String message,
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    final actionKey = 'fallback_${DateTime.now().millisecondsSinceEpoch}';
    if (onAction != null) {
      registerAction(actionKey, onAction);
    }
    _lastFallbackId = show(
      context,
      message: message,
      type: ToastType.warning,
      persistent: true,
      actionLabel: actionLabel,
      onAction: onAction,
    );
  }

  static void updateLatestFallback(
    BuildContext? context, {
    required String message,
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    // 移除旧的 fallback toast
    if (_lastFallbackId != null) {
      final oldEntry = _activeEntries.cast<_ToastEntry?>().firstWhere(
        (e) => e?.recordId == _lastFallbackId,
        orElse: () => null,
      );
      if (oldEntry != null) {
        oldEntry.forceRemove();
      }
    }
    // 插入新的 fallback toast
    showFallbackWarning(
      context,
      message: message,
      actionLabel: actionLabel,
      onAction: onAction,
    );
  }

  // -- 内部辅助 --

  static void _reindexActiveToasts() {
    for (var i = 0; i < _activeEntries.length; i++) {
      final entry = _activeEntries[i];
      if (entry.stackIndex != i) {
        entry.stackIndex = i;
        // v3 4.4.2: 触发重排动画
        final state = entry._key.currentState;
        if (state != null && state.mounted) {
          state._animateToStackIndex(i);
        }
      }
    }
  }
}

class _ToastEntry {
  Object? replaceVisibleFor;
  OverlayEntry? _overlayEntry;
  VoidCallback? onDisposed;
  String? recordId;
  String? actionKey;
  int stackIndex;
  String? message; // v3 5.6: 用于去重检查，不依赖 history

  // v3 5.2: GlobalKey 跨 OverlayEntry 持有 State 引用
  final GlobalKey<_ToastWidgetState> _key = GlobalKey<_ToastWidgetState>();

  // v3 5.3: _isRemoving 互斥标志，防止 animatedRemove + forceRemove 二次调用 crash
  bool _isRemoving = false;

  // v3 5.5: _evicted 标志，被淘汰时设 true，onDisposed 中跳过 _activeEntries.remove
  bool _evicted = false;

  // 方案 A'：缓存创建时的 isImportant 判断，用于 _estimatedHeight
  final bool _isImportant;

  /// 按 isImportant 预估高度（首帧 fallback）
  double get _estimatedHeight {
    if (_isImportant) return 80.0; // error/warning，可能带 action
    return 56.0; // success/info/hint
  }

  factory _ToastEntry._create({
    required OverlayState overlay,
    required String message,
    required Color bgColor,
    required Color fgColor,
    required Color iconColor,
    required IconData icon,
    required int stackIndex,
    required bool persistent,
    required ToastType type,
    Duration? autoDismissDuration,
    String? actionLabel,
    VoidCallback? onAction,
    String? recordId,
    String? actionKey,
  }) {
    // v3 4.6.2: error/persistent/warning 为 important，加 × 按钮
    final isImportant = persistent ||
        type == ToastType.error ||
        type == ToastType.warning;

    final entry = _ToastEntry._internal(
      stackIndex: stackIndex,
      isImportant: isImportant,
    );
    entry.recordId = recordId;
    entry.actionKey = actionKey;
    entry.message = message; // v3 5.6: 用于去重检查

    entry._overlayEntry = OverlayEntry(
      builder: (context) {
        return _ToastWidget(
          key: entry._key, // v3 5.2: 传入 GlobalKey
          message: message,
          bgColor: bgColor,
          fgColor: fgColor,
          iconColor: iconColor,
          icon: icon,
          recordId: recordId ?? '', // 方案 A'：用 recordId 替代 stackIndex
          persistent: persistent,
          autoDismissDuration: autoDismissDuration,
          onRemove: entry._removeSafely,
          actionLabel: actionLabel,
          onAction: onAction,
          actionKey: actionKey,
          isImportant: isImportant,
        );
      },
    );

    overlay.insert(entry._overlayEntry!);
    return entry;
  }

  _ToastEntry._internal({required this.stackIndex, required bool isImportant})
      : _isImportant = isImportant;

  bool _hasSameMessage(String message) {
    // v3 5.6: 直接比较 entry.message，不依赖 history 反查
    return this.message == message;
  }

  /// 即时移除（不走动画）。v3 5.8: AppToast.dismiss() 全局关闭保留此语义。
  void forceRemove() {
    if (_isRemoving) return; // v3 5.3: 互斥
    _isRemoving = true;
    _cleanupHeightRegistry();
    _removeSafely();
  }

  /// 动画移除。v3 4.3.3: 被淘汰走此路径；v3 5.8: AppToast.dismiss 不走此路径。
  void animatedRemove({bool evicted = false, bool force = false}) {
    if (_isRemoving) return; // v3 5.3: 互斥
    _isRemoving = true;
    _evicted = evicted;

    // 方案 A' P1-6：立即清理高度注册，防止退场期间污染
    _cleanupHeightRegistry();

    final state = _key.currentState;
    if (state != null && state.mounted) {
      state._animateDismissFromOutside(evicted: evicted, force: force);
      // v3 5.3: 超时兜底（500ms 未结束强制 remove）
      Timer(const Duration(milliseconds: 500), () {
        if (_overlayEntry != null && _overlayEntry!.mounted) {
          _removeSafely();
        }
      });
    } else {
      _removeSafely(); // 兜底
    }
  }

  /// 清理高度注册表（由 animatedRemove/forceRemove 调用）
  void _cleanupHeightRegistry() {
    if (recordId != null) {
      AppToast._heightMap.remove(recordId!);
      AppToast._layoutVersionNotifier.value++;
    }
  }

  void _removeSafely() {
    _overlayEntry?.remove();
    _overlayEntry = null;
    onDisposed?.call();
    onDisposed = null;
  }
}

class _ToastWidget extends StatefulWidget {
  final String message;
  final Color bgColor;
  final Color fgColor;
  final Color iconColor;
  final IconData icon;
  final String recordId; // 方案 A'：替代 stackIndex，作为偏移计算键
  final bool persistent;
  final Duration? autoDismissDuration;
  final VoidCallback onRemove;
  final String? actionLabel;
  final VoidCallback? onAction;
  final String? actionKey;
  final bool isImportant; // v3 4.6.2: error/persistent/warning 为 true，加 × 按钮

  const _ToastWidget({
    super.key,
    required this.message,
    required this.bgColor,
    required this.fgColor,
    required this.iconColor,
    required this.icon,
    required this.recordId,
    required this.persistent,
    this.autoDismissDuration,
    required this.onRemove,
    this.actionLabel,
    this.onAction,
    this.actionKey,
    required this.isImportant,
  });

  @override
  State<_ToastWidget> createState() => _ToastWidgetState();
}

class _ToastWidgetState extends State<_ToastWidget>
    with TickerProviderStateMixin {
  // v3 5.1: 替换 SingleTickerProviderStateMixin
  AnimationController? _controller; // 进场+退场
  AnimationController? _backController; // 弹回
  AnimationController? _stackController; // 堆叠重排
  AnimationController? _dragController; // 手势驱动
  Animation<Offset>? _slideAnimation; // 进场动画
  Animation<double>? _backAnimation; // 弹回动画（监听用，任务 4 接入）
  CurvedAnimation? _backCurved; // T4-M2: 跟踪 _backAnimation 的 parent，便于 dispose
  Animation<double>? _stackTween; // v3 4.4.2: 堆叠重排 Tween
  CurvedAnimation? _stackCurved; // T7-I1: 跟踪 _stackTween 的 parent，便于 dispose

  bool _reduceMotion = false;
  bool _animationStarted = false;
  bool _isDismissing = false;
  // ignore: unused_field, prefer_final_fields
  bool _isDragging = false; // 任务 4 拖动期间置 true
  Offset _dragOffset = Offset.zero;
  int _exitDirection = 1; // v3 4.3.2: 1=向右滑出，-1=向左滑出

  // 方案 A'：缓存上一帧偏移，用于重排动画 oldOffset
  double? _lastStackOffset;
  // 方案 A'：缓存上次上报的高度，避免重复触发
  double? _lastReportedHeight;

  // v3 5.13: Timer 替换 Future.delayed 支持暂停/resume
  Timer? _autoDismissTimer;
  Duration? _remainingDuration;
  DateTime? _timerStartedAt;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: PartnerTheme.slow, // 300ms
    );
    // v3 任务 8: 进场动画完成时重建，使 _isEntering → false 后 IgnorePointer.ignoring 更新
    _controller!.addStatusListener((status) {
      if (mounted && status == AnimationStatus.completed) {
        setState(() {});
      }
    });
    _backController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 150),
    );
    _stackController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 200),
    );
    _dragController = AnimationController(
      vsync: this,
      duration: Duration.zero, // 手势驱动，duration 无意义
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final newReduceMotion = MotionHelper.shouldReduceMotion(context);

    // v3 4.7: reduce motion 运行时切换，更新所有 controller duration
    if (_reduceMotion != newReduceMotion) {
      _reduceMotion = newReduceMotion;
      _controller?.duration = MotionHelper.functionalDuration(
        context,
        PartnerTheme.slow,
      );
      _backController?.duration = _reduceMotion
          ? const Duration(milliseconds: 50)
          : const Duration(milliseconds: 150);
      _stackController?.duration = _reduceMotion
          ? const Duration(milliseconds: 50)
          : const Duration(milliseconds: 200);
    }

    if (_animationStarted) return;
    _animationStarted = true;

    _slideAnimation =
        Tween<Offset>(
          begin: _reduceMotion ? Offset.zero : const Offset(1, 0),
          end: Offset.zero,
        ).animate(
          CurvedAnimation(
            parent: _controller!,
            curve: MotionHelper.effectiveCurve(context, Curves.easeOutCubic),
            reverseCurve: MotionHelper.effectiveCurve(
              context,
              Curves.easeInCubic,
            ),
          ),
        );

    if (_reduceMotion) {
      _controller!.value = 1.0;
    } else {
      _controller!.forward();
    }

    // v3 5.13: Timer 替换 Future.delayed
    if (widget.autoDismissDuration != null) {
      _startAutoDismissTimer(widget.autoDismissDuration!);
    } else if (!widget.persistent) {
      _startAutoDismissTimer(PartnerTheme.toastDisplay);
    }

    // 方案 A'：PostFrameCallback 上报高度（首帧布局完成后）
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _reportHeightIfChanged();
    });
  }

  void _startAutoDismissTimer(Duration duration) {
    _remainingDuration = duration;
    _timerStartedAt = DateTime.now();
    _autoDismissTimer = Timer(duration, _dismiss);
  }

  void _pauseAutoDismiss() {
    _autoDismissTimer?.cancel();
    if (_timerStartedAt != null && _remainingDuration != null) {
      _remainingDuration =
          _remainingDuration! - DateTime.now().difference(_timerStartedAt!);
    }
  }

  void _resumeAutoDismiss() {
    // v3 任务 8: persistent toast 无 auto-dismiss timer（_remainingDuration=null），
    // 不应误判为"timer 已耗尽"而 dismiss
    if (_isDismissing || _remainingDuration == null || _autoDismissTimer?.isActive == true) {
      return;
    }
    if (_remainingDuration!.inMilliseconds > 0) {
      _timerStartedAt = DateTime.now();
      _autoDismissTimer = Timer(_remainingDuration!, _dismiss);
    } else {
      _dismiss(); // 拖动太久，剩余时间耗尽，直接 dismiss
    }
  }

  /// 方案 A'：上报自身高度到中央注册表（带多重保护）
  void _reportHeightIfChanged() {
    // P0-2 修复：退场中/未挂载跳过
    if (!mounted || _isDismissing) return;

    // P0-2 修复：被淘汰/已不在 _activeEntries 跳过
    final entry = _findMyEntry();
    if (entry == null || entry._evicted) return;

    final ro = context.findRenderObject();
    if (ro is RenderBox && ro.hasSize) {
      final h = ro.size.height;
      if (_lastReportedHeight == null ||
          (_lastReportedHeight! - h).abs() > 0.5) {
        _lastReportedHeight = h;
        AppToast._reportHeight(widget.recordId, h);
      }
    }
  }

  @override
  void didUpdateWidget(covariant _ToastWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 方案 A'：recordId 不变，无需 stackIndex 检查
  }

  void _dismiss({int? direction}) {
    if (_isDismissing) return;
    _isDismissing = true;

    // v3 4.9.4: dismiss 后通知 TalkBack
    // ignore: deprecated_member_use
    SemanticsService.announce('消息已关闭', TextDirection.ltr);

    // v3 4.3.2: 记录退场方向
    _exitDirection = direction ??
        (_dragOffset.dx >= 0 ? 1 : -1); // 默认跟拖动方向，无拖动时向右

    // 取消自动到期 timer
    _autoDismissTimer?.cancel();

    if (!mounted) {
      widget.onRemove();
      return;
    }
    if (_reduceMotion || _controller == null) {
      widget.onRemove();
    } else {
      _startExitAnimation(direction: _exitDirection);
    }
  }

  void _startExitAnimation({required int direction}) {
    // v3 4.3.2: 方向化 Tween，向左拖向左出，向右拖向右出
    _slideAnimation = Tween<Offset>(
      begin: Offset(direction.toDouble(), 0),
      end: Offset.zero,
    ).animate(CurvedAnimation(
      parent: _controller!,
      curve: Curves.easeInCubic,
      reverseCurve: Curves.easeInCubic,
    ));
    _controller!.value = 1.0; // 从 1 开始
    _controller!.reverse().then((_) {
      widget.onRemove();
    });
  }

  // v3 5.4: entering 期间禁用拖动
  bool get _isEntering =>
      _controller != null &&
      _controller!.isAnimating &&
      !_isDismissing &&
      _controller!.value < 1.0;

  /// v3 任务 2 占位方法的具体实现
  void _animateDismissFromOutside({bool evicted = false, bool force = false}) {
    if (force || _reduceMotion || _controller == null) {
      widget.onRemove();
      return;
    }
    // 被淘汰/外部触发默认向右滑出
    _dismiss(direction: 1);
  }

  // v3 4.4.2: 重排动画
  void _animateToStackIndex(int newIndex) {
    if (_isDragging) return; // v3 4.4.3: 拖动中跳过重排

    // T7-I1: dispose 旧 CurvedAnimation，避免内存泄漏 + N 次重排后每 tick N 次 setState
    _stackTween?.removeListener(_handleStackTick);
    _stackCurved?.dispose();
    _stackCurved = null;

    // 方案 A' P1-5：oldOffset 用缓存的上一帧位置，newOffset 用中央注册表新位置
    final oldOffset = _lastStackOffset ??
        AppToast._computeStackOffset(widget.recordId);
    final newOffset = AppToast._computeStackOffset(widget.recordId);
    _stackCurved = CurvedAnimation(
      parent: _stackController!,
      curve: Curves.easeOutCubic,
    );
    _stackTween = Tween<double>(
      begin: oldOffset,
      end: newOffset,
    ).animate(_stackCurved!)..addListener(_handleStackTick);
    _stackController!.forward(from: 0);
  }

  void _handleStackTick() {
    if (mounted) setState(() {});
  }

  double get _toastWidth {
    // 不能用 context.size（build 期间会抛断言），改用 findRenderObject + hasSize
    final renderObject = context.findRenderObject();
    if (renderObject is RenderBox && renderObject.hasSize) {
      return renderObject.size.width;
    }
    return 200.0;
  }

  double get _dragProgress {
    if (_toastWidth <= 0) return 0.0;
    return (_dragOffset.dx.abs() / _toastWidth).clamp(0.0, 1.0);
  }

  double get _dragOpacity {
    // v3 4.1.3: 前半段 1.0，后半段 1.0→0.5
    final p = _dragProgress;
    if (p < 0.5) return 1.0;
    return 1.0 - (p - 0.5) * 1.0; // 0.5 时 1.0，1.0 时 0.5
  }

  void _handlePanStart(DragStartDetails _) {
    _isDragging = true;
    _backController?.stop();
    _backAnimation = null;
    _pauseAutoDismiss(); // v3 4.8: dragging 期间暂停计时
    // v3 5.12: 标记当前拖动 entry
    AppToast._draggingEntry = _findMyEntry();
  }

  _ToastEntry? _findMyEntry() {
    for (final entry in AppToast._activeEntries) {
      if (entry._key.currentState == this) return entry;
    }
    return null;
  }

  void _handlePanUpdate(DragUpdateDetails details) {
    if (!_isDragging) return;
    // v3 4.1.1: 水平双向跟手，垂直锁死
    _dragOffset = Offset(_dragOffset.dx + details.delta.dx, 0);
    _dragController?.value = _dragProgress;
  }

  void _handlePanEnd(DragEndDetails details) {
    if (!_isDragging) return;
    _isDragging = false;
    AppToast._draggingEntry = null; // v3 5.12: 清空
    _resumeAutoDismiss(); // v3 4.8: 恢复计时
    // NEW-I1: _resumeAutoDismiss 可能已触发 _dismiss，需检查避免弹回与退场冲突
    if (_isDismissing) return;

    final shouldDismiss = _ToastDismissLogic.shouldDismiss(
      dragDx: _dragOffset.dx,
      toastWidth: _toastWidth,
      velocityX: details.velocity.pixelsPerSecond.dx,
      isImportant: widget.isImportant,
    );

    if (shouldDismiss) {
      HapticFeedback.lightImpact(); // v3 4.1.5: 统一 lightImpact
      _dismiss(); // 走标准退场动画，方向由 _dragOffset 自动判定
    } else {
      _animateBack();
    }
  }

  void _handlePanCancel() {
    // An action tap can win the arena before onPanStart. In that case
    // no timer was paused and there is no drag state to restore.
    if (!_isDragging) return;
    // v3 5.12: 手势被抢占时清空 _draggingEntry
    _isDragging = false;
    AppToast._draggingEntry = null;
    _resumeAutoDismiss();
    // NEW-I1: _resumeAutoDismiss 可能已触发 _dismiss，需检查避免弹回与退场冲突
    if (_isDismissing) return;
    _animateBack();
  }

  void _animateBack() {
    // NEW-I1: 退场动画进行中不弹回
    if (_isDismissing) return;
    // T4-M2: dispose 旧 CurvedAnimation，避免多次弹回叠加 listener
    _backCurved?.dispose();
    _backCurved = null;

    final startDx = _dragOffset.dx;
    if (startDx.abs() < 0.5) {
      // T8-I1: 移除 setState，仅更新 _dragController.value 触发 AnimatedBuilder
      _dragOffset = Offset.zero;
      _dragController?.value = 0.0;
      return;
    }
    _backCurved = CurvedAnimation(
      parent: _backController!,
      curve: Curves.easeOutCubic,
    );
    _backAnimation = Tween<double>(begin: startDx, end: 0).animate(_backCurved!)
      ..addListener(() {
        if (!_isDragging && mounted) {
          // T8-I1: 移除 setState，仅更新 _dragController.value 触发 AnimatedBuilder
          _dragOffset = Offset(_backAnimation!.value, 0);
          _dragController?.value = _dragProgress;
        }
      });
    _backController!.forward(from: 0);
  }

  @override
  void dispose() {
    // T5-M1: 清空全局拖动标记，避免已 dispose 的 entry 永久禁用其他 toast
    if (AppToast._draggingEntry?._key.currentState == this) {
      AppToast._draggingEntry = null;
    }
    _autoDismissTimer?.cancel();
    // T7-I1: dispose _stackCurved（_stackTween 的 parent）
    _stackTween?.removeListener(_handleStackTick);
    _stackCurved?.dispose();
    // T4-M2: dispose _backCurved（_backAnimation 的 parent）
    _backCurved?.dispose();
    _controller?.dispose();
    _backController?.dispose();
    _stackController?.dispose();
    _dragController?.dispose();
    _controller = null;
    _backController = null;
    _stackController = null;
    _dragController = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final mediaQuery = MediaQuery.of(context);

    // 方案 A'：用 ValueListenableBuilder 监听高度变化，自动重建
    return ValueListenableBuilder<int>(
      valueListenable: AppToast._layoutVersionNotifier,
      builder: (context, _, _) {
        // v3 4.4.1: 按实际高度堆叠；重排动画时用 _stackTween
        double stackOffset;
        if (_isDragging) {
          // P0-3 修复：拖动中保持当前位置，不响应其他 toast 高度变化
          stackOffset = _lastStackOffset ??
              AppToast._computeStackOffset(widget.recordId);
        } else if (_stackTween != null && _stackController!.isAnimating) {
          stackOffset = _stackTween!.value;
        } else {
          // P0-4 修复：不依赖 widget.stackIndex，直接用 recordId 查询
          stackOffset = AppToast._computeStackOffset(widget.recordId);
        }
        _lastStackOffset = stackOffset;

    // 浮卡口径（§3.7）：圆角 radius2xl + 阴影 shadowMd。
    // 阴影不再走 Material.elevation（自带 shadowColor 无法对齐令牌）：
    // 外层 Container 只画阴影，Material 画不透明底色，保证阴影在底色之下
    // （阴影若与底色同层，会在卡片自身范围内叠出一圈暗边）。
    final toastRadius =
        BorderRadius.circular(PaletteShape.of(context).radius2xl);

    final toastContent = Container(
        decoration: smoothDecoration(
          borderRadius: toastRadius,
          shadows: AppElevation.shadowMd(context),
        ),
        child: Material(
          // 稳定标识（测试与自动化定位用）：视觉令牌会变（B5 起 elevation 归零，
          // 阴影改走 AppElevation），elevation 不再能标识 toast 本体。
          key: ValueKey('toast_surface_${widget.recordId}'),
          color: widget.bgColor,
          elevation: 0,
          shape: SmoothRectangleBorder(borderRadius: toastRadius),
          clipBehavior: Clip.antiAlias,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: (MediaQuery.of(context).size.width * 0.8).clamp(
                0.0,
                400.0,
              ),
            ),
            // Stack 布局：视觉层（Row.center）+ 触摸层（Positioned 解耦）
            // 参考 task_card 的 Stack+Positioned 模式：× 视觉小（与文字按钮等高），触摸层透明扩展到 48×全高
            child: Stack(
              children: [
                // 视觉层：crossAxisAlignment.center 让 × Icon 与文字按钮等高对齐
                Row(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    // 主内容：icon + message + action 按钮
                    Flexible(
                      child: Padding(
                        // 紧凑布局：上下 space1_5(6dp)，左 space2_5(10dp)
                        // isImportant 时右留 space2(8dp) 与 × 按钮间隔，否则右 space2_5(10dp)
                        padding: EdgeInsets.only(
                          top: AppSpacing.s1_5,
                          left: AppSpacing.s2_5,
                          right: widget.isImportant
                              ? AppSpacing.sm
                              : AppSpacing.s2_5,
                          bottom: AppSpacing.s1_5,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              widget.icon,
                              color: widget.iconColor,
                              size: AppSpacing.lg,
                            ),
                            const SizedBox(width: AppSpacing.sm),
                            Flexible(
                              child: Text(
                                widget.message,
                                maxLines: 3, // v3 边界 21: 文本超长截断
                                overflow: TextOverflow.ellipsis,
                                style: context.textTheme.bodyMedium?.copyWith(
                                  color: widget.fgColor,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                            if (widget.actionLabel != null) ...[
                              const SizedBox(width: AppSpacing.sm),
                              Semantics(
                                button: true,
                                label: widget.actionLabel,
                                child: MinTouchTarget(
                                  child: GestureDetector(
                                    behavior: HitTestBehavior.opaque,
                                    onTap: () {
                                      widget.onAction?.call();
                                      if (widget.actionKey != null) {
                                        AppToast.unregisterAction(widget.actionKey!);
                                      }
                                      widget.onRemove();
                                    },
                                    child: Text(
                                      widget.actionLabel!,
                                      style: context.textTheme.bodyMedium?.copyWith(
                                        color: widget.fgColor,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                    // × 视觉占位（纯视觉，触摸由 Stack 顶层 Positioned 提供）
                    if (widget.isImportant)
                      SizedBox(
                        width: PartnerTheme.sizeTouchTarget,
                        child: Align(
                          alignment: Alignment.center,
                          child: Icon(
                            AppIcons.close,
                            size: 18,
                            color: widget.fgColor,
                          ),
                        ),
                      ),
                  ],
                ),
                // × 触摸层：覆盖右侧 48dp × 全高，视觉透明
                if (widget.isImportant)
                  Positioned(
                    right: 0,
                    top: 0,
                    bottom: 0,
                    width: PartnerTheme.sizeTouchTarget,
                    child: Semantics(
                      button: true,
                      label: '关闭',
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => _dismiss(direction: 1),
                        child: const SizedBox.expand(),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
    );

    return Positioned(
      top: mediaQuery.padding.top + 16 + stackOffset,
      right: AppSpacing.lg,
      child: RepaintBoundary(
        child: IgnorePointer(
          ignoring: _isEntering ||
              (AppToast._draggingEntry != null &&
                  AppToast._draggingEntry?._key.currentState != this),
          // An accepted pan also sends onPanEnd on system cancellation.
          // Restore first; only a genuine release may dismiss the toast.
          child: Listener(
            onPointerCancel: (_) => _handlePanCancel(),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onPanStart: _handlePanStart,
              onPanUpdate: _handlePanUpdate,
              onPanEnd: _handlePanEnd,
              onPanCancel: _handlePanCancel,
              child: Semantics(
                liveRegion: true,
                onDismiss: () => _dismiss(direction: 1), // v3 4.9.1: TalkBack dismiss
                child: AnimatedBuilder(
                  animation: _dragController!,
                  builder: (context, child) {
                    return Transform.translate(
                      offset: _dragOffset,
                      child: Opacity(
                        opacity: _dragOpacity,
                        child: child,
                      ),
                    );
                  },
                  child: (_reduceMotion || _slideAnimation == null)
                      ? toastContent
                      : FadeTransition(
                          opacity: _controller!,
                          child: SlideTransition(
                            position: _slideAnimation!,
                            child: toastContent,
                          ),
                        ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
      },
    );
  }
}

/// Toast dismiss 阈值判定纯函数（同文件私有类，不新建文件）。
/// v3 4.1.2 → 优化：普通类型 25% + fling 400px/s&15%；重要类型 30% 无 fling。
/// 缩短手势轨迹，避免划不掉。
class _ToastDismissLogic {
  static bool shouldDismiss({
    required double dragDx,
    required double toastWidth,
    required double velocityX,
    required bool isImportant,
  }) {
    if (toastWidth <= 0) return false;
    final progress = (dragDx.abs() / toastWidth).clamp(0.0, 1.0);

    // 主判据：位移比例
    final distanceThreshold = isImportant ? 0.3 : 0.25;
    final distanceDismiss = progress >= distanceThreshold;

    // 辅助判据：fling（仅非重要类型）
    final flingDismiss =
        !isImportant && velocityX.abs() > 400 && progress > 0.15;

    return distanceDismiss || flingDismiss;
  }
}

@visibleForTesting
bool toastDismissLogicForTest({
  required double dragDx,
  required double toastWidth,
  required double velocityX,
  required bool isImportant,
}) {
  return _ToastDismissLogic.shouldDismiss(
    dragDx: dragDx,
    toastWidth: toastWidth,
    velocityX: velocityX,
    isImportant: isImportant,
  );
}
