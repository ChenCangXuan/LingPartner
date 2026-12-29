import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/partner/todo_batch.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_radius.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/partner_typography.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/chat_reading_edges.dart';
import 'partner_card_parts.dart';
import 'partner_todo_list.dart';

export 'partner_todo_list.dart' show PartnerTodoEdit, PartnerTodoList;

/// 由发起端按草稿标识和版本给 key。跨页面去重、朗读结束与截止时间由上层管理。
class PartnerTodoPreview extends StatefulWidget {
  const PartnerTodoPreview({
    super.key,
    required this.batch,
    required this.seconds,
    required this.remainingSeconds,
    required this.onShown,
    required this.onPause,
    required this.onConfirm,
    required this.onCancel,
    required this.busy,
    this.warning,
    this.edit,
  });

  final TodoBatch batch;
  final int seconds;
  final int? remainingSeconds;
  final VoidCallback onShown;
  final VoidCallback onPause;
  final VoidCallback onConfirm;
  final VoidCallback onCancel;
  final bool busy;
  final String? warning;
  final PartnerTodoEdit? edit;

  @override
  State<PartnerTodoPreview> createState() => _PartnerTodoPreviewState();
}

class _PartnerTodoPreviewState extends State<PartnerTodoPreview> {
  final _details = ScrollController();
  bool _queued = false;
  bool _reported = false;
  bool _manual = false;

  bool get _waiting => widget.remainingSeconds == 0;
  bool get _canAct => !widget.busy && !_waiting;
  bool get _canReport =>
      !_reported &&
      !_manual &&
      !widget.busy &&
      widget.remainingSeconds == null &&
      widget.seconds > 0;

  @override
  void didUpdateWidget(PartnerTodoPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 重新解析同一版本不能再次计时。即便改回原文，新版本也须重新完整展示。
    if (!sameTodoPreview(oldWidget.batch, widget.batch) ||
        oldWidget.edit != null &&
            widget.edit != null &&
            oldWidget.edit!.revision != widget.edit!.revision) {
      _reported = false;
      _manual = false;
    } else if (oldWidget.remainingSeconds != null &&
        widget.remainingSeconds == null) {
      _manual = true;
    }
  }

  @override
  void dispose() {
    _details.dispose();
    super.dispose();
  }

  void _act(VoidCallback action) {
    if (!_canAct) return;
    // 先封住同一帧待发的展示回执，暂停是否成功仍由电脑决定。
    if (widget.remainingSeconds == null && !_manual) {
      setState(() => _manual = true);
    }
    action();
  }

  void _checkAfterPaint() {
    if (!_canReport || _queued) return;
    _queued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _queued = false;
      if (!mounted || !_canReport) return;
      final box = context.findRenderObject();
      if (box is! RenderBox ||
          !box.attached ||
          !box.hasSize ||
          box.size.isEmpty) {
        return;
      }
      final route = ModalRoute.of(context);
      if (route == null ||
          !route.isCurrent ||
          route.offstage ||
          !TickerMode.valuesOf(context).enabled ||
          !Visibility.of(context)) {
        return;
      }
      if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed ||
          route.animation?.isCompleted == false ||
          route.secondaryAnimation?.isDismissed == false ||
          Scrollable.maybeOf(context)?.position.isScrollingNotifier.value ==
              true) {
        _checkAfterPaint();
        return;
      }
      if (_details.hasClients && _details.position.maxScrollExtent > 0) {
        setState(() => _manual = true);
        return;
      }

