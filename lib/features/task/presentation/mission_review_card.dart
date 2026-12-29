/// 掌控看板「新交付与待处理」区卡片（新交付 / 出错 / 已停下未汇报）。
///
/// 视觉与交互基线（方案 §3.1、§3.2）：
/// - 取消左侧 3dp 彩色竖条，改用四色客观状态点（青蓝实心=新交付/已停下，语义红实心=出错）× 已读弱化；
/// - 待验收先看结论和本轮真实成品，自检、来源与时间随后；出错和停下保留原布局。
/// - 卡片默认态零输入框，底部「发指令」图标钮经 `AnimatedSize` 展开一行紧致输入条直发电脑端；
/// - 指令和快聊用文字标明，验收不再比成果更醒目；
///   出错卡为左侧 36dp 图标钮「我知道了」+ 右侧唯一文字主动作「重试」。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../../../app/runtime/app_runtime_container.dart';
import '../../../app/worker_detail_page.dart';
import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_theme.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../ui/partner/partner_context_anchor.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_card.dart';
import '../../../widgets/common/app_tap_target.dart';
import '../../../widgets/common/proof_preview_sheet.dart';
import '../../../worker/mission_board_aggregator.dart';
import '../../../worker/models/workpad_proof_models.dart';
import 'cockpit/cockpit_review_row.dart';
import 'cockpit/cockpit_shared_widgets.dart' show CockpitInlineAction;
import 'cockpit/cockpit_status_and_fast_track.dart';

/// 掌控看板高质感平面交付/异常/已停下卡片。
class MissionReviewCard extends StatefulWidget {
  const MissionReviewCard({
    super.key,
    required this.item,
    this.onApprove,
    this.onRework,
    this.onRetry,
    this.onDismissError,
    this.onOpenFilePreview,
    this.onOpenDetail,
    this.onAskPartner,
    this.aggregator,
    this.busy = false,
    this.boardTime,
  });

  /// 新交付、出错或已停下的根事项快照。
  final RootMissionItem item;

  /// 确认验收或收起已停下的事项。
  final Future<void> Function(RootMissionItem item)? onApprove;

  /// 提交修改意见或下一步指令；未送达时返回 false 以保留原稿。
  final Future<bool> Function(RootMissionItem item, String instruction)?
  onRework;

  /// 出错卡点击「重试」回调。
  final Future<void> Function(RootMissionItem item)? onRetry;

  /// 出错卡点击「我知道了」回调（推进水位线并下板）。
  final Future<void> Function(RootMissionItem item)? onDismissError;

  /// 点击当轮真实交付物触发应用内直览回调（废除假「复制电脑路径」弹层）。
  final CockpitOpenFilePreviewCallback? onOpenFilePreview;

  /// 点击标题或详情入口的回调；为空时默认进入 `WorkerDetailPage`。
  final VoidCallback? onOpenDetail;

  /// 点击「问伙伴」回调；为空时默认以纯引用锚点唤起应用内快聊。
  final void Function(PartnerContextAnchor anchor)? onAskPartner;

  /// 可选聚合器，用于默认跳转详情页时透传。
  final MissionBoardAggregator? aggregator;

  /// 外部提交中的忙态标记。
  final bool busy;

  /// 看板使用紧凑行。独立阅读沿用展开卡片。
  final DateTime? boardTime;

  /// 兼容旧调用：在统一平面弹层中预览单条非文件类文本凭证。
  static Future<void> showProofPreview(BuildContext context, ProofItem proof) {
    return showProofPreviewSheet(context, proof);
  }

  @override
  State<MissionReviewCard> createState() => _MissionReviewCardState();
}

class _MissionReviewCardState extends State<MissionReviewCard> {
  bool _submitting = false;

  /// 底部「发指令」图标钮按需展开的内联输入条（默认态卡内零 TextField）。
  bool _fastTrackExpanded = false;

  bool get _isBusy => widget.busy || _submitting;

