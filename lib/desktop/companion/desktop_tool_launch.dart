import 'package:flutter/material.dart';
import 'package:path/path.dart' as path;
import 'package:uuid/uuid.dart';

import '../../app/runtime/app_runtime_container.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../widgets/common/app_center_dialog.dart';
import '../../widgets/common/app_choice_field.dart';
import '../../widgets/common/app_input.dart';
import '../../widgets/common/app_dialog_actions.dart';
import '../../widgets/common/partner_surface.dart';
import '../desktop_file_browser.dart';
import '../executors/agy_work_port.dart';
import '../executors/codex_work_port.dart';
import '../executors/dsh_execution_models.dart';
import '../executors/dsh_execution_port.dart';
import '../executors/dsh_execution_write_grant.dart';
import '../executors/dsh_work_port.dart';
import '../executors/work_tool_port.dart';
import '../local_rpc.dart';
import '../storage_root.dart' show DesktopChannel;
import '../workspaces/file_system_workspace_backend.dart';
import '../workspaces/workspace_root_registry.dart';

import 'desktop_dsh_host.dart';
import 'desktop_tool_practices.dart';
import 'desktop_tool_scope.dart';
import 'desktop_tool_guard.dart';
import '../local_rpc_types.dart' show DesktopWorkCall;
import 'desktop_tool_practice_offer.dart';

export 'desktop_tool_scope.dart' show localCodexSourceId;

part 'desktop_tool_review.dart';

typedef ToolApproval = ({
  String provider,
  String sourceId,
  String? resume,
  String? prompt,
  Future<WorkToolPort> Function(bool Function() current) open,
  void Function() release,
});

String desktopToolName(String provider) => switch (provider) {
  'codex' => 'Codex',
  'agy' => 'Antigravity',
  'dsh' => 'DSH',
  _ => '其他工具',
};

/// Only the user can start an external session. Choosing a folder for one
/// conversation does not enroll it for monitoring or grant future access.
Future<ToolApproval?> requestDesktopTool(
  BuildContext context,
  RpcValues detail, {
  required Future<void> Function() remoteReady,
  DesktopWorkCall? request,
  RpcValues? previous,
  DesktopToolPracticeOffer? practices,
}) async {
  final provider =
      previous?['provider'] as String? ??
      await AppCenterDialog.showBuilder<String>(
        context,
        builder: (dialog) => AppCenterDialog(
          title: '新建执行会话',
          subtitle: detail['title'] as String,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final item in const [
                  ('codex', '使用本机 Codex，选择只读或工作区写入'),
                  ('agy', '使用本机 Antigravity 的 ACP 会话'),
                  ('dsh', '使用已连接电脑上的 DSH 工作区'),
                ])
                  PartnerActionRow(
                    icon: AppIcons.message,
                    title: desktopToolName(item.$1),
                    subtitle: item.$2,
                    onTap: () => Navigator.pop(dialog, item.$1),
                  ),
              ],
            ),
          ),
        ),
      );
  if (!context.mounted || provider == null) return null;
  final resume = previous?['sessionId'] as String?;
  if (provider == 'dsh') {
    await remoteReady();
    if (!context.mounted ||
        !await connectDesktopDshHost(context) ||
        !context.mounted) {
      return null;
    }
    return _host(context, detail, previous, practices, request);
  }
  if (provider != 'codex' && provider != 'agy') {
    throw const WorkToolFailure('这个执行工具暂不可用。');
  }
  final folder = await DesktopFileBrowser.folder(context);
  if (folder == null || !context.mounted) return null;
  final inspection = await FileSystemWorkspaceBackend().inspectRoot(folder);
  final root = DesktopWorkspaceGrantRecord(
    rootId: workspaceRootIdForIdentity(inspection.identityDigest),
    name: path.basename(inspection.canonicalPath),
    path: inspection.canonicalPath,
    identityDigest: inspection.identityDigest,
    createdAt: DateTime.now().millisecondsSinceEpoch,
  );
  if (!context.mounted) return null;
  String? program;
  if (provider == 'agy') {
    program = (await DesktopFileBrowser.choose(
      context,
      DesktopPickMode.file,
    )).firstOrNull;
    if (program == null || !context.mounted) return null;
    if (path.basename(program).toLowerCase() != 'agy.exe') {
      throw const WorkToolFailure('请选择已安装并信任的 agy.exe。');
    }
  }
  final sourceId = provider == 'codex'
      ? localCodexSourceId(root)
      : desktopToolScope([provider, root.identityDigest, program]);
  if (previous != null && previous['sourceId'] != sourceId) {
    throw const WorkToolFailure('请选择原会话使用的目录和工具。');
  }
  final options = await practices?.preview(root.rootId);
  if (!context.mounted) return null;
  final choice = await showDesktopToolReview(
    context,
    provider,
    root.path,
    detail,
    resume: resume != null,
    program: program,
    practices: options ?? const [],
  );
  if (choice == null) return null;
  practices?.select(choice.practiceIds);
  return (
    sourceId: sourceId,
    provider: provider,
    resume: resume,
    prompt: resume == null ? choice.text : null,
    open: (current) => DesktopToolGuard.open(
      request,
      provider: provider,
      root: root.rootId,
      writable: provider == 'agy' || choice.write,
      launch: () async => provider == 'codex'
          ? await CodexWorkPort.open(
              root: root,
              writable: choice.write,
              accountId: sourceId,
              isCurrent: current,
              resume: resume,
            )
          : await AgyWorkPort.open(
              root: root,
              executable: program!,
              isCurrent: current,
              resume: resume,
            ),
    ),
    release: () {},
  );
}