      switch (_visibility(context, box)) {
        case _Visibility.complete:
          _reported = true;
          widget.onShown();
        case _Visibility.tooTall:
          setState(() => _manual = true);
        case _Visibility.covered:
          // 只随下次实际绘制复核，不能主动请求帧、启动计时或滚动消息。
          _checkAfterPaint();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    _checkAfterPaint();
    // 整个矩形都参与命中测试，留白也计入可见范围。
    return Listener(
      behavior: HitTestBehavior.opaque,
      child: PartnerCardSurface(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.md,
            AppSpacing.md,
            AppSpacing.md,
            AppSpacing.xs,
          ),
          child: PartnerTodoList(
            batch: widget.batch,
            edit: widget.edit,
            busy: widget.busy,
            expired: _waiting,
            onPause: _canAct ? () => _act(widget.onPause) : null,
            // 请求暂停到回执之间不能再上报「已展示」。
            onEditStart: () => _manual = true,
            previewBuilder: _preview,
          ),
        ),
      ),
    );
  }

  Widget _preview(Widget rows, TodoPreviewControls controls) {
    final colors = context.tokenColors;
    final remaining = controls.paused ? null : widget.remainingSeconds;
    final seconds =
        remaining ?? (_manual || controls.paused ? 0 : widget.seconds);
    final count = widget.batch.items.length;
    final warning = widget.warning?.trim();
    final details = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: AppSpacing.sm,
          children: [
            PartnerCardLabel(
              icon: AppIcons.addCircle,
              color: colors.primaryText,
              child: Text(
                '将新增 $count 项',
                semanticsLabel: '将新增 $count 项待办',
                style: PartnerTypography.cardTitle(colors),
              ),
            ),
            if (controls.pausing)
              Semantics(
                liveRegion: true,
                child: Text('正在请求暂停…', style: context.textTheme.bodySmall),
              )
            else if (seconds > 0 && !_waiting)
              Semantics(
                button: true,
                onTapHint: '暂缓整批待办',
                child: InkWell(
                  borderRadius: BorderRadius.circular(context.shape.radiusMd),
                  onTap: controls.guard(() => _act(widget.onPause)),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      vertical: AppSpacing.xs,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          AppIcons.pause,
                          size: PartnerTypography.bodySmall,
                          color: colors.primaryText,
                        ),
                        const SizedBox(width: AppSpacing.xs),
                        Flexible(
                          child: Text(
                            '$seconds 秒后记下',
                            style: PartnerTypography.monoNum(
                              colors.primaryText,
                              size: PartnerTypography.bodySmall,
                              weight: FontWeight.w600,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              )
            else
              Text(
                _waiting ? '等电脑确认结果' : '请手动确认',
                style: PartnerTypography.monoNum(
                  colors.textSecondary,
                  size: PartnerTypography.bodySmall,
                  weight: FontWeight.w600,
                ),
              ),
          ],
        ),
        const SizedBox(height: AppSpacing.sm),
        if (seconds > 0 && widget.seconds > 0)
          ExcludeSemantics(
            child: LinearProgressIndicator(
              minHeight: AppSpacing.half,
              value: (seconds / widget.seconds).clamp(0.0, 1.0),
              color: colors.primary,
              backgroundColor: colors.primaryTint1,
              borderRadius: AppRadius.borderFull,
            ),
          )
        else
          Divider(
            height: AppSpacing.half,
            thickness: AppSpacing.dividerWidth,
            color: colors.borderHairline,
          ),
        rows,
        if (warning != null && warning.isNotEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
            child: Semantics(
              liveRegion: true,
              child: Text(
                warning,
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: context.colorScheme.error),
              ),
            ),
          ),
      ],
    );

    return LayoutBuilder(
      builder: (context, bounds) {
        // 两个文字按钮各留一个触控区，主按钮按四字和实际内距预留。
        final rowWidth =
            kMinInteractiveDimension * 2 +
            PartnerTypography.bodyMedium * 4 +
            PartnerTheme.buttonPaddingSM.horizontal +
            AppSpacing.xs * 2;
        final narrow = bounds.maxWidth < rowWidth;
        final actions = _actions(context, narrow: narrow, controls: controls);
        // 消息流拥有滚动。仅独立限高时让明细滚动，保留操作区。
        final actionHeight =
            (narrow ? 2 : 1) * kMinInteractiveDimension + AppSpacing.hairline;
        if (bounds.maxHeight < actionHeight + AppSpacing.xl) {
          return SingleChildScrollView(
            controller: _details,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [details, actions],
            ),
          );
        }
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (bounds.hasBoundedHeight)
              Flexible(
                child: SingleChildScrollView(
                  controller: _details,
                  child: details,
                ),
              )
            else
              details,
            actions,
          ],
        );
      },
    );
  }

  Widget _actions(
    BuildContext context, {
    required bool narrow,
    required TodoPreviewControls controls,
  }) {
    final pause = AppButton(
      size: AppButtonSize.small,
      variant: AppButtonVariant.text,
      label: '暂缓',
      onPressed: controls.guard(() => _act(widget.onPause)),
    );
    final cancel = AppButton(
      size: AppButtonSize.small,
      variant: AppButtonVariant.neutralText,
      label: '取消',
      onPressed: controls.guard(() => _act(widget.onCancel)),
    );
    final confirm = AppButton(
      size: AppButtonSize.small,
      width: narrow ? AppButtonWidth.fill : AppButtonWidth.hug,
      label: '现在记下',
      onPressed: controls.guard(() => _act(widget.onConfirm)),
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Divider(
          height: AppSpacing.hairline,
          thickness: AppSpacing.dividerWidth,
          color: context.tokenColors.borderHairline,
        ),
        if (narrow) ...[
          Row(
            children: [
              Expanded(child: pause),
              Expanded(child: cancel),
            ],
          ),
          confirm,
        ] else
          Row(
            children: [
              pause,
              const Spacer(),
              cancel,
              const SizedBox(width: AppSpacing.xs),
              confirm,
            ],
          ),
      ],
    );
  }
}

enum _Visibility { complete, covered, tooTall }

