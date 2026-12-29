import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';

import '../../widgets/common/app_choice_field.dart';
import '../../widgets/common/app_dialog_actions.dart';
import '../../widgets/common/partner_surface.dart';

import 'package:gpt_markdown/gpt_markdown.dart' show GptMarkdownConfig;

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_chat_metrics.dart';
import '../../core/theme/partner_theme.dart';
import '../../core/theme/partner_typography.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_center_dialog.dart';
import '../../widgets/common/app_loading_state.dart';
import '../../widgets/common/app_overflow_menu.dart';
import '../../widgets/common/partner_row_surface.dart';
import '../../widgets/common/rich_markdown/markdown_split.dart';
import '../../widgets/common/rich_markdown/partner_rich_markdown.dart';
import '../desktop_dialog_fields.dart';
import '../desktop_file_browser.dart';
import '../local_rpc_types.dart' show LocalRpcError, RpcValues;
import 'desktop_results_files.dart';

part 'desktop_results_preview.dart';
part 'desktop_results_share.dart';

Future<void> showDesktopResults(
  BuildContext context, {
  required String workId,
  required Future<RpcValues> Function(String, RpcValues) request,
  String? previewName,
}) => AppCenterDialog.showSteps<void>(
  context,
  builder: (_) =>
      _Results(workId: workId, request: request, previewName: previewName),
);

bool _refreshNeeded(Object? error) =>
    error == DesktopResultIssue.changed ||
    error == DesktopResultIssue.invalidList ||
    error == LocalRpcError.conflict;

/// The dialog and workspace share a verified file, renderer and actions.
typedef DesktopResultLayout = Widget Function({
  required Widget content,
  required List<Widget> actions,
  required DesktopResultFile? file,
  required String? feedback,
});

Widget desktopResultPane({
  required Key key,
  required String workId,
  required Future<RpcValues> Function(String, RpcValues) request,
  required String previewName,
  required DesktopResultLayout layout,
}) => _Results(
  key: key,
  workId: workId,
  request: request,
  previewName: previewName,
  layout: layout,
);

class _Results extends StatefulWidget {
  const _Results({
    super.key,
    this.layout,
    required this.workId,
    required this.request,
    this.previewName,
  });
  final String? previewName;
  final DesktopResultLayout? layout;

  final String workId;
  final Future<RpcValues> Function(String, RpcValues) request;

  @override
  State<_Results> createState() => _ResultsState();
}

class _ResultsState extends State<_Results> with WidgetsBindingObserver {
  Future<List<DesktopResultFile>>? _files;
  DesktopResultFile? _selected;

