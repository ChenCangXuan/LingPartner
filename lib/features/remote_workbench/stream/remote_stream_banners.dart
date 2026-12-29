/// 远控电脑对话流的系统事件横幅、审批撤卡说明条、排队指令条、发送回执条与消息空洞提示卡。
library;

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../core/theme/semantic_colors.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_card.dart';
import 'remote_stream_empty_and_headers.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
import 'package:dshpartner/core/theme/smooth_corner.dart';

/// 待发送指令条：排队中的下一句与插队动作。
class RemotePendingPromptsStrip extends StatelessWidget {
  const RemotePendingPromptsStrip({
    super.key,
    required this.prompts,
    required this.readOnlyReason,
    required this.onSteer,
    required this.onRemove,
  });

  final List<QueuedPrompt> prompts;
  final String? readOnlyReason;
  final Future<void> Function(String id) onSteer;
  final Future<void> Function(String id) onRemove;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final bool readOnly = readOnlyReason != null;
    return AppCard(
      nesting: AppCardNesting.leaf,
      inset: AppCardInset.compact,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            '待发送指令（${prompts.length}）',
            style: TextStyle(
              fontSize: PartnerTypography.caption,
              color: tokens.textSecondary,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: AppSpacing.xs),
          for (final QueuedPrompt prompt in prompts)
            Padding(
              padding: const EdgeInsets.only(top: AppSpacing.xs),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      prompt.text,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: PartnerTypography.bodySmall,
                        color: tokens.textPrimary,
                      ),
                    ),
                  ),
                  if (!prompt.steering)
                    AppButton(
                      label: '立刻插队',
                      variant: AppButtonVariant.text,
                      size: AppButtonSize.small,
                      onPressed: readOnly
                          ? null
                          : () => unawaited(onSteer(prompt.id)),
                    ),
                  AppButton(
                    label: '撤回',
                    variant: AppButtonVariant.text,
                    size: AppButtonSize.small,
                    onPressed: readOnly
                        ? null
                        : () => unawaited(onRemove(prompt.id)),
                  ),
                ],
              ),
            ),
          if (readOnlyReason != null)
            Padding(
              padding: const EdgeInsets.only(top: AppSpacing.xs),
              child: Text(
                readOnlyReason!,
                style: TextStyle(
                  fontSize: PartnerTypography.caption,
                  color: tokens.textTertiary,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// 系统事件条：中文短句作主行，英文原文只作次要细节。
class RemoteNoticeBanner extends StatelessWidget {
  const RemoteNoticeBanner({super.key, required this.item});

  final NoticeChatItem item;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final String label = remoteNoticeLabel(item);
    final String detail = remoteNoticeDetail(item);
    final bool isError = item.failure != null;
    final Widget text = Text(
      label,
      style: TextStyle(
        fontSize: PartnerTypography.caption,
        color: isError ? SemanticColors.errorOf(context) : tokens.textSecondary,
      ),
    );
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: AppSpacing.xs,
      ),
      decoration: smoothDecoration(
        color: tokens.surfaceCard,
        radius: context.shape.listItemRadius,
      ),
      child: detail.isEmpty ? text : Tooltip(message: detail, child: text),
    );
  }
}

/// 审批撤卡说明条：卡片消失后留一句解释，不让动作凭空消失。
class RemoteRevokedNoticeBar extends StatelessWidget {
  const RemoteRevokedNoticeBar({super.key, required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: AppSpacing.xs,
      ),
      decoration: smoothDecoration(
        color: tokens.surfaceCard,
        radius: context.shape.listItemRadius,
      ),
      child: Row(
        children: <Widget>[
          ExcludeSemantics(
            child: Icon(
              AppIcons.info,
              size: AppIconSize.xs,
              color: tokens.textTertiary,
            ),
          ),
          const SizedBox(width: AppSpacing.xs),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: PartnerTypography.caption,
                color: tokens.textSecondary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 发送失败回执：文案 + 重试，草稿留在输入栏。
class RemoteSendReceiptBar extends StatelessWidget {
  const RemoteSendReceiptBar({
    super.key,
    required this.text,
    required this.onRetry,
  });

  final String text;
  final Future<void> Function() onRetry;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final String actionLabel = text.contains('核对发送结果')
        ? '核对发送结果'
        : '重试';
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: AppSpacing.xs,
      ),
      decoration: smoothDecoration(
        color: tokens.surfaceCard,
        radius: context.shape.listItemRadius,
      ),
      child: Row(
        children: <Widget>[
          ExcludeSemantics(
            child: Icon(
              AppIcons.send,
              size: AppIconSize.xs,
              color: SemanticColors.errorOf(context),
            ),
          ),
          const SizedBox(width: AppSpacing.xs),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: PartnerTypography.caption,
                color: SemanticColors.errorOf(context),
              ),
            ),
          ),
          AppButton(
            label: actionLabel,
            variant: AppButtonVariant.text,
            size: AppButtonSize.small,
            onPressed: () => unawaited(onRetry()),
          ),
        ],
      ),
    );
  }
}

/// 消息空洞提示：点开补齐中间缺失的片段。
class RemoteGapNoticeCard extends StatelessWidget {
  const RemoteGapNoticeCard({
    super.key,
    required this.text,
    required this.onFillGap,
  });

  final String text;
  final Future<void> Function() onFillGap;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return AppCard(
      nesting: AppCardNesting.leaf,
      inset: AppCardInset.compact,
      onTap: () => unawaited(onFillGap()),
      child: Row(
        children: <Widget>[
          ExcludeSemantics(
            child: Icon(
              AppIcons.error,
              size: AppIconSize.xs,
              color: SemanticColors.warningOf(context),
            ),
          ),
          const SizedBox(width: AppSpacing.xs),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: PartnerTypography.caption,
                color: tokens.textSecondary,
              ),
            ),
          ),
          ExcludeSemantics(
            child: Icon(
              AppIcons.chevronRight,
              size: AppIconSize.xs,
              color: tokens.textTertiary,
            ),
          ),
        ],
      ),
    );
  }
}
