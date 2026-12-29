import 'package:flutter/material.dart';
import 'package:dshpartner/core/extensions/context_extension.dart';
import '../../../widgets/common/app_input.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
/// 资料库搜索栏。
///
/// 曾经自绘过一套「AnimatedContainer + Row + 裸 TextField」的外壳：浅填充、
/// 柔边框、聚焦换描边色。共享的 [AppInput] 收编之后这些都不用在本文件里
/// 各写一遍——填充、描边、聚焦加粗、最小高度都由组件统一给出，本文件只
/// 负责「搜索」这一层语义：放大镜前缀、有字时的清除键、清空后把焦点留在
/// 输入框里。
class FileLibrarySearchBar extends StatefulWidget {
  final TextEditingController? controller;
  final String hint;
  final ValueChanged<String>? onChanged;
  final VoidCallback? onCleared;

  const FileLibrarySearchBar({
    super.key,
    this.controller,
    this.hint = '搜索标题、摘要、标签',
    this.onChanged,
    this.onCleared,
  });

  @override
  State<FileLibrarySearchBar> createState() => _FileLibrarySearchBarState();
}

class _FileLibrarySearchBarState extends State<FileLibrarySearchBar> {
  late final TextEditingController _controller;

  /// 只为「清除后继续输入」保留：点清除不该把键盘收起来，用户接着改词
  /// 比重新点一次输入框顺手。聚焦描边交给 [AppInput] 自己处理。
  late final FocusNode _focusNode;
  bool _hasText = false;

  @override
  void initState() {
    super.initState();
    _controller = widget.controller ?? TextEditingController();
    _focusNode = FocusNode();
    _hasText = _controller.text.isNotEmpty;
    _controller.addListener(_onTextChanged);
  }

  @override
  void dispose() {
    _controller.removeListener(_onTextChanged);
    _focusNode.dispose();
    if (widget.controller == null) _controller.dispose();
    super.dispose();
  }

  void _onTextChanged() {
    final has = _controller.text.isNotEmpty;
    if (has != _hasText) setState(() => _hasText = has);
  }

  void _clear() {
    _controller.clear();
    widget.onChanged?.call('');
    widget.onCleared?.call();
    _focusNode.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final cs = context.colorScheme;

    return AppInput(
      controller: _controller,
      focusNode: _focusNode,
      hint: widget.hint,
      onChanged: widget.onChanged,
      prefixIcon: AppIcons.search,
      suffixIcon: _hasText
          ? IconButton(
              icon: const Icon(AppIcons.close),
              iconSize: 16,
              color: cs.outline,
              tooltip: '清除',
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
              onPressed: _clear,
            )
          : null,
    );
  }
}
