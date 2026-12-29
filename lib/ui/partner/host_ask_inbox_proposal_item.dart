/// 待处理页的业务变更条目：纸面摘要、独立确认/取消与真实回执。
library;

import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/semantic_colors.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_overflow_menu.dart';
import '../../widgets/common/confirm_card_view.dart' show ConfirmCardKeys;
import '../../writechain/confirm_card.dart' show ConfirmCardSummary;
import '../../writechain/resolve_ui.dart';
import '../partner_write_flow.dart' show ConfirmCardPhase, ConfirmCardState;
import 'host_ask_inbox_widgets.dart';

/// 业务变更：纸面摘要、独立确认/取消与真实回执；失败时先说清做到哪一步。
class HostAskProposalItem extends StatefulWidget {
  const HostAskProposalItem({
    super.key,
    required this.card,
    required this.busy,
    required this.onAskPartner,
    this.onConfirm,
    this.onCancel,
  });

  final ConfirmCardState card;
  final bool busy;
  final VoidCallback onAskPartner;
  final VoidCallback? onConfirm;
  final VoidCallback? onCancel;

  @override
  State<HostAskProposalItem> createState() => _HostAskProposalItemState();
}

class _HostAskProposalItemState extends State<HostAskProposalItem> {
  bool _expanded = false;

  static String _kindLabel(String targetKind) => switch (targetKind) {
    'task' => '任务',
    'record' => '记录',
    'file' => '文件',
    'engine' => '执行步骤',
    _ => targetKind,
  };

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final ConfirmCardState card = widget.card;
    final ConfirmCardSummary s = card.summary;
    final bool pending = card.phase == ConfirmCardPhase.pending;
    final bool confirming =
        card.phase == ConfirmCardPhase.confirming || widget.busy;
    final bool hasBody = card.bodyText.isNotEmpty;
    final String meta = '${_kindLabel(s.targetKind)} · 共 ${s.stepCount} 步';
    final String? where = (s.where?.trim().isNotEmpty ?? false)
        ? s.where!.trim()
        : (s.folderOrList?.trim().isNotEmpty ?? false)
        ? s.folderOrList!.trim()
        : null;
    final String? difference = s.keyDifference?.trim();