Future<ToolApproval?> _host(
  BuildContext context,
  RpcValues detail,
  RpcValues? previous,
  DesktopToolPracticeOffer? practices,
  DesktopWorkCall? request,
) async {
  final port = AppRuntimeContainer.instance.remoteSessionPort;
  final client = port?.client;
  final host = port?.activeHostId;
  if (port == null || client == null || !port.isHostConnected || host == null) {
    throw const WorkToolFailure('请先在设备与设置里连接运行 DSH 的电脑。');
  }
  final identity = await port.account.currentUser();
  if (identity == null) throw const WorkToolFailure('请先登录这台电脑的服务账号。');
  final session = client.mux.generation;
  final service = DshExecutionWriteGrant.scope(
    channel: DesktopChannel.current.name,
    accountId: identity.account,
    origin: identity.serverUrl.toString(),
    hostId: host,
  );
  var allowed = false;
  bool current() =>
      identical(AppRuntimeContainer.instance.remoteSessionPort, port) &&
      port.isHostConnected &&
      identical(port.client, client) &&
      identical(client.mux.generation, session) &&
      port.activeHostId == host;
  final read = await DshExecutionSessions.bind(
    client: client,
    serviceId: service,
    stillAuthorized: current,
  );
  try {
    final choices = await read.workspaces();
    if (choices.isEmpty) throw const WorkToolFailure('这台电脑还没有可选的工作区。');
    if (!context.mounted) return null;
    final workspace = await AppCenterDialog.showBuilder<DshWorkspaceChoice>(
      context,
      builder: (dialog) => AppCenterDialog(
        title: '选择 DSH 工作区',
        subtitle: port.activeHostLabel,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final ws in choices)
                PartnerActionRow(
                  icon: AppIcons.folder,
                  title: ws.title.isEmpty ? path.basename(ws.path) : ws.title,
                  subtitle: ws.path,
                  onTap: () => Navigator.pop(dialog, ws),
                ),
            ],
          ),
        ),
      ),
    );
    if (workspace == null || !context.mounted) return null;
    final sourceId = desktopToolScope([
      service,
      workspace.workspaceId,
      workspace.path,
    ]);
    if (previous != null && previous['sourceId'] != sourceId) {
      throw const WorkToolFailure('请选择原会话所在的电脑和工作区。');
    }
    final resume = previous?['sessionId'] as String?;
    final options = await practices?.preview(
      workspace.workspaceId,
      remote: true,
    );
    if (!context.mounted || !current()) return null;
    final choice = await showDesktopToolReview(
      context,
      'dsh',
      workspace.path,
      detail,
      resume: resume != null,
      program: port.activeHostLabel,
      practices: options ?? const [],
    );
    if (choice == null || !current()) return null;
    practices?.select(choice.practiceIds);
    allowed = true;
    DshExecutionSessions? writer;
    return (
      sourceId: sourceId,
      provider: 'dsh',
      resume: resume,
      prompt: resume == null ? choice.text : null,
      open: (active) => DesktopToolGuard.open(
        request,
        provider: 'dsh',
        root: sourceId,
        path: workspace.path,
        writable: true,
        launch: () async {
          final sessions = writer = await DshExecutionSessions.bind(
            client: client,
            serviceId: service,
            stillAuthorized: () => allowed && active() && current(),
            authorization: const DshExecutionAuthorization.desktopControl(),
          );
          final same = (await sessions.workspaces())
              .where(
                (w) =>
                    w.workspaceId == workspace.workspaceId &&
                    w.path == workspace.path,
              )
              .single;
          return DshWorkPort.open(
            sessions: sessions,
            workspace: same,
            operationId: const Uuid().v4(),
            resume: resume,
          );
        },
      ),
      release: () {
        allowed = false;
        writer?.revoke();
      },
    );
  } finally {
    read.revoke();
  }
}
