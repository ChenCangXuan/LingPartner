/// 电脑工作区管理页（v1.7-W2）：
/// - 列出电脑上已登记的工作区，跳过「全部对话」这类虚拟项，依据
///   `docs/spec/08-界面与在场.md` §8.17.1 的 L2 层级（返回去向工作台）；
/// - 支持新建（填电脑上的目录路径）、重命名与移除登记，动作成功后通知上一层刷新；
/// - 移除登记只清这份名单，电脑上的目录与会话都不动。
library;

import 'dart:async';

import 'package:dsh_client/dsh_client.dart' show Workspace;
import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_spacing.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_dialog_actions.dart';
import '../../widgets/common/app_center_dialog.dart';
import '../../widgets/common/app_confirm_dialog.dart';
import '../../widgets/common/app_empty_state.dart';
import '../../widgets/common/app_input.dart';
import '../../widgets/common/app_toast.dart';
import '../../widgets/common/app_top_bar.dart';
import 'remote_detail_widgets.dart';
import 'remote_editorial_tokens.dart';
import '../../devtest/automation_keys.dart';
import '../../remote/remote_drawer_layout_store.dart';
import 'drawer/remote_drawer_family_logic.dart';
import 'remote_workbench_models.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 电脑工作区管理页。
class RemoteWorkspaceManagePage extends StatefulWidget {
  const RemoteWorkspaceManagePage({
    super.key,
    required this.gateway,
    required this.workspaces,
    required this.onChanged,
    this.onSelectWorkspace,
  });

  /// 远控网关，承担工作区的新建 / 重命名 / 移除登记。
  final RemoteWorkbenchGateway gateway;

  /// 已登记的工作区（可能含「全部对话」虚拟项）。
  final List<RemoteWorkspacePreference> workspaces;

  /// 任一动作成功后的刷新通知，由上一层决定怎么重新取数。
  final VoidCallback onChanged;

  /// 可选：选中某个工作区后的回调，为空时整行不可点。
  final ValueChanged<String>? onSelectWorkspace;

  @override
  State<RemoteWorkspaceManagePage> createState() =>
      _RemoteWorkspaceManagePageState();
}

class _RemoteWorkspaceManagePageState extends State<RemoteWorkspaceManagePage> {
  List<RemoteWorkspacePreference> _workspaces =
      const <RemoteWorkspacePreference>[];
  bool _busy = false;

  /// 用户拖过的显式顺序：列表按它排，与抽屉工作区树同源。
  List<String> _order = const <String>[];

  final RemoteDrawerLayoutStore _layoutStore = RemoteDrawerLayoutStore();

  /// 布局按「真连上那台」分账，未连接时回落到当前主机 id。
  String? get _layoutHostId {
    final String? id =
        widget.gateway.connectedHostId ?? widget.gateway.activeHostId;
    return (id == null || id.trim().isEmpty) ? null : id;
  }

  @override
  void initState() {
    super.initState();
    _workspaces = _realWorkspaces(widget.workspaces);
    unawaited(_loadOrder());
  }

  Future<void> _loadOrder() async {
    final String? hostId = _layoutHostId;
    if (hostId == null) return;
    final RemoteDrawerLayout layout = await _layoutStore.read(hostId);
    if (!mounted || layout.order.isEmpty) return;
    setState(() => _order = layout.order);
  }

  /// 恢复默认顺序：只清用户拖拽顺序，收起状态不动。
  Future<void> _resetOrder() async {
    final String? hostId = _layoutHostId;
    if (_busy || hostId == null) return;
    await _layoutStore.resetOrder(hostId);
    if (!mounted) return;
    setState(() => _order = const <String>[]);
    AppToast.show(context, message: '已恢复默认顺序');
  }

