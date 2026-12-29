/// 远控工作台会话抽屉的附加筛选底部抽屉与工作区选择器弹窗。
library;

import 'package:flutter/material.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../widgets/common/app_choice_field.dart';
import '../../../widgets/common/app_bottom_sheet.dart';
import '../../../widgets/common/app_center_dialog.dart';
import '../remote_detail_widgets.dart';
import '../models/remote_session_models.dart';
import 'remote_drawer_family_logic.dart';
import 'remote_drawer_row_actions.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 低频筛选条件与工作区管理收拢进干净的底部抽屉，避免顶部堆叠两排胖胶囊。
Future<void> openRemoteDrawerExtraFilterSheet(
  BuildContext context, {
  required RemoteDrawerFilterSet Function() getFilter,
  required bool Function() getShowArchived,
  required VoidCallback onToggleAttachments,
  required VoidCallback onToggleReadOnly,
  required VoidCallback onToggleShowArchived,
  required VoidCallback onOpenWorkspaceManage,
  VoidCallback? onMarkAllRead,
}) async {
  await AppBottomSheet.show<void>(
    context,
    title: '筛选与工具',
    subtitle: '按条件收窄会话列表',
    child: StatefulBuilder(
      builder: (BuildContext ctx, StateSetter setSheetState) {
        final RemoteDrawerFilterSet filter = getFilter();
        final bool showArchived = getShowArchived();
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            _FilterToggleRow(
              rowKey: const ValueKey<String>('remote.drawer.tag.attachments'),
              icon: AppIcons.paperclip,
              label: '仅看有附件',
              active: filter.hasAttachments,
              onTap: () {
                onToggleAttachments();
                setSheetState(() {});
              },
            ),
            _FilterToggleRow(
              rowKey: const ValueKey<String>('remote.drawer.tag.readonly'),
              icon: AppIcons.lock,
              label: '仅看只读会话',
              active: filter.readOnly,
              onTap: () {
                onToggleReadOnly();
                setSheetState(() {});
              },
            ),
            _FilterToggleRow(
              rowKey: const ValueKey<String>('remote.drawer.show.archived'),
              icon: AppIcons.archive,
              label: '显示已归档会话',
              active: showArchived,
              onTap: () {
                onToggleShowArchived();
                setSheetState(() {});
              },
            ),
            const Padding(
              padding: EdgeInsets.symmetric(vertical: AppSpacing.xs),
              child: RemoteDivider(),
            ),
            if (onMarkAllRead != null)
              RemoteDrawerActionRow(
                rowKey: const ValueKey<String>(
                  'remote.drawer.entry.markAllRead',
                ),
                icon: AppIcons.check,
                label: '全部标为已读',
                onTap: () {
                  Navigator.of(ctx).pop();
                  onMarkAllRead();
                },
              ),
            RemoteDrawerActionRow(
              rowKey: const ValueKey<String>('remote.drawer.entry.workspaces'),
              icon: AppIcons.folderTree,
              label: '管理工作区',
              onTap: () {
                Navigator.of(ctx).pop();
                onOpenWorkspaceManage();
              },
            ),
          ],
        );
      },
    ),
  );
}

