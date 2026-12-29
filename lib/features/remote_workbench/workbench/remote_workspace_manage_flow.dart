/// 进工作区管理页前的取数：先用电脑上最新的名单，再进页。
library;

import 'dart:async';

import 'package:flutter/material.dart';

import '../remote_workbench_models.dart';
import '../remote_workspace_manage_page.dart';
import 'remote_workbench_controller.dart';

/// 返回 true 表示管理页已经打开并关闭；false 表示没连上、什么都没发生。
Future<bool> openRemoteWorkspaceManage(
  BuildContext context, {
  required RemoteWorkbenchController controller,
  required Future<void> Function() onNeedConnection,
}) async {
  final source = controller.currentDrawerSource;
  if (source == null) {
    await onNeedConnection();
    return false;
  }
  final RemoteWorkbenchGateway gw = source.gateway;
  // 管理页要的是「电脑上现在有哪些工作区」，页面级快照可能停在首次引导时
  // （抽屉自己有独立取数），这里先取一份最新的再进页，避免进到一个空名单。
  RemoteDrawerSnapshot snapshot = controller.drawer;
  try {
    snapshot = await gw.loadDrawerSnapshot();
    controller.updateDrawerSnapshot(snapshot, source: source);
  } on Object {
    // 取数失败就沿用旧快照，管理页自己仍可重试动作。
  }
  if (!context.mounted || source != controller.currentDrawerSource) return false;
  await Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (BuildContext ctx) => RemoteWorkspaceManagePage(
        gateway: gw,
        workspaces: snapshot.workspacePreferences,
        onChanged: () => unawaited(controller.refreshDrawerAndNetwork()),
        onSelectWorkspace: (String _) => Navigator.of(ctx).pop(),
      ),
    ),
  );
  await controller.refreshDrawerAndNetwork();
  return true;
}
