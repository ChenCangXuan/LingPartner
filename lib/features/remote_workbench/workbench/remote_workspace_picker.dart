/// 新建会话的工作区选择：先选这台电脑上已登记的工作区，或现场浏览真实目录并登记。
///
/// 只接受电脑端返回的路径：浏览走 `listDirectory`，登记走 `createWorkspace`；
/// 不提供手填裸路径直接建会话的退路，避免会话没有工作区归属。
library;

import 'dart:async';

import 'package:dsh_client/dsh_client.dart' show DirectoryListing, Workspace;
import 'package:flutter/material.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../widgets/common/app_bottom_sheet.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_empty_state.dart';
import '../../../widgets/common/app_input.dart';
import '../remote_detail_widgets.dart';

/// 选好的工作区：`created` 表示这是刚登记出来的新工作区。
@immutable
class RemoteWorkspaceChoice {
  const RemoteWorkspaceChoice({
    required this.workspaceId,
    required this.title,
    required this.path,
    this.created = false,
  });

  final String workspaceId;
  final String title;
  final String path;
  final bool created;
}

String remoteTailName(String path) {
  final String clean = path.replaceAll('\\', '/');
  final List<String> parts = clean
      .split('/')
      .where((String p) => p.isNotEmpty)
      .toList();
  return parts.isEmpty ? path : parts.last;
}

/// 打开工作区选择面板；取消返回 null，不动当前会话与草稿。
///
/// 只依赖「列目录」和「登记目录」两件事，不把整个网关拖进来：
/// 面板本身与传输层无关，取证场景也能直接用。
Future<RemoteWorkspaceChoice?> showRemoteWorkspacePicker(
  BuildContext context, {
  required Future<DirectoryListing> Function(String? path) listDirectory,
  required Future<Workspace> Function(String path) createWorkspace,
  required List<Workspace> workspaces,
  String? preselectId,
}) {
  return AppBottomSheet.show<RemoteWorkspaceChoice>(
    context,
    title: '这条会话在哪个目录',
    subtitle: '发送第一条消息时才在电脑上创建会话',
    child: _RemoteWorkspaceSheet(
      listDirectory: listDirectory,
      createWorkspace: createWorkspace,
      workspaces: workspaces,
      preselectId: preselectId,
    ),
  );
}

class _RemoteWorkspaceSheet extends StatefulWidget {
  const _RemoteWorkspaceSheet({
    required this.listDirectory,
    required this.createWorkspace,
    required this.workspaces,
    this.preselectId,
  });

  final Future<DirectoryListing> Function(String? path) listDirectory;
  final Future<Workspace> Function(String path) createWorkspace;
  final List<Workspace> workspaces;
  final String? preselectId;

  @override
  State<_RemoteWorkspaceSheet> createState() => _RemoteWorkspaceSheetState();
}

class _RemoteWorkspaceSheetState extends State<_RemoteWorkspaceSheet> {
  final TextEditingController _jump = TextEditingController();
  bool _browsing = false;
  bool _loading = false;
  String? _error;
  DirectoryListing? _listing;
  bool _registering = false;
  String? _registerError;

  @override
  void dispose() {
    _jump.dispose();
    super.dispose();
  }

  Future<void> _open([String? path]) async {
    setState(() {
      _browsing = true;
      _loading = true;
      _error = null;
      _registerError = null;
    });
    try {
      final DirectoryListing listing = await widget.listDirectory(path);
      if (!mounted) return;
      setState(() {
        _listing = listing;
        _loading = false;
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '这个目录打不开，换一个试试';
      });
    }
  }

  void _up() {
    final DirectoryListing? listing = _listing;
    if (listing == null) return;
    final String path = listing.path.replaceAll('\\', '/');
    final int cut = path.lastIndexOf('/');
    if (cut <= 0) {
      unawaited(_open());
      return;
    }
    unawaited(_open(path.substring(0, cut)));
  }

  Future<void> _useCurrent() async {
    final DirectoryListing? listing = _listing;
    if (listing == null || _registering) return;
    setState(() {
      _registering = true;
      _registerError = null;
    });
    try {
      final Workspace ws = await widget.createWorkspace(listing.path);
      if (!mounted) return;
      Navigator.of(context).pop(
        RemoteWorkspaceChoice(
          workspaceId: ws.workspaceId,
          title: ws.title.trim().isEmpty
              ? remoteTailName(ws.path)
              : ws.title.trim(),
          path: ws.path,
          created: true,
        ),
      );
    } on Object {
      if (!mounted) return;
      setState(() {
        _registering = false;
        _registerError = '这个目录没能登记成工作区，换个目录或稍后重试';
      });
    }
  }

