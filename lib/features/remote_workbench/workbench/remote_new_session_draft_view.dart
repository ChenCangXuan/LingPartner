/// 未发送新建会话草稿：结构化草稿配置与草稿页内联轻量参数区。
///
/// 草稿态只做本地状态变更（选工作区、填新目录、选权限档位），
/// 严禁在任何路径上向电脑端建会话：只有真正发送第一条消息时才创建。
library;

import 'dart:async';

import 'package:dsh_client/dsh_client.dart' show Workspace;
import 'package:flutter/material.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../widgets/common/app_bottom_sheet.dart';
import '../../../widgets/common/app_toast.dart';
import '../../../widgets/common/micro_chip.dart';
import '../remote_detail_widgets.dart';
import '../remote_workbench_models.dart';
import 'remote_workbench_controller.dart';
import 'remote_workspace_picker.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 未发送新建会话草稿的结构化配置（纯本地，不对应电脑端任何真实会话）。
@immutable
class RemoteNewSessionDraftConfig {
  const RemoteNewSessionDraftConfig({
    this.workspaceId,
    this.customPath,
    this.permissionPreset,
  });

  /// 选中的已有工作区 id；为空表示跟随电脑默认工作区。
  final String? workspaceId;

  /// 用户手填的新目录路径；非空时优先于 [workspaceId]。
  final String? customPath;

  /// 用户显式选中的权限档位 value；为空表示跟随电脑默认。
  final String? permissionPreset;

  bool get hasCustomPath => (customPath?.trim().isNotEmpty) ?? false;

  RemoteNewSessionDraftConfig copyWith({
    String? workspaceId,
    String? customPath,
    String? permissionPreset,
    bool clearWorkspace = false,
    bool clearCustomPath = false,
    bool clearPermission = false,
  }) {
    return RemoteNewSessionDraftConfig(
      workspaceId: clearWorkspace ? null : (workspaceId ?? this.workspaceId),
      customPath: clearCustomPath ? null : (customPath ?? this.customPath),
      permissionPreset: clearPermission
          ? null
          : (permissionPreset ?? this.permissionPreset),
    );
  }
}

/// 新建草稿页主区：一句说明 + 一排可折行的轻量参数胶囊。
class RemoteNewSessionDraftView extends StatelessWidget {
  const RemoteNewSessionDraftView({super.key, required this.controller});

  final RemoteWorkbenchController controller;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final RemotePermissionCatalog? catalog = controller.permissionCatalog;
    final bool showPermission = catalog != null && catalog.options.isNotEmpty;
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.pageMargin),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Text(
              '新会话',
              style: TextStyle(
                fontSize: PartnerTypography.bodyLarge,
                fontWeight: FontWeight.w600,
                color: tokens.textPrimary,
              ),
            ),
            const SizedBox(height: AppSpacing.xs),
            Text(
              '发送第一条消息后，会在电脑上创建这条会话',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: PartnerTypography.bodySmall,
                color: tokens.textSecondary,
              ),
            ),
            const SizedBox(height: AppSpacing.lg),
            Wrap(
              alignment: WrapAlignment.center,
              spacing: AppSpacing.sm,
              runSpacing: AppSpacing.sm,
              children: <Widget>[
                MicroChip(
                  key: const Key('remote.newSession.workspace'),
                  label: _workspaceLabel(),
                  icon: AppIcons.folder,
                  showChevron: true,
                  selected: true,
                  tooltip: '选择这条会话的工作目录',
                  semanticLabel: '工作区 ${_workspaceLabel()}，点开可更换',
                  onTap: () => unawaited(_pickWorkspace(context)),
                ),
                if (showPermission)
                  MicroChip(
                    key: const Key('remote.newSession.permission'),
                    label: _permissionLabel(catalog),
                    icon: AppIcons.lock,
                    showChevron: true,
                    selected: true,
                    tooltip: '选择这条会话的权限档位',
                    semanticLabel: '权限 ${_permissionLabel(catalog)}，点开可更换',
                    onTap: () => unawaited(_pickPermission(context, catalog)),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  String _workspaceLabel() {
    final RemoteNewSessionDraftConfig config = controller.newSessionDraftConfig;
    if (config.hasCustomPath) {
      return remoteTailName(config.customPath!.trim());
    }
    final String? id = config.workspaceId;
    if (id != null && id.isNotEmpty) {
      for (final Workspace ws in controller.drawer.workspaces) {
        if (ws.workspaceId != id) continue;
        final String title = ws.title.trim();
        return title.isEmpty ? remoteTailName(ws.path) : title;
      }
    }
    return '默认工作区';
  }

  String _permissionLabel(RemotePermissionCatalog catalog) {
    final String? picked = controller.newSessionDraftConfig.permissionPreset;
    for (final RemotePermissionOption option in catalog.options) {
      if (picked != null && option.value == picked) return option.name;
    }
    for (final RemotePermissionOption option in catalog.options) {
      if (option.value == catalog.defaultPreset) return option.name;
    }
    return '默认权限';
  }

  Future<void> _pickWorkspace(BuildContext context) async {
    final RemoteWorkbenchGateway? gw = controller.gateway;
    if (gw == null || !gw.isConnected) {
      AppToast.show(context, message: '电脑还没连上，先连上再选目录');
      return;
    }
    final RemoteWorkspaceChoice? choice = await showRemoteWorkspacePicker(
      context,
      listDirectory: gw.listDirectory,
      createWorkspace: gw.createWorkspace,
      workspaces: controller.drawer.workspaces,
      preselectId: controller.newSessionDraftConfig.workspaceId,
    );
    if (choice == null) return;
    controller.updateNewSessionDraftConfig(workspaceId: choice.workspaceId);
    if (choice.created) {
      unawaited(controller.refreshDrawerAndNetwork());
    }
  }

  Future<void> _pickPermission(
    BuildContext context,
    RemotePermissionCatalog catalog,
  ) async {
    await AppBottomSheet.show<void>(
      context,
      title: '这条会话的权限档位',
      subtitle: '只影响这条会话，不改电脑上的默认设置',
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          RemotePickerOption(
            icon: AppIcons.monitor,
            label: '跟随电脑默认',
            tooltip: '跟随电脑默认',
            subtitle: '不单独指定，用电脑当前的默认档位',
            selected: controller.newSessionDraftConfig.permissionPreset == null,
            onTap: () {
              controller.updateNewSessionDraftConfig(resetPermission: true);
              Navigator.of(context).pop();
            },
          ),
          for (final RemotePermissionOption option in catalog.options)
            RemotePickerOption(
              icon: AppIcons.lock,
              label: option.name,
              tooltip: option.name,
              subtitle: option.description,
              selected:
                  controller.newSessionDraftConfig.permissionPreset ==
                  option.value,
              onTap: () {
                controller.updateNewSessionDraftConfig(
                  permissionPreset: option.value,
                );
                Navigator.of(context).pop();
              },
            ),
        ],
      ),
    );
  }
}
