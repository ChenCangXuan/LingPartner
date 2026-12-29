import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_theme.dart';
import 'app_bottom_sheet.dart';
import 'app_button.dart';
import 'app_confirm_dialog.dart';
import 'app_empty_state.dart';
import 'app_toast.dart';
import 'common_copy.dart';

/// 最近消息是可回读的列表。反色只用于即时提示，历史正文随面板使用纸面字色。
abstract final class ToastInboxDrawer {
  static void open(BuildContext context) {
    AppToast.markAllRead();
    AppBottomSheet.show<void>(
      context,
      title: '最近消息',
      actions: ValueListenableBuilder(
        valueListenable: AppToast.historyNotifier,
        builder: (sheet, records, _) => records.isEmpty
            ? const SizedBox.shrink()
            : AppButton(
                variant: AppButtonVariant.neutralText,
                width: AppButtonWidth.fill,
                corner: AppButtonCorner.dialog,
                label: '清空所有消息',
                onPressed: () async {
                  final confirmed = await AppConfirmDialog.show(
                    sheet,
                    title: '清空消息历史',
                    content: '确定清空所有消息记录吗？',
                    confirmLabel: CommonCopy.clear,
                    destructive: true,
                    irreversible: true,
                  );
                  if (confirmed == true) AppToast.clearHistory();
                },
              ),
      ),
      child: ValueListenableBuilder(
        valueListenable: AppToast.historyNotifier,
        builder: (context, records, _) {
          if (records.isEmpty) {
            return const AppEmptyState(
              size: EmptyStateSize.section,
              icon: AppIcons.bell,
              title: '暂无消息',
            );
          }
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final record in records)
                Dismissible(
                  key: ValueKey(record.id),
                  direction: DismissDirection.endToStart,
                  onDismissed: (_) => AppToast.removeHistoryItem(record.id),
                  background: Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: Icon(
                      AppIcons.delete,
                      color: context.tokenColors.textSecondary,
                    ),
                  ),
                  child: _MessageRow(record),
                ),
            ],
          );
        },
      ),
    );
  }
}

class _MessageRow extends StatelessWidget {
  const _MessageRow(this.record);
  final ToastRecord record;

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    final icon = switch (record.type) {
      ToastType.success => AppIcons.checkCircle,
      ToastType.warning => AppIcons.warning,
      ToastType.error => AppIcons.error,
      ToastType.hint => AppIcons.lightbulb,
      ToastType.info => AppIcons.info,
    };
    final action = record.actionKey;
    return Semantics(
      hint: '左滑删除此消息',
      child: ColoredBox(
        color: ink.surfaceCard,
        child: Padding(
          padding: const EdgeInsets.symmetric(
            vertical: AppSpacing.s2_5,
            horizontal: AppSpacing.sm,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(icon, size: AppIconSize.md, color: ink.textSecondary),
              const SizedBox(width: AppSpacing.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      record.message,
                      style: context.textTheme.bodyMedium?.copyWith(
                        color: ink.textPrimary,
                      ),
                    ),
                    const SizedBox(height: AppSpacing.xs),
                    Text(
                      _formatTimestamp(record.timestamp),
                      style: context.textTheme.bodySmall?.copyWith(
                        color: ink.textSecondary,
                      ),
                    ),
                    if (action != null &&
                        record.actionLabel != null &&
                        AppToast.isActionRegistered(action))
                      Material(
                        type: MaterialType.transparency,
                        child: InkWell(
                          borderRadius: BorderRadius.circular(
                            context.shape.listItemRadius,
                          ),
                          onTap: () {
                            if (!AppToast.isActionRegistered(action)) return;
                            AppToast.executeAction(action);
                            AppToast.unregisterAction(action);
                          },
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(
                              minHeight: PartnerTheme.sizeTouchTarget,
                              minWidth: PartnerTheme.sizeTouchTarget,
                            ),
                            child: Align(
                              alignment: AlignmentDirectional.centerStart,
                              child: Text(
                                record.actionLabel!,
                                style: context.textTheme.labelLarge?.copyWith(
                                  color: ink.primaryText,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  String _formatTimestamp(DateTime dt) {
    final now = DateTime.now();
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    if (dt.year == now.year && dt.month == now.month && dt.day == now.day) {
      return '$hh:$mm';
    }
    final mo = dt.month.toString().padLeft(2, '0');
    final dd = dt.day.toString().padLeft(2, '0');
    return '$mo/$dd $hh:$mm';
  }
}
