/// 远控工作台与压栈子页的直入划词、合一浮动胶囊条与子页回跳引用（支柱六第 2 条）。
///
/// - [RemoteMessageSelection]：长按直接选中手指下词句并带出拖拽手柄，顶部经
///   `AppTextSelectionMenu` 展示合一横向胶囊条：
///   `引用 | 复制 | 朗读 | 全选 | 更多`（「朗读」只在调用方给出
///   [RemoteMessageSelection.readAloudSourceId] 时出现，送引擎前一律先过 TtsTextSanitizer）；
///   流式期复用 [RemoteHeldSelectables] 延后选区注册；
///   处在抽屉承载子树内时，把选区上的横向拖拽原样转交抽屉，避免选区自己的横向识别器
///   抢走消息区整列右滑；
/// - [showRemoteMessageMoreSheet]：点「更多」展示精确到秒时间、整条复制/引用动作与
///   「朗读结论」（只念清洗后的结论段，整条念会把过程也念出来）；
/// - [quoteFromRemoteSubpageAndPopToWorkbench]：在 `RemoteStepDetailPage` / `RemoteLongTextPage`
///   等压栈子页点「引用」时，自动回传工作台控制器并执行 `Navigator.popUntil` 退回工作台栈顶。
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/gestures.dart'
    show HorizontalDragGestureRecognizer, PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart'
    show Clipboard, ClipboardData, HapticFeedback;

import '../../../core/theme/app_icons.dart';
import '../../../widgets/common/app_bottom_sheet.dart';
import '../../../widgets/common/app_overflow_menu.dart';
import '../../../widgets/common/app_toast.dart';
import '../../../ui/partner/partner_read_aloud_action.dart';
import '../remote_detail_widgets.dart';
import '../remote_shell_drawer.dart';
import 'remote_held_selectables.dart';

/// 转交会话抽屉的拖拽设备：触摸与手写笔；鼠标拖拽仍留给选区自身做拖选。
const Set<PointerDeviceKind> _kRemoteSelectionDragDevices = <PointerDeviceKind>{
  PointerDeviceKind.touch,
  PointerDeviceKind.stylus,
  PointerDeviceKind.invertedStylus,
};

/// 格式化精确到秒的远控消息时刻（供「更多」面板抬头展示）。
String formatRemotePreciseTimestamp(DateTime time) {
  final DateTime local = time.toLocal();
  String two(int v) => v.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}:${two(local.second)}';
}

/// 在压栈子页触发「引用」：回传工作台插入内联引用芯片并 `popUntil` 退回工作台栈顶。
void quoteFromRemoteSubpageAndPopToWorkbench(
  BuildContext subpageContext, {
  required String text,
  required ValueChanged<String> onQuote,
  Route<dynamic>? workbenchRoute,
}) {
  final String trimmed = text.trim();
  if (trimmed.isEmpty) return;
  onQuote(text);
  final NavigatorState? nav = Navigator.maybeOf(subpageContext);
  if (nav == null) return;
  nav.popUntil((Route<dynamic> route) {
    if (workbenchRoute != null && identical(route, workbenchRoute)) {
      return true;
    }
    return route.isFirst;
  });
}

/// 远控消息与子页直入划词容器：长按直接进入系统选区并弹出合一横向胶囊条。
class RemoteMessageSelection extends StatefulWidget {
  const RemoteMessageSelection({
    super.key,
    required this.text,
    required this.child,
    this.onQuote,
    this.onMore,
    this.live = false,
    this.readAloudSourceId,
    this.readAloudSessionId,
  });

  /// 整条原文（无局部选区时供引用与复制兜底）。
  final String text;

  final Widget child;

  /// 点击「引用」回调：传出当前选中片段；未选局部时传整条原文。
  final ValueChanged<String>? onQuote;

  /// 点击「更多」回调：打开精确时间与整条操作面板。
  final VoidCallback? onMore;

  /// 是否仍在流式写入（流式期通过 [RemoteHeldSelectables] 延后选区注册）。
  final bool live;

  /// 长按菜单「朗读」的来源标识；为 `null` 时不出现该项。
  ///
  /// 压栈子页（长文本页、步骤详情页）也直接用这个容器，它们没有朗读需求，
  /// 不传即为 `null`，菜单与改造前完全一致。
  final String? readAloudSourceId;

  /// 朗读所属会话；切会话停播按它比对。
  final String? readAloudSessionId;

  @override
  State<RemoteMessageSelection> createState() => _RemoteMessageSelectionState();
}

