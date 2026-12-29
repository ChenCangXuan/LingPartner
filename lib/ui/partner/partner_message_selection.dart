/// 伙伴对话页消息直入划词与合一浮动工具条（支柱六第 2 条）。
///
/// - [PartnerMessageSelection]：单条消息边界限幅自滚选区 + 流式延迟注册（[_HeldSelectables]），
///   长按直接选中手指下词句并带出可拖拽手柄，上方经 [AppTextSelectionMenu]
///   展示合一工具条：`引用 | 复制 | 朗读 | 全选 | 更多`（废除两步「选取文字」跳转，
///   「更多」固定末位；「朗读」只在调用方给出 [PartnerMessageSelection.readAloudSourceId]
///   时出现，有选区念选区、无选区念整条，送引擎前一律先过 TtsTextSanitizer）。
/// - [showPartnerMessageMoreSheet]：点「更多」展开精确到秒时间、复制整条原文、朗读整条与整条引用面板。
///
/// 整条回复已退役：引用是唯一入口，右拉手势与「回复」按钮项都不再存在。
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart'
    show Clipboard, ClipboardData, HapticFeedback;

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../widgets/common/app_bottom_sheet.dart';
import '../../widgets/common/app_sheet_content.dart';
import '../../widgets/common/app_overflow_menu.dart';
import '../../widgets/common/app_toast.dart';
import 'partner_chat_view_models.dart' show formatPreciseMessageTimestamp;
import 'partner_read_aloud_action.dart';

/// 单条消息直入划词容器：长按直接选中词句并弹出合一浮动胶囊条。
class PartnerMessageSelection extends StatefulWidget {
  const PartnerMessageSelection({
    super.key,
    required this.text,
    required this.child,
    this.onQuote,
    this.onMore,
    this.live = false,
    this.readAloudSourceId,
    this.readAloudSessionId,
  });

  /// 整条消息原文（无局部选区时供复制与引用兜底）。
  final String text;

  final Widget child;

  /// 点击「引用」回调：传出选中的片段，若无局部选区则传整条原文。
  final ValueChanged<String>? onQuote;

  /// 点击「更多」回调：打开精确到秒时间与整条操作面板。
  final VoidCallback? onMore;

  /// 是否仍在流式写入（流式期间延迟注册 selectable，触碰或停流后一次性移交）。
  final bool live;

  /// 长按菜单「朗读」的来源标识；为 `null` 时不出现该项。
  ///
  /// 拼接规则见 `partner_read_aloud_action.dart`：同一条消息上必须稳定，
  /// 否则控制器认不出「正在念的就是这一条」，按钮不会切成「停止」。
  final String? readAloudSourceId;

  /// 朗读所属会话；切会话停播按它比对，快聊浮窗收起也按它停。
  final String? readAloudSessionId;

  @override
  State<PartnerMessageSelection> createState() =>
      _PartnerMessageSelectionState();
}

class _PartnerMessageSelectionState extends State<PartnerMessageSelection>
    with AutomaticKeepAliveClientMixin {
  late final _PartnerMessageEdgeSelection _edgeSelection =
      _PartnerMessageEdgeSelection();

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
      // 「朗读」紧跟「复制」：都是「把这一条拿走」的动作，相邻最省眼。
      // 有选区只念选区，没有则念整条——与「复制」同一套载荷口径。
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
      // 「更多」固定末位。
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
    final Widget content = _HeldSelectables(
      live: widget.live,
      child: widget.child,
    );
    return SelectionArea(
      onSelectionChanged: _onSelectionChanged,
      contextMenuBuilder: _buildToolbar,
      child: scrollable == null
          ? content
          : Builder(
              builder: (BuildContext innerContext) {
                final ValueListenable<SelectableRegionSelectionStatus>? status =
                    SelectableRegionSelectionStatusScope.maybeOf(innerContext);
                if (status == null) return content;
                _edgeSelection
                  ..scrollable = scrollable
                  ..status = status;
                return SelectionContainer(
                  delegate: _edgeSelection,
                  child: content,
                );
              },
            ),
    );
  }
}

/// 单消息边界限幅自滚选区代理：拖选接近视口上下边缘时驱动外层列表平滑滚动，
/// 但严格停在本条消息边界内，不越界拉动整段对话。
class _PartnerMessageEdgeSelection extends StaticSelectionContainerDelegate {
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

/// 流式期间暂存子节点 selectable，待手指按下、键盘获焦或流式结束后一次性注册。
class _HeldSelectables extends StatefulWidget {
  const _HeldSelectables({required this.live, required this.child});

