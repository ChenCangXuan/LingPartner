/// ZIP 压缩包尾部 64 KiB 秒开目录树预览面板（总方案 §2.1 #2）。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icon_size.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/partner_theme.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../remote/remote_file_preview_client.dart';
import '../../../widgets/common/app_empty_state.dart';
import '../../../widgets/common/app_loading_state.dart';
import '../../../widgets/common/app_tap_target.dart';
import '../../../widgets/common/app_toast.dart';
import '../remote_detail_widgets.dart';
import '../remote_editorial_tokens.dart';
import 'preview_format_classifier.dart';
import 'remote_file_preview_error.dart' show describeRemotePreviewError;
import 'zip_archive_reader.dart';

/// ZIP 压缩包秒开目录树面板（面包屑 + 即时搜索 + 点击条目按需单抽直览）。
class ZipArchivePane extends StatefulWidget {
  const ZipArchivePane({
    super.key,
    required this.client,
    required this.sessionId,
    required this.archivePath,
    required this.onOpenEntry,
    this.initialLocalFile,
  });

  final RemoteFilePreviewClient client;
  final String sessionId;
  final String archivePath;
  final ValueChanged<ZipArchiveEntry> onOpenEntry;
  final File? initialLocalFile;

  @override
  State<ZipArchivePane> createState() => _ZipArchivePaneState();
}

class _ZipArchivePaneState extends State<ZipArchivePane> {
  final TextEditingController _searchController = TextEditingController();

  bool _loading = true;
  String? _errorText;
  List<ZipArchiveEntry> _entries = const <ZipArchiveEntry>[];
  String _currentDir = '';
  String _query = '';

  @override
  void initState() {
    super.initState();
    unawaited(_loadListing());
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _loadListing() async {
    setState(() {
      _loading = true;
      _errorText = null;
    });
    try {
      final List<ZipArchiveEntry> entries;
      if (widget.initialLocalFile != null) {
        final File file = widget.initialLocalFile!;
        final int size = await file.length();
        entries = await readZipListing((int offset, int length) async {
          final RandomAccessFile raf = await file.open();
          try {
            await raf.setPosition(offset);
            return await raf.read(length);
          } finally {
            await raf.close();
          }
        }, size);
      } else {
        final RemoteFileStat info = await widget.client.stat(
          widget.sessionId,
          widget.archivePath,
        );
        final int? size = info.bytes;
        if (size == null || size < 22) {
          throw const ZipListingException('not-zip');
        }
        entries = await readZipListing(
          (int offset, int length) => widget.client.readRange(
            widget.sessionId,
            widget.archivePath,
            offset: offset,
            length: length,
          ),
          size,
        );
      }
      if (!mounted) return;
      setState(() {
        _entries = entries;
        _loading = false;
      });
    } on ZipListingException catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _errorText = error.code == 'too-large'
            ? '压缩包目录索引过大，暂时无法在手机端展开。'
            : '这份文件不是标准压缩包格式，无法展开目录。';
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _errorText = describeRemotePreviewError(
          error,
          fallback: '读取压缩包目录失败，请检查电脑连接后重试。',
        );
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const AppLoadingState(message: '正在读取压缩包目录');
    }
    if (_errorText != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.lg),
          child: AppEmptyState(
            icon: AppIcons.archive,
            title: '无法展开压缩包',
            description: _errorText!,
            primaryActionLabel: '重新加载',
            onPrimaryAction: _loadListing,
          ),
        ),
      );
    }

    final bool searching = _query.trim().isNotEmpty;
    final List<ZipArchiveEntry> searchHits = searching
        ? searchZipEntries(_entries, _query)
        : const <ZipArchiveEntry>[];
    final List<ZipTreeItem> treeItems = searching
        ? const <ZipTreeItem>[]
        : listZipDirectoryChildren(_entries, _currentDir);
    final List<String> crumbs = _currentDir.isEmpty
        ? const <String>[]
        : _currentDir.split('/');

    return Column(
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.pageMargin,
            AppSpacing.sm,
            AppSpacing.pageMargin,
            AppSpacing.xs,
          ),
          child: RemoteSearchField(
            controller: _searchController,
            hint: '在 ${_entries.length} 个压缩包条目中搜索',
            onChanged: (value) => setState(() => _query = value),
          ),
        ),
        if (!searching)
          SizedBox(
            height: PartnerTheme.sizeTouchTarget,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
              children: <Widget>[
                _BreadcrumbChip(
                  label: '根目录',
                  active: _currentDir.isEmpty,
                  onTap: _currentDir.isEmpty
                      ? null
                      : () => setState(() => _currentDir = ''),
                ),
                for (int i = 0; i < crumbs.length; i++) ...<Widget>[
                  const Center(
                    child: Icon(AppIcons.chevronRight, size: AppIconSize.xs),
                  ),
                  _BreadcrumbChip(
                    label: crumbs[i],
                    active: i == crumbs.length - 1,
                    onTap: i == crumbs.length - 1
                        ? null
                        : () => setState(
                            () => _currentDir = crumbs
                                .sublist(0, i + 1)
                                .join('/'),
                          ),
                  ),
                ],
              ],
            ),
          ),
        const RemoteDivider(),
        Expanded(
          child: (searching ? searchHits.isEmpty : treeItems.isEmpty)
              ? Center(
                  child: AppEmptyState(
                    icon: searching ? AppIcons.searchEmpty : AppIcons.folder,
                    title: searching ? '没有找到匹配文件' : '当前目录为空',
                    description: searching ? '换个关键词试试看。' : null,
                    compact: true,
                  ),
                )
              : ListView.separated(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.pageMargin,
                  ),
                  itemCount: searching ? searchHits.length : treeItems.length,
                  separatorBuilder: (_, _) => const RemoteDivider(),
                  itemBuilder: (context, index) {
                    if (searching) {
                      final entry = searchHits[index];
                      return _ArchiveRow(
                        title: entry.name,
                        subtitle:
                            '${entry.path} · ${formatPreviewFileSize(entry.size)}',
                        encrypted: entry.encrypted,
                        onTap: () => _handleEntryTap(entry),
                      );
                    }
                    final item = treeItems[index];
                    return _ArchiveRow(
                      title: item.name,
                      subtitle: item.isFolder
                          ? '${item.childCount} 项'
                          : '${formatPreviewFileSize(item.size)}${item.encrypted ? ' · 已加密' : ''}',
                      folder: item.isFolder,
                      encrypted: item.encrypted,
                      onTap: () {
                        if (item.isFolder) {
                          setState(() => _currentDir = item.fullPath);
                        } else if (item.entry != null) {
                          _handleEntryTap(item.entry!);
                        }
                      },
                    );
                  },
                ),
        ),
      ],
    );
  }

  void _handleEntryTap(ZipArchiveEntry entry) {
    if (entry.encrypted) {
      AppToast.show(
        context,
        message: '压缩包内该文件已加密，暂不支持直接预览',
        type: ToastType.warning,
      );
      return;
    }
    widget.onOpenEntry(entry);
  }
}

