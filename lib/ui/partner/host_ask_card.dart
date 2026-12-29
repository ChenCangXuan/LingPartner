/// 宿主审批 / 提问卡片（契约 `02` §2.5.9、`09`「审批三层永不合并」；证据债 D47）。
///
/// ## 它是什么
///
/// 宿主那边有一步卡住了：要么某个工具要用户批准（第二层「执行审批」），
/// 要么它反过来问用户一件事（第三层「澄清提问」）。这张卡把那条待答请求
/// 摆到对话里，让用户当场答掉。
///
/// ## 它与业务确认卡的区别（**不许合并**）
///
/// `ConfirmCardView` 走的是**业务提案**（第一层）：壳自己冻结了步骤、自己
/// 生成的摘要、点确认才执行。这张卡相反——动作已经在宿主那边停住了，
/// 壳只负责把「要不要放行 / 答案是哪个」送回去。两层的授权范围不同
/// （`09`：业务确认不授予执行权限，反之亦然），所以类型、键、文案全分开，
/// 连卡片定位键都不同（这里按 `eventId`，那里按 `planId`）。
///
/// ## 它不认识 dsh_client
///
/// `lib/ui/**` 不引 `package:dsh_client`。宿主事件在 `lib/remote/host_ask_bridge.dart`
/// 里被翻成 [HostAskCardModel]，本文件只吃那份中立模型。
library;

import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../core/theme/semantic_colors.dart';
import '../../core/theme/smooth_corner.dart';
import '../../devtest/automation_keys.dart';
import '../../widgets/common/app_info_pill.dart';
import '../../widgets/common/rich_markdown/partner_rich_markdown.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

import 'host_ask_inbox_models.dart'
    show
        HostAskCardModel,
        HostAskCardOption,
        HostAskCardPhase,
        HostAskCardQuestion;
import 'host_ask_submission.dart' show HostAskDecision;

export 'host_ask_inbox_models.dart'
    show
        HostAskCardModel,
        HostAskCardOption,
        HostAskCardPhase,
        HostAskCardQuestion;
export 'host_ask_submission.dart'
    show
        HostAskDecision,
        HostAskUiSubmitOutcome,
        HostAskUiSubmitResult,
        sendHostAskAnswer,
        submitHostAskAnswer;

/// 一张宿主待答卡。
///
/// 本卡不提供任何「顺手扩权」的控件（`09`：执行审批不放行业务提案）。
/// 多题澄清卡与多选题在本地暂存作答并在全部选定后一次性回投。
class HostAskCard extends StatefulWidget {
  const HostAskCard({
    super.key,
    required this.model,
    this.onDecide,
    this.onAnswer,
    this.busy = false,
    this.flat = false,
    this.showLayerLabel = true,
  });

  final HostAskCardModel model;

  /// 审批卡的两个动作；`null` 表示只读投影（按钮渲染但禁用）。
  final ValueChanged<HostAskDecision>? onDecide;

  /// 提问卡的选择动作。
  final ValueChanged<HostAskDecision>? onAnswer;

  /// 页面正在回投这一条时锁住动作，避免重复点击和误以为还能改选。
  final bool busy;

  /// 嵌在纸面分组里时不画外层卡片框与内边距。
  final bool flat;

  /// 分组标题已经说明类别时，可收起卡内的重复分类胶囊。
  final bool showLayerLabel;

  @override
  State<HostAskCard> createState() => _HostAskCardState();
}

class _HostAskCardState extends State<HostAskCard> {
  int _currentIndex = 0;
  final Map<String, List<String>> _draftAnswers = <String, List<String>>{};

