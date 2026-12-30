import 'package:dsh_remote/dsh_remote.dart';
import 'package:flutter/material.dart';

import '../../app/runtime/app_runtime_container.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../widgets/common/app_center_dialog.dart';
import '../../widgets/common/app_dialog_actions.dart';
import '../../widgets/common/partner_surface.dart';
import '../executors/dsh_execution_port.dart';
import '../executors/dsh_execution_write_grant.dart';
import '../executors/work_tool_port.dart';
import '../local_rpc_types.dart';
import '../storage_root.dart';
import 'desktop_dsh_host.dart';
import 'desktop_office_dsh_resolver.dart';

Future<void> revokeOfficeDsh(DesktopWorkCall request, [String? root]) async {
  final result = await request('office.request', {
    'action': 'dshMapping',
    'request': 'revoke',
    'root': ?root,
  });
  if (result['ok'] != true) throw const WorkToolFailure('未能确认撤销，请检查电脑后台。');
}

Future<void> disconnectOfficeDsh(DesktopWorkCall request) async {
  final result = await request('office.request', const {
    'action': 'dshMapping',
    'request': 'disconnect',
  });
  if (result['ok'] != true) throw const WorkToolFailure('未能断开后台连接。');
}

Future<bool> officeDshRemembered(DesktopWorkCall request, String root) async {
  final result = await request('office.request', {
    'action': 'dshMapping',
    'request': 'remembered',
    'root': root,
  });
  return result['remembered'] == true;
}

Future<bool> restoreOfficeDsh(DesktopWorkCall request, String root) async {
  if (AppRuntimeContainer.instance.remoteSessionPort?.isHostConnected == true) {
    throw const WorkToolFailure('请先断开窗口中的 DSH 连接。');
  }
  final result = await request('office.request', {
    'action': 'dshMapping',
    'request': 'restore',
    'root': root,
  });
  final id = result['id'];
  return id is String && await _wait(request, id, result);
}

Future<bool> _wait(DesktopWorkCall request, String id, RpcValues result) async {
  final elapsed = Stopwatch()..start();
  while (result['pending'] == true) {
    if (elapsed.elapsed > const Duration(seconds: 80)) return false;
    await Future<void>.delayed(const Duration(milliseconds: 500));
    result = await request('office.request', {
      'action': 'dshMapping',
      'request': 'status',
      'id': id,
    });
  }
  return result['ok'] == true;
}

Future<bool> _confirm(
  BuildContext context,
  String title,
  String button,
  Widget body,
) async =>
    await AppCenterDialog.showBuilder<bool>(
      context,
      builder: (dialog) => AppCenterDialog(
        title: title,
        actions: AppDialogActions(
          confirmLabel: button,
          onConfirm: () => Navigator.pop(dialog, true),
          onCancel: () => Navigator.pop(dialog),
        ),
        child: body,
      ),
    ) ==
    true;

