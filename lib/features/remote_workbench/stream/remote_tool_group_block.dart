/// 远控电脑对话流的工具分组折叠块与单个工具执行卡片。
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../core/theme/semantic_colors.dart';
import '../../../core/theme/smooth_corner.dart';
import '../../../widgets/common/app_card.dart';
import '../../../widgets/common/min_touch_target.dart';
import '../remote_tool_fold_card.dart';
import '../models/remote_diff_models.dart';
import '../models/remote_file_preview_request.dart';
import '../models/remote_turn_artifacts.dart'
    show remoteArtifactBaseName, remoteArtifactMimeOf;
import 'remote_approval_card.dart';
import 'remote_stream_row_builder.dart';
import 'remote_tool_detail_blocks.dart';
import 'remote_tool_images.dart';

String formatRemoteToolElapsed(Duration d) {
  if (d.inSeconds < 1) return '${d.inMilliseconds}ms';
  if (d.inSeconds < 60) return '${d.inSeconds}s';
  return '${d.inMinutes}m${d.inSeconds % 60}s';
}

/// 连续多步无审批工具调用的左侧导轨聚合流：
/// - 顶部一行极简总览头（步数 + 总耗时 + 折叠态右侧迷你缩略图条 `RemoteToolImageStrip` + 一键展开/收起）；
/// - 超过 3 步且均已结束的历史组默认收拢，不展开即可直接点右侧小图全屏左右滑看；
/// - 含待决审批的工具永不入组，始终独立展开。
class RemoteToolGroupBlock extends StatefulWidget {
  const RemoteToolGroupBlock({
    super.key,
    required this.entries,
    required this.onOpenDetail,
    this.sessionId = '',
    this.hostId = '',
    this.transcript,
    this.imageLoader,
    this.onOpenFilePreview,
    this.onExpandTruncatedTool,
    this.onQuote,
  });

  final List<RemoteToolStepEntry> entries;
  final void Function(TraceSpan span) onOpenDetail;
  final String sessionId;
  final String hostId;
  final ChatTranscript? transcript;
  final Future<Uint8List?> Function(ImageAttachment image)? imageLoader;
  final RemoteOpenFilePreview? onOpenFilePreview;
  final Future<bool> Function(int seq)? onExpandTruncatedTool;
  final ValueChanged<String>? onQuote;

  static const int _autoCollapseThreshold = 3;

  @override
  State<RemoteToolGroupBlock> createState() => _RemoteToolGroupBlockState();
}

class _RemoteToolGroupBlockState extends State<RemoteToolGroupBlock> {
  late bool _expanded;
  bool _restored = false;

  bool get _anyRunning => widget.entries.any(
    (RemoteToolStepEntry e) =>
        e.item.status == ToolStatus.streaming ||
        e.item.status == ToolStatus.running,
  );

  bool get _anyFailed => widget.entries.any(
    (RemoteToolStepEntry e) =>
        e.item.status == ToolStatus.failed ||
        e.item.status == ToolStatus.denied,
  );

  String get _stableId => toolGroupStableCallId(widget.entries);

  String get _storageKey => 'remote_tool_group:$_stableId';

