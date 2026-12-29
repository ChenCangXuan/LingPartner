import 'dart:math' as math;
import 'dart:ui' show ImageFilter, PointerDeviceKind;

import 'package:flutter/material.dart';

import '../../core/accessibility/motion_helper.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_elevation.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/palette/palette_slots.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/smooth_corner.dart';

/// 选择与编辑共用的居中弹窗。标题和操作固定，正文独立滚动。
/// 分步选择使用 [showSteps]，自管状态的表单使用 [showBuilder]。
/// 内容通过 Navigator.pop(value) 回传结果。
class AppCenterDialog extends StatelessWidget {
  /// 只读详情：占可用高度 55%，正文长但要留出上下文（记忆详情用）。
  static const double heightDetail = 0.55;

  /// 默认档：短表单、选择器、确认（占可用高度 70%）。
  static const double heightRegular = 0.7;

  /// 长列表与长表单：占可用高度 92%，避免内容被 70% 上限切成内部滚动。
  static const double heightTall = 0.92;

  /// 遮罩跟随页面纸色，浅深色共用同一透明度。
  static Color scrimColor(BuildContext context) =>
      context.tokenColors.surfaceBase.withValues(alpha: 0.6);

  /// 开启时仅响应从标题区开始的向下触控拖动。
  final bool enableDrag;

  /// 标题；为 null 时不画标题栏。
  final String? title;

  /// 标题下的补充说明（可选，小字灰色）。
  final String? subtitle;

  /// 分步弹窗的上一步。提供时标题栏显示返回，系统返回执行同一动作。
  final VoidCallback? onBack;

  /// 可选的返回按钮标识，供既有自动化入口复用。
  final Key? backKey;

  /// 弹窗内容。
  final Widget child;

  /// 内容区最大高度占屏幕可用高度的比例（默认 [heightRegular]）。
  final double maxHeightFraction;

  /// 正文滚动控制器；调用方要在原地换内容并保住阅读位置时自己拿着它。
  final ScrollController? scrollController;

  /// 是否显示右上关闭按钮（有标题时默认显示）。
  final bool showClose;

  /// 底部动作区（固定在卡片底部、不随内容滚动）；为 null 时不画。
  ///
  /// 内容只读或点选即生效时留 null，退出靠右上角关闭按钮与遮罩。
  final Widget? actions;

  /// 短列表和设置表单沿用表单阅读宽度。
  final bool formWidth;

  const AppCenterDialog({
    this.formWidth = false,
    super.key,
    this.title,
    this.subtitle,
    this.onBack,
    this.backKey,
    required this.child,
    this.maxHeightFraction = heightRegular,
    this.showClose = true,
    this.enableDrag = false,
    this.actions,
    this.scrollController,
  }) : assert(onBack == null || title != null),
       assert(backKey == null || onBack != null);

  /// 弹出中央弹窗（无标题）。
  static Future<T?> show<T>(
    BuildContext context, {
    required Widget child,
    double maxHeightFraction = heightRegular,
    bool barrierDismissible = true,
    Widget? actions,
  }) {
    return _showWith<T>(
      context,
      title: null,
      subtitle: null,
      child: child,
      maxHeightFraction: maxHeightFraction,
      barrierDismissible: barrierDismissible,
      showClose: false,
      actions: actions,
    );
  }

  /// 弹出中央弹窗（带标题与关闭按钮）。
  static Future<T?> showWithTitle<T>(
    BuildContext context, {
    required String title,
    String? subtitle,
    bool formWidth = false,
    required Widget child,
    double maxHeightFraction = heightRegular,
    bool barrierDismissible = true,
    Widget? actions,
    ScrollController? scrollController,
  }) {
    return _showWith<T>(
      context,
      title: title,
      subtitle: subtitle,
      formWidth: formWidth,
      child: child,
      maxHeightFraction: maxHeightFraction,
      barrierDismissible: barrierDismissible,
      showClose: true,
      actions: actions,
      scrollController: scrollController,
    );
  }

