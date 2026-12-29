import 'package:flutter/material.dart';

import '../../core/accessibility/motion_helper.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_elevation.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_chat_metrics.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/smooth_corner.dart';
import '../../core/tts/tts_input_surface.dart';
import 'app_overflow_menu.dart';
import 'app_send_button.dart';
import 'min_touch_target.dart';
import 'quote_aware_text_editing_controller.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 聊天输入胶囊：伙伴完整对话页与手机远控工作台共用的自适应输入区。
///
/// ## 自适应双形态布局（借鉴 Muse 输入框交互）
///
/// - **短输入紧凑态**：内容较短时维持「左附件键 — 中输入框 — 右发送键」一排三段结构，
///   纵向紧凑省屏；
/// - **长输入展开态**：文字长度接近单行中间可用宽度（86% 阈值）、出现换行或含内联引用时，
///   文字输入区自动上移占满整条横向宽度，附件键与发送键稳居下方独立一行（左右贴边对齐），
///   充分利用横向空间；删短至 72% 以下时自动平滑收回，借助双阈值滞回防临界抖动，
///   并通过稳定 [GlobalKey] 复用 `TextField` 子树，切换过程零失焦、零断输入法组合态。
///
/// ## 两个调用点只传状态，不传样式
///
/// - 伙伴对话页：`hasInput` 由正文与待发附件共同决定，发送键永不进入处理中态；
/// - 远控工作台：`hasInput` 还要叠加「连接是否可用」，处理中态需要可点的停止键
///   （`isProcessing` + `onStop`），长按发送键弹出「排队 / 引导」两档。
///
/// 样式参数一律不给：调用点如果还能传字号或颜色，两个页面迟早又会漂开。
class AppChatComposerField extends StatefulWidget {
  const AppChatComposerField({
    super.key,
    required this.controller,
    required this.focusNode,
    required this.hintText,
    required this.hasInput,
    required this.onSend,
    this.fieldKey,
    this.attachKey,
    this.sendKey,
    this.onAttach,
    this.attachIcon = AppIcons.paperclip,
    this.minLines = 1,
    this.maxLines = 5,
    this.enabled = true,
    this.onWorkspace = false,
    this.multiline = false,
    this.isProcessing = false,
    this.onStop,
    this.onSendLongPress,
    this.tooltipAttach = '添加附件',
    this.submitOnEnter = true,
    this.header,
    this.actionRowContent,
    this.inputAccessibilityLabel,
    this.onSizeAnimationEnd,
    this.inputSurfaceId,
  });

  /// 正文控制器，由调用点持有（草稿恢复、按会话隔离都在调用点做）。
  final TextEditingController controller;

  /// 输入焦点，由调用点持有（发送后是否回焦、面板收起由调用点决定）。
  final FocusNode focusNode;

  /// 占位文案，随四形态变化。
  final String hintText;

  /// 发送键是否点亮；`false` 时发送键为静默底且不可点。
  final bool hasInput;

  /// 发送回调；键盘的「发送」动作是否也走这里由 [submitOnEnter] 决定。
  final VoidCallback onSend;

  /// 输入框的键，供自动化与测试定位。
  final Key? fieldKey;

  /// 附件圆键的键。
  final Key? attachKey;

  /// 发送键的键。
  final Key? sendKey;

  /// 点附件圆键的回调；为空时圆键只做视觉占位并禁用。
  final VoidCallback? onAttach;

  /// 附件圆键的图标，默认回形针（两页统一）。
  ///
  /// 回形针是「挂上东西」的通用符号；加号留给「新建/新增」语义，两者不再混用。
  final IconData attachIcon;

  final int minLines;

  /// 输入框最大行数，超过即内部滚动。
  final int maxLines;

  /// 是否可输入；`false` 时输入框变灰且不响应键盘。
  final bool enabled;

  /// 桌面工作区和输入框同为浅色纸面，需要一圈可辨识的边缘。
  final bool onWorkspace;

  /// 调用方显式要求多行态时为真；本组件同时按当前文本实测宽自动升降级。
  final bool multiline;

  /// 是否处于处理中态（生成中 / 已排队）。
  final bool isProcessing;

  /// 处理中态下的停止回调；为空时发送键只显示处理中、不可点。
  final VoidCallback? onStop;

  /// 长按发送键的回调（远控用来弹「排队下一句 / 引导本轮」）。
  final VoidCallback? onSendLongPress;

  /// 附件圆键的 tooltip。
  final String tooltipAttach;

  /// 键盘回车是否直接发送。
  final bool submitOnEnter;

  /// 可选顶部插槽（例如伙伴对话页的暂存附件条），随输入框同处一枚胶囊内。
  final Widget? header;

  /// Optional content between attach and send. Presence selects the existing
  /// stacked layout, including when the editable is still empty.
  final Widget? actionRowContent;

  /// Accessible name for an input that deliberately has no visible hint.
  final String? inputAccessibilityLabel;