  @override
  void didUpdateWidget(covariant RemoteWorkspaceManagePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.workspaces, widget.workspaces)) {
      _workspaces = _realWorkspaces(widget.workspaces);
    }
  }

  /// 只保留真实工作区，跳过「全部对话」虚拟项。
  static List<RemoteWorkspacePreference> _realWorkspaces(
    List<RemoteWorkspacePreference> all,
  ) {
    return all
        .where((RemoteWorkspacePreference item) => !item.isAll)
        .toList(growable: false);
  }

  Future<void> _createWorkspace() async {
    if (_busy) {
      return;
    }
    final String? path = await AppCenterDialog.showWithTitle<String>(
      context,
      title: '添加工作区',
      subtitle: '填电脑上已有的目录，会话就会归到这个目录下。',
      child: const _WorkspaceFormDialog(
        hint: '电脑上的目录路径',
        confirmLabel: '添加',
        fieldKey: ValueKey<String>('remote.workspace.create.field'),
      ),
    );
    if (!mounted) {
      return;
    }
    final String target = (path ?? '').trim();
    if (target.isEmpty) {
      return;
    }
    setState(() => _busy = true);
    try {
      final Workspace created = await widget.gateway.createWorkspace(target);
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _workspaces = <RemoteWorkspacePreference>[
          ..._workspaces,
          RemoteWorkspacePreference(
            workspaceId: created.workspaceId,
            title: created.title,
            path: created.path,
            sessionCount: created.sessionIds.length,
            isAll: false,
          ),
        ];
      });
      widget.onChanged();
      AppToast.show(context, message: '已添加工作区');
    } on Object {
      if (!mounted) {
        return;
      }
      setState(() => _busy = false);
      AppToast.show(
        context,
        message: '没建成，确认这个目录在电脑上存在',
        type: ToastType.error,
      );
    }
  }

  Future<void> _renameWorkspace(RemoteWorkspacePreference workspace) async {
    if (_busy) {
      return;
    }
    final String? title = await AppCenterDialog.showWithTitle<String>(
      context,
      title: '重命名工作区',
      subtitle: '只改这份名单里显示的名字，电脑上的目录不变。',
      child: _WorkspaceFormDialog(
        initialText: workspace.displayTitle,
        hint: '工作区名称',
        confirmLabel: '保存',
        fieldKey: const ValueKey<String>('remote.workspace.rename.field'),
      ),
    );
    if (!mounted) {
      return;
    }
    final String next = (title ?? '').trim();
    if (next.isEmpty || next == workspace.displayTitle) {
      return;
    }
    setState(() => _busy = true);
    try {
      await widget.gateway.renameWorkspace(workspace.workspaceId, next);
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _workspaces = _workspaces
            .map(
              (RemoteWorkspacePreference item) =>
                  item.workspaceId == workspace.workspaceId
                  ? RemoteWorkspacePreference(
                      workspaceId: item.workspaceId,
                      title: next,
                      path: item.path,
                      sessionCount: item.sessionCount,
                      isAll: false,
                    )
                  : item,
            )
            .toList(growable: false);
      });
      widget.onChanged();
      AppToast.show(context, message: '已重命名');
    } on Object {
      if (!mounted) {
        return;
      }
      setState(() => _busy = false);
      AppToast.show(context, message: '名字没改成，稍后再试一次', type: ToastType.error);
    }
  }

  Future<void> _deleteWorkspace(RemoteWorkspacePreference workspace) async {
    if (_busy) {
      return;
    }
    final bool? confirmed = await AppConfirmDialog.show(
      context,
      title: '删除这个工作区？',
      content: '只会从这台电脑的工作区列表里移除登记，电脑上的目录和会话都不会被删除。',
      confirmLabel: '删除',
      destructive: true,
      irreversible: true,
    );
    if (!mounted || confirmed != true) {
      return;
    }
    setState(() => _busy = true);
    try {
      await widget.gateway.deleteWorkspace(workspace.workspaceId);
      if (!mounted) {
        return;
      }
      setState(() {
        _busy = false;
        _workspaces = _workspaces
            .where(
              (RemoteWorkspacePreference item) =>
                  item.workspaceId != workspace.workspaceId,
            )
            .toList(growable: false);
      });
      widget.onChanged();
      AppToast.show(context, message: '已移除工作区登记');
    } on Object {
      if (!mounted) {
        return;
      }
      setState(() => _busy = false);
      AppToast.show(context, message: '没移除成，稍后再试一次', type: ToastType.error);
    }
  }

  void _selectWorkspace(RemoteWorkspacePreference workspace) {
    final ValueChanged<String>? onSelect = widget.onSelectWorkspace;
    if (onSelect == null) {
      return;
    }
    onSelect(workspace.workspaceId);
    Navigator.of(context).maybePop();
  }

  @override
  Widget build(BuildContext context) {
    // 顺序与抽屉同源：活跃置顶 → 用户拖过的顺序 → 未排序（这里拿不到活跃态，
    // 活跃段退化为按用户顺序，不会和抽屉顺序打架）。
    final List<RemoteWorkspacePreference> ordered =
        sortRemoteWorkspacePreferences(_workspaces, order: _order);
    return Scaffold(
      body: Column(
        children: <Widget>[
          AppTopBar(title: '工作区管理', leading: AppTopBarButton.back(context)),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.pageMargin,
              AppSpacing.sm,
              AppSpacing.pageMargin,
              AppSpacing.sm,
            ),
            child: AppButton(
              label: '添加工作区',
              icon: AppIcons.folderPlus,
              width: AppButtonWidth.fill,
              onPressed: _createWorkspace,
            ),
          ),
          Expanded(
            child: ordered.isEmpty
                ? const AppEmptyState(
                    icon: AppIcons.folderOpen,
                    title: '还没有工作区',
                    description: '点上方按钮，填一个电脑上已有的目录，会话就会按目录归在一起。',
                  )
                : ListView.separated(
                    padding: const EdgeInsets.fromLTRB(
                      AppSpacing.pageMargin,
                      AppSpacing.xs,
                      AppSpacing.pageMargin,
                      AppSpacing.xl,
                    ),
                    itemCount: ordered.length,
                    separatorBuilder: (_, _) => const RemoteDivider(),
                    itemBuilder: (BuildContext context, int index) {
                      final RemoteWorkspacePreference workspace =
                          ordered[index];
                      return _WorkspaceRow(
                        workspace: workspace,
                        onSelect: widget.onSelectWorkspace == null
                            ? null
                            : () => _selectWorkspace(workspace),
                        onRename: () => _renameWorkspace(workspace),
                        onDelete: () => _deleteWorkspace(workspace),
                      );
                    },
                  ),
          ),
          if (_order.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.pageMargin,
                0,
                AppSpacing.pageMargin,
                AppSpacing.md,
              ),
              child: AppButton(
                key: AutomationKeys.remoteWorkspaceResetOrder,
                variant: AppButtonVariant.neutral,
                width: AppButtonWidth.fill,
                icon: AppIcons.undo,
                label: '恢复默认顺序',
                onPressed: _busy ? null : () => unawaited(_resetOrder()),
              ),
            ),
        ],
      ),
    );
  }
}