/// Call from local workspace settings with the registered root ID.
/// Refresh tools even on cancellation after a host switch.
Future<bool> confirmOfficeDsh(
  BuildContext context,
  DesktopWorkCall request,
  String root,
) async {
  const changed = WorkToolFailure('连接或工作区已变化，请重新选择 DSH 电脑。');
  Future<RpcValues> call(String step, RpcValues args) => request(
    'office.request',
    {'action': 'dshMapping', 'request': step, ...args},
  );
  if (!await _confirm(
    context,
    '连接 DSH 电脑',
    '选择电脑',
    const Text('同一设备只能连接一台 DSH 主机。继续会断开当前后台连接，保留已记住的工作区。不会停止已提交的工作。'),
  )) {
    return false;
  }
  await disconnectOfficeDsh(request);
  final preview = await call('prepare', {'root': root});
  final local = preview['path'];
  final id = preview['id'];
  if (local is! String || id is! String) throw changed;
  if (!context.mounted || !await connectDesktopDshHost(context)) return false;
  final runtime = AppRuntimeContainer.instance;
  final port = runtime.remoteSessionPort;
  final client = port?.client;
  if (port == null || client == null) throw changed;
  final generation = client.mux.generation;
  final hostId = port.activeHostId;
  bool current() =>
      identical(runtime.remoteSessionPort, port) &&
      port.isHostConnected &&
      identical(port.client, client) &&
      identical(client.mux.generation, generation) &&
      port.activeHostId == hostId;
  final owner = await port.account.currentUser();
  final host = (await port.account.listHosts())
      .where((h) => h.id == hostId)
      .singleOrNull;
  if (owner == null ||
      host == null ||
      !host.online ||
      host.trust != RemoteHostTrust.pinned ||
      !current()) {
    throw changed;
  }
  final key = officeHostChoice(owner, host);
  final read = await DshExecutionSessions.bind(
    client: client,
    stillAuthorized: current,
    serviceId: DshExecutionWriteGrant.scope(
      channel: DesktopChannel.current.name,
      accountId: owner.account,
      origin: owner.serverUrl.toString(),
      hostId: host.id,
    ),
  );
  final String choice;
  var remember = true;
  try {
    final choices = await read.workspaces();
    if (choices.isEmpty) throw const WorkToolFailure('这台电脑没有可选的 DSH 工作区。');
    if (!context.mounted) return false;
    final workspace = await AppCenterDialog.showBuilder<DshWorkspaceChoice>(
      context,
      builder: (dialog) => AppCenterDialog(
        title: '选择对应的 DSH 工作区',
        subtitle: officeHostLabel(host),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final ws in choices)
              PartnerActionRow(
                icon: AppIcons.folder,
                title: ws.title.isEmpty ? ws.path : ws.title,
                subtitle: ws.path,
                onTap: () => Navigator.pop(dialog, ws),
              ),
          ],
        ),
      ),
    );
    if (workspace == null || !context.mounted) return false;
    if (!read.isLive ||
        RegExp(
          r'[\x00-\x1f\x7f-\x9f\u061c\u200b-\u200f\u2028-\u202e\u2066-\u2069]',
        ).hasMatch(workspace.path)) {
      throw changed;
    }
    choice = officeWorkspaceChoice(key, workspace);
    final approved = await _confirm(
      context,
      '允许后台控制 DSH',
      '确认并授权',
      Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('${officeHostLabel(host)} · ${host.fingerprint}'),
          Text('${owner.account} · ${owner.serverUrl.origin}'),
          const SizedBox(height: AppSpacing.lg),
          const Text('本机工作区'),
          SelectableText(local),
          const SizedBox(height: AppSpacing.md),
          const Text('DSH 工作区'),
          SelectableText(workspace.path),
          const SizedBox(height: AppSpacing.lg),
          if (local != workspace.path) const Text('两个位置不同，请核对目标目录及其内容。'),
          const Text('允许后台在所选 DSH 工作区创建、继续和停止会话。审批在 DSH 主机上处理。'),
          const SizedBox(height: AppSpacing.md),
          StatefulBuilder(
            builder: (_, refresh) => CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              title: const Text('记住此工作区'),
              subtitle: Text(
                remember
                    ? '允许重启后重新连接同一主机和目录。仅在本机保存授权摘要，可随时撤销。'
                    : '仅本次后台运行有效，并清除此工作区之前记住的授权。',
              ),
              value: remember,
              onChanged: (value) => refresh(() => remember = value == true),
            ),
          ),
        ],
      ),
    );
    if (!approved || !context.mounted) return false;
    if (!read.isLive) throw changed;
  } finally {
    read.revoke();
  }
  await disconnectDesktopDshHost();
  final result = await call('confirm', {
    'root': root,
    'id': id,
    'digest': key,
    'option': choice,
    'kind': remember ? 'remember' : 'once',
  });
  if (!await _wait(request, id, result)) throw changed;
  return true;
}