  void _pick(Workspace ws) {
    Navigator.of(context).pop(
      RemoteWorkspaceChoice(
        workspaceId: ws.workspaceId,
        title: ws.title.trim().isEmpty
            ? remoteTailName(ws.path)
            : ws.title.trim(),
        path: ws.path,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return _browsing ? _buildBrowser(context) : _buildList(context);
  }

  Widget _buildList(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _WorkspaceRow(
          key: const Key('remote.workspace.create'),
          icon: AppIcons.folderPlus,
          title: '创建工作区',
          subtitle: '去这台电脑上挑一个目录，登记后直接进这条会话',
          onTap: () => unawaited(_open()),
        ),
        const SizedBox(height: AppSpacing.xs),
        if (widget.workspaces.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: AppSpacing.sm),
            child: AppEmptyState(
              size: EmptyStateSize.inline,
              showIcon: false,
              title: '这台电脑还没有登记过工作区，先创建一个',
            ),
          )
        else
          for (final Workspace ws in widget.workspaces)
            _WorkspaceRow(
              key: ValueKey<String>('remote.workspace.item.${ws.workspaceId}'),
              icon: AppIcons.folder,
              title: ws.title.trim().isEmpty
                  ? remoteTailName(ws.path)
                  : ws.title.trim(),
              subtitle: ws.path,
              selected: widget.preselectId == ws.workspaceId,
              onTap: () => _pick(ws),
            ),
      ],
    );
  }

  Widget _buildBrowser(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final DirectoryListing? listing = _listing;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (listing != null)
          Text(
            listing.path,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: PartnerTypography.caption,
              color: tokens.textSecondary,
            ),
          ),
        if (_loading)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: AppSpacing.md),
            child: Text('正在读取电脑目录…'),
          )
        else if (_error != null)
          _BrowserError(
            text: _error!,
            onRetry: () => unawaited(_open(_listing?.path)),
          )
        else if (listing != null) ...<Widget>[
          _WorkspaceRow(
            key: const Key('remote.workspace.up'),
            icon: AppIcons.arrowUpLeft,
            title: '上一层',
            onTap: _up,
          ),
          for (final ({String name, String path, bool hidden}) entry
              in listing.entries)
            _WorkspaceRow(
              key: ValueKey<String>('remote.workspace.dir.${entry.path}'),
              icon: AppIcons.folder,
              title: entry.name,
              subtitle: entry.hidden ? '隐藏目录' : null,
              onTap: () => unawaited(_open(entry.path)),
            ),
          if (listing.entries.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
              child: Text(
                '这个目录下面没有子目录',
                style: TextStyle(
                  fontSize: PartnerTypography.caption,
                  color: tokens.textSecondary,
                ),
              ),
            ),
          if (listing.truncated)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
              child: Text(
                '这个目录里的子目录太多，只列出了一部分',
                style: TextStyle(
                  fontSize: PartnerTypography.caption,
                  color: tokens.textTertiary,
                ),
              ),
            ),
        ],
        const SizedBox(height: AppSpacing.sm),
        AppInput(
          key: const Key('remote.workspace.jump'),
          controller: _jump,
          hint: '也可以粘贴电脑上的完整路径，例如 D:\\Projects',
          isDense: true,
          onSubmitted: (String value) {
            final String path = value.trim();
            if (path.isEmpty) return;
            unawaited(_open(path));
          },
        ),
        if (_registerError != null)
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.xs),
            child: Text(
              _registerError!,
              style: TextStyle(
                fontSize: PartnerTypography.caption,
                color: tokens.textSecondary,
              ),
            ),
          ),
        const SizedBox(height: AppSpacing.sm),
        AppButton(
          key: const Key('remote.workspace.use'),
          label: '使用这个文件夹',
          icon: AppIcons.check,
          variant: AppButtonVariant.primary,
          loading: _registering,
          onPressed: listing == null || _loading
              ? null
              : () => unawaited(_useCurrent()),
        ),
      ],
    );
  }
}

class _BrowserError extends StatelessWidget {
  const _BrowserError({required this.text, required this.onRetry});

  final String text;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
          child: Text(text),
        ),
        Align(
          alignment: Alignment.centerLeft,
          child: AppButton(
            key: const Key('remote.workspace.retry'),
            label: '重试',
            variant: AppButtonVariant.secondary,
            size: AppButtonSize.small,
            onPressed: onRetry,
          ),
        ),
      ],
    );
  }
}

class _WorkspaceRow extends StatelessWidget {
  const _WorkspaceRow({
    super.key,
    required this.icon,
    required this.title,
    required this.onTap,
    this.subtitle,
    this.selected = false,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final String? sub = subtitle;
    return Tooltip(
      message: title,
      excludeFromSemantics: true,
      child: RemotePickerSurface(
        selected: selected,
        semanticsLabel: sub == null ? title : '$title，$sub',
        onTap: onTap,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: AppSpacing.space12),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: AppSpacing.s1_5),
            child: Row(
              children: <Widget>[
                ExcludeSemantics(
                  child: Icon(
                    icon,
                    size: AppIconSize.sm,
                    color: selected ? tokens.primaryText : tokens.textSecondary,
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: PartnerTypography.bodyMedium,
                          fontWeight: selected
                              ? FontWeight.w600
                              : FontWeight.w400,
                          color: tokens.textPrimary,
                        ),
                      ),
                      if (sub != null && sub.isNotEmpty)
                        Text(
                          sub,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: PartnerTypography.caption,
                            color: tokens.textTertiary,
                          ),
                        ),
                    ],
                  ),
                ),
                if (selected)
                  Icon(
                    AppIcons.check,
                    size: AppIconSize.sm,
                    color: tokens.primaryText,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
