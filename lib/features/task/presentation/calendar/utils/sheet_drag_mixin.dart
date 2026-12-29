import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../../../core/theme/calendar_tokens.dart';
import '../../../../../core/theme/semantic_colors.dart';
import '../../../../../core/theme/smooth_corner.dart';
import '../../../../../data/database/task_database.dart';
import '../providers/calendar_settings_provider.dart';
import './calendar_actions.dart';
import './calendar_color_utils.dart';
import './calendar_drag_controller.dart';
import './calendar_utils.dart';
import './edge_page_navigator.dart';
import '../../../../../core/logging/app_logger.dart';
import '../../../../../widgets/common/app_toast.dart';
import '../../../../../core/extensions/context_extension.dart';
import '../../../../../compat/symnex_names.dart';

/// Mixin that encapsulates the shared sheet-drag logic used by all calendar
/// view variants (week / 3-day / day). Subclasses only need to provide
/// view-specific date resolution via [datesFromPageIndex] and [dayCount].
mixin SheetDragMixin<T extends ConsumerStatefulWidget> on ConsumerState<T> {
  // -- Subclass must provide these -------------------------------------------

  CalendarDragController? get dragController;
  EdgePageNavigator? get edgeNavigator;
  PageController get pageController;
  int get initialPage;
  Map<int, GlobalKey> get taskStackKeys;
  ValueNotifier<DragGhostState> get ghostNotifier;

  /// Number of visible day columns (7 for week, 3 for 3-day, 1 for day).
  int get dayCount;

  /// Resolve the list of visible dates for the given [pageIndex].
  /// For day-view this returns a single-element list.
  List<DateTime> datesFromPageIndex(int pageIndex);

  /// Tag sort-order map for the current module.
  Map<String, Color> get currentTaskColorMap;

  /// Whether the current theme is dark.
  bool get isDark => Theme.of(context).brightness == Brightness.dark;

  // -- Mixin-owned state -----------------------------------------------------

  Task? _sheetDragTask;
  int? _sheetDragPointerId;
  final ValueNotifier<Offset?> sheetDragPositionNotifier = ValueNotifier(null);
  OverlayEntry? _dragOverlayEntry;
  bool _sheetClosed = false;
  VoidCallback? _closeSheet;
  VoidCallback? _hideSheet;

  // -- Public API for subclasses ---------------------------------------------

  void onSheetDragInitiated(
    Task task,
    int pointerId,
    Offset globalPosition,
    VoidCallback closeSheet,
    VoidCallback hideSheet,
  ) {
    AppLogger.instance.i(
      '[SHEET-DRAG] initiated: taskId=${task.id}, pointerId=$pointerId, pos=$globalPosition',
      tag: LogTag.ui,
    );

    _sheetDragTask = task;
    _closeSheet = closeSheet;
    _hideSheet = hideSheet;
    sheetDragPositionNotifier.value = globalPosition;

    final detectedZone = dragController?.detectDragZone(globalPosition);
    AppLogger.instance.i(
      '[SHEET-DRAG] detectDragZone: $detectedZone',
      tag: LogTag.ui,
    );

    setState(() {
      dragController?.startSheetDrag(
        task,
        globalPosition,
        isDark: isDark,
        taskColorMap: currentTaskColorMap,
      );
    });

    AppLogger.instance.i(
      '[SHEET-DRAG] ghost after start: top=${ghostNotifier.value.top}, height=${ghostNotifier.value.height}, isInAllDay=${ghostNotifier.value.isInAllDayArea}, dayIndex=${ghostNotifier.value.dayIndex}, draggingTaskId=${ghostNotifier.value.draggingTaskId}',
      tag: LogTag.ui,
    );

    final t = CalendarTokens.of(context);
    final dark = isDark;
    final color = CalendarColorUtils.taskColorFromList(
      listGroupId: task.listGroupId,
      listId: task.listId,
      colorMap: currentTaskColorMap,
      isDark: dark,
    );
    final fgColor = SemanticColors.moduleForegroundFromColor(
      color,
      isDark: dark,
    );
    final barHeight = t.allDayTaskBarHeight;
    final fontSize = t.taskTitleNormal;

    _sheetClosed = false;
    _sheetDragPointerId = pointerId;

    GestureBinding.instance.pointerRouter.addRoute(
      pointerId,
      _handleSheetDragPointerEvent,
    );

    _dragOverlayEntry = OverlayEntry(
      builder: (overlayContext) {
        return ValueListenableBuilder<Offset?>(
          valueListenable: sheetDragPositionNotifier,
          builder: (context, position, _) {
            if (position == null || _sheetDragTask == null) {
              return const SizedBox.shrink();
            }
            return Positioned(
              left: position.dx - 100,
              top: position.dy - barHeight / 2,
              child: IgnorePointer(
                child: Material(
                  elevation: 8,
                  shape: SmoothRectangleBorder(
                    borderRadius: BorderRadius.circular(context.shape.radiusXs),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: Container(
                    height: barHeight,
                    width: 200,
                    decoration: smoothDecoration(
                      color: color.withValues(alpha: 0.7),
                      borderRadius: BorderRadius.circular(
                        context.shape.radiusXs,
                      ),
                    ),
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    alignment: Alignment.centerLeft,
                    child: Text(
                      _sheetDragTask!.title,
                      style: TextStyle(
                        fontFamily: SymNexTypography.fontFamilySans,
                        fontFamilyFallback: SymNexTypography.fontFamilyFallback,
                        fontSize: fontSize,
                        color: fgColor,
                        height: 1.2,
                      ),
                      overflow: TextOverflow.ellipsis,
                      maxLines: 1,
                    ),
                  ),
                ),
              ),
            );
          },
        );
      },
    );

    Overlay.of(context).insert(_dragOverlayEntry!);
    AppLogger.instance.i(
      '[SHEET-DRAG] OverlayEntry inserted + pointerRouter registered for pointer $pointerId',
      tag: LogTag.ui,
    );
  }

  void onSheetDragUpdate(Task task, Offset globalPosition, Offset delta) {
    AppLogger.instance.i(
      '[SHEET-DRAG] update via callback: taskId=${task.id}, pos=$globalPosition',
      tag: LogTag.ui,
    );
    sheetDragPositionNotifier.value = globalPosition;
    dragController?.handleSheetDragUpdate(
      task,
      globalPosition,
      delta,
      isDark: isDark,
      taskColorMap: currentTaskColorMap,
    );
    if (!_sheetClosed &&
        dragController?.currentZone == DragSourceZone.timeline) {
      AppLogger.instance.i(
        '[SHEET-DRAG] leaving sheet zone -> hiding sheet content',
        tag: LogTag.ui,
      );
      _hideSheet?.call();
      _sheetClosed = true;
    }
    edgeNavigator?.checkEdgeZone(
      globalPosition,
      MediaQuery.of(context).size,
      () {
        final currentPage = pageController.page?.round() ?? initialPage;
        final direction =
            globalPosition.dx < MediaQuery.of(context).size.width / 2 ? -1 : 1;
        pageController.animateToPage(
          currentPage + direction,
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeInOut,
        );
      },
    );
  }

  void onSheetDragEnd(Task task, Offset globalPosition) {
    AppLogger.instance.i(
      '[SHEET-DRAG] end via callback: taskId=${task.id}, pos=$globalPosition',
      tag: LogTag.ui,
    );
    if (_sheetClosed) return;
    finishSheetDrag(globalPosition);
  }

  // -- Internal helpers ------------------------------------------------------

  void _handleSheetDragPointerEvent(PointerEvent event) {
    if (_sheetDragTask == null) return;
    if (!_sheetClosed) return;

    if (event is PointerMoveEvent) {
      sheetDragPositionNotifier.value = event.position;
      dragController?.handleSheetDragUpdate(
        _sheetDragTask!,
        event.position,
        event.delta,
        isDark: isDark,
        taskColorMap: currentTaskColorMap,
      );
      edgeNavigator?.checkEdgeZone(
        event.position,
        MediaQuery.of(context).size,
        () {
          final currentPage = pageController.page?.round() ?? initialPage;
          final direction =
              event.position.dx < MediaQuery.of(context).size.width / 2
              ? -1
              : 1;
          pageController.animateToPage(
            currentPage + direction,
            duration: const Duration(milliseconds: 300),
            curve: Curves.easeInOut,
          );
        },
      );
    } else if (event is PointerUpEvent || event is PointerCancelEvent) {
      AppLogger.instance.i(
        '[SHEET-DRAG] pointer ${event is PointerUpEvent ? 'up' : 'cancel'} via pointerRouter: taskId=${_sheetDragTask!.id}, pos=${event.position}',
        tag: LogTag.ui,
      );
      finishSheetDrag(event.position);
    }
  }

  Future<void> finishSheetDrag(Offset? globalPosition) async {
    AppLogger.instance.i(
      '[SHEET-DRAG] finish: pos=$globalPosition, zone=${dragController?.currentZone}',
      tag: LogTag.ui,
    );

    if (_sheetDragPointerId != null) {
      GestureBinding.instance.pointerRouter.removeRoute(
        _sheetDragPointerId!,
        _handleSheetDragPointerEvent,
      );
    }

    edgeNavigator?.leaveEdgeZone();
    // 拖到日期条是「取消落位」（ghost 变灰）：只收起拖拽态，不改任务时间。
    final isCancelDrop =
        dragController?.currentZone == DragSourceZone.dateBar ||
        dragController?.ghostNotifier.value.isCancelled == true;

    _dragOverlayEntry?.remove();
    _dragOverlayEntry = null;

    sheetDragPositionNotifier.value = null;

    _closeSheet?.call();
    _closeSheet = null;
    _hideSheet = null;
    _sheetClosed = false;
    _sheetDragPointerId = null;

    // Task 来源：Sheet 拖动（_sheetDragTask）或 AllDay 区域直接拖动（ghostNotifier）。
    // day_view 的 AllDay 拖动走 CalendarDragController.startAllDayDrag，不经过
    // onSheetDragInitiated，故 _sheetDragTask 为 null，需从 ghostNotifier 回退获取。
    final task = _sheetDragTask ?? ghostNotifier.value.task;

    final pageIndex = pageController.page?.round() ?? initialPage;
    final dates = datesFromPageIndex(pageIndex);

    if (!isCancelDrop &&
        task != null &&
        globalPosition != null &&
        dragController?.currentZone == DragSourceZone.timeline) {
      final dayIndex =
          ghostNotifier.value.dayIndex?.clamp(0, dayCount - 1) ?? 0;
      final targetDate = dates[dayIndex];
      final stackKey = taskStackKeys[pageIndex];
      final stackRenderBox =
          stackKey?.currentContext?.findRenderObject() as RenderBox?;
      if (stackRenderBox != null) {
        final stackLocalPos = stackRenderBox.globalToLocal(globalPosition);
        final t = CalendarTokens.of(context);
        final settings = ref.read(calendarSettingsProvider);
        final relativeHour = snapToTime(stackLocalPos.dy, t.hourHeight, 0);
        final newHour = (relativeHour + settings.startHour).clamp(0.0, 23.0);
        final success = await CalendarActions.onCrossZoneDrop(
          ref: ref,
          task: task,
          sourceZone: DragSourceZone.allDay,
          targetZone: DragSourceZone.timeline,
          targetDate: targetDate,
          targetHour: newHour,
        );
        if (success) {
          HapticFeedback.mediumImpact();
        } else {
          handleTaskUpdateFailure();
        }
      }
    } else if (!isCancelDrop &&
        task != null &&
        globalPosition != null &&
        dragController?.currentZone == DragSourceZone.allDay) {
      final dayIndex =
          ghostNotifier.value.dayIndex?.clamp(0, dayCount - 1) ?? 0;
      final targetDate = dates[dayIndex];
      final success = await CalendarActions.onCrossZoneDrop(
        ref: ref,
        task: task,
        sourceZone: DragSourceZone.allDay,
        targetZone: DragSourceZone.allDay,
        targetDate: targetDate,
      );
      if (success) {
        HapticFeedback.lightImpact();
      } else {
        handleTaskUpdateFailure();
      }
    }

    if (mounted) {
      setState(() {
        dragController?.resetDragState();
      });
    }
    _sheetDragTask = null;
  }

  /// Call from dispose to clean up mixin-owned resources.
  void disposeSheetDrag() {
    sheetDragPositionNotifier.dispose();
    _dragOverlayEntry?.remove();
    _dragOverlayEntry = null;
  }

  /// 统一处理任务更新失败：显示错误 Toast。
  ///
  /// 当传入 [error] 时走 [SymnexErrorReporter] 生成用户可读消息；
  /// 否则使用默认文案（适用于操作返回 false 的场景）。
  void handleTaskUpdateFailure([Object? error]) {
    if (!mounted) return;
    final result = error != null
        ? SymnexErrorReporter.toUserMessage(error)
        : null;
    AppToast.show(
      context,
      message: result?.description ?? '没能更新这个任务，再试一次？',
      type: ToastType.error,
      actionLabel: result?.actionLabel,
    );
  }
}