  @override
  void initState() {
    super.initState();
    _expanded =
        _anyRunning ||
        widget.entries.length <= RemoteToolGroupBlock._autoCollapseThreshold;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_restored) return;
    _restored = true;
    final Object? stored = PageStorage.maybeOf(context)?.readState(
      context,
      identifier: _storageKey,
    );
    if (stored is bool) {
      _expanded = stored;
    }
  }

  void _toggle() {
    final bool next = !_expanded;
    setState(() => _expanded = next);
    PageStorage.maybeOf(context)?.writeState(
      context,
      next,
      identifier: _storageKey,
    );
  }

  Duration? _totalDuration() {
    int totalMs = 0;
    bool hasAny = false;
    for (final RemoteToolStepEntry e in widget.entries) {
      final Duration? d = e.span?.duration;
      if (d != null) {
        totalMs += d.inMilliseconds;
        hasAny = true;
      }
    }
    if (!hasAny) return null;
    return Duration(milliseconds: totalMs);
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final bool running = _anyRunning;
    final bool failed = _anyFailed;
    final Duration? totalDuration = running ? null : _totalDuration();
    final Color statusColor = running
        ? tokens.primary
        : failed
        ? SemanticColors.errorOf(context)
        : SemanticColors.successOf(context);
    // 失败在折叠态也必须看得见：不能只靠一个绿点冒充「都好了」。
    final int failedCount = widget.entries
        .where(
          (RemoteToolStepEntry e) =>
              e.item.status == ToolStatus.failed ||
              e.item.status == ToolStatus.denied,
        )
        .length;
    final String summaryTitle = running
        ? '正在执行 ${widget.entries.length} 步'
        : failed
        ? '执行 ${widget.entries.length} 步，$failedCount 步没成功'
        : '已执行 ${widget.entries.length} 步';
    final List<RemoteToolImageRef> collapsedImages = _expanded
        ? const <RemoteToolImageRef>[]
        : collectRemoteToolImageRefs(
            widget.entries.map((RemoteToolStepEntry e) => e.item),
            cwd: widget.transcript?.header?.cwd,
          );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Material(
          color: SemanticColors.transparent,
          child: SizedBox(
            height: RemoteToolFoldCard.foldRowHeight,
            child: Row(
              children: <Widget>[
                Expanded(
                  child: MinTouchTarget(
                    tooltip: _expanded ? '收起工具步骤' : '展开工具步骤',
                    centerAlign: false,
                    child: InkWell(
                      key: ValueKey<String>('remote.tool.group.$_stableId'),
                      onTap: _toggle,
                      customBorder: SmoothRectangleBorder(
                        borderRadius: BorderRadius.circular(
                          context.shape.radiusSm,
                        ),
                      ),
                      child: SizedBox(
                        height: RemoteToolFoldCard.foldRowHeight,
                        child: Row(
                          children: <Widget>[
                            ExcludeSemantics(
                              child: Container(
                                width: AppSpacing.s1_5,
                                height: AppSpacing.s1_5,
                                margin: const EdgeInsets.symmetric(
                                  horizontal: AppSpacing.xs,
                                ),
                                decoration: BoxDecoration(
                                  color: statusColor,
                                  shape: BoxShape.circle,
                                ),
                              ),
                            ),
                            const SizedBox(width: AppSpacing.xs),
                            Text(
                              summaryTitle,
                              style: TextStyle(
                                fontSize: PartnerTypography.caption,
                                fontWeight: FontWeight.w600,
                                color: tokens.textSecondary,
                              ),
                            ),
                            if (totalDuration != null) ...<Widget>[
                              const SizedBox(width: AppSpacing.xs),
                              Text(
                                '· ${formatRemoteToolElapsed(totalDuration)}',
                                style: PartnerTypography.monoNum(
                                  tokens.textTertiary,
                                  size: PartnerTypography.label,
                                  weight: FontWeight.w400,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                if (collapsedImages.isNotEmpty) ...<Widget>[
                  RemoteToolImageStrip(
                    sessionId: widget.sessionId,
                    hostId: widget.hostId,
                    images: collapsedImages,
                    imageLoader: widget.imageLoader,
                    onOpenFilePreview: widget.onOpenFilePreview,
                  ),
                  const SizedBox(width: AppSpacing.sm),
                ],
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _toggle,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        _expanded ? '收起' : '展开',
                        style: TextStyle(
                          fontSize: PartnerTypography.label,
                          color: tokens.textTertiary,
                        ),
                      ),
                      const SizedBox(width: AppSpacing.half),
                      ExcludeSemantics(
                        child: Icon(
                          _expanded
                              ? AppIcons.chevronUp
                              : AppIcons.chevronDown,
                          size: AppIconSize.xxs,
                          color: tokens.textTertiary,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
        if (_expanded)
          Padding(
            padding: const EdgeInsets.only(
              left: AppSpacing.s1_5,
              top: AppSpacing.half,
            ),
            child: DecoratedBox(
              decoration: BoxDecoration(
                border: Border(
                  left: BorderSide(
                    color: tokens.dividerLine,
                    width: AppSpacing.quarter,
                  ),
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.only(left: AppSpacing.md),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    for (int idx = 0; idx < widget.entries.length; idx += 1)
                      Padding(
                        padding: EdgeInsets.only(
                          top: idx == 0 ? AppSpacing.none : AppSpacing.half,
                        ),
                        child: RemoteToolExecutionCard(
                          sessionId: widget.sessionId,
                          hostId: widget.hostId,
                          cwd: widget.transcript?.header?.cwd,
                          item: widget.entries[idx].item,
                          span: widget.entries[idx].span,
                          readOnlyReason: null,
                          onOpenDetail: widget.entries[idx].span == null
                              ? null
                              : () => widget.onOpenDetail(
                                  widget.entries[idx].span!,
                                ),
                          onDecideApproval: null,
                          imageLoader: widget.imageLoader,
                          onOpenFilePreview: widget.onOpenFilePreview,
                          truncationInfo: widget.transcript == null
                              ? null
                              : extractToolTruncationInfo(
                                  widget.transcript!,
                                  widget.entries[idx].item,
                                ),
                          onExpandTruncatedTool: widget.onExpandTruncatedTool,
                          onQuote: widget.onQuote,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// 工具执行行：单层平面导轨，头部挂文件一键「预览」，`read_image` 行下内联原比例缩略图。
class RemoteToolExecutionCard extends StatelessWidget {
  const RemoteToolExecutionCard({
    super.key,
    required this.item,
    required this.span,
    required this.readOnlyReason,
    required this.onOpenDetail,
    required this.onDecideApproval,
    this.sessionId = '',
    this.hostId = '',
    this.cwd,
    this.imageLoader,
    this.onOpenFilePreview,
    this.truncationInfo,
    this.onExpandTruncatedTool,
    this.onQuote,
  });

  final ToolChatItem item;
  final TraceSpan? span;
  final String? readOnlyReason;
  final VoidCallback? onOpenDetail;
  final Future<void> Function(ApprovalDecision decision)? onDecideApproval;
  final String sessionId;
  final String hostId;
  final String? cwd;
  final Future<Uint8List?> Function(ImageAttachment image)? imageLoader;
  final RemoteOpenFilePreview? onOpenFilePreview;
  final RemoteTruncationInfo? truncationInfo;
  final Future<bool> Function(int seq)? onExpandTruncatedTool;
  final ValueChanged<String>? onQuote;

  static const int _summaryMaxChars = 60;

  String _summary(String resultText) {
    final String trimmed = resultText.trim();
    if (trimmed.isNotEmpty) {
      final int newline = trimmed.indexOf('\n');
      if (newline < 0) return trimmed;
      return trimmed.substring(0, newline).trim();
    }
    final String args = item.arguments.trim();
    if (args.isEmpty) return '';
    if (args.length <= _summaryMaxChars) return args;
    return '${args.substring(0, _summaryMaxChars)}…';
  }

  String? _statusLabel(ToolStatus status, {required bool hasDuration}) {
    return switch (status) {
      ToolStatus.streaming => '准备中',
      ToolStatus.running => '执行中',
      ToolStatus.awaitingApproval => '等待批准',
      ToolStatus.succeeded => hasDuration ? null : '已完成',
      ToolStatus.failed => '执行失败',
      ToolStatus.denied => '已拒绝',
      ToolStatus.cancelled => '已取消',
    };
  }

  Color _statusColor(
    BuildContext context,
    PartnerTokenColors tokens,
    ToolStatus status,
  ) {
    return switch (status) {
      ToolStatus.succeeded => SemanticColors.successOf(context),
      ToolStatus.failed || ToolStatus.denied => SemanticColors.errorOf(context),
      ToolStatus.awaitingApproval ||
      ToolStatus.cancelled => SemanticColors.warningOf(context),
      ToolStatus.streaming || ToolStatus.running => tokens.primaryText,
    };
  }

  void _openPreview(BuildContext context, String filePath) {
    final RemoteOpenFilePreview? opener =
        onOpenFilePreview ?? RemoteFilePreviewBridge.defaultOpener;
    if (opener == null) return;
    unawaited(
      opener(
        context,
        RemoteFilePreviewRequest(
          sessionId: sessionId,
          hostId: hostId,
          path: filePath,
          displayName: remoteArtifactBaseName(filePath),
          label: remoteArtifactBaseName(filePath),
          mimeType: remoteArtifactMimeOf(filePath),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final ToolChatItem item = this.item;
    final List<RemoteDiffBlock> diffs = extractRemoteDiffs(
      item.meta,
      item.resultText,
    );
    final String resultText = item.resultText;
    final Color statusColor = _statusColor(context, tokens, item.status);
    final Duration? duration = span?.duration;
    final RemoteOpenFilePreview? effectiveOpener =
        onOpenFilePreview ?? RemoteFilePreviewBridge.defaultOpener;
    final String? targetPath = extractRemoteToolTargetPath(
      arguments: item.arguments,
      meta: item.meta,
      resultText: resultText,
      cwd: cwd,
    );
    final List<RemoteToolImageRef> inlineImages = isRemoteReadImageTool(item)
        ? collectRemoteToolImageRefs(<ToolChatItem>[item], cwd: cwd)
        : const <RemoteToolImageRef>[];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        RemoteToolFoldCard(
          storageKey: 'remote_fold_tool:${item.callId}',
          title: item.name,
          icon: diffs.isNotEmpty ? AppIcons.fileDiff : AppIcons.toolbox,
          iconColor: statusColor,
          summary: _summary(resultText),
          statusLabel: _statusLabel(item.status, hasDuration: duration != null),
          statusColor: statusColor,
          elapsed: duration == null ? null : formatRemoteToolElapsed(duration),
          onOpenDetail: onOpenDetail,
          onPreviewFile: targetPath != null && effectiveOpener != null
              ? () => _openPreview(context, targetPath)
              : null,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              for (final RemoteDiffBlock diff in diffs) ...<Widget>[
                RemoteDiffPreviewBlock(
                  diff: diff,
                  onPreviewFile: effectiveOpener == null
                      ? null
                      : (String path) => _openPreview(context, path),
                ),
                const SizedBox(height: AppSpacing.sm),
              ],
              if (resultText.isNotEmpty) ...<Widget>[
                RemoteToolResultBlock(
                  text: resultText,
                  onQuote: onQuote,
                  workbenchRoute: ModalRoute.of(context),
                ),
                const SizedBox(height: AppSpacing.sm),
              ],
              if (truncationInfo != null &&
                  onExpandTruncatedTool != null) ...<Widget>[
                Align(
                  alignment: Alignment.centerLeft,
                  child: RemoteToolExpandButton(
                    key: ValueKey<String>('remote.tool.expand.${item.callId}'),
                    info: truncationInfo!,
                    onExpand: onExpandTruncatedTool!,
                  ),
                ),
                const SizedBox(height: AppSpacing.sm),
              ],
              if (item.arguments.trim().isNotEmpty) ...<Widget>[
                RemoteToolArgumentsBlock(arguments: item.arguments),
                const SizedBox(height: AppSpacing.sm),
              ],
              if (item.failure != null)
                RemoteToolFailureLine(
                  raw: item.failure!.reason ?? item.failure!.code,
                ),
            ],
          ),
        ),
        if (inlineImages.isNotEmpty)
          RemoteInlineToolImage(
            sessionId: sessionId,
            hostId: hostId,
            images: inlineImages,
            imageLoader: imageLoader,
            onOpenFilePreview: effectiveOpener,
          ),
        if (item.pendingApproval != null && onDecideApproval != null) ...<Widget>[
          const SizedBox(height: AppSpacing.sm),
          AppCard(
            nesting: AppCardNesting.level1,
            inset: AppCardInset.compact,
            child: RemoteApprovalInlineActions(
              request: item.pendingApproval!,
              approvalOutcome: item.approvalOutcome,
              readOnlyReason: readOnlyReason,
              onDecide: (ApprovalDecision d) => unawaited(onDecideApproval!(d)),
            ),
          ),
        ],
      ],
    );
  }
}
