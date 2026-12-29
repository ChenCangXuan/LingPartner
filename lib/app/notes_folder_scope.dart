import 'package:flutter/material.dart';

import '../core/extensions/context_extension.dart';
import '../core/theme/app_icon_size.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_theme.dart';
import '../core/theme/partner_typography.dart';
import '../devtest/automation_keys.dart';

/// 当前文件夹筛选。只在筛选生效时出现，与笔记分类独立。
class NotesFolderScope extends StatelessWidget {
  const NotesFolderScope({
    super.key,
    required this.path,
    required this.onClear,
  });

  final String path;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final lastSlash = path.lastIndexOf('/');
    final shortPath = lastSlash < 0 ? path : '… / ${path.substring(lastSlash + 1)}';
    final fullLabel = '文件夹筛选：$path';
    return Row(
      children: [
        Expanded(
          child: Semantics(
            label: fullLabel,
            excludeSemantics: true,
            child: Tooltip(
              message: fullLabel,
              excludeFromSemantics: true,
              child: Text(
                '文件夹筛选：$shortPath',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: PartnerTypography.caption,
                  color: tokens.textSecondary,
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: AppSpacing.xs),
        IconButton(
          tooltip: '清除文件夹筛选',
          style: IconButton.styleFrom(
            minimumSize: const Size.square(PartnerTheme.sizeTouchTarget),
            visualDensity: VisualDensity.standard,
          ),
          icon: Icon(
            AppIcons.close,
            size: AppIconSize.md,
            color: tokens.textSecondary,
          ),
          onPressed: onClear,
        ),
      ],
    );
  }
}

/// 文件夹筛选入口可在检索面内，也可跟在同页的切换工具旁。
class NotesFolderButton extends StatelessWidget {
  const NotesFolderButton({
    super.key,
    required this.path,
    required this.onPressed,
  });

  final String? path;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => IconButton(
    key: AutomationKeys.notesFolderTree,
    tooltip: path == null ? '按文件夹筛选' : '文件夹筛选：$path',
    isSelected: path != null,
    style: IconButton.styleFrom(
      minimumSize: const Size.square(PartnerTheme.sizeTouchTarget),
      visualDensity: VisualDensity.standard,
    ),
    icon: Icon(
      path != null ? AppIcons.folderOpen : AppIcons.folderTree,
      size: AppIconSize.md,
      color: path != null ? context.tokenColors.primaryText : null,
    ),
    onPressed: onPressed,
  );
}
