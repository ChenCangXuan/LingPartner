import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_spacing.dart';
import 'app_center_dialog.dart';
import 'app_dialog_actions.dart';
import 'common_copy.dart';

class AppConfirmDialog extends StatelessWidget {
  final String title;
  final String? content;
  final String confirmLabel;
  final String cancelLabel;
  final bool destructive;

  /// 正文是否追加「此操作不可撤销」。
  ///
  /// 只有**应用内没有任何入口能恢复原状**时才为真（手工重建不算恢复）。
  /// 归档、移入回收站、撤销授权、移除登记这类可逆动作一律为假——
  /// 以前这里跟着 [destructive] 自动追加，于是「组内任务不会被删除」后面
  /// 紧跟一句「此操作不可撤销」，正文自相矛盾。
  final bool irreversible;
  final VoidCallback? onConfirm;

  /// 异步失效的确认窗可指定自身的关闭动作，普通弹窗沿用当前导航返回。
  final VoidCallback? onCancel;

  /// 标记实际纸面范围，四周可点的遮罩不计入此矩形。
  final ValueKey<String>? rootKey;

  /// 自动化锚点：确认按钮。
  final ValueKey<String>? confirmKey;

  /// 自动化锚点：取消按钮。
  final ValueKey<String>? cancelKey;

  const AppConfirmDialog({
    super.key,
    required this.title,
    this.content,
    this.confirmLabel = CommonCopy.confirm,
    this.cancelLabel = CommonCopy.cancel,
    this.destructive = false,
    this.irreversible = false,
    this.onConfirm,
    this.onCancel,
    this.rootKey,
    this.confirmKey,
    this.cancelKey,
  });

  static Future<bool?> show(
    BuildContext context, {
    required String title,
    String? content,
    String confirmLabel = CommonCopy.confirm,
    String cancelLabel = CommonCopy.cancel,
    bool destructive = false,
    bool irreversible = false,
    ValueKey<String>? rootKey,
    ValueKey<String>? confirmKey,
    ValueKey<String>? cancelKey,
  }) {
    return AppCenterDialog.showBuilder<bool>(
      context,
      useRootNavigator: true,
      builder: (dialog) => AppConfirmDialog(
        title: title,
        content: content,
        confirmLabel: confirmLabel,
        cancelLabel: cancelLabel,
        destructive: destructive,
        irreversible: irreversible,
        rootKey: rootKey,
        confirmKey: confirmKey,
        cancelKey: cancelKey,
        onConfirm: () => Navigator.of(dialog).pop(true),
      ),
    );
  }

  /// 丢弃未保存更改的快捷确认弹窗。
  static Future<bool?> discardUnsaved(BuildContext context) {
    return show(
      context,
      title: '放弃编辑？',
      content: '当前修改尚未保存',
      confirmLabel: CommonCopy.discard,
      destructive: true,
      irreversible: true,
    );
  }

  /// 删除账单的快捷确认弹窗。
  static Future<bool?> deleteBillConfirm(BuildContext context) {
    return show(
      context,
      title: '删除账单',
      content: '确定要删除此账单吗？',
      confirmLabel: CommonCopy.delete,
      cancelLabel: CommonCopy.cancel,
      destructive: true,
      irreversible: true,
    );
  }

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    // 单独构建确认窗的宿主可能已拼入说明，避免出现两次。
    final message =
        irreversible && !(content?.endsWith(CommonCopy.irreversible) ?? false)
        ? [
            if (content != null && content!.isNotEmpty) content!,
            CommonCopy.irreversible,
          ].join('\n')
        : content;
    return AppDialogSurface.confirmation(
      surfaceKey: rootKey,
      header: Padding(
        padding: EdgeInsets.fromLTRB(
          AppSpacing.xl,
          AppSpacing.xl,
          AppSpacing.xl,
          message == null ? AppSpacing.xl : AppSpacing.md,
        ),
        child: Semantics(
          header: true,
          child: Text(
            title,
            style: context.textTheme.titleLarge?.copyWith(
              color: tokens.textPrimary,
            ),
          ),
        ),
      ),
      body: message == null
          ? null
          : Text(
              message,
              style: context.textTheme.bodyMedium?.copyWith(
                color: tokens.textSecondary,
              ),
            ),
      actions: AppDialogActions(
        confirmLabel: confirmLabel,
        onConfirm: onConfirm,
        onCancel: onCancel ?? () => Navigator.of(context).pop(false),
        cancelLabel: cancelLabel,
        destructive: destructive,
        confirmKey: confirmKey,
        cancelKey: cancelKey,
      ),
    );
  }
}