  final bool live;
  final Widget child;

  @override
  State<_HeldSelectables> createState() => _HeldSelectablesState();
}

class _HeldSelectablesState extends State<_HeldSelectables> {
  late final _SelectableGate _gate = _SelectableGate(!widget.live);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _gate.region = SelectionContainer.maybeOf(context);
    if (Focus.maybeOf(context)?.hasFocus ?? false) _gate.open();
  }

  @override
  void didUpdateWidget(covariant _HeldSelectables oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.live) _gate.open();
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) => _gate.open(),
      child: SelectionRegistrarScope(registrar: _gate, child: widget.child),
    );
  }
}

class _SelectableGate implements SelectionRegistrar {
  _SelectableGate(this._open);

  final Set<Selectable> _held = <Selectable>{};
  bool _open;
  SelectionRegistrar? _region;

  SelectionRegistrar? get region => _region;
  set region(SelectionRegistrar? value) {
    if (identical(value, _region)) return;
    if (_open) {
      for (final Selectable s in _held) {
        _region?.remove(s);
        value?.add(s);
      }
    }
    _region = value;
  }

  void open() {
    if (_open) return;
    _open = true;
    final SelectionRegistrar? target = _region;
    if (target == null || _held.isEmpty) return;
    for (final Selectable s in _held) {
      target.add(s);
    }
    SchedulerBinding.instance.ensureVisualUpdate();
  }

  @override
  void add(Selectable selectable) {
    _held.add(selectable);
    if (_open) _region?.add(selectable);
  }

  @override
  void remove(Selectable selectable) {
    if (!_held.remove(selectable)) return;
    if (_open) _region?.remove(selectable);
  }
}

/// 气泡浮动菜单点「更多」后展开的操作面板（展示精确到秒时间、整条复制与整条引用）。
Future<void> showPartnerMessageMoreSheet(
  BuildContext context, {
  required String text,
  DateTime? createdAt,
  VoidCallback? onQuoteWhole,
  String? readAloudSourceId,
  String? readAloudSessionId,
}) async {
  final PartnerTokenColors tokens = context.tokenColors;
  final String? action = await AppBottomSheet.show<String>(
    context,
    title: '消息操作',
    child: Column(
      key: const ValueKey<String>('partner_message_more_sheet'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (createdAt != null) ...<Widget>[
          Padding(
            key: const ValueKey<String>(
              'partner_message_more_precise_timestamp',
            ),
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.sm,
              AppSpacing.xs,
              AppSpacing.sm,
              AppSpacing.sm,
            ),
            child: Text(
              formatPreciseMessageTimestamp(createdAt),
              style: PartnerTypography.monoNum(
                tokens.textTertiary,
                size: PartnerTypography.label,
              ),
            ),
          ),
        ],
        AppSheetRow(
          key: const ValueKey<String>('partner_message_more_copy_all'),
          icon: AppIcons.copy,
          title: const Text('复制整条原文'),
          onTap: () => Navigator.of(context).pop('copy'),
        ),
        // 气泡工具条里已经有「朗读」这一项，这里再给一条是给「刚选中了半句、
        // 又想把整条念完」的场景：工具条那项按选区念，面板这项永远念整条。
        // 两项都只出现一次，菜单内无重复项（契约 08 §8.20.3）。
        if (readAloudSourceId != null && text.trim().isNotEmpty)
          AppSheetRow(
            key: const ValueKey<String>('partner_message_more_read_aloud_all'),
            icon: AppIcons.readAloud,
            title: Text(readAloudWholeLabel(readAloudSourceId)),
            onTap: () => Navigator.of(context).pop('read_aloud'),
          ),
        if (onQuoteWhole != null && text.trim().isNotEmpty)
          AppSheetRow(
            key: const ValueKey<String>('partner_message_more_quote_all'),
            icon: AppIcons.message,
            title: const Text('整条引用'),
            onTap: () => Navigator.of(context).pop('quote'),
          ),
      ],
    ),
  );
  if (!context.mounted || action == null) return;
  switch (action) {
    case 'copy':
      unawaited(Clipboard.setData(ClipboardData(text: text)));
      AppToast.show(context, message: '已复制整条');
    case 'read_aloud':
      unawaited(
        toggleReadAloud(
          context: context,
          rawText: text,
          sourceId: readAloudSourceId!,
          sessionId: readAloudSessionId,
        ),
      );
    case 'quote':
      onQuoteWhole?.call();
  }
}