  @override
  void didUpdateWidget(HostAskCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.model.eventId != widget.model.eventId) {
      _currentIndex = 0;
      _draftAnswers.clear();
      return;
    }
    final int len = widget.model.questions.length;
    if (len == 0) {
      _currentIndex = 0;
    } else if (_currentIndex >= len) {
      _currentIndex = len - 1;
    }
  }

  @override
  Widget build(BuildContext context) {
    final HostAskCardModel model = widget.model;
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final PartnerTokenColors tokens = context.tokenColors;
    final List<HostAskCardQuestion> questions = model.questions;
    final bool steppedQuestions =
        !model.isApproval && model.isPending && questions.length > 1;
    final HostAskCardQuestion? activeQuestion = questions.isEmpty
        ? null
        : questions[_currentIndex.clamp(0, questions.length - 1)];
    final bool summaryIsQuestion = questions.any(
      (HostAskCardQuestion q) => q.question.trim() == model.summary.trim(),
    );
    final bool showSummary =
        model.summary.trim().isNotEmpty && !summaryIsQuestion;
    final bool showHeaderRow = widget.showLayerLabel || steppedQuestions;

    final Widget content = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        if (showHeaderRow) ...<Widget>[
          Row(
            children: <Widget>[
              if (widget.showLayerLabel)
                AppInfoPill(
                  icon: model.isApproval ? AppIcons.error : AppIcons.help,
                  label: model.layerLabel,
                  tone: model.isPending
                      ? (model.isApproval
                            ? AppInfoPillTone.warning
                            : AppInfoPillTone.primary)
                      : AppInfoPillTone.tertiary,
                ),
              if (steppedQuestions) ...<Widget>[
                const Spacer(),
                Text(
                  '第 ${_currentIndex + 1} / ${questions.length} 题',
                  key: ValueKey<String>(
                    '${AutomationKeys.partnerAskCardRoot.value}.step',
                  ),
                  style: PartnerTypography.monoNum(
                    tokens.textSecondary,
                    size: PartnerTypography.caption,
                    weight: FontWeight.w500,
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: AppSpacing.sm),
        ],
        if (showSummary) ...<Widget>[
          partnerRichMarkdownText(
            context,
            model.summary,
            style: widget.flat
                ? PartnerTypography.cardTitle(
                    tokens,
                    size: PartnerTypography.bodyLarge,
                  )
                : TextStyle(
                    fontSize: PartnerTypography.bodyMedium,
                    color: tokens.textPrimary,
                    height: AppSpacing.textLineHeightCompact,
                  ),
          ),
          if (model.toolName != null && model.isApproval) ...<Widget>[
            const SizedBox(height: AppSpacing.xs),
            Text(
              '工具：${model.toolName}',
              style: PartnerTypography.monoLabel(tokens.textSecondary),
            ),
          ],
        ],
        if (!model.isApproval && model.isPending && activeQuestion != null)
          ..._buildQuestionBlock(
            tokens,
            activeQuestion,
            showQuestionText:
                !showSummary ||
                steppedQuestions ||
                activeQuestion.question != model.summary,
          )
        else
          for (final HostAskCardQuestion q in questions)
            ..._buildQuestionBlock(
              tokens,
              q,
              showQuestionText:
                  !showSummary ||
                  (questions.length > 1 && q.question != model.summary),
            ),
        const SizedBox(height: AppSpacing.sm),
        _actions(context, scheme, tokens),
      ],
    );

    if (widget.flat) {
      return KeyedSubtree(
        key: ValueKey<String>(
          '${AutomationKeys.partnerAskCardRoot.value}.${model.eventId}',
        ),
        child: content,
      );
    }

    return Container(
      key: ValueKey<String>(
        '${AutomationKeys.partnerAskCardRoot.value}.${model.eventId}',
      ),
      width: double.infinity,
      margin: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
      padding: const EdgeInsets.all(AppSpacing.md),
      decoration: smoothDecoration(
        color: tokens.surfaceLowest,
        radius: context.shape.listItemRadius,
        borderColor: tokens.dividerLine,
        borderWidth: AppSpacing.dividerWidth,
      ),
      child: content,
    );
  }

  List<Widget> _buildQuestionBlock(
    PartnerTokenColors tokens,
    HostAskCardQuestion q, {
    required bool showQuestionText,
  }) {
    final String header = q.header?.trim() ?? '';
    final bool questionIsSummary =
        q.question.trim() == widget.model.summary.trim();
    return <Widget>[
      const SizedBox(height: AppSpacing.sm),
      if (header.isNotEmpty)
        Text(
          header,
          style: TextStyle(
            fontSize: PartnerTypography.caption,
            color: tokens.textTertiary,
            fontWeight: FontWeight.w500,
            height: AppSpacing.textLineHeightCompact,
          ),
        ),
      if (showQuestionText && q.question.isNotEmpty)
        Padding(
          padding: EdgeInsets.only(
            top: header.isNotEmpty ? AppSpacing.xs : AppSpacing.none,
          ),
          child: Text(
            q.question,
            style: PartnerTypography.cardTitle(
              tokens,
              size: questionIsSummary
                  ? PartnerTypography.bodyLarge
                  : PartnerTypography.bodyMedium,
            ),
          ),
        ),
      if (q.detail != null && q.detail!.trim().isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(top: AppSpacing.xs),
          child: Text(
            q.detail!,
            style: TextStyle(
              fontSize: PartnerTypography.bodySmall,
              color: tokens.textSecondary,
              height: AppSpacing.textLineHeightCompact,
            ),
          ),
        ),
    ];
  }

  Widget _actions(
    BuildContext context,
    ColorScheme scheme,
    PartnerTokenColors tokens,
  ) {
    switch (widget.model.phase) {
      case HostAskCardPhase.answered:
        return _notice(
          icon: AppIcons.checkCircle,
          // `tertiary` 在 `partner_theme_data.dart` 里映射为 success 语义色。
          tone: scheme.tertiary,
          text: widget.model.answeredLabel == null
              ? '已经答过了。'
              : '已经答过了：${widget.model.answeredLabel}',
        );
      case HostAskCardPhase.submitted:
        return _notice(
          icon: AppIcons.hourglass,
          tone: SemanticColors.warningOf(context),
          text: widget.model.answeredLabel == null
              ? '已提交，等待电脑确认。'
              : '已提交：${widget.model.answeredLabel}，等待电脑确认。',
        );
      case HostAskCardPhase.expired:
        return _notice(
          icon: AppIcons.ban,
          tone: SemanticColors.warningOf(context),
          // **不冒充已批准、也不自动重问**：这条请求已经不在宿主那里等了。
          text: '这条已经失效，不用再答了。',
        );
      case HostAskCardPhase.pending:
        if (widget.busy) {
          return _notice(
            icon: AppIcons.hourglass,
            tone: SemanticColors.warningOf(context),
            text: '正在提交，请稍候…',
          );
        }
        return widget.model.isApproval
            ? _approvalButtons(context, tokens)
            : _questionButtons(context, tokens);
    }
  }

  Widget _approvalButtons(BuildContext context, PartnerTokenColors tokens) {
    final OutlinedBorder shape = SmoothRectangleBorder(
      borderRadius: BorderRadius.circular(context.shape.button),
    );
    return Row(
      children: <Widget>[
        FilledButton(
          key: AutomationKeys.partnerAskCardAllowOnce,
          style: FilledButton.styleFrom(shape: shape),
          onPressed: widget.onDecide == null || widget.busy
              ? null
              : () => widget.onDecide!(
                  const HostAskDecision.approval('allowed-once'),
                ),
          child: const Text('允许这一次'),
        ),
        const SizedBox(width: AppSpacing.buttonGap),
        OutlinedButton(
          key: AutomationKeys.partnerAskCardReject,
          style: OutlinedButton.styleFrom(
            shape: shape,
            side: BorderSide(
              color: tokens.dividerLine,
              width: PartnerTheme.borderWidthThin,
            ),
          ),
          onPressed: widget.onDecide == null || widget.busy
              ? null
              : () => widget.onDecide!(
                  const HostAskDecision.approval('rejected'),
                ),
          child: const Text('不允许'),
        ),
      ],
    );
  }

  bool _allSelectableQuestionsAnswered(List<HostAskCardQuestion> questions) {
    bool hasAnySelectable = false;
    for (final HostAskCardQuestion q in questions) {
      if (q.options.isEmpty) continue;
      hasAnySelectable = true;
      final List<String>? picked = _draftAnswers[q.id];
      if (picked == null || picked.isEmpty) return false;
    }
    return hasAnySelectable;
  }

  Map<String, List<String>> _immutableDraftAnswers(
    List<HostAskCardQuestion> questions,
  ) {
    final Map<String, List<String>> out = <String, List<String>>{};
    for (final HostAskCardQuestion q in questions) {
      final List<String>? picked = _draftAnswers[q.id];
      if (picked != null && picked.isNotEmpty) {
        out[q.id] = List<String>.unmodifiable(picked);
      }
    }
    return Map<String, List<String>>.unmodifiable(out);
  }

  void _selectOption(
    HostAskCardQuestion q,
    HostAskCardOption option, {
    required bool multiQuestion,
  }) {
    if (widget.onAnswer == null || widget.busy) return;
    if (!multiQuestion && !q.multiSelect) {
      widget.onAnswer!(
        HostAskDecision.answers(<String, List<String>>{
          q.id: <String>[option.label],
        }),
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
            _currentIndex + 1 < widget.model.questions.length) {
          _currentIndex += 1;
        }
      }
    });
  }

  /// 提问卡的选项与翻页控制。
  ///
  /// 多选题与多题组在卡片内暂存答案，全部选完点「提交回答」一次回投；
  /// 单题单选维持点击即答的快捷节奏。
  Widget _questionButtons(BuildContext context, PartnerTokenColors tokens) {
    final List<HostAskCardQuestion> questions = widget.model.questions;
    final bool multiQuestion = questions.length > 1;
    final HostAskCardQuestion? q = questions.isEmpty
        ? null
        : questions[_currentIndex.clamp(0, questions.length - 1)];

    if (q == null || q.options.isEmpty) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            '这个问题没有给选项，需要你直接回一句。',
            style: TextStyle(
              fontSize: PartnerTypography.bodySmall,
              color: tokens.textSecondary,
            ),
          ),
          if (multiQuestion) ...<Widget>[
            const SizedBox(height: AppSpacing.sm),
            _questionFooterControls(context, tokens, questions),
          ],
        ],
      );
    }

    final List<String> selectedForQ = _draftAnswers[q.id] ?? const <String>[];
    final bool useSelectionHighlight = multiQuestion || q.multiSelect;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Wrap(
          spacing: AppSpacing.sm,
          runSpacing: AppSpacing.xs,
          children: <Widget>[
            for (final HostAskCardOption option in q.options)
              _buildOptionButton(
                context,
                tokens,
                q,
                option,
                selected:
                    useSelectionHighlight &&
                    selectedForQ.contains(option.label),
                multiSelect: q.multiSelect,
                onTap: widget.onAnswer == null || widget.busy
                    ? null
                    : () => _selectOption(
                        q,
                        option,
                        multiQuestion: multiQuestion,
                      ),
              ),
          ],
        ),
        if (useSelectionHighlight) ...<Widget>[
          const SizedBox(height: AppSpacing.sm),
          _questionFooterControls(context, tokens, questions),
        ],
      ],
    );
  }

  Widget _buildOptionButton(
    BuildContext context,
    PartnerTokenColors tokens,
    HostAskCardQuestion q,
    HostAskCardOption option, {
    required bool selected,
    required bool multiSelect,
    required VoidCallback? onTap,
  }) {
    final String text = option.description == null
        ? option.label
        : '${option.label}（${option.description}）';
    return OutlinedButton(
      key: ValueKey<String>(
        '${AutomationKeys.partnerAskCardOptionPrefix}${q.id}.${option.label}',
      ),
      style: OutlinedButton.styleFrom(
        backgroundColor: selected ? tokens.primaryTint1 : tokens.surfaceCard,
        foregroundColor: selected ? tokens.primaryText : tokens.textPrimary,
        side: BorderSide(
          color: selected ? tokens.primary : tokens.dividerLine,
          width: selected
              ? PartnerTheme.borderWidthThin
              : AppSpacing.dividerWidth,
        ),
        shape: SmoothRectangleBorder(
          borderRadius: BorderRadius.circular(context.shape.button),
        ),
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.md,
          vertical: AppSpacing.sm,
        ),
      ),
      onPressed: onTap,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (multiSelect) ...<Widget>[
            Icon(
              selected ? AppIcons.checkSquare : AppIcons.uncheckedSquare,
              size: AppIconSize.sm,
              color: selected ? tokens.primaryText : tokens.textSecondary,
            ),
            const SizedBox(width: AppSpacing.xs),
          ] else if (selected) ...<Widget>[
            Icon(
              AppIcons.check,
              size: AppIconSize.sm,
              color: tokens.primaryText,
            ),
            const SizedBox(width: AppSpacing.xs),
          ],
          Flexible(
            child: Text(
              text,
              style: TextStyle(
                fontSize: PartnerTypography.bodySmall,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _questionFooterControls(
    BuildContext context,
    PartnerTokenColors tokens,
    List<HostAskCardQuestion> questions,
  ) {
    final bool canPrev = _currentIndex > 0;
    final bool canNext = _currentIndex + 1 < questions.length;
    final bool canSubmit =
        widget.onAnswer != null && _allSelectableQuestionsAnswered(questions);
    final OutlinedBorder shape = SmoothRectangleBorder(
      borderRadius: BorderRadius.circular(context.shape.button),
    );

    return Wrap(
      spacing: AppSpacing.buttonGap,
      runSpacing: AppSpacing.xs,
      children: <Widget>[
        if (canPrev)
          OutlinedButton(
            key: ValueKey<String>(
              '${AutomationKeys.partnerAskCardRoot.value}.prev',
            ),
            style: OutlinedButton.styleFrom(
              shape: shape,
              side: BorderSide(
                color: tokens.dividerLine,
                width: AppSpacing.dividerWidth,
              ),
            ),
            onPressed: widget.busy
                ? null
                : () => setState(() => _currentIndex -= 1),
            child: const Text('上一题'),
          ),
        if (canNext)
          OutlinedButton(
            key: ValueKey<String>(
              '${AutomationKeys.partnerAskCardRoot.value}.next',
            ),
            style: OutlinedButton.styleFrom(
              shape: shape,
              side: BorderSide(
                color: tokens.dividerLine,
                width: AppSpacing.dividerWidth,
              ),
            ),
            onPressed: widget.busy
                ? null
                : () => setState(() => _currentIndex += 1),
            child: const Text('下一题'),
          ),
        FilledButton(
          key: ValueKey<String>(
            '${AutomationKeys.partnerAskCardRoot.value}.submit',
          ),
          style: FilledButton.styleFrom(shape: shape),
          onPressed: canSubmit && !widget.busy
              ? () => widget.onAnswer!(
                  HostAskDecision.answers(_immutableDraftAnswers(questions)),
                )
              : null,
          child: const Text('提交回答'),
        ),
      ],
    );
  }

  Widget _notice({
    required IconData icon,
    required Color tone,
    required String text,
  }) => Row(
    children: <Widget>[
      Icon(icon, size: AppIconSize.sm, color: tone),
      const SizedBox(width: AppSpacing.xs),
      Expanded(
        child: Text(
          text,
          style: TextStyle(fontSize: PartnerTypography.bodyMedium, color: tone),
        ),
      ),
    ],
  );
}
