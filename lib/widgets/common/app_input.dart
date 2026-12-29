import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/palette/palette_slots.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/smooth_corner.dart';
import 'app_overflow_menu.dart';
import 'common_copy.dart';

/// 统一文本输入框（外置标签 + 单层填充 + 极淡边，方案 §3.6）。
///
/// 结构：
/// - 标签移到输入框**上方**独立渲染：正文用 bodySmall / 次要文字，
///   必填星号用 colorScheme.error；输入框内部不再传 label，也不再走
///   悬浮标签动画。
/// - 输入框本体是**单层** TextFormField：fillColor 取 fieldFill，常态
///   描边 dividerSubtle、聚焦描边 1.5dp borderStrong、错误色 error，
///   圆角沿用 radius2xl，contentPadding 12，最小高度 48。
///
/// 与既有双层微悬浮的差异：旧结构在外层套了 AnimatedContainer
/// （surfaceHover@3% + shadowInputShell + padding 6）与外层圆角，形成
/// 「外壳托起内填充」的两层观感；本版去掉外壳与投影，只保留一层填充
/// 加极淡描边，标签随之外置。focus 仍不加主题色光晕，只把描边加深一档。
class AppInput extends StatefulWidget {
  final String? label;
  final String? hint;
  final String? errorText;
  final TextEditingController? controller;

  /// null = 不限行数；默认值 1 保持既有单行语义。
  final int? maxLines;

  /// 最小行数，默认 null（保持既有行为）。
  final int? minLines;
  final int? maxLength;
  final IconData? prefixIcon;
  final Widget? suffixIcon;
  final bool obscureText;
  final bool enabled;
  final TextInputType? keyboardType;
  final List<TextInputFormatter>? inputFormatters;
  final TextInputAction? textInputAction;
  final String? helper;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;
  final VoidCallback? onTap;
  final FormFieldValidator<String>? validator;
  final FocusNode? focusNode;
  final bool isRequired;

  /// 非空时透传给 TextFormField.style，默认 null（沿用主题样式）。
  final TextStyle? textStyle;

  /// 文本对齐，省略时按左对齐（与单行输入框的缺省一致）。
  ///
  /// 只在窄栏里的数字框这类「内容短、居中更好读」的场合传值；
  /// 它不是视觉语义口（不携带颜色、尺寸或间距取值）。
  final TextAlign? textAlign;

  /// 输入框内后缀文案（如单位「x」），默认 null。
  final String? suffixText;

  /// 紧凑排版：true 时压缩上下内距，默认 false。
  ///
  /// 用于嵌在密集面板里的小输入框；字号、描边、圆角仍走令牌。
  final bool isDense;

  /// 是否自动聚焦，默认 false（保持既有行为）。
  final bool autofocus;

  const AppInput({
    super.key,
    this.label,
    this.hint,
    this.errorText,
    this.controller,
    this.maxLines = 1,
    this.minLines,
    this.maxLength,
    this.prefixIcon,
    this.suffixIcon,
    this.obscureText = false,
    this.enabled = true,
    this.isRequired = false,
    this.keyboardType,
    this.inputFormatters,
    this.textInputAction,
    this.helper,
    this.onChanged,
    this.onSubmitted,
    this.onTap,
    this.validator,
    this.focusNode,
    this.textStyle,
    this.textAlign,
    this.suffixText,
    this.isDense = false,
    this.autofocus = false,
  });

  @override
  State<AppInput> createState() => _AppInputState();
}

class _AppInputState extends State<AppInput> {
  /// 聚焦描边宽度：比常态加一档，不引入光晕。
  static const double _focusedBorderWidth = 1.5;

  late final FocusNode _focusNode;

  @override
  void initState() {
    super.initState();
    _focusNode = widget.focusNode ?? FocusNode();
    _focusNode.addListener(_onFocusChange);
  }

  @override
  void dispose() {
    _focusNode.removeListener(_onFocusChange);
    if (widget.focusNode == null) _focusNode.dispose();
    super.dispose();
  }

  void _onFocusChange() {
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = context.colorScheme;
    final tokens = context.tokenColors;
    final hasError = widget.errorText != null;
    final radius = BorderRadius.circular(PaletteShape.of(context).radius2xl);

    // 描边：错误优先；其余常态 dividerSubtle，聚焦加一档到 borderStrong。
    final normalBorderColor = hasError
        ? colorScheme.error
        : tokens.dividerSubtle;
    final focusedBorderColor = hasError
        ? colorScheme.error
        : tokens.borderStrong;

    final Widget field = TextFormField(
      contextMenuBuilder: AppTextSelectionMenu.editable,
      focusNode: _focusNode,
      controller: widget.controller,
      maxLines: widget.maxLines,
      minLines: widget.minLines,
      maxLength: widget.maxLength,
      obscureText: widget.obscureText,
      enabled: widget.enabled,
      keyboardType: widget.keyboardType,
      inputFormatters: widget.inputFormatters,
      textInputAction: widget.textInputAction,
      onChanged: widget.onChanged,
      onFieldSubmitted: widget.onSubmitted,
      onTap: widget.onTap,
      validator: widget.validator,
      autofocus: widget.autofocus,
      style: widget.textStyle,
      textAlign: widget.textAlign ?? TextAlign.start,
      decoration: InputDecoration(
        filled: true,
        fillColor: tokens.fieldFill,
        hintText: widget.hint ?? CommonCopy.inputHintGeneric,
        errorText: widget.errorText,
        helperText: widget.helper,
        helperMaxLines: 2,
        prefixIcon: widget.prefixIcon != null ? Icon(widget.prefixIcon) : null,
        suffixIcon: widget.suffixIcon,
        suffixText: widget.suffixText,
        isDense: widget.isDense,
        border: SmoothOutlineInputBorder(
          borderRadius: radius,
          borderSide: BorderSide(color: normalBorderColor),
        ),
        enabledBorder: SmoothOutlineInputBorder(
          borderRadius: radius,
          borderSide: BorderSide(color: normalBorderColor),
        ),
        focusedBorder: SmoothOutlineInputBorder(
          borderRadius: radius,
          borderSide: BorderSide(
            color: focusedBorderColor,
            width: _focusedBorderWidth,
          ),
        ),
        errorBorder: SmoothOutlineInputBorder(
          borderRadius: radius,
          borderSide: BorderSide(color: colorScheme.error),
        ),
        focusedErrorBorder: SmoothOutlineInputBorder(
          borderRadius: radius,
          borderSide: BorderSide(color: colorScheme.error),
        ),
        contentPadding: const EdgeInsets.all(AppSpacing.md),
        constraints: const BoxConstraints(minHeight: 48),
      ),
    );

    final Widget? label = widget.label == null
        ? null
        : Padding(
            padding: const EdgeInsets.only(bottom: AppSpacing.xs),
            child: Text.rich(
              TextSpan(
                text: widget.label,
                style: TextStyle(
                  fontSize: PartnerTypography.bodySmall,
                  color: tokens.textSecondary,
                ),
                children: [
                  if (widget.isRequired)
                    TextSpan(
                      text: ' *',
                      style: TextStyle(color: colorScheme.error),
                    ),
                ],
              ),
            ),
          );

    return Semantics(
      label: widget.label,
      textField: true,
      child: label == null
          ? field
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [label, field],
            ),
    );
  }
}