/// 工作区竖向列表：全部对话 + 各工作区（含条数）+ 添加 / 管理。
///
/// 顺序与抽屉工作区树同源：都走 [sortRemoteWorkspacePreferences] 的三段投影
/// （活跃置顶 → 用户拖过的顺序 → 未排序），「全部对话」恒在首位。调用方拿不到
/// 活跃态时 [activeIds] 留空即可，此时活跃段退化为用户顺序。
Future<void> openRemoteDrawerWorkspacePicker(
  BuildContext context, {
  required List<RemoteWorkspacePreference> prefs,
  required String? selectedWorkspaceId,
  required ValueChanged<String?> onSelectWorkspace,
  required VoidCallback onAddWorkspace,
  required VoidCallback onOpenWorkspaceManage,
  List<String> order = const <String>[],
  Set<String> activeIds = const <String>{},
}) {
  final List<RemoteWorkspacePreference> ordered =
      sortRemoteWorkspacePreferences(prefs, order: order, activeIds: activeIds);
  return AppCenterDialog.showWithTitle<void>(
    context,
    title: '选择工作区',
    subtitle: '会话会按电脑上的目录分组',
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        for (final RemoteWorkspacePreference w in ordered)
          _WorkspacePickerRow(
            preference: w,
            selected: (selectedWorkspaceId ?? '') == w.workspaceId,
            onTap: () {
              Navigator.of(context).pop();
              onSelectWorkspace(w.workspaceId.isEmpty ? null : w.workspaceId);
            },
          ),
        const SizedBox(height: AppSpacing.sm),
        RemoteDrawerActionRow(
          rowKey: const ValueKey<String>('remote.drawer.workspace.add'),
          icon: AppIcons.folderPlus,
          label: '添加工作区',
          onTap: () {
            Navigator.of(context).pop();
            onAddWorkspace();
          },
        ),
        RemoteDrawerActionRow(
          rowKey: const ValueKey<String>('remote.drawer.workspace.manage'),
          icon: AppIcons.settingsAlt,
          label: '管理工作区',
          onTap: () {
            Navigator.of(context).pop();
            onOpenWorkspaceManage();
          },
        ),
      ],
    ),
  );
}

class _FilterToggleRow extends StatelessWidget {
  const _FilterToggleRow({
    required this.rowKey,
    required this.icon,
    required this.label,
    required this.active,
    required this.onTap,
  });

  final Key rowKey;
  final IconData icon;
  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Tooltip(
      message: label,
      excludeFromSemantics: true,
      child: AppCheckRow(
        key: rowKey,
        value: active,
        onChanged: (_) => onTap(),
        title: Row(
          children: [
            Icon(
              icon,
              size: AppIconSize.sm,
              color: active ? tokens.primaryText : tokens.textSecondary,
            ),
            const SizedBox(width: AppSpacing.md),
            Expanded(child: Text(label)),
          ],
        ),
      ),
    );
  }
}

/// 工作区选择器单行：文件夹图标 + 名称 + 条数 + 选中勾。
///
/// 与抽屉两行档会话行同高同字号（[kRemoteDrawerRowHeightTwoLine]、bodyMedium），避免
/// 「各式各样的大小」。
class _WorkspacePickerRow extends StatelessWidget {
  const _WorkspacePickerRow({
    required this.preference,
    required this.selected,
    required this.onTap,
  });

  final RemoteWorkspacePreference preference;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return RemotePickerSurface(
      key: ValueKey<String>(
        'remote.drawer.workspace.${preference.isAll ? 'all' : preference.workspaceId}',
      ),
      selected: selected,
      onTap: onTap,
      child: SizedBox(
        height: kRemoteDrawerRowHeightTwoLine,
        child: Row(
          children: <Widget>[
            ExcludeSemantics(
              child: Icon(
                preference.isAll ? AppIcons.messages : AppIcons.folder,
                size: AppIconSize.sm,
                color: tokens.textSecondary,
              ),
            ),
            const SizedBox(width: AppSpacing.sm),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    preference.displayTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: context.textTheme.bodyMedium?.copyWith(
                      color: tokens.textPrimary,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    ),
                  ),
                  if (!preference.isAll &&
                      preference.path.isNotEmpty) ...<Widget>[
                    const SizedBox(height: AppSpacing.hairline),
                    Text(
                      preference.path,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: context.textTheme.labelSmall?.copyWith(
                        color: tokens.textTertiary,
                        fontWeight: FontWeight.w400,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: AppSpacing.sm),
            Text(
              '${preference.sessionCount}',
              style: context.textTheme.labelSmall?.copyWith(
                color: tokens.textTertiary,
                fontWeight: FontWeight.w400,
              ),
            ),
            if (selected) ...<Widget>[
              const SizedBox(width: AppSpacing.xs),
              ExcludeSemantics(
                child: Icon(
                  AppIcons.check,
                  size: AppIconSize.sm,
                  color: tokens.primaryText,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