  static Future<T?> _showWith<T>(
    BuildContext context, {
    required String? title,
    required String? subtitle,
    bool formWidth = false,
    required Widget child,
    required double maxHeightFraction,
    required bool barrierDismissible,
    required bool showClose,
    required Widget? actions,
    ScrollController? scrollController,
  }) {
    return _showShell<T>(
      context,
      barrierDismissible: barrierDismissible,
      pageBuilder: (BuildContext ctx) => AppCenterDialog(
        title: title,
        subtitle: subtitle,
        formWidth: formWidth,
        maxHeightFraction: maxHeightFraction,
        showClose: showClose,
        actions: actions,
        scrollController: scrollController,
        child: child,
      ),
    );
  }

  /// 弹出中央弹窗，弹窗本体由调用方自己建：标题 / 内容 / 动作区都要跟着
  /// 调用方自己的状态重建时用（例如下载中与可安装两态的更新弹窗）。
  static Future<T?> showBuilder<T>(
    BuildContext context, {
    required WidgetBuilder builder,
    bool barrierDismissible = true,
    bool useRootNavigator = false,
  }) {
    return _showShell<T>(
      context,
      barrierDismissible: barrierDismissible,
      pageBuilder: builder,
      useRootNavigator: useRootNavigator,
    );
  }

  /// 分步选择：第一页照常构建，第二页只需给出上一步与正在选择的对象。
  ///
  /// ```dart
  /// AppCenterDialog.showSteps(context, builder: (_) => AppCenterDialog(
  ///   title: '选择规格', subtitle: item.name, onBack: showItems, child: options,
  /// ));
  /// ```
  /// 关闭和点按可取消的遮罩直接结束；系统返回只退一步。
  static Future<T?> showSteps<T>(
    BuildContext context, {
    required WidgetBuilder builder,
    bool barrierDismissible = true,
  }) => _showShell<T>(
    context,
    barrierDismissible: barrierDismissible,
    pageBuilder: builder,
    stepped: true,
  );