  /// 尺寸动画跑完那一刻触发（展开与收拢都算；中途被打断重跑时只在最终跑完时触发）。
  ///
  /// 父层若拿本组件的高度去驱动外部布局（例如列表底部留白、羽化遮罩），必须在这里
  /// 补量一次：重建帧末量到的是动画起点的高度，动画期间不会再有第二次量高的机会。
  final VoidCallback? onSizeAnimationEnd;

  /// 输入面标识；给了才把本输入框接进朗读闸门（远控另有自己的面）。
  ///
  /// 为什么收在这里而不是各页各写一份：完整页与远控页都要「用户在打字就让
  /// 朗读先停」，规则一模一样，写两遍迟早漂开。
  final String? inputSurfaceId;

  @override
  State<AppChatComposerField> createState() => _AppChatComposerFieldState();
}

class _AppChatComposerFieldState extends State<AppChatComposerField> {
  /// 进入上文下钮展开态的宽度比例（占单行中间可用宽度的 86%，快碰右边按钮前即上浮）。
  static const double _kStackEnterRatio = 0.86;

  /// 退回左中右紧凑态的宽度比例（滞回防临界字数来回跳动）。
  static const double _kStackExitRatio = 0.72;

  /// 固定子树键：在左中右 Row 与上文下钮 Column 间切换时保活 EditableText，零失焦零断 IME。
  final GlobalKey _fieldSubtreeKey = GlobalKey();
  bool _stacked = false;

