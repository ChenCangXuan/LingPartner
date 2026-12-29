import 'dart:async';

import 'package:flutter/material.dart';

import '../core/extensions/context_extension.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/partner_typography.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_confirm_dialog.dart';
import '../widgets/common/partner_surface.dart';
import 'desktop_workspace_owner.dart';
import 'desktop_workspace_labels.dart';
import 'desktop_workspace_root.dart';
import 'local_rpc.dart';
import 'storage_root.dart';
import 'windows_launch.dart';
import 'workspaces/workspace_view_refresh_gate.dart';

part 'desktop_workspace_activity.dart';

class DesktopWorkspacesPage extends StatefulWidget {
  const DesktopWorkspacesPage({
    super.key,
    required this.connection,
    required this.pickFolder,
    this.onLeads,
    this.onChanges,
    this.onAssociateSession,
  });

  final DesktopNotesConnection connection;
  final Future<String?> Function() pickFolder;
  final VoidCallback? onLeads;
  final VoidCallback? onChanges;
  final VoidCallback? onAssociateSession;

  @override
  State<DesktopWorkspacesPage> createState() => _DesktopWorkspacesPageState();
}

class _DesktopWorkspacesPageState extends State<DesktopWorkspacesPage> {
  Timer? _timer;
  final WorkspaceViewRefreshGate _gate = WorkspaceViewRefreshGate();
  RpcValues? _view;
  WorkspaceFolderPreview? _preview;
  String? _selectedPath;
  String? _error;
  String? _actionError;
  String? _actionErrorSignature;
  bool _actionErrorTiedToState = false;
  bool _reading = true;
  bool _busy = false;
  int _pendingReads = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
    _timer = Timer.periodic(const Duration(seconds: 2), (_) {
      if (mounted && !_busy && _pendingReads == 0) {
        unawaited(_refresh(silent: true));
      }
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _refresh({bool silent = false}) async {
    final ({int sequence, int epoch}) ticket = _gate.issue();
    _pendingReads++;
    if (!silent && mounted) {
      setState(() {
        _reading = true;
        _error = null;
      });
    }
    try {
      final RpcValues result = await widget.connection.request(
        'workspace.read',
        const <String, Object?>{},
      );
      if (!mounted) return;
      if (!_gate.commitSuccess(
        sequence: ticket.sequence,
        epoch: ticket.epoch,
      )) {
        return;
      }
      setState(() {
        _view = result;
        _error = null;
        if (_actionError != null && _actionErrorTiedToState) {
          final String now = _stateSignature(result);
          if (_actionErrorSignature != null && _actionErrorSignature != now) {
            _actionError = null;
            _actionErrorSignature = null;
            _actionErrorTiedToState = false;
          }
        }
      });
    } on LocalRpcError catch (error) {
      _applyReadFailure(ticket, _rpcMessage(error));
    } on Object {
      _applyReadFailure(ticket, '后台暂时没有回应，请稍后重试。');
    } finally {
      _pendingReads--;
      if (mounted && _pendingReads == 0 && _reading) {
        setState(() => _reading = false);
      }
    }
  }

  /// 读取失败后不再陈列上一次的结果：旧摘要和“已核对到现在”都已失效。
  void _applyReadFailure(({int sequence, int epoch}) ticket, String message) {
    if (!mounted) return;
    if (!_gate.commitFailure(sequence: ticket.sequence, epoch: ticket.epoch)) {
      return;
    }
    setState(() {
      _view = null;
      _error = message;
    });
  }

  /// 会改变后台状态的操作开始：此前发起的读取一律作废，界面不再陈列旧状态。
  /// 返回操作前的状态指纹，用于事后判断状态是否真的没变。
  String? _beginMutation() {
    final String? before = _view == null ? null : _stateSignature(_view!);
    _gate.markMutation();
    setState(() {
      _busy = true;
      _error = null;
      _actionError = null;
      _actionErrorSignature = null;
      _actionErrorTiedToState = false;
      _view = null;
      _reading = false;
    });
    return before;
  }

  /// 操作结束后重新读取真实状态；读取失败时保持作废，不回填旧内容。
  ///
  /// 操作失败的原因只在状态确实没变时保留；状态已经变了就不再挂着旧原因。
  Future<void> _finishMutation(String? before) async {
    try {
      await _refresh(silent: true);
    } finally {
      if (mounted) {
        setState(() {
          if (_actionError != null && _actionErrorTiedToState) {
            _actionErrorSignature = _view == null
                ? null
                : _stateSignature(_view!);
            if (before != null &&
                _actionErrorSignature != null &&
                before != _actionErrorSignature) {
              _actionError = null;
              _actionErrorSignature = null;
              _actionErrorTiedToState = false;
            }
          }
          _busy = false;
        });
      }
    }
  }

  /// 只取会改变用户判断的部分：哪些文件夹在什么状态、今天核到什么程度。
  String _stateSignature(RpcValues view) {
    final List<RpcValues> roots = (view['roots'] as List).cast<RpcValues>();
    final RpcValues? today = view['today'] as RpcValues?;
    final List<RpcValues> ordered = List<RpcValues>.of(roots)
      ..sort(
        (RpcValues a, RpcValues b) =>
            (a['rootId'] as String).compareTo(b['rootId'] as String),
      );
    return <String>[
      for (final RpcValues root in ordered)
        '${root['rootId']}:${root['state']}',
      'today:${today?['coverageComplete']}:${today?['newVersions']}',
    ].join('|');
  }

  Future<void> _pickFolder() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _actionError = null;
    });
    try {
      final String? selected = await widget.pickFolder();
      if (!mounted) return;
      setState(() {
        if (selected != null && selected.trim().isNotEmpty) {
          _selectedPath = selected.trim();
          _preview = null;
        }
      });
    } on Object {
      if (mounted) {
        setState(() => _actionError = '没有打开文件夹选择窗口，请重试。');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _previewFolder() async {
    final String? path = _selectedPath;
    if (_busy || path == null) return;
    setState(() {
      _busy = true;
      _actionError = null;
      _preview = null;
    });
    try {
      final WorkspaceFolderPreview preview = await widget.connection
          .previewWorkspace(path);
      if (!mounted) return;
      setState(() {
        _preview = preview;
        _selectedPath = preview.path;
      });
    } on StorageFailure catch (error) {
      if (mounted) {
        setState(() => _actionError = _workspaceMessage(error.code));
      }
    } on LocalRpcError catch (error) {
      if (mounted) setState(() => _actionError = _rpcMessage(error));
    } on Object {
      if (mounted) {
        setState(() => _actionError = '没有完成范围预览，请稍后重试。');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _confirmFolder() async {
    final WorkspaceFolderPreview? preview = _preview;
    if (_busy || preview == null) return;
    final String? before = _beginMutation();
    String? failure;
    try {
      await widget.connection.confirmWorkspace(preview.approval);
    } on StorageFailure catch (error) {
      failure = _workspaceMessage(error.code);
    } on LocalRpcError catch (error) {
      failure = _rpcMessage(error);
    } on Object {
      failure = '没有确认开始观察，请重新预览后再试。';
    }
    if (!mounted) return;
    setState(() {
      if (failure == null) {
        _preview = null;
        _selectedPath = null;
      } else {
        _actionError = failure;
        _actionErrorTiedToState = true;
      }
    });
    await _finishMutation(before);
  }

  Future<void> _resumeFolder(String rootId) async {
    if (_busy) return;
    final String? before = _beginMutation();
    String? failure;
    try {
      await widget.connection.resumeWorkspace(rootId);
    } on StorageFailure catch (error) {
      failure = _workspaceMessage(error.code);
    } on LocalRpcError catch (error) {
      failure = _rpcMessage(error);
    } on Object {
      failure = '还没有连接原来的文件夹，请稍后重试。';
    }
    if (mounted && failure != null) {
      setState(() {
        _actionError = failure;
        _actionErrorTiedToState = true;
      });
    }
    await _finishMutation(before);
  }

  Future<void> _disableFolder(String rootId, String name) async {
    if (_busy) return;
    final bool? confirmed = await AppConfirmDialog.show(
      context,
      title: '取消对这个文件夹的授权？',
      content: '将停止观察“$name”，并清除本页今天的文件变化。文件夹里的文件不会被删除。',
      confirmLabel: '确认停用',
      cancelLabel: '保留授权',
      destructive: true,
      irreversible: false,
    );
    if (confirmed != true || !mounted || _busy) return;
    final String? before = _beginMutation();
    String? failure;
    try {
      await widget.connection.disableWorkspace(rootId);
    } on StorageFailure catch (error) {
      failure = _workspaceMessage(error.code);
    } on LocalRpcError catch (error) {
      failure = _rpcMessage(error);
    } on Object {
      failure = '后台没有确认停用，请刷新后核对授权状态。';
    }
    if (mounted && failure != null) {
      setState(() {
        _actionError = failure;
        _actionErrorTiedToState = true;
      });
    }
    await _finishMutation(before);
  }

  String _workspaceMessage(String code) {
    if (code.contains('missing') ||
        code.contains('unavailable') ||
        code.contains('unresolvable') ||
        code.contains('list-failed') ||
        code.contains('stat-failed')) {
      return '找不到原来的文件夹，仍保持未连接。';
    }
    if (code.contains('reparse') ||
        code.contains('link') ||
        code.contains('junction') ||
        code.contains('not-directory') ||
        code.contains('not-absolute')) {
      return '这个位置包含链接、联接或无法确认的目录，不能开始观察。';
    }
    if (code.contains('changed') ||
        code.contains('replaced') ||
        code.contains('already-authorized')) {
      return '原位置已经是另一个文件夹，不能沿用这次授权。请先停用旧授权再重新选择。';
    }
    if (code.contains('preview-stale')) {
      return '这次预览已失效，请重新预览后再确认。';
    }
    if (code.contains('confirm-cancelled')) {
      return '这次确认已取消或已被后续操作取代，没有写入新授权。';
    }
    if (code == 'workspace-failed' || code.contains('not-writable')) {
      return '授权记录写入失败，本次更改没有生效，原授权状态保持不变。请检查磁盘空间或权限后重试。';
    }
    if (code.contains('limit')) return '最多可以观察 32 个文件夹。';
    return '没有完成这次操作，请稍后重试。';
  }

  String _rpcMessage(LocalRpcError error) {
    if (error == LocalRpcError.denied) return '后台没有接受当前窗口的访问。';
    if (error == LocalRpcError.unavailable ||
        error == LocalRpcError.timeout ||
        error == LocalRpcError.disconnected) {
      return '后台暂时没有回应，请稍后重试。';
    }
    return '文件夹状态未能读取，请稍后重试。';
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return SingleChildScrollView(
      padding: const EdgeInsets.only(bottom: AppSpacing.section),
      child: PartnerReadingPane(
        maxWidth: 2 * PartnerLayout.readable + AppSpacing.section,
        child: LayoutBuilder(
          builder: (context, bounds) {
            final wide = bounds.maxWidth >= PartnerLayout.withInspector;
            final left = Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                DesktopWorkspaceOwner(
                  labels: _view == null
                      ? DesktopWorkspaceLabels.unavailable
                      : DesktopWorkspaceLabels.fromRoots(_view!['roots']),
                  key: ObjectKey(widget.connection),
                  request: widget.connection.request,
                  onLeads: widget.onLeads,
                ),
                if (widget.onAssociateSession case final open?) ...[
                  const Divider(height: AppSpacing.xl),
                  PartnerActionRow(
                    key: const ValueKey('workspace.associate'),
                    icon: AppIcons.link,
                    title: '关联已有会话',
                    subtitle: '先核对本机原会话，再选择交办。关联不会授予文件权限。',
                    trailing: const Icon(AppIcons.chevronRight),
                    onTap: open,
                  ),
                ],
                const Divider(height: AppSpacing.xxl),
                Row(
                  children: [
                    Expanded(
                      child: Text('本机文件夹', style: theme.textTheme.titleMedium),
                    ),
                    if (_selectedPath == null)
                      AppButton(
                        key: const ValueKey<String>('workspace.choose'),
                        variant: AppButtonVariant.secondary,
                        label: '选择文件夹',
                        onPressed: _busy ? null : _pickFolder,
                      ),
                  ],
                ),
                const SizedBox(height: AppSpacing.xs),
                Text(
                  '只观察你在本机确认的文件夹。默认只看文件名、大小和修改时间，不读取正文，也不发送给模型或远端。',
                  key: const ValueKey<String>('workspace.privacy'),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: context.tokenColors.textSecondary,
                  ),
                ),
                if (_error case final String error) ...[
                  const SizedBox(height: AppSpacing.sm),
                  Text(
                    error,
                    key: const ValueKey<String>('workspace.error'),
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                ],
                if (_actionError case final String message) ...[
                  const SizedBox(height: AppSpacing.sm),
                  Text(
                    message,
                    key: const ValueKey<String>('workspace.action.error'),
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                ],
                if (_busy)
                  const Padding(
                    padding: EdgeInsets.only(top: AppSpacing.sm),
                    child: LinearProgressIndicator(),
                  ),
                const SizedBox(height: AppSpacing.lg),
                if (_selectedPath != null) ...[
                  _selectionSection(theme),
                  const SizedBox(height: AppSpacing.lg),
                ],
                _rootsSection(theme),
              ],
            );
            final activity = Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [_todaySection(theme), _gapsSection(theme)],
            );
            if (!wide) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  left,
                  const Divider(height: AppSpacing.xxl),
                  activity,
                ],
              );
            }
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(flex: 6, child: left),
                const SizedBox(width: AppSpacing.section),
                Expanded(
                  flex: 5,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      border: Border(
                        left: BorderSide(
                          width: AppSpacing.hairline,
                          color: context.tokenColors.dividerLine,
                        ),
                      ),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.only(
                        left: AppSpacing.section,
                        top: AppSpacing.xl,
                        bottom: AppSpacing.xl,
                      ),
                      child: activity,
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  BoxDecoration _pendingDecoration(ThemeData theme) => BoxDecoration(
    color: theme.colorScheme.surfaceContainerHighest,
    borderRadius: BorderRadius.circular(context.shape.radiusXl),
  );

  Widget _selectionSection(ThemeData theme) {
    final WorkspaceFolderPreview? preview = _preview;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text('已选文件夹', style: theme.textTheme.labelLarge),
        const SizedBox(height: AppSpacing.xs),
        SelectableText(
          _selectedPath!,
          key: const ValueKey<String>('workspace.selected.path'),
        ),
        const SizedBox(height: AppSpacing.md),
        if (preview == null)
          Wrap(
            spacing: AppSpacing.xs,
            runSpacing: AppSpacing.xs,
            children: <Widget>[
              AppButton(
                key: const ValueKey<String>('workspace.preview'),
                label: '预览范围',
                onPressed: _busy ? null : _previewFolder,
              ),
              AppButton(
                key: const ValueKey<String>('workspace.reselect'),
                variant: AppButtonVariant.neutralText,
                label: '重新选择',
                onPressed: _busy
                    ? null
                    : () => setState(() {
                        _selectedPath = null;
                        _preview = null;
                        _actionError = null;
                      }),
              ),
            ],
          )
        else ...<Widget>[
          Container(
            key: const ValueKey<String>('workspace.preview.result'),
            width: double.infinity,
            padding: const EdgeInsets.all(AppSpacing.md),
            decoration: _pendingDecoration(theme),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text('待确认的范围', style: theme.textTheme.titleSmall),
                const SizedBox(height: AppSpacing.xs),
                Text(
                  preview.truncated
                      ? '找到 ${preview.fileCount} 个文件，已到单次预览上限。'
                      : '找到 ${preview.fileCount} 个文件。',
                ),
                if (preview.rejectedCount > 0)
                  Text('有 ${preview.rejectedCount} 个链接、联接或异常位置已拒绝，不会读取。'),
                if (preview.unreadableCount > 0)
                  Text('有 ${preview.unreadableCount} 处暂时无法读取，文件清单会有未能观察的部分。'),
                if (preview.alreadyAuthorized)
                  const Text('这个文件夹已有授权，确认后会重新启用观察。'),
                const SizedBox(height: AppSpacing.xs),
                const Text('点确认后才开始监听变化并建立文件清单。'),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          Wrap(
            spacing: AppSpacing.sm,
            runSpacing: AppSpacing.sm,
            children: <Widget>[
              AppButton(
                key: const ValueKey<String>('workspace.confirm'),
                label: '确认并开始观察',
                onPressed: _busy ? null : _confirmFolder,
              ),
              AppButton(
                key: const ValueKey<String>('workspace.reselect'),
                variant: AppButtonVariant.neutralText,
                label: '重新选择',
                onPressed: _busy
                    ? null
                    : () => setState(() {
                        _selectedPath = null;
                        _preview = null;
                        _actionError = null;
                      }),
              ),
            ],
          ),
        ],
      ],
    );
  }

  Widget _rootsSection(ThemeData theme) {
    final List<RpcValues> roots = _view == null
        ? const <RpcValues>[]
        : (_view!['roots'] as List).cast<RpcValues>();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        _sectionTitle(theme, '已授权文件夹'),
        const SizedBox(height: AppSpacing.md),
        if (_view == null)
          Text(_statusLine(), key: const ValueKey<String>('workspace.status'))
        else if (roots.isEmpty)
          const Text('还没有观察的文件夹。')
        else
          for (int index = 0; index < roots.length; index++) ...<Widget>[
            if (index > 0) const Divider(height: AppSpacing.xl),
            DesktopWorkspaceRoot(
              root: roots[index],
              busy: _busy,
              onResume: _resumeFolder,
              onDisable: _disableFolder,
            ),
          ],
      ],
    );
  }

  /// 没有可陈列的状态时，只说明现在为什么没有，不回填上一次的授权与变化。
  String _statusLine() {
    if (_reading) return '正在读取本机文件夹状态…';
    if (_error != null) {
      return '本机文件夹状态没能读取，暂不显示上一次的授权和变化。';
    }
    if (_busy) return '正在更新本机文件夹状态…';
    return '正在读取本机文件夹状态…';
  }

  Widget _sectionTitle(ThemeData theme, String text) => Text(
    text,
    style: PartnerTypography.readingTitle.copyWith(
      fontSize: PartnerTypography.bodyLarge,
      color: theme.colorScheme.onSurface,
    ),
  );
}