/// 新建 / 重命名共用的小表单：一个输入框 + 取消 / 确认。
///
/// 输入控制器由本组件自己持有，并在退场动画结束后随状态一起释放：
/// 若交给页面在 await 之后立刻释放，弹窗尚未完全拆除时输入框会继续使用它。
class _WorkspaceFormDialog extends StatefulWidget {
  const _WorkspaceFormDialog({
    required this.hint,
    required this.confirmLabel,
    required this.fieldKey,
    this.initialText = '',
  });

  /// 预填内容，重命名时带当前标题。
  final String initialText;
  final String hint;
  final String confirmLabel;
  final Key fieldKey;

  @override
  State<_WorkspaceFormDialog> createState() => _WorkspaceFormDialogState();
}

class _WorkspaceFormDialogState extends State<_WorkspaceFormDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.initialText,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        AppInput(
          key: widget.fieldKey,
          controller: _controller,
          hint: widget.hint,
          autofocus: true,
          isDense: true,
        ),
        const SizedBox(height: AppSpacing.lg),
        AppDialogActions(
          confirmLabel: widget.confirmLabel,
          onConfirm: () => Navigator.of(context).pop(_controller.text.trim()),
          onCancel: () => Navigator.of(context).pop(),
        ),
      ],
    );
  }
}

/// 单个工作区行：标题 + 路径 + 会话数，右侧两枚 48dp 图标动作。
class _WorkspaceRow extends StatelessWidget {
  const _WorkspaceRow({
    required this.workspace,
    required this.onRename,
    required this.onDelete,
    this.onSelect,
  });

  final RemoteWorkspacePreference workspace;
  final VoidCallback onRename;
  final VoidCallback onDelete;
  final VoidCallback? onSelect;

  @override
  Widget build(BuildContext context) {
    final type = RemoteEditorialTokens(context.tokenColors);
    final String path = workspace.path.trim();
    return RemotePaperItem(
      onTap: onSelect,
      child: Row(
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  workspace.displayTitle,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: type.heading,
                ),
                const SizedBox(height: AppSpacing.half),
                Text(
                  path.isEmpty ? '未记录路径' : path,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: type.note,
                ),
                const SizedBox(height: AppSpacing.half),
                Text('${workspace.sessionCount} 条会话', style: type.note),
              ],
            ),
          ),
          const SizedBox(width: AppSpacing.xs),
          RemoteIconAction(
            icon: AppIcons.edit,
            label: '重命名工作区',
            onPressed: onRename,
          ),
          RemoteIconAction(
            icon: AppIcons.delete,
            label: '删除工作区',
            onPressed: onDelete,
          ),
        ],
      ),
    );
  }
}