  /// 输入面与朗读闸门的绑定；没给 [AppChatComposerField.inputSurfaceId] 时为 null。
  TtsInputSurface? _input;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onControllerChanged);
    _syncInputSurface();
  }

  @override
  void didUpdateWidget(covariant AppChatComposerField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller) ||
        !identical(oldWidget.focusNode, widget.focusNode) ||
        oldWidget.inputSurfaceId != widget.inputSurfaceId) {
      if (!identical(oldWidget.controller, widget.controller)) {
        oldWidget.controller.removeListener(_onControllerChanged);
        widget.controller.addListener(_onControllerChanged);
      }
      _input?.detach();
      _input = null;
      _syncInputSurface();
    }
  }

  /// 按当前参数挂上 / 摘掉输入面绑定。没有面标识时什么也不做。
  void _syncInputSurface() {
    final String? surfaceId = widget.inputSurfaceId;
    if (surfaceId == null) return;
    _input = TtsInputSurface(
      surfaceId: surfaceId,
      controller: widget.controller,
      focusNode: widget.focusNode,
    )..attach();
  }

  @override
  void dispose() {
    _input?.detach();
    _input = null;
    widget.controller.removeListener(_onControllerChanged);
    super.dispose();
  }

  void _onControllerChanged() {
    if (mounted) setState(() {});
  }

  bool _resolveStacked(
    BuildContext context,
    TextStyle inputStyle,
    double maxWidth,
  ) {
    final TextEditingController ctrl = widget.controller;
    if (ctrl is QuoteAwareTextEditingController && ctrl.hasQuotes) {
      return true;
    }
    final String text = ctrl is QuoteAwareTextEditingController
        ? ctrl.displayPreviewText
        : ctrl.text;
    if (text.contains('\n')) return true;
    if (text.isEmpty) return false;
    if (widget.multiline) return true;
    if (!maxWidth.isFinite || maxWidth <= 0) return _stacked;
    final double inlineFieldWidth =
        maxWidth -
        PartnerChatMetrics.composerPadRight * 2 -
        PartnerChatMetrics.sendButtonSize * 2 -
        AppSpacing.sm * 2;
    if (inlineFieldWidth <= 0) return true;
    final TextPainter painter = TextPainter(
      text: TextSpan(text: text, style: inputStyle),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    )..layout(maxWidth: double.infinity);
    final double naturalWidth = painter.width;
    painter.dispose();
    final double threshold = _stacked
        ? inlineFieldWidth * _kStackExitRatio
        : inlineFieldWidth * _kStackEnterRatio;
    return _stacked ? naturalWidth > threshold : naturalWidth >= threshold;
  }

  Widget _buildAttachButton(BuildContext context, PartnerTokenColors tokens) {
    final available = widget.enabled && widget.onAttach != null;
    return Semantics(
      button: true,
      enabled: available,
      label: widget.tooltipAttach,
      child: MinTouchTarget(
        tooltip: widget.tooltipAttach,
        child: GestureDetector(
          key: widget.attachKey,
          onTap: widget.enabled ? widget.onAttach : null,
          behavior: HitTestBehavior.opaque,
          child: SizedBox.square(
            dimension: PartnerChatMetrics.sendButtonSize,
            child: Icon(
              widget.attachIcon,
              size: AppIconSize.lg,
              color: available
                  ? tokens.textSecondary
                  : tokens.disabledWarmFg.withValues(alpha: 0.64),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildSendButton() {
    return GestureDetector(
      onLongPress: widget.enabled ? widget.onSendLongPress : null,
      child: AppSendButton(
        key: widget.sendKey,
        isProcessing: widget.isProcessing,
        hasInput: widget.enabled && widget.hasInput,
        onStop: widget.onStop,
        onSend: widget.onSend,
      ),
    );
  }

  Widget _buildTextField(
    BuildContext context,
    PartnerTokenColors tokens,
    TextStyle inputStyle,
  ) {
    final field = TextField(
      contextMenuBuilder: AppTextSelectionMenu.editable,
      key: widget.fieldKey,
      controller: widget.controller,
      focusNode: widget.focusNode,
      onTapOutside: widget.inputAccessibilityLabel == null
          ? null
          : (_) => widget.focusNode.unfocus(),
      enabled: widget.enabled,
      minLines: widget.minLines,
      maxLines: widget.maxLines,
      textInputAction: widget.submitOnEnter
          ? TextInputAction.send
          : TextInputAction.newline,
      onSubmitted: widget.submitOnEnter ? (String _) => widget.onSend() : null,
      onChanged: (String _) => _input?.noteEdit(),
      style: inputStyle,
      cursorColor: Theme.of(context).colorScheme.primary,
      decoration: InputDecoration(
        hintText: widget.hintText,
        // 占位文案只占一行：窄屏下「指令」这类词会被中文断行拆开。
        hintMaxLines: 1,
        hintStyle: inputStyle.copyWith(color: tokens.textTertiary),
        border: InputBorder.none,
        enabledBorder: InputBorder.none,
        focusedBorder: InputBorder.none,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(vertical: AppSpacing.s2_5),
      ),
    );
    final label = widget.inputAccessibilityLabel;
    return KeyedSubtree(
      key: _fieldSubtreeKey,
      child: label == null ? field : Semantics(label: label, child: field),
    );
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final TextStyle inputStyle = PartnerTypography.chatInput(tokens);
    final Duration animDuration = MotionHelper.functionalDuration(
      context,
      const Duration(milliseconds: 160),
    );

    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final bool stacked =
            widget.actionRowContent != null ||
            _resolveStacked(context, inputStyle, constraints.maxWidth);
        _stacked = stacked;
        final bool expandedRadius =
            stacked || widget.multiline || widget.header != null;
        final BorderRadius radius = BorderRadius.circular(
          expandedRadius
              ? PartnerChatMetrics.composerMultilineRadius
              : PartnerChatMetrics.composerRadius,
        );
        final Widget attachBtn = _buildAttachButton(context, tokens);
        final Widget sendBtn = _buildSendButton();
        final Widget field = _buildTextField(context, tokens, inputStyle);

        final Widget body = stacked
            ? Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Padding(
                    padding: EdgeInsets.symmetric(horizontal: AppSpacing.md),
                    child: field,
                  ),
                  const SizedBox(height: AppSpacing.xs),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: <Widget>[
                      attachBtn,
                      if (widget.actionRowContent case final content?)
                        Expanded(child: content),
                      sendBtn,
                    ],
                  ),
                ],
              )
            : Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: <Widget>[
                  attachBtn,
                  const SizedBox(width: AppSpacing.sm),
                  Expanded(child: field),
                  const SizedBox(width: AppSpacing.sm),
                  sendBtn,
                ],
              );

        final surface = ClipRect(
          clipper: const _ComposerPaintBounds(),
          child: AnimatedSize(
            duration: animDuration,
            curve: Curves.easeOutCubic,
            alignment: Alignment.bottomCenter,
            onEnd: widget.onSizeAnimationEnd,
            child: Container(
              decoration: smoothDecoration(
                color: tokens.composerSurface,
                borderRadius: radius,
                side: AppElevation.composerBorder(context),
                shadows: AppElevation.shadowInputShell(context),
              ),
              padding: EdgeInsets.fromLTRB(
                PartnerChatMetrics.composerPadRight,
                PartnerChatMetrics.composerPadV + (stacked ? AppSpacing.xs : 0),
                PartnerChatMetrics.composerPadRight,
                PartnerChatMetrics.composerPadV,
              ),
              child: widget.header == null
                  ? body
                  : Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        widget.header!,
                        const SizedBox(height: AppSpacing.xs),
                        body,
                      ],
                    ),
            ),
          ),
        );
        return widget.inputAccessibilityLabel == null
            ? surface
            : TextFieldTapRegion(child: surface);
      },
    );
  }
}

/// The upper edge is also the chat's reading boundary. Clip only the shadow
/// above this edge, leaving the bottom and both sides free to paint.
class _ComposerPaintBounds extends CustomClipper<Rect> {
  const _ComposerPaintBounds();
  @override
  Rect getClip(Size size) => Rect.fromLTRB(
    -AppSpacing.xl,
    0,
    size.width + AppSpacing.xl,
    size.height + AppSpacing.xl,
  );
  @override
  bool shouldReclip(_ComposerPaintBounds oldClipper) => false;
}
