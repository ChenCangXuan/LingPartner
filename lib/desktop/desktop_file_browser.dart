import 'dart:async';

import 'package:flutter/material.dart';

import 'desktop_shortcuts.dart';

import 'package:path/path.dart' as p;

import '../core/extensions/context_extension.dart';
import '../core/theme/app_icon_size.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_theme.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_center_dialog.dart';
import '../widgets/common/app_dialog_actions.dart';
import '../widgets/common/app_input.dart';
import '../widgets/common/partner_row_surface.dart';
import '../widgets/common/selection_segment.dart';
import 'windows_folder_picker.dart';

enum DesktopPickMode { folder, file, attachments }

class DesktopFileBrowser extends StatefulWidget {
  const DesktopFileBrowser({
    super.key,
    required this.mode,
    this.folders = const DesktopFolders(),
  });
  final DesktopPickMode mode;
  final DesktopFolders folders;

  static Future<List<String>> choose(
    BuildContext context,
    DesktopPickMode mode,
  ) async =>
      await AppCenterDialog.showBuilder<List<String>>(
        context,
        builder: (_) => DesktopFileBrowser(mode: mode),
      ) ??
      const [];

  static Future<String?> folder(BuildContext context) async =>
      (await choose(context, DesktopPickMode.folder)).firstOrNull;

  @override
  State<DesktopFileBrowser> createState() => _FileBrowserState();
}

