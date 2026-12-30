import 'package:flutter/material.dart';

import '../../core/theme/app_icons.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_confirm_dialog.dart';
import '../../widgets/common/app_toggle.dart';
import '../../widgets/common/partner_surface.dart';

/// Inline in the tool manager. Only an explicit stop with running work
/// warrants an extra decision. The remote host picker is independent.
class DesktopLocalDshControl extends StatelessWidget {
  const DesktopLocalDshControl({
    super.key,
    required this.enabled,
    required this.detected,
    required this.pending,
    required this.status,
    required this.active,
    required this.changed,
    required this.retry,
    required this.change,
  });

  final bool enabled, detected, pending, changed, retry;
  final String status;
  final int active;
  final Future<void> Function(String) change;

  Future<void> _toggle(BuildContext context, bool value) async {
    if (pending) return;
    if (!value && active > 0) {
      final confirmed = await AppConfirmDialog.show(
        context,
        title: '停止本机 DSH？',
        content: '还有 $active 场工作正在进行。关闭后会中断这些工作，已保存的记录仍可查看。',
        confirmLabel: '停止并关闭',
        cancelLabel: '继续运行',
      );
      if (!context.mounted || confirmed != true) return;
    }
    await change(value ? 'enable' : 'disable');
  }

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      PartnerActionRow(
        title: '本机 DSH',
        subtitle: status,
        trailing: AppToggle(
          key: const ValueKey('office.toggle.dsh'),
          label: '启用本机 DSH',
          value: enabled,
          onChanged: pending || !enabled && !detected
              ? null
              : (value) => _toggle(context, value),
        ),
      ),
      if ((changed && detected) || retry)
        Align(
          alignment: Alignment.centerLeft,
          child: AppButton(
            label: changed ? '启用新版 DSH' : '重试启动',
            icon: AppIcons.refresh,
            variant: AppButtonVariant.neutralText,
            size: AppButtonSize.small,
            onPressed: pending
                ? null
                : () => change(changed ? 'enable' : 'retry'),
          ),
        ),
    ],
  );
}