class _RemoteMessageSelectionState extends State<RemoteMessageSelection>
    with AutomaticKeepAliveClientMixin {
  late final _RemoteMessageEdgeSelection _edgeSelection =
      _RemoteMessageEdgeSelection();

  String _selected = '';

  @override
  bool get wantKeepAlive => _selected.isNotEmpty;

  void _onSelectionChanged(SelectedContent? content) {
    final bool had = _selected.isNotEmpty;
    _selected = content?.plainText ?? '';
    final bool has = _selected.isNotEmpty;
    if (!had && has) {
      unawaited(HapticFeedback.selectionClick());
    }
    if (had != has) {
      updateKeepAlive();
    }
  }

  @override
  void dispose() {
    _edgeSelection.dispose();
    super.dispose();
  }

  void _dismissSelection(SelectableRegionState region) {
    ContextMenuController.removeAny();
    region.hideToolbar();
    region.clearSelection();
  }

  Widget _buildToolbar(BuildContext context, SelectableRegionState region) {
    final List<ContextMenuButtonItem> systemItems =
        region.contextMenuButtonItems;
    ContextMenuButtonItem? findSystem(ContextMenuButtonType type) {
      for (final ContextMenuButtonItem item in systemItems) {
        if (item.type == type) return item;
      }
      return null;
    }

    final String picked = _selected.trim();
    final bool hasPartial = picked.isNotEmpty;
    final String quotePayload = hasPartial ? _selected : widget.text;
    final String copyPayload = hasPartial ? _selected : widget.text;
    final ContextMenuButtonItem? systemSelectAll = findSystem(
      ContextMenuButtonType.selectAll,
    );

    final List<ContextMenuButtonItem> items = <ContextMenuButtonItem>[
      if (widget.onQuote != null && quotePayload.trim().isNotEmpty)
        ContextMenuButtonItem(
          label: '引用',
          onPressed: () {
            _dismissSelection(region);
            widget.onQuote!(quotePayload);
          },
        ),
      ContextMenuButtonItem(
        label: '复制',
        onPressed: () {
          _dismissSelection(region);
          unawaited(Clipboard.setData(ClipboardData(text: copyPayload)));
          AppToast.show(context, message: hasPartial ? '已复制选中内容' : '已复制整条');
        },
      ),
      // 「朗读」跟在「复制」后面：先拿走文字，再决定听不听。
      // 有选区只念选区，没有则念整条。
      if (widget.readAloudSourceId != null && copyPayload.trim().isNotEmpty)
        ContextMenuButtonItem(
          label: readAloudLabel(widget.readAloudSourceId!),
          onPressed: () {
            _dismissSelection(region);
            unawaited(
              toggleReadAloud(
                context: context,
                rawText: copyPayload,
                sourceId: widget.readAloudSourceId!,
                sessionId: widget.readAloudSessionId,
              ),
            );
          },
        ),
      if (systemSelectAll != null)
        ContextMenuButtonItem(
          type: ContextMenuButtonType.selectAll,
          label: '全选',
          onPressed: systemSelectAll.onPressed,
        ),
      if (widget.onMore != null)
        ContextMenuButtonItem(
          label: '更多',
          onPressed: () {
            _dismissSelection(region);
            widget.onMore!();
          },
        ),
    ];

    return AppTextSelectionMenu(
      anchors: region.contextMenuAnchors,
      buttonItems: items,
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final ScrollableState? scrollable = Scrollable.maybeOf(
      context,
      axis: Axis.vertical,
    );
    final Widget content = RemoteHeldSelectables(
      live: widget.live,
      child: widget.child,
    );
    final Widget draggable = _attachDrawerDrag(context, content);
    return SelectionArea(
      onSelectionChanged: _onSelectionChanged,
      contextMenuBuilder: _buildToolbar,
      child: scrollable == null
          ? draggable
          : Builder(
              builder: (BuildContext innerContext) {
                final ValueListenable<SelectableRegionSelectionStatus>? status =
                    SelectableRegionSelectionStatusScope.maybeOf(innerContext);
                if (status == null) return draggable;
                _edgeSelection
                  ..scrollable = scrollable
                  ..status = status;
                return SelectionContainer(
                  delegate: _edgeSelection,
                  child: draggable,
                );
              },
            ),
    );
  }

  /// 选区上的横向拖拽原样转交会话抽屉。
  ///
  /// `SelectableRegion` 对触摸横向拖拽是抢先取胜的一方，若不把这段位移交给抽屉，
  /// 消息区整列右滑就打不开抽屉；选区内部层级更深的代码块与表格横向滚动仍由它们自己吃掉，
  /// 抽屉不受影响。不在抽屉承载子树内（压栈子页、弹窗）时原样返回，不引入任何手势。
  Widget _attachDrawerDrag(BuildContext context, Widget child) {
    final RemoteShellDrawerHostState? drawer =
        RemoteShellDrawerHost.maybeStateOf(context);
    if (drawer == null) return child;
    return RawGestureDetector(
      behavior: HitTestBehavior.translucent,
      gestures: <Type, GestureRecognizerFactory>{
        HorizontalDragGestureRecognizer:
            GestureRecognizerFactoryWithHandlers<
              HorizontalDragGestureRecognizer
            >(
              () => HorizontalDragGestureRecognizer(
                debugOwner: this,
                supportedDevices: _kRemoteSelectionDragDevices,
              ),
              (HorizontalDragGestureRecognizer instance) {
                instance.onStart = (DragStartDetails details) {
                  drawer.beginChildHorizontalDrag();
                };
                instance.onUpdate = (DragUpdateDetails details) {
                  drawer.updateChildHorizontalDrag(details.delta.dx);
                };
                instance.onEnd = (DragEndDetails details) {
                  drawer.endChildHorizontalDrag(details.primaryVelocity ?? 0);
                };
                instance.onCancel = () {
                  drawer.endChildHorizontalDrag(0);
                };
              },
            ),
      },
      child: child,
    );
  }
}

/// 单消息边界限幅自滚选区代理：拖选接近视口边缘时温和滚屏并严格停在单条消息边界内。
class _RemoteMessageEdgeSelection extends StaticSelectionContainerDelegate {
  late ScrollableState scrollable;
  late ValueListenable<SelectableRegionSelectionStatus> status;
  bool _stepping = false;

  @override
  SelectionResult dispatchSelectionEvent(SelectionEvent event) {
    final SelectionResult result = super.dispatchSelectionEvent(event);
    if (event is! SelectionEdgeUpdateEvent ||
        result == SelectionResult.pending) {
      return result;
    }

    final RenderObject? viewportObj = scrollable.context.findRenderObject();
    if (viewportObj is! RenderBox || !viewportObj.hasSize) return result;
    final double y = viewportObj.globalToLocal(event.globalPosition).dy;
    final double height = viewportObj.size.height;
    final double band = math.min(64.0, height / 3);
    final double over = y < band
        ? y - band
        : math.max(0.0, y - (height - band));
    if (over == 0) return result;

    final Rect bounds = MatrixUtils.transformRect(
      getTransformTo(viewportObj),
      Offset.zero & containerSize,
    );
    final double room = over < 0 ? -bounds.top : bounds.bottom - height;
    final double step = math.min(room, over.abs().clamp(4.0, 24.0));
    if (step < 1) return result;

    final ScrollPosition position = scrollable.position;
    final double direction = scrollable.axisDirection == AxisDirection.up
        ? -over.sign
        : over.sign;
    final double target = (position.pixels + direction * step)
        .clamp(position.minScrollExtent, position.maxScrollExtent)
        .toDouble();
    if (target == position.pixels) return result;

    if (status.value == SelectableRegionSelectionStatus.finalized) {
      SchedulerBinding.instance.ensureVisualUpdate();
    } else if (!_stepping) {
      _stepping = true;
      unawaited(
        position
            .animateTo(
              target,
              duration: const Duration(milliseconds: 32),
              curve: Curves.linear,
            )
            .whenComplete(() {
              _stepping = false;
            }),
      );
    }
    return SelectionResult.pending;
  }
}

/// 点浮动工具条「更多」后展开的远控消息操作面板（精确到秒时间 + 整条复制/引用）。
Future<void> showRemoteMessageMoreSheet(
  BuildContext context, {
  required String text,
  DateTime? timestamp,
  ValueChanged<String>? onQuote,
  String? readAloudSourceId,
  String? readAloudSessionId,
}) async {
  final String trimmed = text.trim();
  await AppBottomSheet.show<void>(
    context,
    title: timestamp == null ? '消息操作' : formatRemotePreciseTimestamp(timestamp),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (trimmed.isNotEmpty)
          RemoteSheetAction(
            icon: AppIcons.copy,
            title: '复制整条原文',
            onTap: () {
              Navigator.of(context).pop();
              unawaited(Clipboard.setData(ClipboardData(text: trimmed)));
              AppToast.show(context, message: '已复制整条');
            },
          ),
        // 工具条里的「朗读」按选区念；这里这条永远只念清洗后的结论段，
        // 整条念会把过程也念出来。两项各出现一次，菜单内无重复项
        // （契约 08 §8.20.3）。
        if (readAloudSourceId != null && trimmed.isNotEmpty)
          RemoteSheetAction(
            icon: AppIcons.readAloud,
            title: readAloudConclusionLabel(readAloudSourceId),
            onTap: () {
              Navigator.of(context).pop();
              final String conclusion = readAloudConclusionOf(trimmed);
              unawaited(
                toggleReadAloud(
                  context: context,
                  rawText: conclusion.isEmpty ? trimmed : conclusion,
                  sourceId: readAloudSourceId,
                  sessionId: readAloudSessionId,
                ),
              );
            },
          ),
        if (onQuote != null && trimmed.isNotEmpty)
          RemoteSheetAction(
            icon: AppIcons.quote,
            title: '引用整条',
            onTap: () {
              Navigator.of(context).pop();
              onQuote(trimmed);
            },
          ),
      ],
    ),
  );
}