  /// 默认跟随调用处最近的导航器。页面弹窗留在底栏之上，根层面板
  /// 的子弹窗覆盖面板本身。全局确认继续使用根导航器。
  static Future<T?> _showShell<T>(
    BuildContext context, {
    required bool barrierDismissible,
    required WidgetBuilder pageBuilder,
    bool stepped = false,
    bool useRootNavigator = false,
  }) {
    final navigator = Navigator.of(context, rootNavigator: useRootNavigator);
    return navigator.push<T>(
      _AppDialogRoute<T>(
        stepped: stepped,
        softenBackground:
            Theme.of(context).platform == TargetPlatform.windows &&
            !MediaQuery.disableAnimationsOf(context) &&
            !MediaQuery.highContrastOf(context),
        barrierDismissible: barrierDismissible,
        barrierLabel: MaterialLocalizations.of(context)
            .modalBarrierDismissLabel,
        barrierColor: scrimColor(context),
        transitionDuration: MotionHelper.functionalDuration(
          context,
          PartnerTheme.medium,
        ),
        pageBuilder: (ctx, _, _) => pageBuilder(ctx),
        transitionBuilder: (ctx, animation, _, child) {
          final progress = animation.drive(
            CurveTween(curve: MotionHelper.effectiveCurve(ctx, Curves.easeOut)),
          );
          return FadeTransition(
            opacity: progress,
            child: ScaleTransition(
              scale: progress.drive(
                Tween<double>(
                  begin: MotionHelper.effectiveScale(ctx, 0.96),
                  end: 1.0,
                ),
              ),
              child: child,
            ),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final dialog = AppDialogSurface._(
      this,
      header: title == null ? null : _header(context, context.tokenColors),
    );
    final back = onBack;
    if (back == null) return dialog;
    final route = ModalRoute.of(context);
    assert(
      route is _AppDialogRoute && route.stepped,
      '需要上一步时，请使用 AppCenterDialog.showSteps 打开弹窗',
    );
    return PopScope<Object?>(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) back();
      },
      child: dialog,
    );
  }

  Widget _header(BuildContext context, PartnerTokenColors tokens) {
    final desktop = Theme.of(context).platform == TargetPlatform.windows;
    final edge = desktop ? AppSpacing.xl : AppSpacing.lg;
    final inset = edge - (PartnerTheme.sizeTouchTarget - AppIconSize.lg) / 2;
    final back = onBack;
    Widget action(
      Widget icon,
      String label,
      VoidCallback onTap, {
      Key? key,
    }) => IconButton(
      key: key,
      tooltip: label,
      iconSize: AppIconSize.lg,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints.tightFor(
        width: PartnerTheme.sizeTouchTarget,
        height: PartnerTheme.sizeTouchTarget,
      ),
      style: ButtonStyle(
        visualDensity: VisualDensity.standard,
        foregroundColor: WidgetStatePropertyAll(tokens.textSecondary),
        shape: WidgetStatePropertyAll(
          SmoothRectangleBorder(
            borderRadius: BorderRadius.circular(
              PaletteShape.of(context).topBarPebble,
            ),
          ),
        ),
        overlayColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.pressed)) return tokens.iconPressedBg;
          if (states.contains(WidgetState.focused)) return tokens.primaryTint2;
          if (states.contains(WidgetState.hovered)) return tokens.iconHoverBg;
          return null;
        }),
      ),
      onPressed: onTap,
      icon: icon,
    );

    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.md, bottom: AppSpacing.sm),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsetsDirectional.only(
              start: back == null ? edge : inset,
              end: showClose || back != null ? inset : edge,
            ),
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                minHeight: PartnerTheme.sizeTouchTarget,
              ),
              child: Row(
                children: [
                  if (back != null)
                    action(
                      const Icon(AppIcons.chevronLeft),
                      '返回',
                      back,
                      key: backKey,
                    ),
                  Expanded(
                    child: Semantics(
                      header: true,
                      child: Text(
                        title!,
                        textAlign: back == null
                            ? TextAlign.start
                            : TextAlign.center,
                        style: context.textTheme.titleLarge?.copyWith(
                          color: tokens.textPrimary,
                        ),
                      ),
                    ),
                  ),
                  if (showClose)
                    action(
                      desktop
                          ? const CloseButtonIcon()
                          : const Icon(AppIcons.close),
                      '关闭',
                      () {
                        if (ModalRoute.isCurrentOf(context) != false) {
                          Navigator.of(context).pop();
                        }
                      },
                    )
                  else if (back != null)
                    const SizedBox(width: PartnerTheme.sizeTouchTarget),
                ],
              ),
            ),
          ),
          // 子步骤的归属独占完整正文宽度，保留同名项的后缀。
          if (subtitle != null && subtitle!.isNotEmpty)
            Padding(
              padding: EdgeInsets.symmetric(horizontal: edge),
              child: Text(
                subtitle!,
                textAlign: back == null ? TextAlign.start : TextAlign.center,
                style: context.textTheme.bodySmall?.copyWith(
                  color: tokens.textSecondary,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Flutter 默认的遮罩和系统返回都会调用 maybePop。分步弹窗只把系统返回
/// 交给当前步骤；遮罩和右上角关闭一样，直接取消整次选择。
class _AppDialogRoute<T> extends RawDialogRoute<T> {
  _AppDialogRoute({
    required this.stepped,
    required this.softenBackground,
    required super.pageBuilder,
    required super.barrierDismissible,
    required super.barrierLabel,
    required super.barrierColor,
    required super.transitionDuration,
    required super.transitionBuilder,
  }) : super(
         requestFocus: true,
         traversalEdgeBehavior: TraversalEdgeBehavior.closedLoop,
       );

  final bool stepped;
  final bool softenBackground;

  @override
  ImageFilter? get filter =>
      softenBackground ? ImageFilter.blur(sigmaX: 3, sigmaY: 3) : null;

  @override
  Widget buildModalBarrier() {
    if (!stepped || !barrierDismissible) return super.buildModalBarrier();
    return AnimatedModalBarrier(
      color: animation!.drive(
        ColorTween(
          begin: barrierColor!.withValues(alpha: 0),
          end: barrierColor,
        ).chain(CurveTween(curve: barrierCurve)),
      ),
      semanticsLabel: barrierLabel,
      barrierSemanticsDismissible: semanticsDismissible,
      onDismiss: () {
        if (isCurrent) navigator?.pop();
      },
    );
  }
}

/// 编辑、选择与确认共用的纸面。装饰和命中范围只覆盖可见本体，
/// 四周留白交给路由遮罩，避免点在窗外却无法取消。
class AppDialogSurface extends StatefulWidget {
  AppDialogSurface._(AppCenterDialog dialog, {required this.header})
    : maxWidth = dialog.formWidth
          ? PartnerTheme.formMaxWidth
          : PartnerTheme.contentMaxWidth,
      body = dialog.child,
      actions = dialog.actions,
      maxHeightFraction = dialog.maxHeightFraction,
      scrollController = dialog.scrollController,
      enableDrag = dialog.enableDrag,
      surfaceKey = null;

  const AppDialogSurface.confirmation({
    super.key,
    required this.header,
    required this.body,
    required this.actions,
    this.surfaceKey,
  }) : maxWidth = PartnerTheme.contentMaxWidth,
       maxHeightFraction = null,
       scrollController = null,
       enableDrag = false;

  final double maxWidth;
  final Widget? header;
  final Widget? body;
  final Widget? actions;
  final Key? surfaceKey;
  final double? maxHeightFraction;
  final ScrollController? scrollController;
  final bool enableDrag;

  @override
  State<AppDialogSurface> createState() => _AppDialogSurfaceState();
}

class _AppDialogSurfaceState extends State<AppDialogSurface> {
  // 键盘弹出或窗口缩矮时，即使正文移到整窗滚动区也要保留编辑状态。
  final _bodyKey = GlobalKey();
  double _drag = 0;

  void _finishDrag({bool canceled = false}) {
    final dismiss = !canceled && _drag >= AppSpacing.space16;
    setState(() => _drag = 0);
    if (dismiss && ModalRoute.isCurrentOf(context) == true) {
      Navigator.of(context).maybePop();
    }
  }

  Widget _header(Widget header) {
    if (!widget.enableDrag ||
        ModalRoute.of(context)?.barrierDismissible == false) {
      return header;
    }
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      supportedDevices: const {
        PointerDeviceKind.touch,
        PointerDeviceKind.stylus,
      },
      onVerticalDragUpdate: (details) {
        setState(() => _drag = math.max(0.0, _drag + details.delta.dy));
      },
      onVerticalDragCancel: () => _finishDrag(canceled: true),
      onVerticalDragEnd: (_) => _finishDrag(),
      child: header,
    );
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final tokens = context.tokenColors;
    final shape = PaletteShape.of(context);
    final radius = BorderRadius.circular(
      Theme.of(context).platform == TargetPlatform.windows
          ? shape.radius2xl
          : shape.radius3xl,
    );
    final confirmation = widget.maxHeightFraction == null;
    final desktop = Theme.of(context).platform == TargetPlatform.windows;
    final inset = confirmation || desktop ? AppSpacing.xl : AppSpacing.lg;
    final vertical = confirmation ? AppSpacing.xl : AppSpacing.sm;
    final header = widget.header;
    final body = widget.body == null
        ? null
        : KeyedSubtree(key: _bodyKey, child: widget.body!);
    final actions = widget.actions;
    final bodyPadding = EdgeInsets.only(
      left: inset,
      right: inset,
      top: header == null ? inset : 0,
      bottom: actions == null ? inset : AppSpacing.xl,
    );
    final footer = actions == null
        ? null
        : Padding(
            padding: EdgeInsets.only(left: inset, right: inset, bottom: inset),
            child: actions,
          );
    return LayoutBuilder(
      builder: (context, bounds) {
        // 分支 Scaffold 与部分旧表单已在外侧让出键盘高度，只补尚未让出的部分。
        final consumed = math.max(0.0, media.size.height - bounds.maxHeight);
        final keyboard = math.max(0.0, media.viewInsets.bottom - consumed);
        final margin =
            bounds.maxWidth <
                PartnerTheme.dialogMinWidth + AppSpacing.pageMargin * 4
            ? AppSpacing.pageMargin
            : AppSpacing.pageMargin * 2;
        final padding = EdgeInsets.fromLTRB(
          media.padding.left + margin,
          media.padding.top + vertical,
          media.padding.right + margin,
          media.padding.bottom + keyboard + vertical,
        );
        final height = math.max(
          0.0,
          math.min(
            bounds.maxHeight - padding.vertical,
            (media.size.height - media.padding.vertical) *
                (widget.maxHeightFraction ?? 1.0),
          ),
        );
        // 极矮的窗口或横屏软键盘下，标题和操作本身就可能占满整窗。
        // 此时整窗内容一起滚动，仍能到达末尾的操作。
        final compact =
            height < PartnerTheme.sizeTouchTarget * 4 + AppSpacing.xl;
        final column = Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (header != null) _header(header),
            if (body != null)
              if (compact)
                Padding(padding: bodyPadding, child: body)
              else
                Flexible(
                  child: _DialogScrollArea(
                    controller: widget.scrollController,
                    padding: bodyPadding,
                    child: body,
                  ),
                ),
            ?footer,
          ],
        );
        Widget paper = Container(
          key: widget.surfaceKey,
          decoration: smoothDecoration(
            borderRadius: radius,
            shadows: Theme.of(context).platform == TargetPlatform.windows
                ? AppElevation.shadowMd(context)
                : AppElevation.shadow2xl(context),
          ),
          child: Material(
            color: tokens.surfaceCard,
            shape: SmoothRectangleBorder(
              borderRadius: radius,
              side: BorderSide(
                color: context.isDarkMode
                    ? tokens.glassOverlayBorder
                    : desktop
                    ? tokens.dividerSubtle
                    : tokens.dividerLine,
                width: PartnerTheme.borderWidthThin,
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: compact
                ? SingleChildScrollView(
                    controller: widget.scrollController,
                    child: column,
                  )
                : column,
          ),
        );
        if (widget.enableDrag) {
          paper = AnimatedContainer(
            duration: _drag > 0
                ? Duration.zero
                : MotionHelper.effectiveDuration(context, PartnerTheme.fast),
            curve: Curves.easeOut,
            transform: Matrix4.translationValues(
              0,
              math.min(_drag, AppSpacing.space16),
              0,
            ),
            child: paper,
          );
        }
        return Padding(
          padding: padding,
          child: Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: widget.maxWidth,
                maxHeight: height,
              ),
              child: paper,
            ),
          ),
        );
      },
    );
  }
}