_Visibility _visibility(BuildContext context, RenderBox box) {
  final view = View.of(context);
  final media = MediaQueryData.fromView(view);
  final safe = media.padding.deflateRect(
    media.viewInsets.deflateRect(Offset.zero & media.size),
  );
  final rect = MatrixUtils.transformRect(
    box.getTransformTo(null),
    Offset.zero & box.size,
  );
  if (!rect.isFinite || rect.isEmpty) return _Visibility.covered;
  var visible = safe.intersect(
    MediaQuery.viewInsetsOf(context).deflateRect(Offset.zero & media.size),
  );
  final surfaces = <Rect>[];

  // 对话列表本身允许越界绘制，顶栏下方还有无法靠命中测试识别的渐隐区。
  final fade = context.findAncestorWidgetOfExactType<ChatReadingTopFade>();
  final mask = context.findAncestorRenderObjectOfType<RenderShaderMask>();
  if (fade != null && mask != null) {
    visible = visible.intersect(
      MatrixUtils.transformRect(
        mask.getTransformTo(null),
        Rect.fromLTRB(
          0,
          fade.recoveryBottom,
          mask.size.width,
          mask.size.height,
        ),
      ),
    );
  }

  RenderObject child = box;
  while (child.parent != null) {
    final parent = child.parent!;
    if (!parent.paintsChild(child) ||
        parent is RenderOpacity && parent.opacity < 1 ||
        parent is RenderAnimatedOpacity && parent.opacity.value < 1) {
      return _Visibility.covered;
    }
    final clip = parent is RenderBox && parent is RenderAbstractViewport
        ? Offset.zero & parent.size
        : parent.describeApproximatePaintClip(child);
    if (clip != null) {
      visible = visible.intersect(
        MatrixUtils.transformRect(parent.getTransformTo(null), clip),
      );
    }
    // Stack 和 Overlay 中后绘制的兄弟层可能穿透点击。
    if (parent is ContainerRenderObjectMixin<RenderBox, StackParentData> &&
        parent is! RenderIndexedStack) {
      var above = false;
      parent.visitChildren((sibling) {
        if (above && sibling is RenderBox) _collectSurfaces(sibling, surfaces);
        if (identical(sibling, child)) above = true;
      });
    }
    child = parent;
  }

  // 快聊的输入面与消息通铺在同一层。扣掉停靠在下沿的整宽输入面，
  // 过长的预告即使分几次滚过也不会开始倒计时。
  if (fade != null) {
    for (final surface in surfaces) {
      if (surface.left <= rect.left &&
          surface.right >= rect.right &&
          surface.bottom >= visible.bottom &&
          surface.top > visible.top &&
          surface.top < visible.bottom) {
        visible = Rect.fromLTRB(
          visible.left,
          visible.top,
          visible.right,
          surface.top,
        );
      }
    }
  }
  if (visible.isEmpty) return _Visibility.covered;
  if (rect.height > visible.height) return _Visibility.tooTall;
  if (visible.intersect(rect) != rect || surfaces.any(rect.overlaps)) {
    return _Visibility.covered;
  }

  // 弹层、输入栏和浮动操作可与列表共用路由，必须实际命中这张卡。
  for (final x in [rect.left + 0.5, rect.center.dx, rect.right - 0.5]) {
    for (final y in [rect.top + 0.5, rect.center.dy, rect.bottom - 0.5]) {
      final result = HitTestResult();
      WidgetsBinding.instance.hitTestInView(result, Offset(x, y), view.viewId);
      if (!result.path.any((entry) => identical(entry.target, box))) {
        return _Visibility.covered;
      }
    }
  }
  return _Visibility.complete;
}

// 输入面上方的「回到底部」隐藏后仍占位，不能把整列当成不透明面。
void _collectSurfaces(RenderBox sibling, List<Rect> surfaces) {
  if (!sibling.hasSize ||
      sibling.size.isEmpty ||
      sibling is RenderOffstage && sibling.offstage ||
      sibling is RenderFollowerLayer &&
          sibling.link.leader == null &&
          !sibling.showWhenUnlinked ||
      sibling is RenderOpacity && sibling.opacity == 0 ||
      sibling is RenderAnimatedOpacity && sibling.opacity.value == 0) {
    return;
  }
  // 输入光标和选区的 TapRegion 覆盖整个窗口，但它只参与命中，不绘制遮罩。
  // 继续核对真实子内容，弹层、色块和遮挡仍然有效。
  if (sibling is RenderTapRegion ||
      sibling is RenderExcludeSemantics ||
      sibling is RenderFollowerLayer ||
      sibling is RenderRepaintBoundary ||
      sibling is RenderSemanticsAnnotations ||
      sibling is RenderFlex ||
      sibling is RenderShiftedBox ||
      sibling is RenderIgnorePointer ||
      sibling is RenderConstrainedBox ||
      sibling is RenderOpacity ||
      sibling is RenderAnimatedOpacity) {
    sibling.visitChildren((child) {
      if (child is RenderBox) _collectSurfaces(child, surfaces);
    });
    return;
  }
  surfaces.add(
    MatrixUtils.transformRect(
      sibling.getTransformTo(null),
      sibling.paintBounds,
    ),
  );
}
