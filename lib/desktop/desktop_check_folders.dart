import 'dart:async';

import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';

import '../core/extensions/context_extension.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/app_spacing.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_center_dialog.dart';
import '../widgets/common/app_confirm_dialog.dart';
import '../widgets/common/partner_surface.dart';
import 'desktop_file_browser.dart';
import 'desktop_lead_registry.dart';
import 'local_rpc_types.dart';

class DesktopCheckFolders extends StatefulWidget {
  const DesktopCheckFolders({
    super.key,
    required this.request,
    this.pickFolder = DesktopFileBrowser.folder,
  });

  final DesktopRpcRequest request;
  final Future<String?> Function(BuildContext) pickFolder;

  @override
  State<DesktopCheckFolders> createState() => _DesktopCheckFoldersState();
}

class _DesktopCheckFoldersState extends State<DesktopCheckFolders> {
  static const _access =
      '只有另行获准“负责人只读检查”的已配对手机，才能查看这里的目录路径和负责人名册，'
      '并为工作区长期任命负责人。';
  static const _use =
      '手机可让本机 Codex 读取和分析所选目录中的文件。检查时会把负责人的职责和相关约定发给 Codex，'
      '结果可回传手机，可能消耗本机账号额度。';
  static const _limits = '仅允许读取，不允许修改文件。文件夹观察需单独授权，原有观察授权不变。';

  List<RpcValues>? _items;
  int _version = 0;
  bool _busy = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load({String? message}) async {
    if (!_busy) setState(() => _busy = true);
    try {
      final result = await widget.request('checks.folders', const {});
      if (!mounted) return;
      setState(() {
        _version = result['version'] as int;
        _items = (result['items'] as List).cast<RpcValues>();
        _error = message;
        _busy = false;
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _error = '暂时无法核对授权，请重新读取。';
        _items = null;
        _busy = false;
      });
    }
  }

  Future<void> _change([RpcValues? item]) async {
    if (_busy || _items == null) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final adding = item == null;
    var sent = false;
    try {
      final RpcValues target;
      final String path;
      if (item == null) {
        final selected = await widget.pickFolder(context);
        if (!mounted || selected == null) return;
        final preview = await widget.request('checks.folders', {
          'path': selected,
        });
        if (!mounted) return;
        if (preview['version'] != _version) throw LocalRpcError.conflict;
        path = preview['path'] as String;
        target = {'previewId': preview['previewId'], 'confirmed': true};
      } else {
        path = item['path'] as String;
        target = {'grantId': item['grantId']};
      }
      final approved = await AppConfirmDialog.show(
        context,
        title: adding ? '允许手机只读检查此文件夹？' : '撤销此文件夹的只读检查授权？',
        content: adding
            ? '$path\n\n$_access\n\n$_use\n\n$_limits'
            : '$path\n\n撤销后，手机不能再用这次授权发起检查。原有文件夹观察和长期分工不变。',
        confirmLabel: adding ? '允许只读检查' : '撤销授权',
        confirmKey: const ValueKey('workspace.checks.confirm'),
        destructive: !adding,
      );
      if (!mounted || approved != true) return;
      sent = true;
      await widget.request(adding ? 'checks.grant' : 'checks.revoke', {
        'operationId': const Uuid().v4(),
        'expectedVersion': _version,
        ...target,
      });
      if (mounted) await _load();
    } on Object catch (error) {
      if (!mounted) return;
      final message = switch (error) {
        LocalRpcError.conflict => '目录或授权已变化，或此目录已添加。请核对列表后重新选择。',
        LocalRpcError.tooLarge => '授权已达上限，请先撤销不再使用的文件夹。',
        LocalRpcError.denied || LocalRpcError.invalidParams when adding =>
          '请选择可用的本机项目文件夹。不能选择磁盘根目录、系统目录、链接、私人资料库及其上级或子目录。',
        _ => sent ? '未能确认操作结果，请核对授权列表。' : '无法核对所选文件夹，请重新选择。',
      };
      await _load(message: message);
    } finally {
      if (mounted && _busy) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final items = _items;
    final theme = Theme.of(context);
    return AppCenterDialog(
      title: '手机只读检查',
      maxHeightFraction: AppCenterDialog.heightTall,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(_access),
          const SizedBox(height: AppSpacing.sm),
          const Text(_use),
          const SizedBox(height: AppSpacing.sm),
          Text(
            _limits,
            style: theme.textTheme.bodySmall?.copyWith(
              color: context.tokenColors.textSecondary,
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
          Wrap(
            spacing: AppSpacing.sm,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              AppButton(
                key: const ValueKey('workspace.checks.add'),
                icon: AppIcons.folderPlus,
                label: '选择本机文件夹',
                onPressed: _busy || items == null ? null : () => _change(),
              ),
              AppButton(
                key: const ValueKey('workspace.checks.refresh'),
                variant: AppButtonVariant.neutralText,
                label: '重新读取',
                onPressed: _busy ? null : () => _load(),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.md),
          if (_busy && items == null) const LinearProgressIndicator(),
          if (_error case final message?)
            Text(
              message,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
          if (items != null && items.isEmpty) const Text('还没有授权手机检查任何文件夹。'),
          if (items != null)
            for (final item in items)
              PartnerActionRow(
                title: item['path'] as String,
                subtitle: item['available'] == true
                    ? '已授权只读检查'
                    : '无法核对原目录，暂不能检查。可撤销后重新选择。',
                trailing: AppButton(
                  key: ValueKey('workspace.checks.revoke.${item['grantId']}'),
                  variant: AppButtonVariant.neutralText,
                  label: '撤销',
                  onPressed: _busy ? null : () => _change(item),
                ),
              ),
        ],
      ),
    );
  }
}
