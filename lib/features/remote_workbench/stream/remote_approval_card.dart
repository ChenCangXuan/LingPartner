/// 远控电脑对话流的执行审批卡、四问结构、审批结果标签与技术详情折叠块。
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
import '../../../widgets/common/min_touch_target.dart';
import '../../../writechain/confirm_card.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
import 'package:dshpartner/core/theme/smooth_corner.dart';
/// 审批结果五档文案：允许本次 / 已拒绝 / 通行证放行 / 已过期 / 已撤回。
/// 闭集外的状态一律落「状态未知」；null 表示尚未产生结果，不渲染标签。
String? remoteApprovalOutcomeText(Object? outcome) {
  if (outcome == null) return null;
  final String key = outcome is Enum ? outcome.name : outcome.toString();
  return switch (key) {
    'allowedOnce' => '已允许本次',
    'rejected' => '已拒绝',
    'skipped' => '已跳过',
    'expired' => '已过期',
    'revoked' => '已在电脑端撤销',
    _ => '状态未知',
  };
}

/// 审批结果文案标签：只在结果存在时出现，与审批操作按钮分开。
class RemoteApprovalOutcomeLabel extends StatelessWidget {
  const RemoteApprovalOutcomeLabel({super.key, required this.outcome});

  final Object? outcome;

  @override
  Widget build(BuildContext context) {
    final String? text = remoteApprovalOutcomeText(outcome);
    if (text == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.xs),
      child: Text(
        text,
        style: TextStyle(
          fontSize: PartnerTypography.caption,
          color: context.tokenColors.textSecondary,
        ),
      ),
    );
  }
}

/// 远端审批卡的四问：与本地写入确认卡共用同一组字段语义与文案。
class _RemoteApprovalFourQuestions {
  const _RemoteApprovalFourQuestions(this.request);

  final ApprovalRequest request;

  String get what {
    final String description = request.describe('zh').trim();
    return description.isNotEmpty ? description : request.toolName;
  }

  String? get when {
    final Object? explicit = request.raw['when'];
    if (explicit is String && explicit.trim().isNotEmpty) return explicit.trim();
    return ConfirmCardBuilder.whenFromText(request.describe('zh'));
  }

  String? get where {
    final Object? explicit = request.raw['where'];
    if (explicit is String && explicit.trim().isNotEmpty) return explicit.trim();
    final Object? folder = request.raw['folderPath'];
    if (folder is String && folder.trim().isNotEmpty) return folder.trim();
    final Object? listId = request.raw['listId'];
    if (listId != null) return '清单 #$listId';
    return null;
  }

  String? get touchesExisting {
    final Object? explicit = request.raw['touchesExisting'];
    if (explicit is String && explicit.trim().isNotEmpty) return explicit.trim();
    final Object? operation = request.raw['operation'];
    if (operation == 'update' || operation == 'delete') return '是，改动了已有内容';
    if (request.raw['before'] is Map) return '是，改动了已有内容';
    return null;
  }
}

/// 审批卡（独立出现，不与执行卡合并）。
class RemoteApprovalCard extends StatelessWidget {
  const RemoteApprovalCard({
    super.key,
    required this.request,
    this.approvalOutcome,
    required this.readOnlyReason,
    required this.onDecide,
  });

  final ApprovalRequest request;
  final Object? approvalOutcome;
  final String? readOnlyReason;
  final Future<void> Function(ApprovalDecision decision) onDecide;

  @override
  Widget build(BuildContext context) {
    return AppCard(
      nesting: AppCardNesting.level1,
      inset: AppCardInset.compact,
      child: RemoteApprovalInlineActions(
        request: request,
        approvalOutcome: approvalOutcome,
        readOnlyReason: readOnlyReason,
        onDecide: (ApprovalDecision d) => unawaited(onDecide(d)),
      ),
    );
  }
}

/// 远端审批卡的四问行：空值整行不渲染，复用确认卡的标签与配色口径。
Widget _remoteQuestionRow(
  PartnerTokenColors tokens,
  String label,
  String value,
) => Padding(
  padding: const EdgeInsets.only(top: AppSpacing.xs),
  child: Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: <Widget>[
      SizedBox(
        width: AppSpacing.lg * 6,
        child: Text(
          label,
          style: TextStyle(
            fontSize: PartnerTypography.caption,
            color: tokens.textTertiary,
          ),
        ),
      ),
      Expanded(
        child: Text(
          value,
          style: TextStyle(
            fontSize: PartnerTypography.caption,
            color: tokens.textSecondary,
          ),
        ),
      ),
    ],
  ),
);