  @override
  void initState() {
    super.initState();
    if (widget.layout != null) WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    if (widget.layout != null) WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _files == null) {
      setState(() {});
    }
  }

  Future<List<DesktopResultFile>> _list({String? previewName}) async {
    final files = await DesktopResultFile.list(widget.workId, widget.request);
    // A label is only a display hint. The current verified list supplies
    // every read handle. On a change let the user choose from the fresh list.
    final matches = files.where((file) => file.name == previewName);
    if (widget.layout != null && matches.length != 1) {
      throw DesktopResultIssue.changed;
    }
    if (mounted &&
        (files.length == 1 || widget.layout != null) &&
        matches.length == 1) {
      setState(() => _selected = matches.single);
    }
    return files;
  }

  void _send(List<DesktopResultFile> files) =>
      AppCenterDialog.showBuilder<void>(
        context,
        builder: (_) => _SendToPhone(source: widget, files: files),
      );

  void _refresh() => setState(() {
    _selected = null;
    _files = _list(
      previewName: widget.layout == null ? null : widget.previewName,
    );
  });

  @override
  Widget build(BuildContext context) {
    // Continue receiving work status in the background, but defer opening a
    // new document until the user is back. Never reset an open reader on blur.
    if (_files == null) {
      final layout = widget.layout;
      final state = WidgetsBinding.instance.lifecycleState;
      if (layout != null &&
          (ModalRoute.isCurrentOf(context) == false ||
              (state != null && state != AppLifecycleState.resumed))) {
        return layout(
          content: const Center(child: Text('回到此页后显示成果')),
          actions: const [],
          file: null,
          feedback: null,
        );
      }
      _files = _list(previewName: widget.previewName);
    }
    final file = _selected;
    if (file != null) {
      return _Viewer(
        file: file,
        layout: widget.layout,
        onBack: () => setState(() => _selected = null),
        onRefresh: _refresh,
        onSend: () => _send([file]),
      );
    }
    if (widget.layout case final layout?) {
      return FutureBuilder<List<DesktopResultFile>>(
        future: _files,
        builder: (context, snapshot) => layout(
          content: snapshot.hasError
              ? _Message(
                  text: _refreshNeeded(snapshot.error)
                      ? '成果已有变化，请刷新交办。'
                      : '暂时无法读取成果。',
                  onRetry: _refresh,
                )
              : const AppLoadingState(message: '正在读取成果…'),
          actions: const [],
          file: null,
          feedback: null,
        ),
      );
    }
    return AppCenterDialog(
      title: '成果',
      actions: FutureBuilder<List<DesktopResultFile>>(
        future: _files,
        builder: (context, snapshot) {
          final files = snapshot.data;
          if (files == null ||
              files.isEmpty ||
              snapshot.connectionState != ConnectionState.done) {
            return const SizedBox.shrink();
          }
          return Align(
            alignment: Alignment.centerRight,
            heightFactor: 1,
            child: AppButton(
              icon: AppIcons.smartphone,
              label: '发送到手机',
              variant: AppButtonVariant.neutralText,
              onPressed: () => _send(files),
            ),
          );
        },
      ),
      maxHeightFraction: AppCenterDialog.heightTall,
      child: FutureBuilder<List<DesktopResultFile>>(
        future: _files,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return const AppLoadingState(message: '正在读取成果…');
          }
          if (snapshot.hasError) {
            return _Message(
              text: _refreshNeeded(snapshot.error)
                  ? '无法确认这次交办的文件信息。'
                  : '暂时无法获取成果，请检查本机连接。',
              onRetry: _refresh,
            );
          }
          final files = snapshot.requireData;
          if (files.isEmpty) {
            return _Message(
              text: '这次交办还没有可查看的成果。',
              action: '刷新',
              icon: AppIcons.folderOpen,
              onRetry: _refresh,
            );
          }
          const rowHeight = PartnerTheme.sizeTouchTarget + AppSpacing.xl;
          return SizedBox(
            height: math.min(
              rowHeight * files.length,
              _bodyHeight(context, footer: true),
            ),
            child: ListView.builder(
              key: const PageStorageKey('desktop.results.list'),
              primary: false,
              itemExtent: rowHeight,
              itemCount: files.length,
              itemBuilder: (context, i) => _FileRow(
                file: files[i],
                onTap: () => setState(() => _selected = files[i]),
              ),
            ),
          );
        },
      ),
    );
  }
}

double _bodyHeight(BuildContext context, {bool footer = false}) {
  final window =
      MediaQuery.sizeOf(context).height -
      MediaQuery.paddingOf(context).vertical;
  const header = PartnerTheme.sizeTouchTarget + AppSpacing.md + AppSpacing.sm;
  const action = PartnerTheme.sizeTouchTarget + AppSpacing.xl;
  return math.max(
    PartnerTheme.sizeTouchTarget * 2,
    window * AppCenterDialog.heightTall -
        header -
        AppSpacing.lg -
        (footer ? action : 0),
  );
}

extension on DesktopResultFile {
  String get sizeLabel => size < 1024
      ? '$size B'
      : size < 1024 * 1024
      ? '${(size / 1024).toStringAsFixed(1)} KB'
      : '${(size / (1024 * 1024)).toStringAsFixed(1)} MB';

  String get kind => sheet
      ? 'Excel 工作簿'
      : markdown
      ? 'Markdown 文稿'
      : previewable
      ? '纯文本'
      : '文件';