class _FileBrowserState extends State<DesktopFileBrowser>
    with WidgetsBindingObserver {
  StreamSubscription<void>? _watch;
  Timer? _refresh;
  bool _refreshAgain = false;

  void _scheduleRefresh() {
    if (!mounted) return;
    if (_busy) {
      _refreshAgain = true;
      return;
    }
    _refresh ??= Timer(const Duration(milliseconds: 180), () {
      _refresh = null;
      if (mounted) unawaited(_open(_directory, refreshing: true));
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _scheduleRefresh();
  }

  void _follow(String? path) {
    unawaited(_watch?.cancel());
    _watch = null;
    if (path == null) return;
    try {
      _watch = widget.folders
          .changes(path)
          .listen(
            (_) {
              if (_directory == path) _scheduleRefresh();
            },
            onError: (
              Object _,
            ) {}, // Manual refresh remains available on unsupported volumes.
            cancelOnError: true,
          );
    } on UnsupportedError {
      // A volume need not support native notifications to be browsable.
    } on Exception {
      // Recheck when focus returns.
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _open(null);
  }

  final _query = TextEditingController();
  final _input = FocusNode();
  final _list = ScrollController();
  final _selected = <String>{};
  List<DesktopLocation> _entries = const [];
  String? _directory, _error;
  bool _busy = false;
  int _generation = 0;

  bool get _foldersOnly => widget.mode == DesktopPickMode.folder;
  bool get _many => widget.mode == DesktopPickMode.attachments;

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _refresh?.cancel();
    unawaited(_watch?.cancel());
    _query.dispose();
    _input.dispose();
    _list.dispose();
    super.dispose();
  }

  Future<void> _open(String? path, {bool refreshing = false}) async {
    final run = ++_generation;
    _refresh?.cancel();
    _refresh = null;
    _refreshAgain = false;
    if (!refreshing) {
      _query.clear();
      if (_list.hasClients) _list.jumpTo(0);
      setState(() {
        if (!_many) _selected.clear();
        _directory = path;
        _error = null;
        _entries = const [];
        _busy = true;
      });
      _follow(path);
    }
    try {
      final result = path == null
          ? await widget.folders.places()
          : await widget.folders.contents(path, foldersOnly: _foldersOnly);
      if (!mounted || run != _generation) return;
      setState(() {
        _error = null;
        _entries = result;
        _busy = false;
      });
    } on Exception {
      if (!mounted || run != _generation) return;
      setState(() {
        _busy = false;
        _error = '打不开这个文件夹，请检查路径或访问权限。';
      });
    } finally {
      if (mounted && run == _generation && _refreshAgain) _scheduleRefresh();
    }
  }

  void _up() {
    final path = _directory;
    if (path == null) return;
    final parent = p.dirname(path);
    _open(parent == path ? null : parent);
  }

  void _tap(DesktopLocation entry) {
    if (entry.folder) {
      _open(entry.path);
      return;
    }
    setState(() {
      if (_selected.remove(entry.path)) return;
      if (!_many) _selected.clear();
      _selected.add(entry.path);
    });
  }

  void _jump(String value, List<DesktopLocation> visible) {
    final input = value.trim().replaceAll('"', '');
    if (p.isAbsolute(input)) {
      _open(p.normalize(input));
    } else if (visible.length == 1) {
      _tap(visible.single);
    }
  }

  void _editPath() {
    _input.requestFocus();
    _query.text = _directory ?? '';
    _query.selection = TextSelection(
      baseOffset: 0,
      extentOffset: _query.text.length,
    );
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final path = _directory;
    final typed = _query.text.trim().replaceAll('"', '');
    final input = typed.toLowerCase();
    final browse =
        p.isAbsolute(typed) && (path == null || !p.equals(typed, path));
    final visible = _entries
        .where(
          (entry) =>
              p.isAbsolute(input) ||
              entry.label.toLowerCase().contains(input) ||
              (entry.drive && entry.path.toLowerCase().startsWith(input)),
        )
        .toList();
    final chosen = _foldersOnly
        ? [if (path != null && !_busy && _error == null) path]
        : _selected.toList();
    final ink = context.tokenColors;
    return CallbackShortcuts(
      bindings: DesktopKeyScope.bindings(context, {
        DesktopAction.path: _editPath,
        DesktopAction.up: _up,
      }),
      child: AppCenterDialog(
        title: switch (widget.mode) {
          DesktopPickMode.folder => '选择文件夹',
          DesktopPickMode.file => '打开原件',
          DesktopPickMode.attachments => '添加附件',
        },
        maxHeightFraction: AppCenterDialog.heightTall,
        actions: AppDialogActions(
          confirmLabel: browse
              ? '进入文件夹'
              : switch (widget.mode) {
                  DesktopPickMode.folder => '选择此文件夹',
                  DesktopPickMode.file => '打开',
                  DesktopPickMode.attachments =>
                    chosen.isEmpty ? '添加附件' : '添加 ${chosen.length} 个附件',
                },
          onCancel: () => Navigator.of(context).pop(),
          onConfirm: browse
              ? () => _open(p.normalize(typed))
              : chosen.isEmpty
              ? null
              : () => Navigator.of(context).pop(chosen),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                AppButton.iconButton(
                  iconData: AppIcons.partnerComputer,
                  semanticLabel: '此电脑',
                  onPressed: path == null ? null : () => _open(null),
                ),
                if (path != null)
                  AppButton.iconButton(
                    iconData: AppIcons.arrowUp,
                    semanticLabel: '上一级',
                    onPressed: _up,
                  ),
                Expanded(
                  child: Tooltip(
                    message: path ?? '此电脑',
                    child: InkWell(
                      onTap: _editPath,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          vertical: AppSpacing.md,
                        ),
                        child: Text(
                          path ?? '常用位置',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: context.textTheme.titleSmall,
                        ),
                      ),
                    ),
                  ),
                ),
                AppButton.iconButton(
                  iconData: AppIcons.refresh,
                  semanticLabel: '刷新',
                  onPressed: () => _open(path, refreshing: true),
                ),
              ],
            ),
            AppInput(
              controller: _query,
              focusNode: _input,
              hint: '筛选名称，或粘贴文件夹路径后按回车',
              prefixIcon: AppIcons.search,
              isDense: true,
              onChanged: (_) => setState(() {}),
              onSubmitted: (v) => _jump(v, visible),
              suffixIcon: input.isEmpty
                  ? null
                  : AppButton.iconButton(
                      iconData: AppIcons.close,
                      semanticLabel: '清空',
                      onPressed: () => setState(_query.clear),
                    ),
            ),
            const SizedBox(height: AppSpacing.sm),
            SizedBox(
              height: (MediaQuery.sizeOf(context).height * .44)
                  .clamp(
                    PartnerTheme.sizeTouchTarget * 2,
                    PartnerTheme.sizeTouchTarget * 8,
                  )
                  .toDouble(),
              child: browse
                  ? Center(
                      child: AppButton(
                        variant: AppButtonVariant.neutralText,
                        icon: AppIcons.folderOpen,
                        label: typed,
                        onPressed: () => _open(p.normalize(typed)),
                      ),
                    )
                  : _busy
                  ? const Center(child: CircularProgressIndicator())
                  : _error != null || visible.isEmpty
                  ? Center(
                      child: Text(
                        _error ??
                            (input.isEmpty
                                ? (_foldersOnly ? '没有子文件夹' : '文件夹是空的')
                                : '没有匹配的内容'),
                        style: context.textTheme.bodyMedium?.copyWith(
                          color: ink.textSecondary,
                        ),
                      ),
                    )
                  : ListView.builder(
                      primary: false,
                      controller: _list,
                      itemCount: visible.length,
                      itemBuilder: (_, i) => _LocationRow(
                        entry: visible[i],
                        slot: PartnerRowSurface.group(
                          previous:
                              i > 0 && _selected.contains(visible[i - 1].path),
                          next:
                              i + 1 < visible.length &&
                              _selected.contains(visible[i + 1].path),
                        ),
                        selected: _selected.contains(visible[i].path),
                        onTap: () => _tap(visible[i]),
                      ),
                    ),
            ),
            if (!_foldersOnly && chosen.isNotEmpty)
              Row(
                children: [
                  Expanded(
                    child: Tooltip(
                      message: chosen.join('\n'),
                      child: Text(
                        chosen.map(p.basename).join('、'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: context.textTheme.bodySmall,
                      ),
                    ),
                  ),
                  AppButton(
                    label: '清空已选',
                    variant: AppButtonVariant.neutralText,
                    size: AppButtonSize.small,
                    onPressed: () => setState(_selected.clear),
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}

class _LocationRow extends StatelessWidget {
  const _LocationRow({
    required this.entry,
    required this.slot,
    required this.selected,
    required this.onTap,
  });
  final DesktopLocation entry;
  final SelectionSegmentSlot slot;
  final bool selected;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    return Semantics(
      button: true,
      selected: entry.folder ? null : selected,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(context.shape.radiusMd),
        child: PartnerRowSurface(
          slot: slot,
          selected: selected,
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              minHeight: PartnerTheme.sizeTouchTarget,
            ),
            child: Row(
              children: [
                Icon(
                  entry.drive
                      ? AppIcons.hardDrive
                      : entry.folder
                      ? AppIcons.folder
                      : AppIcons.fileText,
                  size: AppIconSize.lg,
                  color: ink.textSecondary,
                ),
                const SizedBox(width: AppSpacing.md),
                Expanded(
                  child: Tooltip(
                    message: entry.path,
                    child: Text(
                      entry.label,
                      style: context.textTheme.bodyMedium,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
                if (entry.folder)
                  Icon(
                    AppIcons.chevronRight,
                    size: AppIconSize.sm,
                    color: ink.textTertiary,
                  )
                else if (selected)
                  Icon(
                    AppIcons.check,
                    size: AppIconSize.md,
                    color: ink.primary,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
