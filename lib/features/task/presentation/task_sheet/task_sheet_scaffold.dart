import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../../core/extensions/context_extension.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/smooth_corner.dart';
import '../../../../core/theme/task_sheet_tokens.dart';

class TaskSheetExpandController extends ChangeNotifier {
  TaskSheetExpandController({required bool initialFull}) : _full = initialFull;
  bool _full;
  bool get isFull => _full;

  void expandForEdit() {
    if (_full) return;
    _full = true;
    notifyListeners();
  }
}

/// One reading order and one scroll viewport, including at large text scales.
/// Only the close/expand rail is fixed; nothing in the body can be clipped by
/// an oversized header or fixed footer when the IME occupies the lower screen.
class TaskSheetScaffold extends StatefulWidget {
  const TaskSheetScaffold({
    super.key,
    required this.expandController,
    required this.topInset,
    required this.canPop,
    required this.onRequestClose,
    this.leading,
    this.isNew = false,
    required this.header,
    required this.bodyChildren,
    required this.footer,
  });

  final TaskSheetExpandController expandController;
  final double topInset;
  final bool canPop;
  final VoidCallback onRequestClose;
  final Widget? leading;
  final bool isNew;
  final Widget header;
  final List<Widget> bodyChildren;
  final Widget footer;

  @override
  State<TaskSheetScaffold> createState() => _TaskSheetScaffoldState();
}

class _TaskSheetScaffoldState extends State<TaskSheetScaffold> {
  double _railDrag = 0;

  @override
  Widget build(BuildContext context) {
    final MediaQueryData media = MediaQuery.of(context);
    final theme = Theme.of(context);
    final bool full = widget.expandController.isFull;
    return PopScope(
      canPop: widget.canPop,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) widget.onRequestClose();
      },
      child: LayoutBuilder(
        builder: (context, box) {
          final maxH = box.maxHeight.isFinite
              ? box.maxHeight
              : media.size.height;
          final bottom = media.viewInsets.bottom.clamp(0.0, maxH);
          final avail = math.max(0.0, maxH - bottom - widget.topInset);
          final railHeight = avail >= TaskSheetTokens.railHeight
              ? TaskSheetTokens.railHeight
              : avail >= TaskSheetTokens.touch
                  ? TaskSheetTokens.touch
                  : 0.0;
          final safeBottom = math.max(media.padding.bottom, AppSpacing.sm);
          final bodyHeight = full
              ? math.max(0.0, avail - railHeight - safeBottom)
              : 0.0;
          final radius = BorderRadius.vertical(
            top: Radius.circular(context.shape.overlay),
          );
          return Padding(
            padding: EdgeInsets.only(bottom: bottom),
            child: ConstrainedBox(
              constraints: full
                  ? BoxConstraints.tightFor(height: avail)
                  : BoxConstraints(maxHeight: avail),
              child: DecoratedBox(
                decoration: smoothDecoration(
                  color: theme.colorScheme.surface,
                  borderRadius: radius,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (railHeight > 0)
                      SizedBox(height: railHeight, child: _rail(context, full)),
                    Flexible(
                      child: SingleChildScrollView(
                        key: const ValueKey('task_sheet_document'),
                        keyboardDismissBehavior:
                            ScrollViewKeyboardDismissBehavior.manual,
                        padding: EdgeInsets.only(bottom: safeBottom),
                        // 短稿时工具靠下，长稿或键盘升起时随正文滚动。
                        child: ConstrainedBox(
                          constraints: BoxConstraints(minHeight: bodyHeight),
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: TaskSheetTokens.gutter,
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  children: [
                                    widget.header,
                                    const SizedBox(height: AppSpacing.sm),
                                    ...widget.bodyChildren,
                                    const SizedBox(height: AppSpacing.lg),
                                  ],
                                ),
                              ),
                              widget.footer,
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _rail(BuildContext context, bool full) {
    final tokens = context.tokenColors;
    return Stack(
      alignment: Alignment.center,
      children: [
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onVerticalDragStart: (_) => _railDrag = 0,
            onVerticalDragUpdate: (info) => _railDrag += info.delta.dy,
            onVerticalDragCancel: () => _railDrag = 0,
            onVerticalDragEnd: (info) {
              final velocity = info.velocity.pixelsPerSecond.dy;
              if (velocity >= 700 || _railDrag >= 72) {
                widget.onRequestClose();
              } else if (velocity <= -700 || _railDrag <= -72) {
                widget.expandController.expandForEdit();
              }
              _railDrag = 0;
            },
            child: Semantics(
              container: true,
              button: !full,
              label: widget.isNew ? null : full ? '任务详情' : '展开任务详情',
              onTap: full ? null : widget.expandController.expandForEdit,
              child: InkWell(
                excludeFromSemantics: true,
                onTap: full ? null : widget.expandController.expandForEdit,
                child: Center(
                  child: Container(
                    width: AppSpacing.xxl,
                    height: AppSpacing.xs,
                    decoration: smoothDecoration(
                      color: tokens.textTertiary.withValues(alpha: 0.38),
                      borderRadius: BorderRadius.circular(context.shape.radiusMd),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        // 两端等宽，让拉手始终落在屏幕中线。
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.s2_5),
          child: Row(
            children: [
              Expanded(
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: widget.leading,
                ),
              ),
              const SizedBox(width: TaskSheetTokens.touch),
              Expanded(
                child: Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: Tooltip(
                    message: widget.isNew ? '关闭新建任务' : '关闭任务详情',
                    child: InkWell(
                      key: const ValueKey('task_sheet_close'),
                      onTap: widget.onRequestClose,
                      borderRadius: BorderRadius.circular(context.shape.radiusMd),
                      child: SizedBox.square(
                        dimension: TaskSheetTokens.touch,
                        child: Center(
                          child: Text(
                            '关闭',
                            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                              color: tokens.textSecondary,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
