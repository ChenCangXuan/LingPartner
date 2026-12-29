/// 自建会话重命名。
library;

import 'package:flutter/material.dart';

import '../../widgets/common/app_dialog_actions.dart';
import '../../widgets/common/app_center_dialog.dart';
import '../../widgets/common/app_input.dart';
import '../../widgets/common/keyboard_padding.dart';

/// 自建会话重命名弹窗（契约 08 8.4.1d；视觉同 FolderPathDialog）。
///
/// 三个 Key（session-rename-field / -cancel / -confirm）是测试定位点，逐字保留；
/// 弹窗内完成写入；成功返回原文本，失败在同一输入框继续编辑。
class PartnerSessionRenameDialog extends StatefulWidget {
  const PartnerSessionRenameDialog({
    super.key,
    required this.initialName,
    required this.onSave,
  });

  /// 预填值：库里原始标题（空串就空着，不把「未命名会话」当默认输入）。
  final String initialName;
  final Future<bool> Function(String title) onSave;

  /// 弹出重命名弹窗；取消或点遮罩返回 null。
  static Future<String?> show(
    BuildContext context, {
    required String initialName,
    required Future<bool> Function(String title) onSave,
  }) {
    return AppCenterDialog.showBuilder<String>(
      context,
      builder: (_) =>
          PartnerSessionRenameDialog(initialName: initialName, onSave: onSave),
    );
  }

  @override
  State<PartnerSessionRenameDialog> createState() =>
      _PartnerSessionRenameDialogState();
}

class _PartnerSessionRenameDialogState
    extends State<PartnerSessionRenameDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialName,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  bool _saving = false;
  bool _failed = false;

  Future<void> _confirm() async {
    if (_saving) return;
    final String title = _controller.text;
    setState(() {
      _saving = true;
      _failed = false;
    });
    bool saved = false;
    try {
      saved = await widget.onSave(title);
    } on Object {
      // A failed save keeps the same editor and unsaved text.
    }
    if (!mounted) return;
    setState(() {
      _saving = false;
      _failed = !saved;
    });
    if (saved && ModalRoute.of(context)?.isCurrent == true) {
      Navigator.of(context).pop<String>(title);
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope<String>(
      canPop: !_saving,
      child: KeyboardPadding(
        child: AppCenterDialog(
          title: '重命名会话',
          showClose: !_saving,
          actions: AppDialogActions(
            confirmLabel: '确认',
            confirmKey: const ValueKey<String>('session-rename-confirm'),
            onConfirm: _confirm,
            confirmLoading: _saving,
            cancelEnabled: !_saving,
            onCancel: () => Navigator.of(context).pop<String>(),
            cancelKey: const ValueKey<String>('session-rename-cancel'),
          ),
          child: AppInput(
            key: const ValueKey<String>('session-rename-field'),
            controller: _controller,
            hint: '给这个会话起个名字',
            enabled: !_saving,
            errorText: _failed ? '改名没成功，稍后再试一次。' : null,
            onSubmitted: (_) => _confirm(),
          ),
        ),
      ),
    );
  }
}
