/// 待处理页的审批与提问条目：首屏给动作与选项，原文留在可展开处。
library;

import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/semantic_colors.dart';
import '../../remote/host_ask_bridge.dart'
    show HostAskEntry, HostAskQuestion, HostAskRequest, HostAskStatus;
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_overflow_menu.dart';
import 'host_ask_card.dart' show HostAskCard, HostAskDecision;
import 'host_ask_inbox_models.dart';
import 'host_ask_inbox_widgets.dart';

/// 执行审批：首屏给真实动作名、后果与真批准，工程名和完整原文收在「查看请求」。
class HostAskApprovalItem extends StatelessWidget {
  const HostAskApprovalItem({
    super.key,
    required this.entry,
    required this.busy,
    required this.expanded,
    required this.onToggleDetails,
    required this.onAskPartner,
    this.onOpenContext,
    this.onDecide,
  });

  final HostAskEntry entry;
  final bool busy;
  final bool expanded;
  final VoidCallback onToggleDetails;
  final VoidCallback onAskPartner;
  final VoidCallback? onOpenContext;
  final ValueChanged<HostAskDecision>? onDecide;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final HostAskRequest ask = entry.request;
    final String action = hostAskActionLabel(ask);
    final String reason = ask.reason?.trim() ?? '';
    final String? toolName = ask.toolName?.trim();
    final bool pending = entry.isPending;
    final bool waiting = entry.status == HostAskStatus.submitted;
    final String? answeredLabel = entry.answeredLabel?.trim();
    final String waitingText = waiting
        ? (answeredLabel == null || answeredLabel.isEmpty
              ? '已提交，等待电脑确认。'
              : '已提交：$answeredLabel，等待电脑确认。')
        : '这条已经处理过。';
    final bool reasonAsTitle = reason.isNotEmpty && action == reason;
    final bool showReason = reason.isNotEmpty && !reasonAsTitle;

    return Padding(
      key: ValueKey<String>('hostAskApproval.${ask.eventId}'),
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: <Widget>[
              Expanded(
                child: Text(
                  waiting ? '等待电脑确认' : '来自电脑端会话',
                  style: PartnerTypography.monoLabel(tokens.textTertiary),
                ),
              ),
              buildHostAskPartnerButton(context, onTap: onAskPartner),
            ],
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            action,
            maxLines: reasonAsTitle && !expanded ? 3 : null,
            overflow: reasonAsTitle && !expanded
                ? TextOverflow.ellipsis
                : TextOverflow.visible,
            style: PartnerTypography.cardTitle(
              tokens,
              size: PartnerTypography.bodyLarge,
            ),
          ),
          if (showReason) ...<Widget>[
            const SizedBox(height: AppSpacing.xs),
            Text(
              reason,
              maxLines: expanded ? null : 3,
              overflow: expanded ? null : TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: PartnerTypography.bodySmall,
                color: tokens.textSecondary,
                height: AppSpacing.textLineHeightCompact,
              ),
            ),
          ],
          const SizedBox(height: AppSpacing.xs),
          Text(
            hostAskApprovalConsequence(ask),
            style: TextStyle(
              fontSize: PartnerTypography.bodySmall,
              color: tokens.textSecondary,
              height: AppSpacing.textLineHeightCompact,
            ),
          ),
          if (!pending) ...<Widget>[
            const SizedBox(height: AppSpacing.sm),
            buildHostAskNotice(
              context,
              icon: waiting ? AppIcons.hourglass : AppIcons.checkCircle,
              text: waitingText,
              tone: waiting
                  ? SemanticColors.warningOf(context)
                  : SemanticColors.successOf(context),
            ),
          ],
          const SizedBox(height: AppSpacing.sm),
          if (pending && busy)
            buildHostAskNotice(
              context,
              icon: AppIcons.hourglass,
              text: '正在提交，请稍候…',
              tone: SemanticColors.warningOf(context),
            )
          else
            Wrap(
              spacing: AppSpacing.sm,
              runSpacing: AppSpacing.xs,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                if (pending) ...<Widget>[
                  AppButton(
                    key: ValueKey<String>(
                      'hostAskApproval.allowOnce.${ask.eventId}',
                    ),
                    variant: AppButtonVariant.primary,
                    size: AppButtonSize.medium,
                    icon: AppIcons.check,
                    label: '允许这一次',
                    onPressed: onDecide == null || busy
                        ? null
                        : () => onDecide!(
                            const HostAskDecision.approval('allowed-once'),
                          ),
                  ),
                  AppButton(
                    key: ValueKey<String>(
                      'hostAskApproval.reject.${ask.eventId}',
                    ),
                    variant: AppButtonVariant.neutral,
                    size: AppButtonSize.medium,
                    label: '不允许',
                    onPressed: onDecide == null || busy
                        ? null
                        : () => onDecide!(
                            const HostAskDecision.approval('rejected'),
                          ),
                  ),
                ],
                AppButton(
                  key: ValueKey<String>(
                    'hostAskApproval.details.${ask.eventId}',
                  ),
                  variant: AppButtonVariant.neutralText,
                  size: AppButtonSize.medium,
                  icon: expanded ? AppIcons.chevronUp : AppIcons.chevronDown,
                  label: expanded ? '收起请求' : '查看请求',
                  onPressed: onToggleDetails,
                ),
              ],
            ),
          if (expanded) ...<Widget>[
            const SizedBox(height: AppSpacing.sm),
            _RequestDetails(
              summary: ask.summary,
              toolName: toolName,
              reason: reason,
              onOpenContext: onOpenContext,
            ),
          ],
        ],
      ),
    );
  }
}