class _ArchiveRow extends StatelessWidget {
  const _ArchiveRow({
    required this.title,
    required this.subtitle,
    required this.encrypted,
    required this.onTap,
    this.folder = false,
  });

  final String title;
  final String subtitle;
  final bool folder;
  final bool encrypted;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final type = RemoteEditorialTokens(tokens);
    return RemotePaperItem(
      onTap: onTap,
      child: Row(
        children: [
          Icon(
            folder
                ? AppIcons.folder
                : encrypted
                ? AppIcons.lock
                : AppIcons.fileGeneric,
            size: AppIconSize.lg,
            color: folder ? tokens.primaryText : tokens.textSecondary,
          ),
          const SizedBox(width: AppSpacing.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: type.heading,
                ),
                const SizedBox(height: AppSpacing.half),
                Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: type.note,
                ),
              ],
            ),
          ),
          if (folder) ...[
            const SizedBox(width: AppSpacing.sm),
            Icon(
              AppIcons.chevronRight,
              size: AppIconSize.sm,
              color: tokens.textTertiary,
            ),
          ],
        ],
      ),
    );
  }
}

class _BreadcrumbChip extends StatelessWidget {
  const _BreadcrumbChip({
    required this.label,
    required this.active,
    required this.onTap,
  });

  final String label;
  final bool active;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final content = ConstrainedBox(
      constraints: const BoxConstraints(minWidth: PartnerTheme.sizeTouchTarget),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
        child: Center(
          child: Text(
            label,
            style: PartnerTypography.metricLabel.copyWith(
              color: active ? tokens.textPrimary : tokens.primaryText,
              fontWeight: active ? FontWeight.w600 : FontWeight.w500,
            ),
          ),
        ),
      ),
    );
    if (active) return Semantics(selected: true, child: content);
    return AppTapTarget(
      onTap: onTap,
      borderRadius: BorderRadius.circular(context.shape.listItemRadius),
      child: content,
    );
  }
}
