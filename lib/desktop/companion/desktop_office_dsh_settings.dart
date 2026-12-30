import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_center_dialog.dart';
import '../../widgets/common/app_choice_field.dart';
import '../../widgets/common/app_confirm_dialog.dart';
import '../../widgets/common/partner_surface.dart';
import '../desktop_account.dart';
import '../desktop_account_form.dart';
import '../executors/work_tool_port.dart';
import '../local_rpc_types.dart';
import '../storage_root.dart';
import 'desktop_dsh_host.dart';
import 'desktop_office_dsh_dialog.dart';

Future<void> showDesktopDshSettings(
  BuildContext context,
  DesktopWorkCall request,
  String? root, {
  DesktopAccount? account,
}) => AppCenterDialog.showBuilder<void>(
  context,
  builder: (_) => _Settings(request: request, initial: root, account: account),
  barrierDismissible: false,
);

class _Settings extends StatefulWidget {
  const _Settings({required this.request, required this.initial, this.account});
  final DesktopAccount? account;
  final DesktopWorkCall request;
  final String? initial;
  @override
  State<_Settings> createState() => _SettingsState();
}

class _SettingsState extends State<_Settings> {
  late final account =
      widget.account ?? DesktopAccount.device(DesktopChannel.current.name);
  late String? root = widget.initial;
  List<RpcValues> roots = const [];
  String? accountLabel, error;
  RpcValues? target;
  int? revision;
  bool pending = false, remembered = false;
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _run(Future<void> Function() change) async {
    if (pending) return;
    setState(() {
      pending = true;
      error = null;
    });
    try {
      await change();
    } on WorkToolFailure catch (e) {
      error = e.message;
    } catch (_) {
      error = '无法确认更改结果，请重新核对电脑和账号。';
    } finally {
      if (mounted) await _load(keepError: true);
    }
  }

  Future<void> _load({bool keepError = false}) async {
    setState(() {
      pending = true;
      if (!keepError) error = null;
      remembered = false;
      target = null;
    });
    try {
      final login = await account.currentUser();
      accountLabel = login == null
          ? null
          : '${login.account} · ${login.serverUrl.origin}';
      final response = await widget.request('office.request', {
        'action': 'list',
      });
      roots = (response['roots'] as List).cast<RpcValues>();
      if (root == null && roots.length == 1) {
        root = roots.single['rootId'] as String;
      }
      if (!roots.any((item) => item['rootId'] == root)) {
        root = null;
        return;
      }
      final selected = root!;
      remembered = await officeDshRemembered(widget.request, selected);
      final result = await widget.request('office.request', {
        'action': 'tools',
        'root': selected,
      });
      revision = result['revision'] as int?;
      target = (result['tools'] as List).cast<RpcValues>().singleWhere(
        (tool) => tool['provider'] == 'dsh',
      );
    } catch (_) {
      error ??= '暂时无法读取 DSH 连接，请检查电脑后台。';
    } finally {
      if (mounted) setState(() => pending = false);
    }
  }

  Future<void> _login() async {
    final ok = await AppCenterDialog.showBuilder<bool>(
      context,
      builder: (dialog) => DesktopAccountForm(
        account: account,
        serverHint: '在目标电脑的 DSH 中打开「远程连接管理」，核对服务地址。',
        onSignedIn: () => Navigator.pop(dialog, true),
        builder: (body, actions) => AppCenterDialog(
          title: '登录 DSH 连接服务',
          subtitle: '使用目标 DSH 电脑上的同一服务和账号。',
          formWidth: true,
          actions: actions,
          child: body,
        ),
      ),
    );
    if (mounted && ok == true) await _load();
  }

