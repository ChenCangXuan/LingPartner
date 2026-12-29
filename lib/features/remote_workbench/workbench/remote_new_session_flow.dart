/// 新建会话的第一步：先定这条会话在电脑上的哪个目录。
///
/// 抽屉、顶栏切换器、空态三处的新建入口共用这一条路径：抽屉里已经指明工作区
/// 就直接进草稿，其余情况先让人选一个已登记的工作区，或现场浏览真实目录登记。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../remote_workbench_models.dart';
import 'remote_workbench_controller.dart';
import 'remote_workspace_picker.dart';

/// 返回 true 表示已经进入草稿态；false 表示用户取消，什么都没变。
Future<bool> startRemoteNewSession(
  BuildContext context, {
  required RemoteWorkbenchController controller,
  String? workspaceId,
}) async {
  // 抽屉里已经指明「在这个工作区新建」：不再多问一遍，直接进草稿。
  final String? given = workspaceId?.trim();
  if (given != null && given.isNotEmpty) {
    controller.startNewSessionDraft(initialWorkspaceId: given);
    return true;
  }
  // 其余入口先定工作区：从这台电脑已登记的列表里选，或现场浏览真实目录登记。
  // 取消就什么都不变：不切会话、不停流、不动草稿。
  final RemoteWorkbenchGateway gw = controller.gateway!;
  final RemoteWorkspaceChoice? choice = await showRemoteWorkspacePicker(
    context,
    listDirectory: gw.listDirectory,
    createWorkspace: gw.createWorkspace,
    workspaces: controller.drawer.workspaces,
  );
  if (choice == null) return false;
  // 点新建先进入本地未发送草稿态，真正发消息时再向电脑端创建，
  // 避免左侧会话列表出现空占位会话。
  controller.startNewSessionDraft(initialWorkspaceId: choice.workspaceId);
  if (choice.created) {
    unawaited(controller.refreshDrawerAndNetwork());
  }
  return true;
}
