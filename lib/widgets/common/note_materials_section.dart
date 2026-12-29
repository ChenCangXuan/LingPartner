/// 笔记底部的资料区（契约 `12` §12.6.2、`09` §9.6.3）。
///
/// ## 只读展示 + 两件真实动作
///
/// 有引用时按顺序列出：图片给缩略图、其它文件给类型图标与大小；点一下用系统
/// 应用打开，右侧「移除」只摘这一篇的引用（**不动资料库原件，也不动别的笔记**）。
/// 空的时候**整块不占位**——返回空盒子，不留一条「还没有挂文件」的空行。
///
/// ## 为什么读不到原图也照样显示
///
/// 资料行在、原件被清理掉了：仍然列出标题，只把缩略图位置换成类型图标，并在
/// 点击时如实说「原件不在本机」。隐藏这一行会让用户以为引用丢了。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../business/file_library_type_icon.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/logging/app_logger.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../data/db/databases.dart';
import '../../data/db/record_tables_v2.dart';
import '../../data/repositories/attachment_refs_repository.dart';
import '../../services/file_library/file_open_channel.dart';
import '../../services/file_library/file_storage_service.dart';
import '../common/app_toast.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 笔记底部的资料区。
class NoteMaterialsSection extends StatefulWidget {
  const NoteMaterialsSection({
    super.key,
    required this.database,
    required this.recordId,
    this.storage,
    this.onChanged,
    this.revision = 0,
    this.inlineIds = const {},
  });

  final RecordsDatabase database;

  /// 这篇笔记的记录 id。
  final String recordId;

  /// 热层读取（缩略图用）；为空时现建。
  final FileStorageService? storage;

  /// 引用变化后回调（编辑器据此提示「资料变了」）。
  final VoidCallback? onChanged;

  /// 外部改动计数：页面在别处挂了资料后加一，这里据此重读。
  ///
  /// 用计数而不是让页面持有本组件的状态：本组件自己也在写引用，两边各管一段，
  /// 谁写谁刷新，不互相踩。
  final int revision;
  final Set<String> inlineIds;

  @override
  State<NoteMaterialsSection> createState() => _NoteMaterialsSectionState();
}

class _NoteMaterialsSectionState extends State<NoteMaterialsSection> {
  bool _loading = true;
  bool _failed = false;
  List<FileLibraryEntryV2Row> _rows = const <FileLibraryEntryV2Row>[];
  FileStorageService? _storage;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(NoteMaterialsSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.recordId != widget.recordId ||
        oldWidget.revision != widget.revision) {
      _load();
    }
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final List<String> ids = await AttachmentRefsRepository(widget.database)
          .listFor(widget.recordId);
      final List<FileLibraryEntryV2Row> rows = ids.isEmpty
          ? const <FileLibraryEntryV2Row>[]
          : await (widget.database.select(
              widget.database.fileLibraryEntriesV2,
            )..where((FileLibraryEntriesV2 t) => t.id.isIn(ids))).get();
      final Map<String, FileLibraryEntryV2Row> byId =
          <String, FileLibraryEntryV2Row>{
            for (final FileLibraryEntryV2Row row in rows) row.id: row,
          };
      if (!mounted) return;
      setState(() {
        _rows = <FileLibraryEntryV2Row>[
          for (final String id in ids)
            if (byId[id] != null) byId[id]!,
        ];
        _loading = false;
      });
    } catch (error, stack) {
      AppLogger.instance.e(
        '笔记资料读取失败 error=$error',
        tag: LogTag.ui,
        error: error,
        stackTrace: stack,
      );
      if (!mounted) return;
      setState(() {
        _failed = true;
        _loading = false;
      });
    }
  }

  Future<FileStorageService> _ensureStorage() async {
    final FileStorageService? injected = widget.storage;
    if (injected != null) return injected;
    return _storage ??= await FileStorageService.create();
  }

  Future<void> _open(FileLibraryEntryV2Row row) async {
    final String path = row.originalFileUri.trim();
    if (path.isEmpty || !await File(path).exists()) {
      if (!mounted) return;
      AppToast.show(
        context,
        message: '「${row.title}」的原件不在本机了，资料库里还留着它的信息',
        type: ToastType.warning,
      );
      return;
    }
    final FileOpenResult result = await FileOpenChannel().openFile(
      path,
      title: row.title,
    );
    if (!mounted || result.ok) return;
    AppToast.show(
      context,
      message: result.code == FileOpenCode.noContext
          ? '这会儿调不动系统应用'
          : '打不开这个文件（${result.code}）',
      type: ToastType.error,
    );
  }

  /// 移除这一篇的引用。**不删资料库原件**，也不影响别的笔记。
  Future<void> _detach(FileLibraryEntryV2Row row) async {
    await AttachmentRefsRepository(widget.database)
        .detach(recordId: widget.recordId, attachmentId: row.id);
    if (!mounted) return;
    await _load();
    widget.onChanged?.call();
    if (!mounted) return;
    AppToast.show(context, message: '已从这篇笔记移除「${row.title}」，资料库里的原件还在');
  }

  @override
  Widget build(BuildContext context) {
    // **空时不占位**：没有引用就什么都不画，不留一条空标题。
    final tail = _rows.where((row) => !widget.inlineIds.contains(row.id));
    if (!_loading && !_failed && tail.isEmpty) return const SizedBox.shrink();
    final tokens = context.tokenColors;
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.lg),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(AppIcons.paperclip, size: 16, color: tokens.textTertiary),
              const SizedBox(width: AppSpacing.xs),
              Text(
                '资料',
                style: TextStyle(
                  fontSize: PartnerTypography.caption,
                  color: tokens.textTertiary,
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.sm),
          if (_loading)
            Text(
              '正在读资料…',
              style: TextStyle(
                fontSize: PartnerTypography.caption,
                color: tokens.textTertiary,
              ),
            )
          else if (_failed)
            Text(
              '资料读不出来，稍后重试',
              style: TextStyle(
                fontSize: PartnerTypography.caption,
                color: tokens.textTertiary,
              ),
            )
          else
            for (final FileLibraryEntryV2Row row in tail)
              _MaterialTile(
                key: ValueKey<String>('note.material.${row.id}'),
                row: row,
                storageLoader: _ensureStorage,
                onOpen: () => _open(row),
                onRemove: () => _detach(row),
              ),
        ],
      ),
    );
  }
}

