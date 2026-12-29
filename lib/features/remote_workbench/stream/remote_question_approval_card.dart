/// 远控电脑对话流的澄清提问卡（并汇出执行审批卡模块）。
library;

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../devtest/automation_keys.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_card.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
import 'package:dshpartner/core/theme/smooth_corner.dart';
export 'remote_approval_card.dart';

/// 澄清提问卡（与审批、业务提案三层分离；平面单层 AppCard，无双层套框）。
class RemoteQuestionCard extends StatefulWidget {
  const RemoteQuestionCard({
    super.key,
    required this.request,
    required this.readOnlyReason,
    required this.onAnswer,
    required this.onReject,
  });

  final UserQuestionRequest request;
  final String? readOnlyReason;
  final Future<void> Function(List<QuestionAnswer> answers) onAnswer;
  final Future<void> Function() onReject;

  @override
  State<RemoteQuestionCard> createState() => _RemoteQuestionCardState();
}

class _RemoteQuestionCardState extends State<RemoteQuestionCard> {
  int _currentIndex = 0;
  final Map<String, List<String>> _draftAnswers = <String, List<String>>{};

  @override
  void didUpdateWidget(RemoteQuestionCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.request.eventId != widget.request.eventId) {
      _currentIndex = 0;
      _draftAnswers.clear();
      return;
    }
    final int len = widget.request.questions.length;
    if (len == 0) {
      _currentIndex = 0;
    } else if (_currentIndex >= len) {
      _currentIndex = len - 1;
    }
  }

  bool _allSelectableAnswered(List<UserQuestion> questions) {
    bool hasAny = false;
    for (final UserQuestion q in questions) {
      if (q.options.isEmpty) continue;
      hasAny = true;
      final List<String>? picked = _draftAnswers[q.id];
      if (picked == null || picked.isEmpty) return false;
    }
    return hasAny;
  }

  void _selectOption(
    UserQuestion q,
    QuestionOption option, {
    required bool multiQuestion,
  }) {
    if (widget.readOnlyReason != null) return;
    if (!multiQuestion && !q.multiSelect) {
      unawaited(
        widget.onAnswer(<QuestionAnswer>[
          QuestionAnswer(q.id, selected: <String>[option.label]),
        ]),
      );
      return;
    }
    setState(() {
      if (q.multiSelect) {
        final List<String> next = List<String>.of(
          _draftAnswers[q.id] ?? const <String>[],
        );
        if (next.contains(option.label)) {
          next.remove(option.label);
        } else {
          next.add(option.label);
        }
        if (next.isEmpty) {
          _draftAnswers.remove(q.id);
        } else {
          _draftAnswers[q.id] = next;
        }
      } else {
        _draftAnswers[q.id] = <String>[option.label];
        if (multiQuestion &&
            _currentIndex + 1 < widget.request.questions.length) {
          _currentIndex += 1;
        }
      }
    });
  }

  void _submitDraft() {
    final List<QuestionAnswer> answers = <QuestionAnswer>[
      for (final UserQuestion q in widget.request.questions)
        QuestionAnswer(
          q.id,
          selected: List<String>.unmodifiable(
            _draftAnswers[q.id] ?? const <String>[],
          ),
        ),
    ];
    unawaited(widget.onAnswer(answers));
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final bool readOnly = widget.readOnlyReason != null;
    final List<UserQuestion> questions = widget.request.questions;
    final bool multiQuestion = questions.length > 1;
    final UserQuestion? q = questions.isEmpty
        ? null
        : questions[_currentIndex.clamp(0, questions.length - 1)];
    final bool useMultiFlow = multiQuestion || (q?.multiSelect ?? false);
    final List<String> selectedForQ =
        q == null ? const <String>[] : (_draftAnswers[q.id] ?? const <String>[]);

    return AppCard(
      key: ValueKey<String>(
        '${AutomationKeys.partnerAskCardRoot.value}.${widget.request.eventId}',
      ),
      nesting: AppCardNesting.level1,
      inset: AppCardInset.compact,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            children: <Widget>[
              ExcludeSemantics(
                child: Icon(
                  AppIcons.help,
                  size: AppIconSize.xs,
                  color: tokens.primaryText,
                ),
              ),
              const SizedBox(width: AppSpacing.xs),
              Text(
                '电脑澄清提问',
                style: TextStyle(
                  fontSize: PartnerTypography.caption,
                  color: tokens.textSecondary,
                  fontWeight: FontWeight.w500,
                ),
              ),
              if (multiQuestion) ...<Widget>[
                const Spacer(),
                Text(
                  '第 ${_currentIndex + 1} / ${questions.length} 题',
                  key: ValueKey<String>(
                    '${AutomationKeys.partnerAskCardRoot.value}.step',
                  ),
                  style: PartnerTypography.monoNum(
                    tokens.textTertiary,
                    size: PartnerTypography.label,
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            q?.header ??
                (q != null && q.question.isNotEmpty
                    ? q.question
                    : '电脑端需要你确认以下问题后继续执行'),
            style: PartnerTypography.cardTitle(
              tokens,
              size: PartnerTypography.bodyMedium,
            ),
          ),
          if (q != null &&
              q.header != null &&
              q.question.isNotEmpty &&
              q.question != q.header) ...<Widget>[
            const SizedBox(height: AppSpacing.xs),
            Text(
              q.question,
              style: TextStyle(
                fontSize: PartnerTypography.bodySmall,
                color: tokens.textPrimary,
              ),
            ),
          ],
          if (q?.detail != null && q!.detail!.trim().isNotEmpty) ...<Widget>[
            const SizedBox(height: AppSpacing.xs),
            Text(
              q.detail!,
              style: TextStyle(
                fontSize: PartnerTypography.caption,
                color: tokens.textSecondary,
              ),
            ),
          ],
          const SizedBox(height: AppSpacing.sm),
          if (q == null || q.options.isEmpty)
            Text(
              '这个问题没有给选项，需要你直接回一句。',
              style: TextStyle(
                fontSize: PartnerTypography.bodySmall,
                color: tokens.textSecondary,
              ),
            )
          else
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                for (int i = 0; i < q.options.length; i += 1)
                  Padding(
                    padding: EdgeInsets.only(
                      top: i == 0 ? AppSpacing.none : AppSpacing.xs,
                    ),
                    child: _buildOptionRow(
                      context,
                      tokens,
                      q,
                      q.options[i],
                      selected:
                          useMultiFlow &&
                          selectedForQ.contains(q.options[i].label),
                      multiQuestion: multiQuestion,
                      readOnly: readOnly,
                    ),
                  ),
              ],
            ),
          const SizedBox(height: AppSpacing.sm),
          Row(
            children: <Widget>[
              if (useMultiFlow && _currentIndex > 0)
                AppButton(
                  key: ValueKey<String>(
                    '${AutomationKeys.partnerAskCardRoot.value}.prev',
                  ),
                  label: '上一题',
                  variant: AppButtonVariant.secondary,
                  size: AppButtonSize.small,
                  onPressed: () => setState(() => _currentIndex -= 1),
                ),
              if (useMultiFlow && _currentIndex + 1 < questions.length) ...<Widget>[
                if (_currentIndex > 0) const SizedBox(width: AppSpacing.xs),
                AppButton(
                  key: ValueKey<String>(
                    '${AutomationKeys.partnerAskCardRoot.value}.next',
                  ),
                  label: '下一题',
                  variant: AppButtonVariant.secondary,
                  size: AppButtonSize.small,
                  onPressed: () => setState(() => _currentIndex += 1),
                ),
              ],
              const Spacer(),
              AppButton(
                label: '暂不回答',
                variant: AppButtonVariant.neutralText,
                size: AppButtonSize.small,
                onPressed: readOnly ? null : () => unawaited(widget.onReject()),
              ),
              if (useMultiFlow) ...<Widget>[
                const SizedBox(width: AppSpacing.xs),
                AppButton(
                  key: ValueKey<String>(
                    '${AutomationKeys.partnerAskCardRoot.value}.submit',
                  ),
                  label: '提交回答',
                  variant: AppButtonVariant.primary,
                  size: AppButtonSize.small,
                  onPressed: !readOnly && _allSelectableAnswered(questions)
                      ? _submitDraft
                      : null,
                ),
              ],
            ],
          ),
          if (widget.readOnlyReason != null)
            Padding(
              padding: const EdgeInsets.only(top: AppSpacing.xs),
              child: Text(
                widget.readOnlyReason!,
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

  Widget _buildOptionRow(
    BuildContext context,
    PartnerTokenColors tokens,
    UserQuestion q,
    QuestionOption option, {
    required bool selected,
    required bool multiQuestion,
    required bool readOnly,
  }) {
    final BorderRadius radius = BorderRadius.circular(
      context.shape.listItemRadius,
    );
    final SmoothRectangleBorder optionShape = SmoothRectangleBorder(
      borderRadius: radius,
    );
    return Material(
      color: selected
          ? tokens.primaryTint1
          : tokens.surfaceSunken.withValues(alpha: 0.45),
      shape: optionShape,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: ValueKey<String>(
          '${AutomationKeys.partnerAskCardOptionPrefix}${q.id}.${option.label}',
        ),
        customBorder: optionShape,
        onTap: readOnly
            ? null
            : () => _selectOption(q, option, multiQuestion: multiQuestion),
        child: Container(
          decoration: smoothDecoration(
            borderRadius: radius,
            borderColor: selected ? tokens.primary : tokens.dividerLine,
            borderWidth: selected ? AppSpacing.hairline : AppSpacing.dividerWidth,
          ),
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.md,
            vertical: AppSpacing.s2_5,
          ),
          child: Row(
            children: <Widget>[
              ExcludeSemantics(
                child: Icon(
                  q.multiSelect
                      ? (selected
                            ? AppIcons.checkSquare
                            : AppIcons.uncheckedSquare)
                      : (selected
                            ? AppIcons.checkCircle
                            : AppIcons.uncheckedCircle),
                  size: AppIconSize.xs,
                  color: selected ? tokens.primaryText : tokens.textTertiary,
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      option.label,
                      style: TextStyle(
                        fontSize: PartnerTypography.bodySmall,
                        fontWeight: selected
                            ? FontWeight.w600
                            : FontWeight.w500,
                        color: selected ? tokens.primaryText : tokens.textPrimary,
                      ),
                    ),
                    if (option.description != null &&
                        option.description!.trim().isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: AppSpacing.half),
                        child: Text(
                          option.description!,
                          style: TextStyle(
                            fontSize: PartnerTypography.label,
                            color: tokens.textSecondary,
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
}