  IconData get icon => sheet
      ? AppIcons.fileSheet
      : previewable
      ? AppIcons.fileDoc
      : AppIcons.fileGeneric;
}

class _FileRow extends StatelessWidget {
  const _FileRow({required this.file, required this.onTap});

  final DesktopResultFile file;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    return Semantics(
      button: true,
      child: InkWell(
        borderRadius: BorderRadius.circular(context.shape.radiusMd),
        onTap: onTap,
        child: PartnerRowSurface(
          child: Row(
            children: [
              DecoratedBox(
                decoration: BoxDecoration(
                  color: file.sheet ? ink.statusSuccessTint : ink.primaryTint2,
                  borderRadius: BorderRadius.circular(context.shape.radiusMd),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(AppSpacing.s2_5),
                  child: Icon(
                    file.icon,
                    size: AppIconSize.xl,
                    color: file.sheet ? ink.statusSuccess : ink.primaryText,
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.md),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Tooltip(
                      message: file.name,
                      child: Text(
                        file.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: context.textTheme.titleSmall,
                      ),
                    ),
                    const SizedBox(height: AppSpacing.xs),
                    Text(
                      '${file.kind} · ${file.sizeLabel}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: context.textTheme.bodySmall?.copyWith(
                        color: ink.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              Icon(
                AppIcons.chevronRight,
                size: AppIconSize.md,
                color: ink.textTertiary,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Viewer extends StatefulWidget {
  const _Viewer({
    this.layout,
    required this.file,
    required this.onBack,
    required this.onRefresh,
    required this.onSend,
  });

  final DesktopResultLayout? layout;
  final VoidCallback onSend;
  final DesktopResultFile file;
  final VoidCallback onBack, onRefresh;

  @override
  State<_Viewer> createState() => _ViewerState();
}

class _ViewerState extends State<_Viewer> {
  bool _leaving = false;
  bool _saving = false;
  bool _saveFailed = false;
  bool _changed = false;
  String? _notice;
  late Future<String> _preview = _read();

  ModalRoute<dynamic>? _route;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
  }

  bool _active() => mounted && !_leaving && _route?.isActive == true;

  Future<String> _read() => widget.file.preview(active: _active);

  void _leave(VoidCallback close) {
    _leaving = true;
    close();
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _saveFailed = false;
      _notice = null;
    });
    try {
      final path = await DesktopFileBrowser.folder(context);
      if (!_active() || path == null) return;
      final saved = await widget.file.saveTo(Directory(path), active: _active);
      if (_active()) _notice = '已另存为 $saved';
    } catch (error) {
      if (!_active()) return;
      if (_refreshNeeded(error)) {
        _changed = true;
        return;
      }
      _saveFailed = true;
      _notice = switch (error) {
        DesktopResultIssue.incomplete => '文件校验未通过，请重新尝试。',
        FileSystemException() => '无法写入，请换个文件夹重试。',
        _ => '另存失败，请检查连接后重试。',
      };
    } finally {
      if (_active()) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final name = widget.file.name.characters;
    return FutureBuilder<String>(
      future: _preview,
      builder: (context, snapshot) {
        final loading = snapshot.connectionState != ConnectionState.done;
        final canSave =
            !_changed &&
            !loading &&
            (!snapshot.hasError ||
                snapshot.error == DesktopResultIssue.unreadable);
        if (widget.layout case final layout?) {
          return layout(
            file: widget.file,
            content: _content(snapshot, loading),
            feedback: _notice,
            actions: [
              if (canSave) ...[
                AppButton(
                  label: '发送到手机',
                  iconData: AppIcons.smartphone,
                  variant: AppButtonVariant.neutralText,
                  size: AppButtonSize.small,
                  onPressed: _saving ? null : widget.onSend,
                ),
                _saveButton(inline: true),
              ],
            ],
          );
        }
        return AppCenterDialog(
          title: name.length <= 24
              ? widget.file.name
              : '${name.take(13)}…${name.takeLast(9)}',
          onBack: () => _leave(
            _changed || _refreshNeeded(snapshot.error)
                ? widget.onRefresh
                : widget.onBack,
          ),
          maxHeightFraction: AppCenterDialog.heightTall,
          actions: canSave ? _actions(context) : null,
          child: SizedBox(
            height: _bodyHeight(context, footer: canSave),
            child: _content(snapshot, loading),
          ),
        );
      },
    );
  }

  Widget _content(AsyncSnapshot<String> snapshot, bool loading) {
    if (loading) {
      return const Center(
        child: SingleChildScrollView(
          primary: false,
          child: AppLoadingState(message: '正在读取并核对文件…'),
        ),
      );
    }
    if (_changed || _refreshNeeded(snapshot.error)) {
      return _Message(
        text: '请刷新成果，重新确认当前文件。',
        action: '刷新成果',
        onRetry: () {
          if (widget.layout != null) {
            widget.onRefresh();
          } else {
            _leave(widget.onRefresh);
          }
        },
      );
    }
    if (snapshot.error == DesktopResultIssue.unreadable) {
      return const _Message(
        text: '这份文件暂时无法预览，可以另存原件。',
        icon: AppIcons.fileGeneric,
      );
    }
    if (snapshot.hasError) {
      return _Message(
        text: snapshot.error == DesktopResultIssue.incomplete
            ? '文件校验未通过，请重新读取。'
            : '暂时读不到这份文件，请重试。',
        onRetry: () {
          final next = _read();
          setState(() {
            _preview = next;
          });
        },
      );
    }
    final text = snapshot.requireData;
    if (text.trim().isEmpty) {
      return const _Message(text: '这份文稿没有正文。', icon: AppIcons.fileText);
    }
    return widget.file.sheet
        ? _Sheet(text: text)
        : _Document(text: text, markdown: widget.file.markdown);
  }

  Widget _saveButton({required bool inline}) => AppButton(
    label: _saveFailed ? '重试另存' : '另存为',
    iconData: AppIcons.download,
    loading: _saving,
    loadingLabel: '正在另存',
    size: inline ? AppButtonSize.small : AppButtonSize.medium,
    corner: AppButtonCorner.dialog,
    onPressed: _saving ? null : _save,
  );

  Widget _actions(BuildContext context) {
    final file = widget.file;
    final ink = context.tokenColors;
    final kind = file.sheet ? '首张工作表' : file.kind;
    return Row(
      children: [
        Icon(
          _saveFailed
              ? AppIcons.warning
              : _notice == null
              ? file.icon
              : AppIcons.checkCircle,
          color: _saveFailed
              ? ink.statusError
              : _notice == null
              ? ink.textSecondary
              : ink.statusSuccess,
          size: AppIconSize.md,
        ),
        const SizedBox(width: AppSpacing.sm),
        Expanded(
          child: Semantics(
            liveRegion: true,
            child: Tooltip(
              message: _notice ?? file.name,
              child: Text(
                _notice ?? '$kind · ${file.sizeLabel}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: context.textTheme.bodySmall?.copyWith(
                  color: ink.textSecondary,
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: AppSpacing.sm),
        AppButton.iconButton(
          semanticLabel: '发送到手机',
          iconData: AppIcons.smartphone,
          onPressed: _saving ? null : widget.onSend,
        ),
        _saveButton(inline: false),
      ],
    );
  }
}

class _Message extends StatelessWidget {
  const _Message({
    required this.text,
    this.action = '重试',
    this.icon = AppIcons.warning,
    this.onRetry,
  });

  final String text, action;
  final IconData icon;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    return Center(
      child: SingleChildScrollView(
        primary: false,
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.lg),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: AppIconSize.xxl, color: ink.textSecondary),
            const SizedBox(height: AppSpacing.md),
            Text(
              text,
              textAlign: TextAlign.center,
              style: context.textTheme.bodyMedium,
            ),
            if (onRetry != null)
              AppButton(
                label: action,
                variant: AppButtonVariant.text,
                onPressed: onRetry,
              ),
          ],
        ),
      ),
    );
  }
}
