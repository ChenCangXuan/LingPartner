/// 待处理页的新交付成果条目：来源与状态用文字说明，保留验收与打回能力。
library;

import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/semantic_colors.dart';
import '../../features/task/presentation/cockpit/cockpit_status_and_fast_track.dart'
    show CockpitDeliverableChip, CockpitOpenFilePreviewCallback;
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_input.dart';
import '../../widgets/common/app_tap_target.dart';
import '../../worker/mission_board_aggregator.dart' show RootMissionItem;
import 'host_ask_inbox_widgets.dart';

/// 新交付成果：纸面信息与可点击的成果凭证，验收和打回各有独立动作。
class HostAskReviewItem extends StatelessWidget {
  const HostAskReviewItem({
    super.key,
    required this.item,
    required this.busy,
    required this.reworkOpen,
    required this.reworkController,
    required this.onToggleRework,
    required this.onApprove,
    required this.onRework,
    required this.onOpenDetail,
    required this.onAskPartner,
    this.onOpenFilePreview,
  });

  final RootMissionItem item;
  final bool busy;
  final bool reworkOpen;
  final TextEditingController reworkController;
  final VoidCallback onToggleRework;
  final VoidCallback onApprove;
  final VoidCallback onRework;
  final VoidCallback onOpenDetail;
  final VoidCallback onAskPartner;
  final CockpitOpenFilePreviewCallback? onOpenFilePreview;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final Color? statusColor = item.isFailed
        ? SemanticColors.errorOf(context)
        : item.isStoppedUnreported
        ? SemanticColors.warningOf(context)
        : null;
    final String statusLabel = item.isFailed
        ? '出错'
        : item.isStoppedUnreported
        ? '已停下'
        : '';

    return Padding(
      key: ValueKey<String>('hostAskReview.${item.id}'),
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: <Widget>[
              Expanded(
                child: Wrap(
                  spacing: AppSpacing.sm,
                  runSpacing: AppSpacing.xs,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Icon(
                          item.isRemote
                              ? AppIcons.monitor
                              : AppIcons.smartphone,
                          size: AppIconSize.xs,
                          color: tokens.textTertiary,
                        ),
                        const SizedBox(width: AppSpacing.xs),
                        Text(
                          item.isRemote ? '电脑端' : '手机本机',
                          style: PartnerTypography.monoLabel(
                            tokens.textTertiary,
                          ),
                        ),
                      ],
                    ),
                    if (statusLabel.isNotEmpty)
                      Text(
                        statusLabel,
                        style: PartnerTypography.monoLabel(
                          statusColor ?? tokens.textTertiary,
                        ),
                      ),
                    if (item.childSessionCount > 0)
                      Text(
                        '含 ${item.childSessionCount} 个子任务',
                        style: PartnerTypography.monoLabel(tokens.textTertiary),
                      ),
                  ],
                ),
              ),
              AppTapTarget(
                borderRadius: BorderRadius.circular(context.shape.button),
                onTap: onOpenDetail,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.xs,
                    vertical: AppSpacing.half,
                  ),
                  child: Text(
                    '查看详情',
                    style: TextStyle(
                      fontSize: PartnerTypography.caption,
                      color: tokens.textSecondary,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ),
              buildHostAskPartnerButton(context, onTap: onAskPartner),
            ],
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            item.title,
            style: PartnerTypography.cardTitle(
              tokens,
              size: PartnerTypography.bodyLarge,
            ),
          ),
          if (item.workpad.hasMeaningfulObjective) ...<Widget>[
            const SizedBox(height: AppSpacing.xs),
            Text(
              '目标：${item.workpad.objective}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: PartnerTypography.bodySmall,
                color: tokens.textSecondary,
                height: AppSpacing.textLineHeightCompact,
              ),
            ),
          ],
          if (item.summary.trim().isNotEmpty) ...<Widget>[
            const SizedBox(height: AppSpacing.xs),
            Text(
              item.summary.trim(),
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: PartnerTypography.bodySmall,
                color: tokens.textPrimary,
                height: AppSpacing.textLineHeightCompact,
              ),
            ),
          ],
          if (item.effectivePresentedDeliverables.isNotEmpty) ...<Widget>[
            const SizedBox(height: AppSpacing.sm),
            Wrap(
              spacing: AppSpacing.s1_5,
              runSpacing: AppSpacing.s1_5,
              children: <Widget>[
                for (final deliverable in item.effectivePresentedDeliverables)
                  CockpitDeliverableChip(
                    mission: item,
                    proof: deliverable,
                    siblings: item.effectivePresentedDeliverables,
                    onPaper: true,
                    onOpenFilePreview: onOpenFilePreview,
                  ),
              ],
            ),
          ],
          const SizedBox(height: AppSpacing.sm),
          Wrap(
            spacing: AppSpacing.sm,
            runSpacing: AppSpacing.xs,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              AppButton(
                variant: AppButtonVariant.primary,
                size: AppButtonSize.medium,
                icon: AppIcons.check,
                label: '收到 / 完成',
                loading: busy,
                onPressed: busy ? null : onApprove,
              ),
              AppButton(
                variant: AppButtonVariant.secondary,
                size: AppButtonSize.medium,
                icon: AppIcons.send,
                label: reworkOpen ? '收起指令框' : '发修改意见',
                onPressed: busy ? null : onToggleRework,
              ),
            ],
          ),
          if (reworkOpen) ...<Widget>[
            const SizedBox(height: AppSpacing.sm),
            AppInput(
              controller: reworkController,
              hint: '直接给电脑发修改意见或下一步指令...',
              minLines: 2,
              maxLines: 3,
              isDense: true,
            ),
            const SizedBox(height: AppSpacing.sm),
            Align(
              alignment: Alignment.centerRight,
              child: AppButton(
                variant: AppButtonVariant.primary,
                size: AppButtonSize.medium,
                icon: AppIcons.send,
                label: '发送修改意见',
                loading: busy,
                onPressed: busy ? null : onRework,
              ),
            ),
          ],
        ],
      ),
    );
  }
}
