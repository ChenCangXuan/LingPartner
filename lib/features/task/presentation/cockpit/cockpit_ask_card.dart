/// 掌控驾驶舱「等你拍板」原地审批/提问卡（支持原地放行/拒绝、选答/自填与并发竞态兜底）。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../../../../core/extensions/context_extension.dart';
import '../../../../core/theme/app_icon_size.dart';
import '../../../../core/theme/app_icons.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/partner_theme.dart';
import '../../../../core/theme/partner_token_colors.dart';
import '../../../../core/theme/partner_typography.dart';
import '../../../../core/theme/semantic_colors.dart';
import '../../../../core/theme/smooth_corner.dart';
import '../../../../remote/host_ask_bridge.dart'
    show
        HostAskEntry,
        HostAskKind,
        HostAskOption,
        HostAskQuestion,
        HostAskRequest;
import '../../../../ui/host_ask_inbox_page.dart' show hostAskContextAnchorOf;
import '../../../../ui/partner/partner_context_anchor.dart';
import '../../../../widgets/common/app_button.dart';
import '../../../../widgets/common/app_card.dart';
import '../../../../widgets/common/app_info_pill.dart';
import '../../../../widgets/common/app_input.dart';
import '../../../../widgets/common/app_tap_target.dart';
import '../../../../worker/mission_board_aggregator.dart';
import './cockpit_shared_widgets.dart';
import './cockpit_status_and_fast_track.dart';

/// 第一段：等你拍板卡片（支持原地完成审批放行/拒绝与澄清提问作答，无需强跳页面）。
class CockpitAskCard extends StatefulWidget {
  const CockpitAskCard({
    super.key,
    required this.entry,
    required this.now,
    required this.onAskPartner,
    this.onHandle,
    this.onRespondApproval,
    this.onRespondQuestion,
  });

  final HostAskEntry entry;
  final DateTime now;
  final void Function(PartnerContextAnchor anchor) onAskPartner;
  final VoidCallback? onHandle;
  final Future<void> Function(HostAskEntry entry, String decisionWire)?
  onRespondApproval;
  final Future<void> Function(
    HostAskEntry entry,
    Map<String, List<String>> answers,
  )?
  onRespondQuestion;

  @override
  State<CockpitAskCard> createState() => _CockpitAskCardState();
}

class _CockpitAskCardState extends State<CockpitAskCard> {
  final Map<String, Set<String>> _selectedByQuestion = <String, Set<String>>{};
  final Map<String, TextEditingController> _customControllers =
      <String, TextEditingController>{};
  bool _submitting = false;
  String? _resolvedNotice;
  String? _validationError;

  @override
  void initState() {
    super.initState();
    _syncControllers();
  }