/// 澄清提问：待答时直接给选项，已提交待确认时保留说明且不再给可重复动作。
class HostAskQuestionItem extends StatelessWidget {
  const HostAskQuestionItem({
    super.key,
    required this.entry,
    required this.busy,
    required this.onAskPartner,
    this.onOpenContext,
    this.onAnswer,
  });

  final HostAskEntry entry;
  final bool busy;
  final VoidCallback onAskPartner;
  final VoidCallback? onOpenContext;
  final ValueChanged<HostAskDecision>? onAnswer;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final HostAskRequest ask = entry.request;
    final bool pending = entry.isPending;
    final bool waiting = entry.status == HostAskStatus.submitted;
    final String? answeredLabel = entry.answeredLabel?.trim();
    final String waitingText = waiting
        ? (answeredLabel == null || answeredLabel.isEmpty
              ? '已提交，等待电脑确认。'
              : '已提交：$answeredLabel，等待电脑确认。')
        : '这条已经处理过。';
    final HostAskQuestion? firstQuestion = ask.questions.isEmpty
        ? null
        : ask.questions.first;
    final String detail = firstQuestion?.detail?.trim() ?? '';

    return Padding(
      key: ValueKey<String>('hostAskQuestion.${ask.eventId}'),
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: <Widget>[
              Expanded(
                child: Text(
                  waiting ? '等待电脑确认' : '来自电脑端会话',
                  style: PartnerTypography.monoLabel(tokens.textTertiary),
                ),
              ),
              if (onOpenContext != null && ask.sessionId.isNotEmpty)
                AppButton(
                  variant: AppButtonVariant.neutralText,
                  size: AppButtonSize.small,
                  label: '看上下文',
                  onPressed: onOpenContext,
                ),
              buildHostAskPartnerButton(context, onTap: onAskPartner),
            ],
          ),
          if (pending)
            HostAskCard(
              key: ValueKey<String>('hostAskCard.${ask.eventId}'),
              model: hostAskCardModelOf(entry),
              busy: busy,
              flat: true,
              showLayerLabel: false,
              onAnswer: onAnswer,
            )
          else ...<Widget>[
            const SizedBox(height: AppSpacing.xs),
            Text(
              ask.summary,
              style: PartnerTypography.cardTitle(
                tokens,
                size: PartnerTypography.bodyLarge,
              ),
            ),
            if (detail.isNotEmpty) ...<Widget>[
              const SizedBox(height: AppSpacing.xs),
              Text(
                detail,
                style: TextStyle(
                  fontSize: PartnerTypography.bodySmall,
                  color: tokens.textSecondary,
                  height: AppSpacing.textLineHeightCompact,
                ),
              ),
            ],
            const SizedBox(height: AppSpacing.sm),
            buildHostAskNotice(
              context,
              icon: waiting ? AppIcons.hourglass : AppIcons.checkCircle,
              text: waitingText,
              tone: waiting
                  ? SemanticColors.warningOf(context)
                  : SemanticColors.successOf(context),
            ),
          ],
        ],
      ),
    );
  }
}

class _RequestDetails extends StatelessWidget {
  const _RequestDetails({
    required this.summary,
    required this.toolName,
    required this.reason,
    required this.onOpenContext,
  });

  final String summary;
  final String? toolName;
  final String reason;
  final VoidCallback? onOpenContext;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Container(
      padding: const EdgeInsets.only(
        left: AppSpacing.sm,
        top: AppSpacing.xs,
        bottom: AppSpacing.xs,
      ),
      decoration: BoxDecoration(
        border: Border(
          left: BorderSide(
            color: tokens.dividerLine,
            width: AppSpacing.hairline,
          ),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _detailLine(tokens, label: '原始请求', value: summary),
          if (toolName != null && toolName!.isNotEmpty)
            _detailLine(tokens, label: '工具', value: toolName!, mono: true),
          if (reason.isNotEmpty)
            _detailLine(tokens, label: '说明', value: reason),
          if (onOpenContext != null) ...<Widget>[
            const SizedBox(height: AppSpacing.xs),
            Align(
              alignment: Alignment.centerLeft,
              child: AppButton(
                variant: AppButtonVariant.neutralText,
                size: AppButtonSize.small,
                icon: AppIcons.externalLink,
                label: '看上下文',
                onPressed: onOpenContext,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _detailLine(
    PartnerTokenColors tokens, {
    required String label,
    required String value,
    bool mono = false,
  }) => Padding(
    padding: const EdgeInsets.symmetric(vertical: AppSpacing.half),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        SizedBox(
          width: AppSpacing.space16 + AppSpacing.sm,
          child: Text(
            label,
            style: TextStyle(
              fontSize: PartnerTypography.caption,
              color: tokens.textTertiary,
              height: AppSpacing.textLineHeightCompact,
            ),
          ),
        ),
        const SizedBox(width: AppSpacing.xs),
        Expanded(
          child: SelectableText(
            value,
            contextMenuBuilder: AppTextSelectionMenu.editable,
            style: mono
                ? PartnerTypography.monoLabel(tokens.textSecondary)
                : TextStyle(
                    fontSize: PartnerTypography.bodySmall,
                    color: tokens.textSecondary,
                    height: AppSpacing.textLineHeightCompact,
                  ),
          ),
        ),
      ],
    ),
  );
}