  void _openDetail() {
    if (widget.onOpenDetail != null) {
      widget.onOpenDetail!();
      return;
    }
    final RootMissionItem item = widget.item;
    unawaited(
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => WorkerDetailPage(
            assignmentId: item.assignmentId ?? item.rootSessionId ?? item.id,
            initialMission: item,
            aggregator: widget.aggregator,
            onOpenFilePreview: widget.onOpenFilePreview,
          ),
        ),
      ),
    );
  }

  void _askPartner() {
    final PartnerContextAnchor anchor = widget.item.toContextAnchor();
    if (widget.onAskPartner != null) {
      widget.onAskPartner!(anchor);
      return;
    }
    AppRuntimeContainer.instance.openPartnerWithContext(anchor);
  }

  Future<void> _runGuarded(Future<void> Function()? fn) async {
    if (_isBusy || fn == null) return;
    setState(() => _submitting = true);
    try {
      await fn();
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  Future<bool> _handleFastTrackSubmit(String instruction) async {
    if (_isBusy || widget.onRework == null) return false;
    setState(() => _submitting = true);
    try {
      final bool ok = await widget.onRework!(widget.item, instruction);
      if (ok && mounted) setState(() => _fastTrackExpanded = false);
      return ok;
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  void _toggleFastTrack() {
    setState(() => _fastTrackExpanded = !_fastTrackExpanded);
  }

  String? _buildEndorsementCaption(List<ProofItem> engineering) {
    for (final ProofItem p in engineering) {
      if (p.kind == ProofKind.gate) {
        return '已自检 · ${p.label} · ${p.value}';
      }
    }
    for (final ProofItem p in engineering) {
      if (p.kind == ProofKind.commit) {
        return '已留痕 · ${p.label} · ${p.value}';
      }
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final RootMissionItem item = widget.item;
    final bool isFailed = item.isFailed;
    final bool isStopped = item.isStoppedUnreported;
    final bool deliveryFirst =
        item.isPendingReview &&
        item.objectiveStatus == MissionObjectiveStatus.deliveryReady &&
        item.stopState != 'requested';
    final List<ProofItem> deliverables = item.effectivePresentedDeliverables;
    final String? endorsement = _buildEndorsementCaption(
      item.effectiveEngineeringProofs,
    );
    final String bodyText =
        isStopped && (item.lastReplyExcerpt?.trim().isNotEmpty ?? false)
        ? item.lastReplyExcerpt!.trim()
        : (item.summary.trim().isNotEmpty
              ? item.summary.trim()
              : (item.workpad.hasMeaningfulObjective
                    ? item.workpad.objective.trim()
                    : ''));
    if (widget.boardTime case final now?) {
      VoidCallback? action(Future<void> Function(RootMissionItem)? run) =>
          run == null || _isBusy
          ? null
          : () => unawaited(_runGuarded(() => run(item)));
      return CockpitReviewRow(
        item: item,
        now: now,
        busy: _isBusy,
        body: bodyText,
        endorsement: endorsement,
        onOpenDetail: _openDetail,
        onAskPartner: _askPartner,
        onOpenFilePreview: widget.onOpenFilePreview,
        onApprove: action(widget.onApprove),
        onRetry: action(widget.onRetry),
        onDismissError: action(widget.onDismissError),
        onSend: widget.onRework == null ? null : _handleFastTrackSubmit,
      );
    }
    final bool hasLinkedTask =
        item.linkedTaskId != null && item.linkedTaskId!.trim().isNotEmpty;

    final approveLabel = isStopped ? '确认完成' : '验收完成';
    final String statusLabel = isFailed ? '出错' : (isStopped ? '已停下' : '新交付');
    final String? reroutedTarget = item.isHandoffRerouted
        ? item.canonicalTargetTitle?.trim()
        : null;
    final String metaText = <String>[
      item.isRemote ? '电脑端' : '手机本机',
      statusLabel,
      if (item.childSessionCount > 0) '含 ${item.childSessionCount} 个子任务',
      // 换壳续跑提示并入同一行元信息，不再单独占一行
      if (reroutedTarget != null && reroutedTarget.isNotEmpty)
        '已自动切至最新续跑会话：$reroutedTarget',
      _formatShortClock(item.updatedAt),
    ].join(' · ');

    final metaLine = CockpitCardMetaLine(
      status: item.objectiveStatus,
      dimmed: item.isRead,
      text: metaText,
    );
    final endorsementLine = <Widget>[
      if (endorsement != null) ...<Widget>[
        if (!deliveryFirst || deliverables.isEmpty)
          const SizedBox(height: AppSpacing.xs),
        Text(
          endorsement,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: PartnerTypography.monoNum(
            tokens.textTertiary,
            size: PartnerTypography.label,
          ),
        ),
      ],
    ];
    final deliverableRow = <Widget>[
      if (deliverables.isNotEmpty) ...<Widget>[
        if (!deliveryFirst) const SizedBox(height: AppSpacing.sm),
        Wrap(
          spacing: AppSpacing.s1_5,
          runSpacing: AppSpacing.s1_5,
          children: <Widget>[
            for (int i = 0; i < deliverables.length; i++)
              CockpitDeliverableChip(
                key: ValueKey<String>('mission_review_proof_${item.id}_$i'),
                mission: item,
                proof: deliverables[i],
                siblings: deliverables,
                onPaper: deliveryFirst,
                onOpenFilePreview: widget.onOpenFilePreview,
              ),
          ],
        ),
      ],
    ];

    final Widget content = Padding(
      padding: deliveryFirst
          ? const EdgeInsets.only(
              left: CockpitCardTokens.cardPadH,
              right: CockpitCardTokens.cardPadH,
              top: AppSpacing.sm,
            )
          : const EdgeInsets.symmetric(
              horizontal: AppSpacing.xs,
              vertical: AppSpacing.sm,
            ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (!deliveryFirst) ...[
            metaLine,
            const SizedBox(height: AppSpacing.s1_5),
          ],

          // 标题保持原详情入口。
          AppTapTarget(
            key: ValueKey<String>('mission_review_title_${item.id}'),
            borderRadius: BorderRadius.circular(context.shape.listItemRadius),
            onTap: _openDetail,
            child: Padding(
              padding: deliveryFirst
                  ? EdgeInsets.zero
                  : const EdgeInsets.symmetric(vertical: AppSpacing.half),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: <Widget>[
                  Expanded(
                    child: Text(
                      item.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: PartnerTypography.cardTitle(
                        tokens,
                        size: deliveryFirst
                            ? PartnerTypography.titleLarge
                            : PartnerTypography.titleMedium,
                        color: item.isRead
                            ? tokens.readTitleColor
                            : tokens.textPrimary,
                      ),
                    ),
                  ),
                  const SizedBox(width: AppSpacing.xs),
                  Icon(
                    AppIcons.chevronRight,
                    size: AppIconSize.sm,
                    color: tokens.textTertiary,
                  ),
                ],
              ),
            ),
          ),

          // 原结论或停下摘录保持不变。
          if (isStopped && bodyText.isNotEmpty) ...<Widget>[
            const SizedBox(height: AppSpacing.xs),
            Text(
              '电脑端停下前最后回复',
              style: TextStyle(
                fontSize: PartnerTypography.label,
                color: tokens.textTertiary,
              ),
            ),
          ],
          if (bodyText.isNotEmpty) ...<Widget>[
            const SizedBox(height: AppSpacing.xs),
            Text(
              bodyText,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: PartnerTypography.bodySmall,
                color: item.isRead
                    ? tokens.readBodyColor
                    : tokens.textSecondary,
                height: AppSpacing.textLineHeightCompact,
              ),
            ),
          ],

          if (deliveryFirst) ...[
            ...deliverableRow,
            ...endorsementLine,
            const SizedBox(height: AppSpacing.xs),
            metaLine,
          ] else ...[
            ...endorsementLine,
            ...deliverableRow,
          ],

          const SizedBox(height: AppSpacing.xs),
          Divider(
            height: AppSpacing.hairline,
            thickness: AppSpacing.dividerWidth,
            color: tokens.dividerSubtle,
          ),
          const SizedBox(height: AppSpacing.xs),

          // 4. 按需展开的一行紧致输入条（默认态卡内零 TextField，发送成功即自动收起）
          CockpitExpandingSheet(
            key: ValueKey<String>('mission_review_fast_track_sheet_${item.id}'),
            expanded: _fastTrackExpanded && widget.onRework != null,
            child: Padding(
              padding: const EdgeInsets.only(bottom: AppSpacing.xs),
              child: CockpitFastTrackInputBar(
                item: item,
                busy: _isBusy,
                autofocus: true,
                onSubmit: _handleFastTrackSubmit,
              ),
            ),
          ),

          if (hasLinkedTask && !isFailed)
            Text(
              '点「$approveLabel」将同时勾销关联待办',
              style: TextStyle(
                fontSize: PartnerTypography.caption,
                color: tokens.textSecondary,
              ),
            ),
          // 允许大字下动作组与主操作自然分行，保持每个图标的触控范围。
          OverflowBar(
            alignment: MainAxisAlignment.spaceBetween,
            overflowAlignment: OverflowBarAlignment.end,
            overflowSpacing: AppSpacing.xs,
            children: [
              Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (widget.onRework != null) ...<Widget>[
                    CockpitInlineAction(
                      key: ValueKey<String>(
                        'mission_review_fast_track_toggle_${item.id}',
                      ),
                      surfaceKey: ValueKey<String>(
                        'mission_review_fast_track_toggle_surface_${item.id}',
                      ),
                      icon: AppIcons.message,
                      label: _fastTrackExpanded ? '收起指令' : '发指令',
                      selected: _fastTrackExpanded,
                      onPressed: _isBusy ? null : _toggleFastTrack,
                    ),
                    const SizedBox(width: CockpitCardTokens.actionGap),
                  ],
                  CockpitInlineAction(
                    key: ValueKey<String>('mission_review_ask_${item.id}'),
                    surfaceKey: ValueKey<String>(
                      'mission_review_ask_surface_${item.id}',
                    ),
                    icon: AppIcons.aiSpark,
                    label: '问伙伴',
                    onPressed: _askPartner,
                  ),
                ],
              ),
              if (isFailed)
                Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    // 出错卡：「我知道了」降级为左侧 36dp 图标钮，右侧只留唯一文字主动作「重试」。
                    CockpitIconActionButton(
                      key: ValueKey<String>(
                        'mission_review_dismiss_error_${item.id}',
                      ),
                      surfaceKey: ValueKey<String>(
                        'mission_review_dismiss_error_surface_${item.id}',
                      ),
                      icon: AppIcons.check,
                      semanticLabel: '我知道了',
                      onPressed: _isBusy
                          ? null
                          : () => unawaited(
                              _runGuarded(
                                widget.onDismissError == null
                                    ? null
                                    : () => widget.onDismissError!(item),
                              ),
                            ),
                    ),
                    const SizedBox(width: CockpitCardTokens.actionGap),
                    AppButton(
                      key: ValueKey<String>('mission_review_retry_${item.id}'),
                      variant: AppButtonVariant.primary,
                      size: AppButtonSize.small,
                      icon: AppIcons.rotateCcw,
                      label: '重试',
                      loading: _isBusy,
                      onPressed: _isBusy
                          ? null
                          : () => unawaited(
                              _runGuarded(
                                widget.onRetry == null
                                    ? null
                                    : () => widget.onRetry!(item),
                              ),
                            ),
                    ),
                  ],
                )
              else
                AppButton(
                  key: ValueKey<String>('mission_review_approve_${item.id}'),
                  variant: AppButtonVariant.text,
                  size: AppButtonSize.small,
                  icon: AppIcons.check,
                  label: approveLabel,
                  loading: _isBusy,
                  onPressed: _isBusy
                      ? null
                      : () => unawaited(
                          _runGuarded(
                            widget.onApprove == null
                                ? null
                                : () => widget.onApprove!(item),
                          ),
                        ),
                ),
            ],
          ),
        ],
      ),
    );

    return AppCard(
      key: ValueKey<String>('mission_review_card_${item.id}'),
      inset: AppCardInset.none,
      selection: deliveryFirst ? AppCardSelection.bare : AppCardSelection.paper,
      // 已读不整卡降透明度：文字只降一档配色，主动作保持主色可点。
      child: content,
    );
  }
}

String _formatShortClock(DateTime dt) {
  final DateTime local = dt.toLocal();
  final DateTime now = DateTime.now();
  final Duration diff = now.difference(local);
  if (diff.inSeconds >= 0 && diff.inMinutes < 1) {
    return '刚刚';
  }
  if (diff.inMinutes >= 1 && diff.inHours < 1) {
    return '${diff.inMinutes} 分钟前';
  }
  final String hh = local.hour.toString().padLeft(2, '0');
  final String mm = local.minute.toString().padLeft(2, '0');
  if (local.year == now.year &&
      local.month == now.month &&
      local.day == now.day) {
    return '$hh:$mm';
  }
  return '${local.month}/${local.day} $hh:$mm';
}