  Future<void> _revoke({bool logout = false}) async {
    final yes = await AppConfirmDialog.show(
      context,
      title: logout ? '退出 DSH 账号？' : '撤销这个工作区的授权？',
      content: logout
          ? '将断开远程 DSH 并清除本账号记住的工作区授权。手机与电脑的配对不变。'
          : '新任务将不再发往这台远程主机。已提交的工作可能仍在运行。',
      confirmLabel: logout ? '退出账号' : '撤销',
    );
    if (!mounted || yes != true) return;
    await _run(() async {
      await revokeOfficeDsh(widget.request, logout ? null : root!);
      if (logout) {
        await disconnectDesktopDshHost();
        await account.signOut();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final selected = root;
    final connected = target?['available'] == true && target?['local'] != true;
    final local = target?['localEnabled'] == true;
    final blocked = target?['allowed'] != true || target?['enabled'] != true;
    return AppCenterDialog(
      formWidth: true,
      title: '远程主机与工作区',
      showClose: !pending,
      subtitle: '为选定的工作区指定远程 DSH，其他工作区不受影响。',
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (pending) const LinearProgressIndicator(),
          if (roots.isNotEmpty)
            AppChoiceField<String>(
              label: '灵伙伴工作区',
              value: root,
              hint: '选择工作区',
              options: {
                for (final item in roots)
                  item['rootId'] as String: item['name'] as String,
              },
              onChanged: pending
                  ? null
                  : (id) {
                      root = id;
                      _load();
                    },
            )
          else if (!pending)
            const Text('请先从会话目录添加一个工作区。'),
          if (selected != null && roots.any((r) => r['rootId'] == selected))
            Padding(
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
              child: SelectableText(
                roots.firstWhere((r) => r['rootId'] == selected)['path']
                        as String? ??
                    '',
                style: context.textTheme.bodySmall,
              ),
            ),
          PartnerActionRow(
            title: accountLabel == null ? '登录远程 DSH 服务' : '远程 DSH 账号',
            icon: AppIcons.remoteHost,
            subtitle: accountLabel ?? '用目标电脑「远程连接管理」中的服务和账号登录。',
            onTap: pending || accountLabel != null ? null : _login,
            trailing: accountLabel == null
                ? null
                : AppButton(
                    label: '退出',
                    variant: AppButtonVariant.neutralText,
                    size: AppButtonSize.small,
                    onPressed: pending ? null : () => _revoke(logout: true),
                  ),
          ),
          if (selected != null && target != null) ...[
            if (local)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
                child: Text(
                  connected || remembered
                      ? '撤销远程授权后，新任务会自动改用本机 DSH。'
                      : '指定远程主机后，这个工作区的新任务将优先使用远程 DSH。',
                ),
              ),
            if (connected)
              PartnerActionRow(
                title: target!['host'] as String,
                subtitle: target!['workspace'] as String,
                icon: AppIcons.folder,
              ),
            if (target!['enabled'] == false && revision != null)
              AppButton(
                label: '启用 DSH 工具',
                onPressed: pending
                    ? null
                    : () => _run(() async {
                        final reply = await widget.request('office.request', {
                          'action': 'configureTools',
                          'provider': 'dsh',
                          'revision': revision,
                          'enabled': true,
                        });
                        if (reply['error'] case final String message) {
                          throw WorkToolFailure(message);
                        }
                      }),
              )
            else if (blocked)
              Text(target!['reason'] as String? ?? '请先启用 DSH，并核对当前工作区权限。'),
            if (!connected && remembered && !blocked)
              AppButton(
                label: '恢复已授权的连接',
                onPressed: pending
                    ? null
                    : () => _run(() async {
                        if (!await restoreOfficeDsh(widget.request, selected)) {
                          throw const WorkToolFailure('请重新核对 DSH 账号、主机和工作区。');
                        }
                      }),
              ),
            if (accountLabel != null && !blocked)
              AppButton(
                label: connected || remembered ? '重新选择主机和工作区' : '选择主机和工作区',
                variant: connected || remembered
                    ? AppButtonVariant.neutralText
                    : AppButtonVariant.primary,
                onPressed: pending
                    ? null
                    : () => _run(() async {
                        await confirmOfficeDsh(
                          context,
                          widget.request,
                          selected,
                        );
                      }),
              ),
            if (remembered || connected)
              AppButton(
                label: '撤销这个工作区的授权',
                variant: AppButtonVariant.neutralText,
                onPressed: pending ? null : _revoke,
              ),
          ],
          if (error != null) ...[
            Text(
              error!,
              style: context.textTheme.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.error,
              ),
            ),
            AppButton(
              label: '重新核对',
              variant: AppButtonVariant.neutralText,
              onPressed: pending ? null : _load,
            ),
          ],
        ],
      ),
    );
  }
}
