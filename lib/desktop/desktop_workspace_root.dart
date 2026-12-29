import 'package:flutter/material.dart';

import '../core/extensions/context_extension.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/app_spacing.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_overflow_menu.dart';
import '../widgets/common/partner_surface.dart';
import 'local_rpc_types.dart';

/// Each folder keeps its counts, notices and actions under the same name.
class DesktopWorkspaceRoot extends StatelessWidget {
  const DesktopWorkspaceRoot({
    super.key,
    required this.root,
    required this.busy,
    required this.onResume,
    required this.onDisable,
  });

  final RpcValues root;
  final bool busy;
  final ValueChanged<String> onResume;
  final void Function(String, String) onDisable;

  @override
  Widget build(BuildContext context) {
    final String rootId = root['rootId'] as String;
    final String name = root['name'] as String;
    final String state = root['state'] as String;
    final bool baselineComplete = root['baselineComplete'] as bool;
    final int baselineCount = root['baselineCount'] as int;
    final int savingCount = root['savingCount'] as int;
    final int blockedCount = root['blockedCount'] as int;
    final int openGapCount = root['openGapCount'] as int;
    final String stateText = switch (state) {
      'observing' => '正在观察',
      'saving' => '正在确认保存',
      'connecting' => '正在连接',
      _ => '未连接',
    };
    final colors = context.tokenColors;
    final text = Theme.of(context).textTheme.bodySmall;
    final disconnected = state == 'unconnected';
    return Column(
      key: ValueKey('workspace.root.$rootId'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        PartnerActionRow(
          title: name,
          icon: disconnected ? AppIcons.folderOff : AppIcons.folder,
          trailing: busy
              ? const SizedBox.shrink()
              : AppOverflowMenu(
                  key: ValueKey('workspace.options.$rootId'),
                  tooltip: '管理“$name”',
                  items: [
                    AppOverflowMenuItem(
                      icon: AppIcons.unlink,
                      label: '停用并取消授权',
                      isDestructive: true,
                      onTap: () => onDisable(rootId, name),
                    ),
                  ],
                ),
        ),
        Padding(
          padding: const EdgeInsets.only(
            left: AppSpacing.section,
            right: AppSpacing.sm,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: AppSpacing.md,
                runSpacing: AppSpacing.xs,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    stateText,
                    style: text?.copyWith(
                      color: disconnected
                          ? colors.primaryText
                          : colors.textSecondary,
                    ),
                  ),
                  Text(
                    baselineComplete ? '已有清单 $baselineCount 个文件' : '尚未载入文件清单',
                    style: text?.copyWith(color: colors.textSecondary),
                  ),
                ],
              ),
              for (final notice in [
                if (savingCount > 0) '有 $savingCount 个文件仍在保存，稳定后再计入。',
                if (blockedCount > 0) '有 $blockedCount 处链接或联接已拒绝，不会跟随。',
                if (openGapCount > 0) '有 $openGapCount 段未能观察的时段仍需核对。',
              ])
                Padding(
                  padding: const EdgeInsets.only(top: AppSpacing.xs),
                  child: Text(notice, style: text),
                ),
              if (disconnected) ...[
                const SizedBox(height: AppSpacing.sm),
                AppButton(
                  key: ValueKey('workspace.resume.$rootId'),
                  size: AppButtonSize.small,
                  variant: AppButtonVariant.neutral,
                  label: '启用观察',
                  onPressed: busy ? null : () => onResume(rootId),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}
