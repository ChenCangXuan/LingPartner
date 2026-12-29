import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/accessibility/motion_helper.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/smooth_corner.dart';
import '../../widgets/common/app_button.dart';
import 'partner_card_parts.dart';

/// 一条消息中已完成的结果共用一张卡面，按稳定身份保留翻页位置。
class PartnerDeliveryStack extends StatefulWidget {
  const PartnerDeliveryStack({
    super.key,
    required this.identities,
    required this.itemBuilder,
    this.failed = 0,
  });

  /// 按显示顺序提供互不重复的身份，后到的结果可以插入前面。
  final List<Object> identities;

  /// 只构建卡片内层。selected 仅在展开且选中时为真。
  /// focus 只记录收起后要显示的条目，打开详情由条目自己处理。
  final Widget Function(
    BuildContext context,
    int index,
    bool selected,
    VoidCallback focus,
  )
  itemBuilder;
  final int failed;

  /// 组内每一项都可区分收起和展开未选中，便于设置分组标题和读屏状态。
  static bool expandedOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_DeliveryLayout>()?.expanded ??
      false;

  @override
  State<PartnerDeliveryStack> createState() => _PartnerDeliveryStackState();
}

class _DeliveryLayout extends InheritedWidget {
  const _DeliveryLayout({required this.expanded, required super.child});

  final bool expanded;

  @override
  bool updateShouldNotify(_DeliveryLayout oldWidget) =>
      oldWidget.expanded != expanded;
}

