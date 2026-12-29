import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as path;

import '../business/file_library_type_icon.dart';
import '../core/extensions/context_extension.dart';
import '../core/partner/present_result.dart' show PresentSource;
import '../core/theme/app_icon_size.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_theme.dart';
import '../data/repositories/file_library_repository.dart'
    show FileLibrarySource;
import '../features/file_library/widgets/file_library_search_bar.dart';
import '../ui/partner/partner_collection.dart'
    show CollectionOpenResult, CollectionOriginal;
import '../widgets/common/app_button.dart';
import '../widgets/common/app_center_dialog.dart';
import '../widgets/common/app_overflow_menu.dart';
import '../widgets/common/app_segmented_control.dart';
import '../widgets/common/partner_surface.dart';
import 'companion/desktop_documents.dart';
import 'companion/desktop_results.dart' show desktopSheetPreview;
import 'desktop_detail_frame.dart';
import 'desktop_note_file.dart';
import 'desktop_panes.dart';
import 'local_rpc.dart';
import 'windows_launch.dart';

part 'desktop_library_saved.dart';
part 'desktop_library_open.dart';
part 'desktop_library_preview.dart';

/// 只显示已存入资料库的原件。浏览目录和打开详情均为只读操作。
class DesktopLibrary extends StatelessWidget {
  const DesktopLibrary({
    super.key,
    required this.connection,
    required this.onAdd,
  });

  final DesktopNotesConnection connection;

  /// 由窗口负责选取并保存文件。成功后重新读取目录，取消时保留原来的视图。
  final Future<bool> Function(BuildContext context) onAdd;

  @override
  Widget build(BuildContext context) => _SavedLibrary(
    key: ObjectKey(connection),
    connection: connection,
    onAdd: onAdd,
  );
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
  '.txt' ||
  '.md' ||
  '.markdown' ||
  '.tsv' ||
  '.csv' ||
  '.json' ||
  '.log' ||
  '.yaml' ||
  '.xml' => 'text',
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

_Kind _kindOf(String type) => switch (type) {
  'image' => _Kind.image,
  'audio' || 'video' => _Kind.media,
  'other' => _Kind.other,
  _ => _Kind.document,
};

class _LibraryBrowse {
  final search = TextEditingController();
  final scroll = ScrollController();
  _Kind filter = _Kind.all;
  String get query => search.text.trim().toLowerCase();
  bool matches(_Kind kind) => filter == _Kind.all || filter == kind;

  void rewind() {
    if (scroll.hasClients) scroll.jumpTo(0);
  }

  void clear() {
    search.clear();
    filter = _Kind.all;
    rewind();
  }

  void dispose() {
    search.dispose();
    scroll.dispose();
  }
}

class _LibraryControls extends StatelessWidget {
  const _LibraryControls({required this.browse, required this.onChange});

  final _LibraryBrowse browse;
  final VoidCallback onChange;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.lg,
          vertical: AppSpacing.sm,
        ),
        child: FileLibrarySearchBar(
          controller: browse.search,
          hint: '搜索文件名',
          onChanged: (_) => onChange(),
        ),
      ),
      AppSegmentedControl.singleValue<_Kind>(
        placement: SegmentedPlacement.groupToolbar,
        segments: [
          for (final kind in _Kind.values)
            SegmentItem(value: kind, label: kind.label),
        ],
        selectedValue: browse.filter,
        onValueChanged: (value) {
          browse.filter = value;
          onChange();
        },
      ),
    ],
  );
}

class _LibraryHint extends StatelessWidget {
  const _LibraryHint(this.icon, this.title, [this.hint]);

  final IconData icon;
  final String title;
  final String? hint;

  @override
  Widget build(BuildContext context) => Center(
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(AppSpacing.lg),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: AppIconSize.xxl, color: context.colorScheme.primary),
          const SizedBox(height: AppSpacing.lg),
          Text(
            title,
            style: context.textTheme.titleMedium,
            textAlign: TextAlign.center,
          ),
          if (hint != null) ...[
            const SizedBox(height: AppSpacing.sm),
            Text(
              hint!,
              style: context.textTheme.bodyMedium?.copyWith(
                color: context.colorScheme.onSurfaceVariant,
              ),
              textAlign: TextAlign.center,
            ),
          ],
        ],
      ),
    ),
  );
}
