import 'dart:convert';
import 'dart:io' show File;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as path;

import '../business/file_library_type_icon.dart';
import '../core/extensions/context_extension.dart';
import '../core/theme/app_icon_size.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/app_spacing.dart';
import '../features/file_library/widgets/file_library_search_bar.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_overflow_menu.dart';
import '../widgets/common/app_segmented_control.dart';
import '../widgets/common/partner_surface.dart';
import 'desktop_detail_frame.dart';
import 'desktop_file_browser.dart';
import 'desktop_panes.dart';
import 'local_rpc.dart';
import 'windows_launch.dart';

/// 工作区只提供今日变动索引。手选原件的预览只留在这个页面。
class DesktopWorkspaceChanges extends StatefulWidget {
  const DesktopWorkspaceChanges({
    super.key,
    required this.connection,
    required this.onAsk,
    this.onWorkspaces,
    this.topBarBuilder,
  }) : assert(topBarBuilder == null || onWorkspaces != null);

  final DesktopNotesConnection connection;
  final ValueChanged<String> onAsk;
  final VoidCallback? onWorkspaces;

  /// 由窗口提供顶栏，当前布局决定返回列表还是工作区。
  final Widget Function(String backLabel, VoidCallback onBack)? topBarBuilder;

  @override
  State<DesktopWorkspaceChanges> createState() =>
      _DesktopWorkspaceChangesState();
}

enum _Kind {
  all('全部'),
  document('文档'),
  image('图片'),
  media('影音'),
  other('其他');

  const _Kind(this.label);
  final String label;
}

String _typeOf(String name) => switch (path.extension(name).toLowerCase()) {
  '.jpg' ||
  '.jpeg' ||
  '.png' ||
  '.webp' ||
  '.gif' ||
  '.bmp' ||
  '.heic' ||
  '.heif' => 'image',
  '.txt' || '.md' || '.csv' || '.json' || '.log' || '.yaml' || '.xml' => 'text',
  '.pdf' => 'pdf',
  '.htm' || '.html' => 'html',
  '.doc' ||
  '.docx' ||
  '.ppt' ||
  '.pptx' ||
  '.xls' ||
  '.xlsx' ||
  '.rtf' ||
  '.odt' => 'office',
  '.mp4' || '.mkv' || '.avi' || '.mov' || '.webm' => 'video',
  '.mp3' || '.wav' || '.aac' || '.flac' || '.m4a' => 'audio',
  _ => 'other',
};

class _Entry {
  _Entry({
    required this.id,
    required this.name,
    this.folder,
    this.at,
    this.review = false,
    this.size,
    this.image,
    this.text,
    this.notice,
  });

  final String id;
  final String name;
  final String? folder;
  final DateTime? at;
  final bool review;
  final int? size;
  final Uint8List? image;
  final String? text;
  final String? notice;
  late final String type = _typeOf(name);
  bool get local => folder == null;
  _Kind get kind => switch (type) {
    'image' => _Kind.image,
    'audio' || 'video' => _Kind.media,
    'other' => _Kind.other,
    _ => _Kind.document,
  };
  String get time {
    final date = at;
    if (date == null) return '';
    String two(int value) => value.toString().padLeft(2, '0');
    return '${date.month}月${date.day}日 ${two(date.hour)}:${two(date.minute)}';
  }

  String get source => local ? '本机手选' : '文件索引 · $folder';
  String get reference => local
      ? '本机文件「$name」（仅引用文件名，未附原件）'
      : '工作区「$folder」的文件索引「$name」· $time（未附原件）';
}

// 只读取用户主动挑选的文件。索引名称永远不作为路径使用。
Future<_Entry?> _chooseFile(BuildContext context) async {
  final chosen = await DesktopFileBrowser.choose(context, DesktopPickMode.file);
  if (chosen.isEmpty) return null;
  final file = File(chosen.single);
  final name = path.basename(file.path);
  final size = await file.length();
  final type = _typeOf(name);
  final image = type == 'image';
  final limit = image ? 8 * 1024 * 1024 : 128 * 1024;
  _Entry picked({String? notice, String? text, Uint8List? bytes}) => _Entry(
    id: 'local',
    name: name,
    size: size,
    image: bytes,
    text: text,
    notice: notice,
  );
  if (size == 0) return picked(notice: '文件为空');
  if (!image && type != 'text' && type != 'html') {
    return picked(notice: '暂不支持预览这种格式。');
  }
  if (image && size > limit) return picked(notice: '图片超过 8 MB，暂不预览。');
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in file.openRead(0, size.clamp(0, limit).toInt())) {
    bytes.add(chunk);
  }
  if (image) return picked(bytes: bytes.takeBytes());
  try {
    final truncated = size > limit;
    final text = utf8.decode(bytes.takeBytes(), allowMalformed: truncated);
    return picked(text: text, notice: truncated ? '仅显示开头 128 KB' : null);
  } on FormatException {
    return picked(notice: '仅支持预览 UTF-8 文本。');
  }
}