/// 弹窗正文滚动区：内容超出时在底缘叠一段渐隐，提示下面还有内容。
///
/// 没有这层提示时，折叠处会把末行切成半个字，读起来像排版出错。
class _DialogScrollArea extends StatefulWidget {
  const _DialogScrollArea({
    required this.padding,
    required this.child,
    this.controller,
  });

  final EdgeInsetsGeometry padding;
  final Widget child;
  final ScrollController? controller;

  @override
  State<_DialogScrollArea> createState() => _DialogScrollAreaState();
}

class _DialogScrollAreaState extends State<_DialogScrollArea> {
  static const double _fadeHeight = AppSpacing.space5;

  final ScrollController _ownController = ScrollController();
  bool _moreBelow = false;

  ScrollController get _controller => widget.controller ?? _ownController;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_syncMoreBelow);
  }

  @override
  void didUpdateWidget(covariant _DialogScrollArea oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      (oldWidget.controller ?? _ownController).removeListener(_syncMoreBelow);
      _controller.addListener(_syncMoreBelow);
    }
  }

  @override
  void dispose() {
    _controller.removeListener(_syncMoreBelow);
    _ownController.dispose();
    super.dispose();
  }

  void _syncMoreBelow() {
    if (!mounted ||
        !_controller.hasClients ||
        _controller.positions.length != 1) {
      return;
    }
    final ScrollPosition position = _controller.position;
    if (!position.hasContentDimensions) return;
    final bool next =
        position.maxScrollExtent > 1 &&
        position.pixels < position.maxScrollExtent - 1;
    if (next != _moreBelow) setState(() => _moreBelow = next);
  }

  @override
  Widget build(BuildContext context) {
    final Color surface = context.tokenColors.surfaceCard;
    return NotificationListener<ScrollMetricsNotification>(
      onNotification: (ScrollMetricsNotification notification) {
        if (notification.depth == 0) {
          WidgetsBinding.instance.addPostFrameCallback((_) => _syncMoreBelow());
        }
        return false;
      },
      child: Stack(
        children: <Widget>[
          SingleChildScrollView(
            controller: _controller,
            padding: widget.padding,
            child: widget.child,
          ),
          if (_moreBelow)
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              height: _fadeHeight,
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: <Color>[surface.withValues(alpha: 0), surface],
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