class _PartnerDeliveryStackState extends State<PartnerDeliveryStack>
    with AutomaticKeepAliveClientMixin {
  int _index = 0;
  bool _expanded = false;
  bool _hover = false;
  bool _interrupted = false;
  final _drag = ValueNotifier<double>(0);

  @override
  bool get wantKeepAlive => _expanded || _index != 0;

  @override
  void dispose() {
    _drag.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(PartnerDeliveryStack oldWidget) {
    super.didUpdateWidget(oldWidget);
    final old = oldWidget.identities;
    final next = old.isEmpty ? -1 : widget.identities.indexOf(old[_index]);
    _index = next < 0 ? 0 : next;
    if (widget.identities.length <= 1) _expanded = false;
    updateKeepAlive();
  }

  void _move(int by) => _select(_index + by);

  void _select(int next) {
    if (next < 0 || next >= widget.identities.length || next == _index) return;
    setState(() => _index = next);
    updateKeepAlive();
  }

  Widget _entry(int index) {
    final identity = widget.identities[index];
    void focus() {
      if (!mounted) return;
      _select(widget.identities.indexOf(identity));
    }

    return Builder(
      key: ValueKey(identity),
      builder: (context) => widget.itemBuilder(
        context,
        index,
        _expanded && index == _index,
        focus,
      ),
    );
  }

  Widget _stack() {
    final tokens = context.tokenColors;
    final layers = widget.identities.length > 2 ? 2 : 1;
    final reduceMotion = MotionHelper.shouldReduceMotion(context);
    return GestureDetector(
      onHorizontalDragStart: (_) {
        _interrupted = false;
        _drag.value = 0;
      },
      onHorizontalDragUpdate: (details) => _drag.value += details.delta.dx,
      onHorizontalDragCancel: () => _drag.value = 0,
      onHorizontalDragEnd: (details) {
        final velocity = details.primaryVelocity ?? 0;
        final distance = _drag.value;
        _drag.value = 0;
        if (_interrupted) return;
        if (distance.abs() < AppSpacing.xl && velocity.abs() < 250) return;
        _move(
          (distance.abs() < AppSpacing.xl ? velocity : distance) < 0 ? 1 : -1,
        );
      },
      // 横拖一旦被接纳，系统取消触摸也可能触发 onHorizontalDragEnd。
      child: Listener(
        onPointerCancel: (_) => _interrupted = true,
        child: Stack(
          children: [
            for (var i = layers; i > 0; i--)
              Positioned.fill(
                left: i * AppSpacing.sm,
                right: i * AppSpacing.sm,
                top: i * AppSpacing.xs,
                bottom: (layers - i) * AppSpacing.xs,
                child: DecoratedBox(
                  decoration: smoothDecoration(
                    color: i == 1 ? tokens.surfaceSunken : tokens.surfaceCard,
                    borderRadius: BorderRadius.circular(context.shape.card),
                    borderColor: tokens.borderHairline,
                    borderWidth: AppSpacing.hairline,
                  ),
                ),
              ),
            Padding(
              padding: EdgeInsets.only(bottom: layers * AppSpacing.xs),
              // 拖动时只移动顶层，保留卡片内容和焦点，松手后回到原位。
              child: ValueListenableBuilder<double>(
                valueListenable: _drag,
                child: PartnerCardSurface(child: _entry(_index)),
                builder: (context, distance, child) {
                  if (reduceMotion) return child!;
                  return AnimatedContainer(
                    duration: distance == 0 ? PartnerTheme.fast : Duration.zero,
                    curve: Curves.easeOut,
                    transform: Matrix4.translationValues(
                      (distance / 3).clamp(-AppSpacing.md, AppSpacing.md),
                      0,
                      0,
                    ),
                    child: child,
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _controls() => LayoutBuilder(
    builder: (context, bounds) {
      final arrows = !_expanded && _hover && bounds.maxWidth >= 240;
      final count = widget.identities.length;
      final previous = !_expanded && _index > 0;
      final next = !_expanded && _index < count - 1;
      String position(int index) => '第 ${index + 1} 张，共 $count 张';
      return Row(
        children: [
          Expanded(
            child: Semantics(
              value: position(_index),
              increasedValue: next ? position(_index + 1) : null,
              decreasedValue: previous ? position(_index - 1) : null,
              onIncrease: next ? () => _move(1) : null,
              onDecrease: previous ? () => _move(-1) : null,
              excludeSemantics: true,
              child: Text(
                '${_index + 1} / $count',
                style: PartnerTypography.monoNum(
                  context.tokenColors.textSecondary,
                  size: PartnerTypography.bodySmall,
                ),
              ),
            ),
          ),
          if (arrows) ...[
            AppButton.iconButton(
              iconData: AppIcons.chevronLeft,
              semanticLabel: '上一张',
              onPressed: previous ? () => _move(-1) : null,
            ),
            AppButton.iconButton(
              iconData: AppIcons.chevronRight,
              semanticLabel: '下一张',
              onPressed: next ? () => _move(1) : null,
            ),
          ],
          Semantics(
            expanded: _expanded,
            child: AppButton(
              variant: AppButtonVariant.neutralText,
              size: AppButtonSize.small,
              label: _expanded ? '收起' : '全部展开',
              onPressed: () {
                setState(() => _expanded = !_expanded);
                updateKeepAlive();
              },
            ),
          ),
        ],
      );
    },
  );

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return _DeliveryLayout(expanded: _expanded, child: _body(context));
  }

  Widget _body(BuildContext context) {
    final count = widget.identities.length;
    if (count == 0) {
      return widget.failed > 0 ? _summary(context) : const SizedBox.shrink();
    }
    if (count == 1 && widget.failed == 0) {
      return PartnerCardSurface(child: _entry(0));
    }
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: CallbackShortcuts(
        bindings: {
          if (!_expanded && count > 1) ...{
            const SingleActivator(LogicalKeyboardKey.arrowLeft): () =>
                _move(-1),
            const SingleActivator(LogicalKeyboardKey.arrowRight): () =>
                _move(1),
          },
        },
        child: Focus(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_expanded || count == 1)
                PartnerCardSurface(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (int i = 0; i < count; i++) ...[
                        if (i != 0)
                          Divider(
                            indent: AppSpacing.md,
                            endIndent: AppSpacing.md,
                            height: AppSpacing.hairline,
                            thickness: AppSpacing.dividerWidth,
                            color: context.tokenColors.borderHairline,
                          ),
                        _entry(i),
                      ],
                    ],
                  ),
                )
              else
                _stack(),
              if (count > 1) _controls(),
              if (widget.failed > 0) _summary(context),
            ],
          ),
        ),
      ),
    );
  }

  Widget _summary(BuildContext context) => Semantics(
    liveRegion: true,
    child: Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
      child: Text(
        '已完成 ${widget.identities.length} 项 · ${widget.failed} 项未完成',
        style: Theme.of(context).textTheme.bodySmall
            ?.copyWith(color: context.tokenColors.textSecondary),
      ),
    ),
  );
}