/// 一行资料：缩略图（图片）或类型图标（其它），标题 + 大小，点开 + 移除。
class _MaterialTile extends StatefulWidget {
  const _MaterialTile({
    super.key,
    required this.row,
    required this.storageLoader,
    required this.onOpen,
    required this.onRemove,
  });

  final FileLibraryEntryV2Row row;
  final Future<FileStorageService> Function() storageLoader;
  final VoidCallback onOpen;
  final VoidCallback onRemove;

  @override
  State<_MaterialTile> createState() => _MaterialTileState();
}

class _MaterialTileState extends State<_MaterialTile> {
  Uint8List? _thumb;
  bool _thumbTried = false;

  bool get _isImage => widget.row.fileType == 'image';

  @override
  void initState() {
    super.initState();
    if (_isImage) _loadThumb();
  }

  Future<void> _loadThumb() async {
    if (_thumbTried) return;
    _thumbTried = true;
    final String uri = widget.row.originalFileUri.trim();
    if (uri.isEmpty) return;
    try {
      final FileStorageService storage = await widget.storageLoader();
      final Uint8List bytes = await storage.readHotFile(uri);
      if (!mounted || bytes.isEmpty) return;
      setState(() => _thumb = bytes);
    } catch (_) {
      // 原件不在：保持类型图标，不把它当成错误弹窗（这是可预期的一种状态）。
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final FileLibraryEntryV2Row row = widget.row;
    final bool originalMissing = row.deletedAt != null;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.sm),
      child: InkWell(
        onTap: widget.onOpen,
        borderRadius: BorderRadius.circular(context.shape.card),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
          child: Row(
            children: <Widget>[
              _thumbWidget(tokens),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Text(
                      row.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: PartnerTypography.bodyMedium,
                        color: tokens.textPrimary,
                      ),
                    ),
                    Text(
                      originalMissing
                          ? '原件已移除'
                          : _sizeLabel(row.originalFileSize),
                      style: TextStyle(
                        fontSize: PartnerTypography.caption,
                        color: tokens.textTertiary,
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: '从这篇笔记移除（资料库原件保留）',
                icon: const Icon(AppIcons.close, size: 18),
                color: tokens.textTertiary,
                onPressed: widget.onRemove,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _thumbWidget(PartnerTokenColors tokens) {
    final Uint8List? bytes = _thumb;
    final Widget fallback = Icon(
      fileLibraryTypeIcon(widget.row.fileType),
      size: 22,
      color: tokens.textTertiary,
    );
    return ClipRRect(
      borderRadius: BorderRadius.circular(context.shape.micro),
      child: SizedBox(
        width: AppSpacing.section,
        height: AppSpacing.section,
        child: bytes == null
            ? Center(child: fallback)
            : Image.memory(
                bytes,
                fit: BoxFit.cover,
                errorBuilder: (_, _, _) => Center(child: fallback),
              ),
      ),
    );
  }

  static String _sizeLabel(int bytes) {
    if (bytes <= 0) return '空文件';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
}