    return Padding(
      key: ValueKey<String>('hostAskProposal.${card.planId}'),
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: <Widget>[
              Expanded(
                child: Text(
                  meta,
                  style: PartnerTypography.monoLabel(tokens.textTertiary),
                ),
              ),
              buildHostAskPartnerButton(context, onTap: widget.onAskPartner),
            ],
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            s.title,
            style: PartnerTypography.cardTitle(
              tokens,
              size: PartnerTypography.bodyLarge,
            ),
          ),
          if (difference != null && difference.isNotEmpty) ...<Widget>[
            const SizedBox(height: AppSpacing.xs),
            Text(
              difference,
              style: TextStyle(
                fontSize: PartnerTypography.bodyMedium,
                color: tokens.textPrimary,
                height: AppSpacing.textLineHeightCompact,
              ),
            ),
          ],
          if (s.when != null ||
              where != null ||
              s.touchesExisting != null ||
              s.hierarchyHint != null) ...<Widget>[
            const SizedBox(height: AppSpacing.xs),
            if (s.when != null) _SummaryLine(label: '什么时候', value: s.when!),
            if (where != null) _SummaryLine(label: '在哪', value: where),
            if (s.touchesExisting != null)
              _SummaryLine(label: '是否改动已有', value: s.touchesExisting!),
            if (s.hierarchyHint != null)
              _SummaryLine(label: '层级', value: s.hierarchyHint!),
          ],
          if (s.differenceNotice != null) ...<Widget>[
            const SizedBox(height: AppSpacing.xs),
            Text(
              s.differenceNotice!,
              style: TextStyle(
                fontSize: PartnerTypography.bodySmall,
                color: SemanticColors.warningOf(context),
                height: AppSpacing.textLineHeightCompact,
              ),
            ),
          ],
          if (pending) ...<Widget>[
            const SizedBox(height: AppSpacing.xs),
            Text(
              '确认后会执行这 ${s.stepCount} 步；取消不会执行。',
              style: TextStyle(
                fontSize: PartnerTypography.bodySmall,
                color: tokens.textSecondary,
                height: AppSpacing.textLineHeightCompact,
              ),
            ),
          ],
          const SizedBox(height: AppSpacing.sm),
          _phaseArea(context, tokens, pending, confirming, hasBody),
          if (_expanded && hasBody) ...<Widget>[
            const SizedBox(height: AppSpacing.sm),
            _BodyDetails(text: card.bodyText),
          ],
        ],
      ),
    );
  }

  Widget _phaseArea(
    BuildContext context,
    PartnerTokenColors tokens,
    bool pending,
    bool confirming,
    bool hasBody,
  ) {
    final ConfirmCardState card = widget.card;
    switch (card.phase) {
      case ConfirmCardPhase.pending:
        if (confirming) return _confirming(tokens);
        return Wrap(
          spacing: AppSpacing.sm,
          runSpacing: AppSpacing.xs,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            AppButton(
              key: const ValueKey<String>(ConfirmCardKeys.confirm),
              variant: AppButtonVariant.primary,
              size: AppButtonSize.medium,
              label: '确认',
              onPressed: widget.busy ? null : widget.onConfirm,
            ),
            AppButton(
              key: const ValueKey<String>(ConfirmCardKeys.cancel),
              variant: AppButtonVariant.neutral,
              size: AppButtonSize.medium,
              label: '取消',
              onPressed: widget.busy ? null : widget.onCancel,
            ),
            if (hasBody) _expandButton(),
          ],
        );
      case ConfirmCardPhase.confirming:
        return _confirming(tokens);
      case ConfirmCardPhase.committed:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            buildHostAskNotice(
              context,
              icon: AppIcons.checkCircle,
              text: '已完成。',
              tone: SemanticColors.successOf(context),
            ),
            if (hasBody) ...<Widget>[
              const SizedBox(height: AppSpacing.xs),
              _expandButton(),
            ],
          ],
        );
      case ConfirmCardPhase.cancelled:
        return Text(
          '已取消',
          style: TextStyle(
            fontSize: PartnerTypography.bodyMedium,
            color: tokens.textSecondary,
          ),
        );
      case ConfirmCardPhase.failed:
        return _failureArea(context, tokens, hasBody);
    }
  }

  Widget _confirming(PartnerTokenColors tokens) => Row(
    children: <Widget>[
      const SizedBox(
        width: AppIconSize.sm,
        height: AppIconSize.sm,
        child: CircularProgressIndicator(
          strokeWidth: PartnerTheme.borderWidthThick,
        ),
      ),
      const SizedBox(width: AppSpacing.sm),
      Text(
        '正在执行…',
        style: TextStyle(
          fontSize: PartnerTypography.bodyMedium,
          color: tokens.textSecondary,
        ),
      ),
    ],
  );

  Widget _failureArea(
    BuildContext context,
    PartnerTokenColors tokens,
    bool hasBody,
  ) {
    final ConfirmCardState card = widget.card;
    final String headline = ResolveUi.failureHeadline(
      card.receipt,
      failureCode: card.failureCode,
    );
    final String? reason = ResolveUi.failureReason(
      card.receipt,
      failureCode: card.failureCode,
    );
    final String? note = ResolveUi.failureRetentionNote(card.receipt);
    final Color error = SemanticColors.errorOf(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.only(top: AppSpacing.half),
              child: Icon(AppIcons.error, size: AppIconSize.sm, color: error),
            ),
            const SizedBox(width: AppSpacing.xs),
            Expanded(
              child: Text(
                headline,
                style: PartnerTypography.cardTitle(
                  tokens,
                  size: PartnerTypography.bodyLarge,
                  color: error,
                ),
              ),
            ),
          ],
        ),
        if (reason != null) ...<Widget>[
          const SizedBox(height: AppSpacing.xs),
          Text(
            '原因：$reason',
            style: TextStyle(
              fontSize: PartnerTypography.bodySmall,
              color: tokens.textSecondary,
              height: AppSpacing.textLineHeightCompact,
            ),
          ),
        ],
        if (note != null) ...<Widget>[
          const SizedBox(height: AppSpacing.xs),
          Text(
            note,
            style: TextStyle(
              fontSize: PartnerTypography.bodySmall,
              color: tokens.textSecondary,
              height: AppSpacing.textLineHeightCompact,
            ),
          ),
        ],
        if (hasBody) ...<Widget>[
          const SizedBox(height: AppSpacing.xs),
          Align(alignment: Alignment.centerLeft, child: _expandButton()),
        ],
      ],
    );
  }

  Widget _expandButton() => AppButton(
    key: const ValueKey<String>(ConfirmCardKeys.expand),
    variant: AppButtonVariant.neutralText,
    size: AppButtonSize.medium,
    icon: _expanded ? AppIcons.chevronUp : AppIcons.chevronDown,
    label: _expanded ? '收起完整内容' : '查看完整内容',
    onPressed: () => setState(() => _expanded = !_expanded),
  );
}

class _SummaryLine extends StatelessWidget {
  const _SummaryLine({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.half),
      child: Text.rich(
        TextSpan(
          children: <InlineSpan>[
            TextSpan(
              text: '$label  ',
              style: TextStyle(
                fontSize: PartnerTypography.caption,
                color: tokens.textTertiary,
                height: AppSpacing.textLineHeightCompact,
              ),
            ),
            TextSpan(
              text: value,
              style: TextStyle(
                fontSize: PartnerTypography.bodySmall,
                color: tokens.textPrimary,
                height: AppSpacing.textLineHeightCompact,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _BodyDetails extends StatelessWidget {
  const _BodyDetails({required this.text});

  final String text;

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
      child: SelectableText(
        text,
        contextMenuBuilder: AppTextSelectionMenu.editable,
        style: PartnerTypography.monoLabel(tokens.textSecondary)
            .copyWith(fontSize: PartnerTypography.uiMono),
      ),
    );
  }
}