class _DesktopWorkspaceChangesState extends State<DesktopWorkspaceChanges> {
  final _search = TextEditingController();
  final _scroll = ScrollController();
  List<_Entry> _index = const [];
  _Entry? _local;
  String? _selected;
  String? _status;
  String? _pickError;
  _Kind _filter = _Kind.all;
  bool _detail = false;
  bool _loading = true;
  bool _picking = false;
  int _epoch = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(DesktopWorkspaceChanges oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.connection, widget.connection)) {
      _local = null;
      _selected = null;
      _detail = _picking = false;
      _pickError = null;
      _search.clear();
      _filter = _Kind.all;
      _load();
    }
  }

  @override
  void dispose() {
    _search.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final epoch = ++_epoch;
    setState(() {
      _loading = true;
      _index = const [];
      _status = null;
    });
    try {
      final result = await widget.connection.request(
        'workspace.read',
        const {},
      );
      if (!mounted || epoch != _epoch) return;
      final roots = <String, String>{
        for (final root in (result['roots'] as List).cast<RpcValues>())
          if (root['state'] != 'unconnected')
            root['rootId'] as String: root['name'] as String,
      };
      final today = result['today'] as RpcValues;
      final items = <_Entry>[
        for (final row in (today['entries'] as List).cast<RpcValues>())
          if (roots.containsKey(row['rootId']))
            _Entry(
              id: 'index:${row['factId']}',
              name: row['name'] as String,
              folder: roots[row['rootId']]!,
              at: DateTime.fromMillisecondsSinceEpoch(row['at'] as int),
              review: row['pendingReview'] == true || row['acrossGap'] == true,
            ),
      ]..sort((a, b) => b.at!.compareTo(a.at!));
      setState(() {
        _index = items;
        _loading = false;
        if ((result['roots'] as List).isEmpty) {
          _status = '还没有授权工作区文件夹';
        } else if (today['coverageComplete'] == false ||
            today['hasUnresolvedGaps'] == true) {
          _status = '部分文件变动可能未收录';
        } else if ((today['newVersions'] as int? ?? 0) > items.length) {
          _status = '仅显示今日部分文件变动';
        }
      });
    } on Object {
      if (!mounted || epoch != _epoch) return;
      setState(() {
        _loading = false;
        _status = '暂时无法读取工作区，请刷新重试';
      });
    }
  }

  void _reset() {
    _search.clear();
    _filter = _Kind.all;
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  Future<void> _pick() async {
    final connection = widget.connection;
    setState(() {
      _picking = true;
      _pickError = null;
    });
    try {
      final picked = await _chooseFile(context);
      if (!mounted ||
          !identical(connection, widget.connection) ||
          picked == null) {
        return;
      }
      _reset();
      setState(() {
        _local = picked;
        _selected = picked.id;
        _detail = true;
      });
    } on Object {
      if (mounted && identical(connection, widget.connection)) {
        setState(() => _pickError = '文件未能打开，请重新选择');
      }
    } finally {
      if (mounted && identical(connection, widget.connection)) {
        setState(() => _picking = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final query = _search.text.trim().toLowerCase();
    final files = <_Entry>[?_local, ..._index];
    final visible = files
        .where(
          (item) =>
              (_filter == _Kind.all || item.kind == _filter) &&
              '${item.name} ${item.source}'.toLowerCase().contains(query),
        )
        .toList();
    final current =
        visible.where((item) => item.id == _selected).firstOrNull ??
        visible.firstOrNull;
    return LayoutBuilder(
      builder: (context, box) {
        const kind = DesktopPaneKind.files;
        final split = kind.fits(context, box.maxWidth);
        final sidebar = _directory(
          visible,
          split ? current : null,
          files.isEmpty,
          split: split,
        );
        final inDetail = !split && _detail && current != null;
        final panes = DesktopPanes(
          kind: kind,
          directory: split ? sidebar : null,
          child: !split && !inDetail
              ? PartnerReadingPane(child: sidebar)
              : current != null
              ? _reader(current, narrow: !split)
              : Center(
                  child: files.isEmpty
                      ? AppButton(
                          label: '选择本机文件',
                          iconData: AppIcons.folderOpen,
                          onPressed: _picking ? null : _pick,
                        )
                      : AppButton(
                          label: '清除筛选',
                          variant: AppButtonVariant.neutralText,
                          onPressed: () => setState(_reset),
                        ),
                ),
        );
        final bar = widget.topBarBuilder;
        final leave = widget.onWorkspaces;
        if (bar == null || leave == null) return panes;

        // 窄窗详情只保留一个返回入口。管理工作区和问伙伴直接离开本页。
        final back = inDetail ? _showList : leave;
        return PopScope<Object?>(
          canPop: !inDetail,
          onPopInvokedWithResult: (popped, _) {
            if (!popped && inDetail) _showList();
          },
          child: CallbackShortcuts(
            bindings: {const SingleActivator(LogicalKeyboardKey.escape): back},
            child: Focus(
              autofocus: true,
              child: DesktopPaneHost(
                active: kind,
                expanded: split,
                wide:
                    box.maxWidth >= PartnerLayout.compact &&
                    box.maxHeight >= 420,
                showDirectory: _showList,
                heading: bar(inDetail ? '返回文件变动' : '返回工作区', back),
                child: panes,
              ),
            ),
          ),
        );
      },
    );
  }

  void _showList() => setState(() => _detail = false);

  Widget _directory(
    List<_Entry> files,
    _Entry? active,
    bool empty, {
    required bool split,
  }) {
    final theme = context.textTheme;
    final firstIndexed = files.where((e) => !e.local).firstOrNull;
    final muted = theme.bodySmall?.copyWith(
      color: context.colorScheme.onSurfaceVariant,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DesktopDirectoryHeading(
          title: '文件变动',
          actions: [
            if (!empty && (active == null || active.local))
              IconButton(
                tooltip: '选择本机文件',
                icon: const Icon(AppIcons.add),
                onPressed: _picking ? null : _pick,
              ),
            if (widget.onWorkspaces != null && !empty)
              IconButton(
                tooltip: '管理工作区',
                onPressed: widget.onWorkspaces,
                icon: const Icon(AppIcons.folder),
              ),
            IconButton(
              tooltip: '刷新文件索引',
              icon: const Icon(AppIcons.refresh),
              onPressed: _loading ? null : _load,
            ),
          ],
        ),
        if (_loading) const LinearProgressIndicator(),
        if (!empty) ...[
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.lg,
              vertical: AppSpacing.sm,
            ),
            child: FileLibrarySearchBar(
              controller: _search,
              hint: '搜索文件名或工作区',
              onChanged: (_) => setState(() {}),
            ),
          ),
          AppSegmentedControl<_Kind>(
            placement: SegmentedPlacement.groupToolbar,
            segments: [
              for (final kind in _Kind.values)
                SegmentItem(value: kind, label: kind.label),
            ],
            selected: {_filter},
            onSelectionChanged: (values) =>
                setState(() => _filter = values.single),
          ),
        ],
        Expanded(
          child: ListView(
            key: const PageStorageKey('desktop.workspace.changes.list'),
            controller: _scroll,
            padding: DesktopDirectoryStyle.listPadding,
            children: [
              if (_pickError != null)
                Text(
                  _pickError!,
                  style: theme.bodySmall?.copyWith(
                    color: context.colorScheme.error,
                  ),
                ),
              if (empty && !_loading) ...[
                const SizedBox(height: AppSpacing.section),
                Center(
                  child: Text(_status ?? '今天还没有文件变动', style: theme.titleMedium),
                ),
                const SizedBox(height: AppSpacing.sm),
                Text(
                  '选择本机文件，在此窗口预览图片或文字。',
                  textAlign: TextAlign.center,
                  style: muted,
                ),
                const SizedBox(height: AppSpacing.xl),
                if (!split)
                  Center(
                    child: AppButton(
                      label: '选择本机文件',
                      iconData: AppIcons.folderOpen,
                      onPressed: _picking ? null : _pick,
                    ),
                  ),
                if (widget.onWorkspaces != null)
                  Center(
                    child: AppButton(
                      label: '管理工作区',
                      variant: AppButtonVariant.text,
                      onPressed: widget.onWorkspaces,
                    ),
                  ),
              ] else if (!empty) ...[
                if (_status != null)
                  Padding(
                    padding: const EdgeInsets.all(AppSpacing.sm),
                    child: Text(_status!, style: muted),
                  ),
                if (files.isEmpty) ...[
                  const SizedBox(height: AppSpacing.xl),
                  const Center(child: Text('没有匹配的文件')),
                  if (!split)
                    Center(
                      child: AppButton(
                        label: '清除筛选',
                        variant: AppButtonVariant.neutralText,
                        onPressed: () => setState(_reset),
                      ),
                    ),
                ],
                for (final item in files) ...[
                  if (item.local || item == firstIndexed)
                    Padding(
                      padding: const EdgeInsets.all(AppSpacing.sm),
                      child: Text(item.local ? '此窗口' : '今日工作区变动', style: muted),
                    ),
                  PartnerActionRow(
                    key: ValueKey(item.id),
                    title: item.name,
                    subtitle: item.local
                        ? '本机手选'
                        : '${item.folder} · ${item.time}',
                    leading: _thumbnail(item),
                    selected: item == active,
                    directoryEntry: true,
                    onTap: () => setState(() {
                      _selected = item.id;
                      _detail = true;
                    }),
                  ),
                ],
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _thumbnail(_Entry item) {
    final fallback = Icon(fileLibraryTypeIcon(item.type), size: AppIconSize.xl);
    if (item.image == null) return fallback;
    return SizedBox.square(
      dimension: AppSpacing.section,
      child: Image.memory(
        item.image!,
        cacheWidth: 96,
        fit: BoxFit.contain,
        errorBuilder: (_, _, _) => fallback,
      ),
    );
  }

  Widget _reader(_Entry item, {required bool narrow}) {
    final muted = context.textTheme.bodySmall?.copyWith(
      color: context.colorScheme.onSurfaceVariant,
    );
    final bytes = item.size;
    return DesktopDetailFrame(
      key: ObjectKey(item),
      header: DesktopDetailHeader(
        title: item.name,
        selectable: true,
        leading: narrow && widget.topBarBuilder == null
            ? IconButton(
                tooltip: '返回文件变动',
                onPressed: _showList,
                icon: const Icon(AppIcons.chevronLeft),
              )
            : Icon(
                fileLibraryTypeIcon(item.type),
                color: context.tokenColors.primaryText,
              ),
        caption: Text(item.source, style: muted),
        actions: [
          AppButton(
            label: '问伙伴',
            iconData: AppIcons.quote,
            onPressed: () => widget.onAsk(item.reference),
          ),
          if (!item.local)
            AppButton(
              label: '选择本机文件',
              variant: AppButtonVariant.neutralText,
              iconData: AppIcons.folderOpen,
              onPressed: _picking ? null : _pick,
            ),
          if (item.local)
            IconButton(
              tooltip: '关闭本机预览',
              icon: const Icon(AppIcons.close),
              onPressed: () => setState(() {
                _local = null;
                _selected = null;
                _detail = false;
              }),
            ),
        ],
      ),
      child: DesktopDocumentSurface(
        fluid: item.image != null || !item.local,
        child: ListView(
          primary: false,
          padding: const EdgeInsets.all(AppSpacing.md),
          children: [
            Text(
              [
                item.kind.label,
                if (bytes != null)
                  bytes < 1024
                      ? '$bytes B'
                      : bytes < 1024 * 1024
                      ? '${(bytes / 1024).toStringAsFixed(1)} KB'
                      : '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB',
                if (!item.local) item.time,
                if (item.review) '待核对',
              ].join('   ·   '),
              style: muted,
            ),
            const SizedBox(height: AppSpacing.sm),
            Text(
              item.local
                  ? '仅在此窗口预览。问伙伴时只引用文件名。'
                  : '这里只记录文件变动。问伙伴时引用文件名、工作区和时间，不附原件。',
              style: muted,
            ),
            const Divider(height: AppSpacing.xxl),
            if (!item.local && widget.onWorkspaces != null)
              PartnerActionRow(
                title: item.folder!,
                subtitle: '查看工作区授权',
                icon: AppIcons.folder,
                trailing: const Icon(AppIcons.chevronRight),
                onTap: widget.onWorkspaces,
              ),
            if (item.notice != null) Text(item.notice!, style: muted),
            if (item.image != null)
              Image.memory(
                item.image!,
                fit: BoxFit.contain,
                cacheWidth: 1440,
                errorBuilder: (_, _, _) => const Text('无法预览这张图片'),
              ),
            if (item.text != null)
              SelectableText(
                item.text!,
                contextMenuBuilder: AppTextSelectionMenu.editable,
                style: context.textTheme.bodyLarge,
              ),
          ],
        ),
      ),
    );
  }
}
