import 'dart:async';

import 'package:flutter/material.dart';

import '../../../../core/extensions/context_extension.dart';
import '../../../../core/theme/app_icon_size.dart';
import '../../../../core/theme/app_icons.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/cockpit_tokens.dart';
import '../../../../core/theme/partner_typography.dart';
import '../../../../widgets/common/app_button.dart';
import '../../../../widgets/common/app_tap_target.dart';
import '../../../../worker/mission_board_aggregator.dart';
import 'cockpit_shared_widgets.dart';
import 'cockpit_status_and_fast_track.dart';

/// 列表只呈现一条结论。点正文进原详情，完整交付、文件预览与指令都用同一份事项。
class CockpitReviewRow extends StatefulWidget {
  const CockpitReviewRow({
    super.key,
    required this.item,
    required this.now,
    required this.busy,
    required this.body,
    required this.endorsement,
    required this.onApprove,
    required this.onDismissError,
    required this.onRetry,
    required this.onSend,
    required this.onOpenDetail,
    required this.onAskPartner,
    required this.onOpenFilePreview,
  });

  final RootMissionItem item;
  final DateTime now;
  final bool busy;
  final String body;
  final String? endorsement;
  final VoidCallback? onApprove, onDismissError, onRetry;
  final Future<bool> Function(String)? onSend;
  final VoidCallback onOpenDetail;
  final VoidCallback onAskPartner;
  final CockpitOpenFilePreviewCallback? onOpenFilePreview;

  @override
  State<CockpitReviewRow> createState() => _CockpitReviewRowState();
}

class _CockpitReviewRowState extends State<CockpitReviewRow> {
  bool _writing = false;
  bool _filesOpen = false;

