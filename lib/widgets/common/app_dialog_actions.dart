import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_theme.dart';
import 'app_button.dart';
import 'common_copy.dart';

/// 弹窗固定动作区。取消在前，提交在后。优先等宽并排，
/// 动词或对象放不下时改用两行，避免用户只能看到截断的操作名。
/// [dismissOnly] 只提供退出。清除或重置作为独立辅助操作放在上方。
class AppDialogActions extends StatelessWidget {
  const AppDialogActions({
    super.key,
    required this.confirmLabel,
    required this.onConfirm,
    this.onCancel,
    this.cancelLabel = CommonCopy.cancel,
    this.destructive = false,
    this.confirmKey,
    this.cancelKey,
    this.confirmLoading = false,
    this.confirmLoadingLabel,
    this.cancelEnabled = true,
    this.clearLabel,
    this.onClear,
  });

  /// 只有退路的弹层：多选面板这类「点动作即生效、只想退出」的面板。
  ///
  /// 一个全宽中性按钮，不推进任何事；主按钮槽位留空。
  const AppDialogActions.dismissOnly({
    super.key,
    required String label,
    required VoidCallback onDismiss,
    this.cancelKey,
    this.cancelEnabled = true,
  }) : confirmLabel = null,
       onConfirm = null,
       onCancel = onDismiss,
       cancelLabel = label,
       destructive = false,
       confirmKey = null,
       confirmLoading = false,
       confirmLoadingLabel = null,
       clearLabel = null,
       onClear = null;

  /// 主按钮文案：动词或「动词 + 宾语」，如「保存」「删除分组」「确认完成」。
  ///
  /// 为 null 时不画主按钮（只有退路的弹层走 [AppDialogActions.dismissOnly]）。
  final String? confirmLabel;

  /// 主按钮回调；为 null 时按钮置灰（表单还没填完）。
  final VoidCallback? onConfirm;

  /// 取消回调；为 null 时不画取消按钮（只读说明）。
  final VoidCallback? onCancel;

  /// 取消按钮文案，固定「取消」。
  final String cancelLabel;

  /// 主按钮是否走危险色（删除、清空这类不可逆动作）。
  final bool destructive;

  /// 自动化锚点：主按钮。
  final Key? confirmKey;

  /// 自动化锚点：取消按钮。
  final Key? cancelKey;

  /// 主按钮是否处于提交中（转圈并置灰）。
  final bool confirmLoading;

  /// 提交中显示的文案；为 null 时只转圈。
  final String? confirmLoadingLabel;

  /// 取消按钮是否可点；提交中把它置灰（按钮仍在，退路不能凭空消失）。
  final bool cancelEnabled;

  /// 第三动作文案；只给「清除 / 重置」这类不改提交结果的辅助动作用。
  final String? clearLabel;

  /// 第三动作回调；与 [clearLabel] 同时给才画。
  final VoidCallback? onClear;

  bool _fitsPair(BuildContext context, double width) {
    final style = AppButtonStyles.primary(
      context.colorScheme,
      context.tokenColors,
      AppButtonSize.medium,
      context.shape,
      isFill: true,
      corner: AppButtonCorner.dialog,
    );
    final available =
        (width - AppSpacing.sm) / 2 -
        PartnerTheme.buttonPaddingFillMD.horizontal;
    final painter = TextPainter(
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    );
    bool fits(String label, {double extra = 0}) {
      painter.text = TextSpan(
        text: label,
        style: style.textStyle?.resolve(const <WidgetState>{}),
      );
      painter.layout();
      return painter.width + extra <= available;
    }

    final fitsBoth =
        fits(cancelLabel) &&
        fits(confirmLabel!) &&
        (confirmLoadingLabel == null ||
            fits(
              confirmLoadingLabel!,
              extra: AppSpacing.space5 + AppSpacing.sm,
            ));
    painter.dispose();
    return fitsBoth;
  }

  @override
  Widget build(BuildContext context) {
    // Keep desktop actions together at the trailing edge. The same desktop
    // sheet can be resized down to a phone-sized window without losing actions.
    final desktop = Theme.of(context).platform == TargetPlatform.windows;
    final width = desktop ? AppButtonWidth.hug : AppButtonWidth.fill;
    final Widget? confirm = confirmLabel == null
        ? null
        : AppButton(
            key: confirmKey,
            variant: destructive
                ? AppButtonVariant.danger
                : AppButtonVariant.primary,
            size: AppButtonSize.medium,
            width: width,
            corner: AppButtonCorner.dialog,
            label: confirmLabel!,
            loading: confirmLoading,
            loadingLabel: confirmLoadingLabel,
            onPressed: onConfirm,
          );
    final Widget cancel = AppButton(
      key: cancelKey,
      variant: desktop && confirm != null
          ? AppButtonVariant.neutralText
          : AppButtonVariant.neutral,
      size: AppButtonSize.medium,
      width: width,
      corner: AppButtonCorner.dialog,
      label: cancelLabel,
      onPressed: cancelEnabled ? onCancel : null,
    );
    if (desktop) {
      return Align(
        alignment: AlignmentDirectional.centerEnd,
        child: Wrap(
          alignment: WrapAlignment.end,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: AppSpacing.sm,
          runSpacing: AppSpacing.sm,
          children: [
            if (onClear != null && clearLabel != null)
              AppButton(
                variant: AppButtonVariant.neutralText,
                label: clearLabel!,
                onPressed: onClear,
              ),
            if (confirm == null || onCancel != null) cancel,
            if (confirm != null)
              ConstrainedBox(
                constraints: const BoxConstraints(
                  minWidth: PartnerTheme.sizeTouchTarget * 2,
                ),
                child: confirm,
              ),
          ],
        ),
      );
    }
    final Widget pair;
    if (confirm == null) {
      pair = cancel;
    } else if (onCancel == null) {
      pair = confirm;
    } else {
      pair = LayoutBuilder(
        builder: (context, constraints) {
          if (!_fitsPair(context, constraints.maxWidth)) {
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                cancel,
                const SizedBox(height: AppSpacing.sm),
                confirm,
              ],
            );
          }
          return Row(
            children: [
              Expanded(child: cancel),
              const SizedBox(width: AppSpacing.sm),
              Expanded(child: confirm),
            ],
          );
        },
      );
    }
    if (onClear == null || clearLabel == null) return pair;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        AppButton(
          variant: AppButtonVariant.neutralText,
          size: AppButtonSize.medium,
          width: AppButtonWidth.fill,
          corner: AppButtonCorner.dialog,
          label: clearLabel!,
          onPressed: onClear,
        ),
        const SizedBox(height: AppSpacing.sm),
        pair,
      ],
    );
  }
}
