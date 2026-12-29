/// 入口 #1：轮次下方产物直览卡（替代旧底部死路径列表与「复制 Windows 路径」假弹窗）。
///
/// 优先渲染显式 `deliverables/presented`，未调 `present` 时渲染自动派生交付文件；
/// 点击任意文件行直接走共享 [RemoteOpenFilePreview] 回调打开应用内直览。
library;

import 'dart:async';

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
import '../models/remote_file_preview_request.dart';
import '../models/remote_turn_artifacts.dart';

/// 轮次下方产物直览卡。
class RemoteArtifactCard extends StatefulWidget {
  const RemoteArtifactCard({
    super.key,
    required this.sessionId,
    required this.group,
    this.hostId = '',
    this.onOpenFilePreview,
  });

  /// 收起时默认最多列出的文件数。
  static const int maxCollapsedFiles = 4;

  final String sessionId;
  final String hostId;
  final RemoteTurnArtifactsGroup group;
  final RemoteOpenFilePreview? onOpenFilePreview;

  @override
  State<RemoteArtifactCard> createState() => _RemoteArtifactCardState();
}

class _RemoteArtifactCardState extends State<RemoteArtifactCard> {
  bool _expanded = false;

  void _openFile(BuildContext context, RemoteTurnArtifact file) {
    final RemoteOpenFilePreview? opener =
        widget.onOpenFilePreview ?? RemoteFilePreviewBridge.defaultOpener;
    if (opener == null) return;
    unawaited(
      opener(
        context,
        RemoteFilePreviewRequest(
          sessionId: widget.sessionId,
          hostId: widget.hostId,
          path: file.path,
          displayName: file.name,
          label: file.name,
          mimeType: file.mimeType,
          turn: file.turn,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final List<RemoteTurnArtifact> files = widget.group.files;
    final bool collapsible = files.length > RemoteArtifactCard.maxCollapsedFiles;
    final List<RemoteTurnArtifact> visible =
        collapsible && !_expanded
            ? files.sublist(0, RemoteArtifactCard.maxCollapsedFiles)
            : files;
    final String headerTitle = widget.group.delivered
        ? '交付了 ${files.length} 个文件'
        : '生成了 ${files.length} 个文件';

    return AppCard(
      nesting: AppCardNesting.leaf,
      inset: AppCardInset.compact,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            children: <Widget>[
              ExcludeSemantics(
                child: Icon(
                  widget.group.delivered
                      ? AppIcons.fileCheck
                      : AppIcons.fileDoc,
                  size: AppIconSize.xs,
                  color: tokens.primaryText,
                ),
              ),
              const SizedBox(width: AppSpacing.xs),
              Expanded(
                child: Text(
                  headerTitle,
                  style: TextStyle(
                    fontSize: PartnerTypography.bodySmall,
                    fontWeight: FontWeight.w600,
                    color: tokens.textPrimary,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.sm),
          for (int i = 0; i < visible.length; i += 1) ...<Widget>[
            if (i > 0) const SizedBox(height: AppSpacing.xs),
            _RemoteArtifactRow(
              key: ValueKey<String>(
                'remote.artifact.${widget.group.turn}.${visible[i].path}',
              ),
              file: visible[i],
              onTap: () => _openFile(context, visible[i]),
            ),
          ],
          if (collapsible) ...<Widget>[
            const SizedBox(height: AppSpacing.xs),
            Align(
              alignment: Alignment.centerLeft,
              child: MinTouchTarget(
                tooltip: _expanded ? '收起文件列表' : '展开全部文件',
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => setState(() => _expanded = !_expanded),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      vertical: AppSpacing.xs,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Text(
                          _expanded ? '收起' : '全部 ${files.length} 个文件',
                          style: TextStyle(
                            fontSize: PartnerTypography.caption,
                            fontWeight: FontWeight.w600,
                            color: tokens.primaryText,
                          ),
                        ),
                        const SizedBox(width: AppSpacing.half),
                        ExcludeSemantics(
                          child: Icon(
                            _expanded
                                ? AppIcons.chevronUp
                                : AppIcons.chevronDown,
                            size: AppIconSize.xxs,
                            color: tokens.primaryText,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _RemoteArtifactRow extends StatelessWidget {
  const _RemoteArtifactRow({
    super.key,
    required this.file,
    required this.onTap,
  });

  final RemoteTurnArtifact file;
  final VoidCallback onTap;

  IconData _iconFor(RemoteArtifactKind kind) => switch (kind) {
    RemoteArtifactKind.image => AppIcons.image,
    RemoteArtifactKind.pdf => AppIcons.fileDoc,
    RemoteArtifactKind.document => AppIcons.fileDoc,
    RemoteArtifactKind.spreadsheet => AppIcons.fileSheet,
    RemoteArtifactKind.slides => AppIcons.fileDoc,
    RemoteArtifactKind.archive => AppIcons.hostKit,
    RemoteArtifactKind.audio => AppIcons.audio,
    RemoteArtifactKind.video => AppIcons.video,
    RemoteArtifactKind.web => AppIcons.globe,
    RemoteArtifactKind.markdown => AppIcons.fileText,
    RemoteArtifactKind.text => AppIcons.fileText,
    RemoteArtifactKind.other => AppIcons.fileGeneric,
  };

  Color _accentFor(BuildContext context, PartnerTokenColors tokens) =>
      switch (file.kind) {
        RemoteArtifactKind.pdf => SemanticColors.errorOf(context),
        RemoteArtifactKind.spreadsheet => SemanticColors.successOf(context),
        RemoteArtifactKind.slides => SemanticColors.warningOf(context),
        RemoteArtifactKind.image ||
        RemoteArtifactKind.web => tokens.primaryText,
        _ => tokens.textSecondary,
      };

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final String subtitle = file.description ?? file.typeLabel;
    return Material(
      color: SemanticColors.transparent,
      child: InkWell(
        onTap: onTap,
        customBorder: SmoothRectangleBorder(
          borderRadius: BorderRadius.circular(context.shape.listItemRadius),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.xs,
            vertical: AppSpacing.xs,
          ),
          child: Row(
            children: <Widget>[
              Container(
                width: AppSpacing.xxl,
                height: AppSpacing.xxl,
                decoration: smoothDecoration(
                  color: tokens.surfaceSunken,
                  radius: context.shape.radiusSm,
                  borderColor: tokens.dividerSubtle,
                  borderWidth: AppSpacing.hairline,
                ),
                alignment: Alignment.center,
                child: ExcludeSemantics(
                  child: Icon(
                    _iconFor(file.kind),
                    size: AppIconSize.sm,
                    color: _accentFor(context, tokens),
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      file.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: PartnerTypography.bodySmall,
                        fontWeight: FontWeight.w500,
                        color: tokens.textPrimary,
                      ),
                    ),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: PartnerTypography.label,
                        color: tokens.textTertiary,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: AppSpacing.xs),
              Text(
                '预览',
                style: TextStyle(
                  fontSize: PartnerTypography.label,
                  fontWeight: FontWeight.w500,
                  color: tokens.primaryText,
                ),
              ),
              const SizedBox(width: AppSpacing.half),
              ExcludeSemantics(
                child: Icon(
                  AppIcons.chevronRight,
                  size: AppIconSize.xs,
                  color: tokens.textTertiary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