  @override
  void didUpdateWidget(CockpitReviewRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.item.latestReportSeq != widget.item.latestReportSeq) {
      _filesOpen = false;
    }
  }

  Future<bool> _send(String instruction) async {
    final sent = await widget.onSend?.call(instruction) ?? false;
    if (sent && mounted) setState(() => _writing = false);
    return sent;
  }

  String _excerpt(RootMissionItem item) {
    final body = widget.body;
    if (item.isStoppedUnreported &&
        item.lastReplyExcerpt?.trim().isNotEmpty == true) {
      return body;
    }
    // 有些自开会话直接截取汇报开头作为标题。
    final title = item.title.trim().replaceFirst(RegExp(r'(?:…|\.\.\.)$'), '');
    if (title == body) return '';
    if (!item.isFailed && title.isNotEmpty && body.startsWith(title)) {
      return '';
    }
    return body;
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final ink = context.tokenColors;
    final busy = widget.busy;
    final approveLabel = item.isStoppedUnreported ? '确认完成' : '验收完成';
    final excerpt = _excerpt(item);
    final check = widget.endorsement;
    final files = item.effectivePresentedDeliverables;
    final target = item.canonicalTargetTitle?.trim();
    final (status, tone) = switch (item.objectiveStatus) {
      MissionObjectiveStatus.failed => ('出错', ink.statusError),
      MissionObjectiveStatus.stoppedUnreported => ('已停下', ink.statusWarning),
      MissionObjectiveStatus.awaitingUser => ('等我决定', ink.primaryText),
      MissionObjectiveStatus.running => ('进行中', ink.statusInfo),
      MissionObjectiveStatus.deliveryReady => ('新交付', ink.statusSuccess),
    };
    final source = [
      item.isRemote ? '电脑端' : '手机本机',
      formatCockpitRelativeClock(item.updatedAt, widget.now),
      if (item.childSessionCount > 0) '含 ${item.childSessionCount} 个子任务',
    ].join(' · ');
    final note = TextStyle(
      fontSize: PartnerTypography.caption,
      color: item.isRead ? ink.readBodyColor : ink.textSecondary,
    );

    Widget file(int index) => CockpitDeliverableChip(
      key: ValueKey('mission_review_proof_${item.id}_$index'),
      mission: item,
      proof: files[index],
      siblings: files,
      onPaper: true,
      compact: files.length == 1,
      onOpenFilePreview: widget.onOpenFilePreview,
    );

    return Padding(
      key: ValueKey('mission_review_card_${item.id}'),
      padding: const EdgeInsets.only(top: AppSpacing.md, bottom: AppSpacing.xs),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AppTapTarget(
            key: ValueKey('mission_review_title_${item.id}'),
            borderRadius: BorderRadius.circular(context.shape.listItemRadius),
            onTap: widget.onOpenDetail,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        item.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: PartnerTypography.cardTitle(
                          ink,
                          size: PartnerTypography.titleMedium,
                          color: item.isRead
                              ? ink.readTitleColor
                              : ink.textPrimary,
                        ),
                      ),
                    ),
                    const SizedBox(width: AppSpacing.sm),
                    Icon(
                      AppIcons.chevronRight,
                      size: AppIconSize.sm,
                      color: ink.textSecondary,
                    ),
                  ],
                ),
                if (excerpt.isNotEmpty) ...[
                  const SizedBox(height: AppSpacing.xs),
                  Text(
                    excerpt,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: note.copyWith(fontSize: PartnerTypography.bodySmall),
                  ),
                ],
                if (files.isEmpty) const SizedBox(height: AppSpacing.xs),
                Row(
                  children: [
                    CockpitStatusDot(
                      status: item.objectiveStatus,
                      dimmed: item.isRead,
                      size: CockpitCardTokens.actionStatusDotSize,
                    ),
                    const SizedBox(width: AppSpacing.s1_5),
                    Text(
                      status,
                      style: note.copyWith(
                        color: tone,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    const SizedBox(width: AppSpacing.sm),
                    Expanded(child: Text(source, style: note)),
                    if (files.length == 1)
                      file(0)
                    else if (files.length > 1)
                      Semantics(
                        expanded: _filesOpen,
                        child: AppButton(
                          key: ValueKey('mission_review_files_${item.id}'),
                          variant: AppButtonVariant.neutralText,
                          size: AppButtonSize.small,
                          icon: _filesOpen
                              ? AppIcons.chevronUp
                              : AppIcons.chevronDown,
                          label: '${files.length} 个附件',
                          onPressed: () =>
                              setState(() => _filesOpen = !_filesOpen),
                        ),
                      ),
                  ],
                ),
                if (check != null)
                  Text(
                    check,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: note,
                  ),
                if (item.isHandoffRerouted &&
                    target != null &&
                    target.isNotEmpty &&
                    !_writing)
                  Text(
                    '已自动切至最新续跑会话：$target',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: note,
                  ),
              ],
            ),
          ),
          if (files.length > 1)
            CockpitExpandingSheet(
              expanded: _filesOpen,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [for (var i = 0; i < files.length; i++) file(i)],
              ),
            ),
          CockpitExpandingSheet(
            key: ValueKey('mission_review_fast_track_sheet_${item.id}'),
            expanded: _writing,
            child: CockpitFastTrackInputBar(
              item: item,
              busy: busy,
              autofocus: true,
              onSubmit: _send,
            ),
          ),
          if (!item.isFailed && item.linkedTaskId?.trim().isNotEmpty == true)
            Text('点「$approveLabel」将同时勾销关联待办', style: note),
          OverflowBar(
            alignment: MainAxisAlignment.spaceBetween,
            overflowAlignment: OverflowBarAlignment.end,
            children: [
              Wrap(
                spacing: CockpitCardTokens.actionGap,
                children: [
                  CockpitInlineAction(
                    key: ValueKey(
                      'mission_review_fast_track_toggle_${item.id}',
                    ),
                    surfaceKey: ValueKey(
                      'mission_review_fast_track_toggle_surface_${item.id}',
                    ),
                    icon: AppIcons.message,
                    label: _writing ? '收起指令' : '发指令',
                    selected: _writing,
                    onPressed: busy || widget.onSend == null
                        ? null
                        : () => setState(() => _writing = !_writing),
                  ),
                  CockpitInlineAction(
                    key: ValueKey('mission_review_ask_${item.id}'),
                    surfaceKey: ValueKey(
                      'mission_review_ask_surface_${item.id}',
                    ),
                    icon: AppIcons.aiSpark,
                    label: '问伙伴',
                    onPressed: () => widget.onAskPartner(),
                  ),
                ],
              ),
              if (item.isFailed)
                Wrap(
                  spacing: CockpitCardTokens.actionGap,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    CockpitInlineAction(
                      key: ValueKey('mission_review_dismiss_error_${item.id}'),
                      surfaceKey: ValueKey(
                        'mission_review_dismiss_error_surface_${item.id}',
                      ),
                      icon: AppIcons.eyeOff,
                      label: '已读',
                      onPressed: widget.onDismissError,
                    ),
                    AppButton(
                      key: ValueKey('mission_review_retry_${item.id}'),
                      variant: AppButtonVariant.text,
                      size: AppButtonSize.small,
                      icon: AppIcons.rotateCcw,
                      label: '重试',
                      loading: busy,
                      onPressed: widget.onRetry,
                    ),
                  ],
                )
              else
                AppButton(
                  key: ValueKey('mission_review_approve_${item.id}'),
                  variant: AppButtonVariant.text,
                  size: AppButtonSize.small,
                  icon: AppIcons.check,
                  label: approveLabel,
                  loading: busy,
                  onPressed: widget.onApprove,
                ),
            ],
          ),
        ],
      ),
    );
  }
}
