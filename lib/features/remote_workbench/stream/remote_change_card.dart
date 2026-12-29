/// 入口 #3：整轮代码改动汇总卡 `RemoteChangeCard`，点开进入多文件横滑双列行号
/// `RemoteChangeDiffPage`。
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
import '../models/remote_diff_models.dart';
import '../models/remote_file_preview_request.dart';
import 'remote_change_diff_page.dart';

/// 整轮代码改动汇总卡。
class RemoteChangeCard extends StatelessWidget {
  const RemoteChangeCard({
    super.key,
    required this.sessionId,
    required this.files,
    this.hostId = '',
    this.turn = 0,
    this.onOpenFilePreview,
  });

  static const int maxShownFiles = 3;

  final String sessionId;
  final String hostId;
  final int turn;
  final List<RemoteChangedFile> files;
  final RemoteOpenFilePreview? onOpenFilePreview;

  void _openDiff(BuildContext context, int initialIndex) {
    unawaited(
      Navigator.of(context).push<void>(
        RemoteChangeDiffPage.route(
          sessionId: sessionId,
          hostId: hostId,
          turn: turn,
          files: files,
          initialIndex: initialIndex,
          onOpenFilePreview: onOpenFilePreview,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final int added = files.fold<int>(
      0,
      (int sum, RemoteChangedFile f) => sum + f.addedLines,
    );
    final int removed = files.fold<int>(
      0,
      (int sum, RemoteChangedFile f) => sum + f.removedLines,
    );
    final List<RemoteChangedFile> shown = files.length <= maxShownFiles
        ? files
        : files.sublist(0, maxShownFiles);
    final int hidden = files.length - shown.length;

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
                  AppIcons.fileDiff,
                  size: AppIconSize.xs,
                  color: tokens.primaryText,
                ),
              ),
              const SizedBox(width: AppSpacing.xs),
              Expanded(
                child: Text(
                  '改动了 ${files.length} 个文件',
                  style: TextStyle(
                    fontSize: PartnerTypography.bodySmall,
                    fontWeight: FontWeight.w600,
                    color: tokens.textPrimary,
                  ),
                ),
              ),
              if (files.length > 1)
                RemoteDiffCountsBadge(added: added, removed: removed),
            ],
          ),
          const SizedBox(height: AppSpacing.xs),
          for (int i = 0; i < shown.length; i += 1)
            _RemoteChangeFileRow(
              key: ValueKey<String>('remote.change.file.${shown[i].filePath}'),
              file: shown[i],
              onTap: () => _openDiff(context, i),
            ),
          const SizedBox(height: AppSpacing.xs),
          Material(
            color: SemanticColors.transparent,
            child: InkWell(
              key: const ValueKey<String>('remote.change.view_all'),
              onTap: () => _openDiff(context, 0),
              customBorder: SmoothRectangleBorder(
                borderRadius: BorderRadius.circular(context.shape.radiusSm),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.xs,
                  vertical: AppSpacing.xs,
                ),
                child: Row(
                  children: <Widget>[
                    Text(
                      '查看改动',
                      style: TextStyle(
                        fontSize: PartnerTypography.caption,
                        fontWeight: FontWeight.w600,
                        color: tokens.primaryText,
                      ),
                    ),
                    const Spacer(),
                    if (hidden > 0) ...<Widget>[
                      Text(
                        '还有 $hidden 个文件',
                        style: TextStyle(
                          fontSize: PartnerTypography.label,
                          color: tokens.textTertiary,
                        ),
                      ),
                      const SizedBox(width: AppSpacing.xs),
                    ],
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
          ),
        ],
      ),
    );
  }
}

class _RemoteChangeFileRow extends StatelessWidget {
  const _RemoteChangeFileRow({
    super.key,
    required this.file,
    required this.onTap,
  });

  final RemoteChangedFile file;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final String dir = file.directory;
    return Material(
      color: SemanticColors.transparent,
      child: InkWell(
        onTap: onTap,
        customBorder: SmoothRectangleBorder(
          borderRadius: BorderRadius.circular(context.shape.radiusSm),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.xs,
            vertical: AppSpacing.s1_5,
          ),
          child: Row(
            children: <Widget>[
              ExcludeSemantics(
                child: Icon(
                  file.created ? AppIcons.fileCheck : AppIcons.fileCode,
                  size: AppIconSize.xs,
                  color: file.created
                      ? SemanticColors.successOf(context)
                      : tokens.textTertiary,
                ),
              ),
              const SizedBox(width: AppSpacing.xs),
              Expanded(
                child: Text.rich(
                  TextSpan(
                    children: <InlineSpan>[
                      TextSpan(text: file.fileName),
                      if (file.created)
                        TextSpan(
                          text: '  新建',
                          style: TextStyle(
                            fontSize: PartnerTypography.label,
                            color: SemanticColors.successOf(context),
                          ),
                        ),
                      if (dir.isNotEmpty)
                        TextSpan(
                          text: '  $dir',
                          style: PartnerTypography.monoLabel(
                            tokens.textTertiary,
                          ),
                        ),
                    ],
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: PartnerTypography.bodySmall,
                    color: tokens.textPrimary,
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.xs),
              RemoteDiffCountsBadge(
                added: file.addedLines,
                removed: file.removedLines,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 等宽数字 `+N -M` 差异行计数徽标。
class RemoteDiffCountsBadge extends StatelessWidget {
  const RemoteDiffCountsBadge({
    super.key,
    required this.added,
    required this.removed,
  });

  final int added;
  final int removed;

  @override
  Widget build(BuildContext context) {
    return Text.rich(
      TextSpan(
        children: <InlineSpan>[
          if (added > 0 || removed == 0)
            TextSpan(
              text: '+$added',
              style: PartnerTypography.monoNum(
                SemanticColors.successOf(context),
                size: PartnerTypography.label,
                weight: FontWeight.w600,
              ),
            ),
          if (removed > 0)
            TextSpan(
              text: '${added > 0 ? ' ' : ''}-$removed',
              style: PartnerTypography.monoNum(
                SemanticColors.errorOf(context),
                size: PartnerTypography.label,
                weight: FontWeight.w600,
              ),
            ),
        ],
      ),
    );
  }
}
