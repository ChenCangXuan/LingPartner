import 'package:flutter/material.dart';

/// 键盘感知底部间距 widget。
///
/// 自动读取 [MediaQuery.viewInsets.bottom]（即系统键盘高度）
/// 并作为底部 padding，确保子组件不被键盘遮挡。
///
/// 典型用法：
/// ```dart
/// KeyboardPadding(
///   child: AppCenterDialog(...),
/// )
/// ```
///
/// 在 BottomSheet(isScrollControlled:true) 和 Dialog 场景中，
/// Scaffold 的 resizeToAvoidBottomInset 无法生效，必须手动处理
/// viewInsets.bottom。此 widget 提供统一的语义化封装。
class KeyboardPadding extends StatelessWidget {
  /// 需要键盘适配的子组件。
  final Widget child;

  /// 额外的 padding（叠加在键盘高度之上）。
  /// 例如 `extra: EdgeInsets.only(bottom: 16)` 会在键盘高度之外
  /// 再添加 16px 底部间距。
  final EdgeInsets extra;

  /// 是否启用键盘适配。默认 true。
  /// 设为 false 时直接返回 child，不添加任何 padding。
  final bool enabled;

  const KeyboardPadding({
    super.key,
    required this.child,
    this.extra = EdgeInsets.zero,
    this.enabled = true,
  });

  @override
  Widget build(BuildContext context) {
    if (!enabled) return child;
    final keyboardHeight = MediaQuery.of(context).viewInsets.bottom;
    return Padding(
      padding: EdgeInsets.only(
        bottom: keyboardHeight + extra.bottom,
        left: extra.left,
        top: extra.top,
        right: extra.right,
      ),
      child: child,
    );
  }
}