  @override
  void didUpdateWidget(covariant CockpitAskCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.entry.request.eventId != widget.entry.request.eventId) {
      _selectedByQuestion.clear();
      _disposeControllers();
      _syncControllers();
      _resolvedNotice = null;
      _validationError = null;
    } else if (!widget.entry.isPending && _resolvedNotice == null) {
      _resolvedNotice = widget.entry.answeredLabel?.trim().isNotEmpty == true
          ? '已处理：${widget.entry.answeredLabel}'
          : '已在电脑端或别处处理';
    }
  }

  void _syncControllers() {
    for (final HostAskQuestion q in widget.entry.request.questions) {
      _customControllers.putIfAbsent(q.id, TextEditingController.new);
    }
    if (widget.entry.request.kind == HostAskKind.question &&
        widget.entry.request.questions.isEmpty) {
      _customControllers.putIfAbsent('default', TextEditingController.new);
    }
  }

  void _disposeControllers() {
    for (final TextEditingController c in _customControllers.values) {
      c.dispose();
    }
    _customControllers.clear();
  }

  @override
  void dispose() {
    _disposeControllers();
    super.dispose();
  }

  Future<void> _submitApproval(String decisionWire, String label) async {
    if (_submitting || _resolvedNotice != null) return;
    if (!widget.entry.isPending) {
      setState(() => _resolvedNotice = '已在电脑端或别处处理');
      return;
    }
    final Future<void> Function(HostAskEntry, String)? handler =
        widget.onRespondApproval;
    if (handler == null) {
      widget.onHandle?.call();
      return;
    }
    setState(() {
      _submitting = true;
      _validationError = null;
    });
    try {
      await handler(widget.entry, decisionWire);
      if (mounted) {
        setState(() => _resolvedNotice = '已选择：$label');
      }
    } on Object catch (error) {
      if (!mounted) return;
      if (isAskAlreadyHandledError(error)) {
        setState(() => _resolvedNotice = '已在电脑端或别处处理');
      } else {
        setState(() => _validationError = '暂未送达电脑端，请稍后再试');
      }
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  Future<void> _submitQuestion() async {
    if (_submitting || _resolvedNotice != null) return;
    if (!widget.entry.isPending) {
      setState(() => _resolvedNotice = '已在电脑端或别处处理');
      return;
    }
    final List<HostAskQuestion> questions = widget.entry.request.questions;
    final Map<String, List<String>> answers = <String, List<String>>{};
    if (questions.isEmpty) {
      final String custom = (_customControllers['default']?.text ?? '').trim();
      if (custom.isEmpty) {
        setState(() => _validationError = '请先填写你的回复');
        return;
      }
      answers['default'] = <String>[custom];
    } else {
      for (final HostAskQuestion q in questions) {
        final List<String> vals = <String>[
          ...?_selectedByQuestion[q.id],
          if ((_customControllers[q.id]?.text ?? '').trim().isNotEmpty)
            _customControllers[q.id]!.text.trim(),
        ];
        if (vals.isEmpty) {
          setState(() => _validationError = '请先选择选项或输入补充回答');
          return;
        }
        answers[q.id] = vals;
      }
    }

    final Future<void> Function(HostAskEntry, Map<String, List<String>>)?
    handler = widget.onRespondQuestion;
    if (handler == null) {
      widget.onHandle?.call();
      return;
    }
    setState(() {
      _submitting = true;
      _validationError = null;
    });
    try {
      await handler(widget.entry, answers);
      if (mounted) {
        final String brief = answers.values
            .expand((List<String> v) => v)
            .join('、');
        setState(() => _resolvedNotice = '已提交回复：$brief');
      }
    } on Object catch (error) {
      if (!mounted) return;
      if (isAskAlreadyHandledError(error)) {
        setState(() => _resolvedNotice = '已在电脑端或别处处理');
      } else {
        setState(() => _validationError = '回复未能送达电脑端，请稍后再试');
      }
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  void _toggleOption(HostAskQuestion q, String label) {
    if (_submitting || _resolvedNotice != null) return;
    setState(() {
      _validationError = null;
      final Set<String> current = _selectedByQuestion.putIfAbsent(
        q.id,
        () => <String>{},
      );
      if (q.multiSelect) {
        if (!current.remove(label)) current.add(label);
      } else {
        current
          ..clear()
          ..add(label);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final HostAskRequest ask = widget.entry.request;
    final bool isApproval = ask.kind == HostAskKind.approval;
    final String detailText = isApproval
        ? (ask.reason?.trim() ?? '')
        : (ask.questions.isNotEmpty
              ? (ask.questions.first.detail?.trim() ?? '')
              : '');

    return AppCard(
      key: ValueKey<String>('cockpit_ask_card_${ask.eventId}'),
      inset: AppCardInset.none,
      selection: AppCardSelection.paper,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          vertical: AppSpacing.sm,
          horizontal: AppSpacing.xs,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: <Widget>[
                const CockpitStatusDot(
                  status: MissionObjectiveStatus.awaitingUser,
                ),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: Wrap(
                    spacing: AppSpacing.xs,
                    runSpacing: AppSpacing.xs,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: <Widget>[
                      AppInfoPill(
                        label: isApproval ? '执行审批' : '澄清提问',
                        tone: AppInfoPillTone.warning,
                      ),
                      const AppInfoPill(
                        icon: AppIcons.monitor,
                        label: '电脑端',
                        tone: AppInfoPillTone.secondary,
                      ),
                      Text(
                        formatCockpitRelativeClock(ask.receivedAt, widget.now),
                        style: PartnerTypography.monoNum(
                          tokens.textTertiary,
                          size: PartnerTypography.label,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: AppSpacing.xs),
                CockpitAskPartnerAction(
                  key: ValueKey<String>('cockpit_ask_partner_${ask.eventId}'),
                  onTap: () =>
                      widget.onAskPartner(hostAskContextAnchorOf(widget.entry)),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.s1_5),
            Text(
              ask.summary,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: PartnerTypography.cardTitle(
                tokens,
                size: PartnerTypography.bodyLarge,
              ),
            ),
            if (isApproval &&
                ask.toolName != null &&
                ask.toolName!.trim().isNotEmpty &&
                !ask.summary.contains(ask.toolName!.trim())) ...<Widget>[
              const SizedBox(height: AppSpacing.xs),
              Text(
                ask.toolName!.trim(),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: PartnerTypography.monoLabel(tokens.textTertiary),
              ),
            ],
            if (detailText.isNotEmpty) ...<Widget>[
              const SizedBox(height: AppSpacing.xs),
              Text(
                detailText,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: PartnerTypography.bodySmall,
                  color: tokens.textSecondary,
                  height: AppSpacing.textLineHeightCompact,
                ),
              ),
            ],
            const SizedBox(height: AppSpacing.md),
            if (_resolvedNotice != null)
              Row(
                children: <Widget>[
                  Icon(
                    AppIcons.checkCircle,
                    size: AppIconSize.xs,
                    color: SemanticColors.successOf(context),
                  ),
                  const SizedBox(width: AppSpacing.xs),
                  Expanded(
                    child: Text(
                      _resolvedNotice!,
                      key: ValueKey<String>(
                        'cockpit_ask_resolved_${ask.eventId}',
                      ),
                      style: TextStyle(
                        fontSize: PartnerTypography.bodySmall,
                        color: tokens.textSecondary,
                      ),
                    ),
                  ),
                ],
              )
            else if (isApproval)
              Wrap(
                spacing: CockpitCardTokens.actionGap,
                runSpacing: AppSpacing.xs,
                children: <Widget>[
                  AppButton(
                    key: ValueKey<String>(
                      'cockpit_ask_allow_once_${ask.eventId}',
                    ),
                    variant: AppButtonVariant.primary,
                    size: AppButtonSize.small,
                    icon: AppIcons.check,
                    label: '允许一次',
                    loading: _submitting,
                    onPressed: _submitting
                        ? null
                        : () => unawaited(
                            _submitApproval('allowed-once', '允许一次'),
                          ),
                  ),
                  AppButton(
                    key: ValueKey<String>(
                      'cockpit_ask_allow_session_${ask.eventId}',
                    ),
                    variant: AppButtonVariant.secondary,
                    size: AppButtonSize.small,
                    label: '本会话允许',
                    onPressed: _submitting
                        ? null
                        : () => unawaited(
                            _submitApproval('allowed-session', '本会话允许'),
                          ),
                  ),
                  AppButton(
                    key: ValueKey<String>('cockpit_ask_reject_${ask.eventId}'),
                    variant: AppButtonVariant.neutralText,
                    size: AppButtonSize.small,
                    label: '拒绝',
                    onPressed: _submitting
                        ? null
                        : () => unawaited(_submitApproval('rejected', '拒绝')),
                  ),
                ],
              )
            else
              _buildQuestionInlineForm(context, ask),
            if (_validationError != null) ...<Widget>[
              const SizedBox(height: AppSpacing.xs),
              Text(
                _validationError!,
                style: TextStyle(
                  fontSize: PartnerTypography.caption,
                  color: SemanticColors.errorOf(context),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildQuestionInlineForm(BuildContext context, HostAskRequest ask) {
    final PartnerTokenColors tokens = context.tokenColors;
    final List<HostAskQuestion> questions = ask.questions;
    final List<HostAskQuestion> renderList = questions.isEmpty
        ? const <HostAskQuestion>[HostAskQuestion(id: 'default', question: '')]
        : questions;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        for (int idx = 0; idx < renderList.length; idx++) ...<Widget>[
          if (renderList.length > 1 &&
              renderList[idx].question.trim().isNotEmpty) ...<Widget>[
            Text(
              '${idx + 1}. ${renderList[idx].question.trim()}',
              style: TextStyle(
                fontSize: PartnerTypography.bodySmall,
                color: tokens.textPrimary,
                fontWeight: FontWeight.w500,
              ),
            ),
            const SizedBox(height: AppSpacing.xs),
          ],
          if (renderList[idx].options.isNotEmpty) ...<Widget>[
            Wrap(
              spacing: AppSpacing.xs,
              runSpacing: AppSpacing.xs,
              children: <Widget>[
                for (final HostAskOption opt in renderList[idx].options)
                  _QuestionOptionChip(
                    key: ValueKey<String>(
                      'cockpit_ask_opt_${ask.eventId}_${renderList[idx].id}_${opt.label}',
                    ),
                    label: opt.label,
                    selected:
                        _selectedByQuestion[renderList[idx].id]?.contains(
                          opt.label,
                        ) ??
                        false,
                    onTap: () => _toggleOption(renderList[idx], opt.label),
                  ),
              ],
            ),
            const SizedBox(height: AppSpacing.sm),
          ],
          AppInput(
            key: ValueKey<String>(
              'cockpit_ask_custom_${ask.eventId}_${renderList[idx].id}',
            ),
            controller: _customControllers[renderList[idx].id],
            hint: renderList[idx].options.isEmpty
                ? '输入你的回答...'
                : '或输入其他补充说明（可选）',
            minLines: 1,
            maxLines: 3,
            isDense: true,
            onChanged: (_) {
              if (_validationError != null) {
                setState(() => _validationError = null);
              }
            },
          ),
          if (idx < renderList.length - 1)
            const SizedBox(height: AppSpacing.sm),
        ],
        const SizedBox(height: AppSpacing.sm),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: <Widget>[
            AppButton(
              key: ValueKey<String>('cockpit_ask_submit_${ask.eventId}'),
              variant: AppButtonVariant.primary,
              size: AppButtonSize.small,
              icon: AppIcons.send,
              label: '提交回答',
              loading: _submitting,
              onPressed: _submitting
                  ? null
                  : () => unawaited(_submitQuestion()),
            ),
          ],
        ),
      ],
    );
  }
}

class _QuestionOptionChip extends StatelessWidget {
  const _QuestionOptionChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final BorderRadius radius = BorderRadius.circular(context.shape.radiusSm);
    return AppTapTarget(
      borderRadius: radius,
      onTap: onTap,
      child: DecoratedBox(
        decoration: smoothDecoration(
          color: selected ? tokens.primaryTint2 : tokens.surfaceSunken,
          borderRadius: radius,
          borderColor: selected ? tokens.primary : tokens.dividerLine,
          borderWidth: AppSpacing.dividerWidth,
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.sm,
            vertical: AppSpacing.xs,
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: PartnerTypography.caption,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              color: selected ? tokens.primaryText : tokens.textPrimary,
            ),
          ),
        ),
      ),
    );
  }
}