/// 审批卡的技术详情正文：只列电脑端真给到的字段，缺的整行不写。
///
/// 命令与路径已在四问与「是什么」里露过面，这里补的是排查用的调用标识、
/// 原始参数与它属于哪一层审批面，默认折叠，不抢主视野。
String _remoteApprovalTechnicalDetail(ApprovalRequest request) {
  final StringBuffer buffer = StringBuffer();
  buffer.writeln('工具：${request.toolName}');
  final String? callId = request.callId;
  if (callId != null && callId.isNotEmpty) buffer.writeln('调用 ID：$callId');
  final Object? rawReason = request.reason;
  if (rawReason is String && rawReason.trim().isNotEmpty) {
    buffer.writeln('电脑端原始说明：${rawReason.trim()}');
  }
  final Object? arguments = request.raw['arguments'];
  if (arguments is String && arguments.trim().isNotEmpty) {
    buffer.writeln('原始参数：${arguments.trim()}');
  } else if (arguments is Map && arguments.isNotEmpty) {
    buffer.writeln('原始参数：$arguments');
  }
  buffer.write('审批面：电脑端执行审批（与本地写入确认、澄清提问三层分离）');
  return buffer.toString();
}

/// 审批卡技术详情折叠块：默认收起，展开不重新请求、不改变审批结果。
class _RemoteTechnicalDetail extends StatefulWidget {
  const _RemoteTechnicalDetail({required this.text});

  final String text;

  @override
  State<_RemoteTechnicalDetail> createState() => _RemoteTechnicalDetailState();
}

class _RemoteTechnicalDetailState extends State<_RemoteTechnicalDetail> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        MinTouchTarget(
          tooltip: _expanded ? '收起技术详情' : '展开技术详情',
          child: InkWell(
            key: const ValueKey<String>('remote.approval.technical'),
            customBorder: SmoothRectangleBorder(
              borderRadius: BorderRadius.circular(context.shape.radiusSm),
            ),
            onTap: () => setState(() => _expanded = !_expanded),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
              child: Text(
                _expanded ? '收起技术详情' : '技术详情',
                style: TextStyle(
                  fontSize: PartnerTypography.caption,
                  color: tokens.textTertiary,
                ),
              ),
            ),
          ),
        ),
        if (_expanded)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(AppSpacing.sm),
            decoration: smoothDecoration(
              color: tokens.surfaceSunken.withValues(alpha: 0.5),
              radius: context.shape.listItemRadius,
            ),
            child: SelectableText(
              widget.text,
              style: PartnerTypography.monoLabel(
                tokens.textSecondary,
              ).copyWith(fontSize: PartnerTypography.uiMono),
            ),
          ),
      ],
    );
  }
}

/// 审批卡内联动作区块（独立审批卡与工具执行卡内嵌审批共用）。
class RemoteApprovalInlineActions extends StatelessWidget {
  const RemoteApprovalInlineActions({
    super.key,
    required this.request,
    this.approvalOutcome,
    required this.readOnlyReason,
    required this.onDecide,
  });

  final ApprovalRequest request;
  final Object? approvalOutcome;
  final String? readOnlyReason;
  final ValueChanged<ApprovalDecision> onDecide;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final bool readOnly = readOnlyReason != null;
    final _RemoteApprovalFourQuestions four = _RemoteApprovalFourQuestions(
      request,
    );
    final Object? outcome = approvalOutcome;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Row(
          children: <Widget>[
            ExcludeSemantics(
              child: Icon(
                AppIcons.securityAlert,
                size: AppIconSize.xs,
                color: SemanticColors.warningOf(context),
              ),
            ),
            const SizedBox(width: AppSpacing.xs),
            Expanded(
              child: Text(
                '电脑执行审批：${request.toolName}',
                style: PartnerTypography.cardTitle(
                  tokens,
                  size: PartnerTypography.bodyMedium,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: AppSpacing.xs),
        _remoteQuestionRow(tokens, '是什么', four.what),
        if (four.when != null) _remoteQuestionRow(tokens, '什么时候', four.when!),
        if (four.where != null) _remoteQuestionRow(tokens, '在哪', four.where!),
        if (four.touchesExisting != null)
          _remoteQuestionRow(tokens, '是否改动已有', four.touchesExisting!),
        _RemoteTechnicalDetail(text: _remoteApprovalTechnicalDetail(request)),
        if (outcome != null) RemoteApprovalOutcomeLabel(outcome: outcome),
        const SizedBox(height: AppSpacing.sm),
        Row(
          children: <Widget>[
            Expanded(
              child: AppButton(
                label: '拒绝',
                variant: AppButtonVariant.neutral,
                size: AppButtonSize.small,
                width: AppButtonWidth.fill,
                onPressed: readOnly
                    ? null
                    : () => onDecide(ApprovalDecision.reject),
              ),
            ),
            const SizedBox(width: AppSpacing.sm),
            Expanded(
              child: AppButton(
                label: '允许本次',
                variant: AppButtonVariant.primary,
                size: AppButtonSize.small,
                width: AppButtonWidth.fill,
                onPressed: readOnly
                    ? null
                    : () => onDecide(ApprovalDecision.allowOnce),
              ),
            ),
          ],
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
    );
  }
}
