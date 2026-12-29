/// 从资料库选文件（任务表单附件区与「从资料库选择」按钮的落地实现）。
///
/// ## 这个文件补的是什么
///
/// `task_sheet.dart` 的 `_fileLibraryPickerUnavailable` 此前只弹一句
/// 「从资料库选文件还没接进来」——按钮名承诺了一个动作，点了什么都没发生
/// （正是用户明令禁止的「砍功能」形态）。
///
/// 旧工程的 `FileLibraryPickerSheet`（139 行）依赖 riverpod 的资料库
/// provider；本工程资料库数据在记录域库（`file_library_entries_v2`）。
/// 所以这里重建了一个**同形态**的选择面板：
///
/// | 旧 | 这里 |
/// |---|---|
/// | 瀑布流缩略图 + 标题 | 列表行（图标 + 标题 + 类型角标） |
/// | 搜索 | 搜索框（本地过滤标题） |
/// | 单选返回 fileId | 同 |
///
/// **没有缩略图**：那要 `FileLibraryGridItem`（528 行）+ 原图缓存 + 热层
/// 文件存储三个注入对象，而选择面板只需要「认出是哪个文件」。
/// 给一个占位灰块比给文字更糟——它会让用户以为图没加载出来。
library;

import 'package:flutter/material.dart';

import '../../../../business/file_library_type_icon.dart';
import '../../../../core/theme/app_icon_size.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../data/db/databases.dart';
import '../../../../data/repositories/file_library_repository.dart';
import '../../../../widgets/common/app_bottom_sheet.dart';
import '../../../../widgets/common/app_empty_state.dart';
import '../../../../widgets/common/app_input.dart';
import '../../../../widgets/common/app_loading_state.dart';
import '../../../../widgets/common/partner_surface.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 弹出资料库选择面板，返回选中的 fileId（取消返回 null）。
Future<String?> showFileLibraryPicker(
  BuildContext context,
  RecordsDatabase database, {
  String? subtitle,
}) {
  return AppBottomSheet.show<String>(
    context,
    title: '从资料库选择',
    subtitle: subtitle ?? '选中的文件会作为引用挂到这条任务上',
    child: _FileLibraryPickerBody(database: database),
  );
}

class _FileLibraryPickerBody extends StatefulWidget {
  const _FileLibraryPickerBody({required this.database});

  final RecordsDatabase database;

  @override
  State<_FileLibraryPickerBody> createState() => _FileLibraryPickerBodyState();
}

class _FileLibraryPickerBodyState extends State<_FileLibraryPickerBody> {
  final TextEditingController _search = TextEditingController();
  List<FileLibraryPickRow> _items = const <FileLibraryPickRow>[];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final List<FileLibraryEntryV2Row> rows =
        await FileLibraryRepository(
          widget.database,
        ).latestVisible(limit: 100);
    if (!mounted) return;
    final counts = <String, int>{};
    for (final row in rows) {
      counts.update(row.title, (n) => n + 1, ifAbsent: () => 1);
    }
    setState(() {
      _items = <FileLibraryPickRow>[
        for (final FileLibraryEntryV2Row r in rows)
          FileLibraryPickRow(
            id: r.id,
            title: r.title,
            fileType: r.fileType,
            archiveStatus: r.archiveStatus,
            detail: counts[r.title] == 1 ? '' : _describe(r),
          ),
      ];
      _loading = false;
    });
  }

  String _describe(FileLibraryEntryV2Row row) {
    final time = row.createdAt.toLocal();
    String pad(int n) => n.toString().padLeft(2, '0');
    return '${time.month}月${time.day}日 ${pad(time.hour)}:${pad(time.minute)} · ${row.originalFileSize} 字节';
  }

  List<FileLibraryPickRow> get _visible {
    final String needle = _search.text.trim().toLowerCase();
    if (needle.isEmpty) return _items;
    return <FileLibraryPickRow>[
      for (final FileLibraryPickRow i in _items)
        if (i.title.toLowerCase().contains(needle)) i,
    ];
  }

  @override
  Widget build(BuildContext context) {
    final List<FileLibraryPickRow> visible = _visible;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        AppInput(
          controller: _search,
          hint: '搜索标题',
          prefixIcon: AppIcons.search,
          onChanged: (String _) => setState(() {}),
        ),
        const SizedBox(height: AppSpacing.sm),
        if (_loading)
          const AppLoadingState(message: '正在读取资料…')
        else if (_items.isEmpty)
          const Padding(
            padding: EdgeInsets.only(top: AppSpacing.lg),
            child: AppEmptyState(
              icon: AppIcons.folderOpen,
              title: '资料库还是空的',
              description: '先在资料库页保存文件，再回来选择',
            ),
          )
        else if (visible.isEmpty)
          const Padding(
            padding: EdgeInsets.only(top: AppSpacing.lg),
            child: AppEmptyState(
              icon: AppIcons.searchEmpty,
              title: '没有匹配的文件',
              description: '换个关键词试试',
            ),
          )
        else
          for (final item in visible)
            PartnerActionRow(
              key: ValueKey<String>('filePick.${item.id}'),
              icon: _iconOf(item.fileType),
              title: item.title,
              subtitle: [
                item.typeLabel,
                if (item.detail.isNotEmpty) item.detail,
                if (item.isCold) '已归档（原件需还原）',
              ].join(' · '),
              trailing: const Icon(AppIcons.add, size: AppIconSize.sm),
              onTap: () {
                if (ModalRoute.isCurrentOf(context) == true) {
                  Navigator.of(context).pop(item.id);
                }
              },
            ),
      ],
    );
  }

  /// 文件类型图标走全应用唯一映射（契约 §8.12f.1）。
  static IconData _iconOf(String fileType) => fileLibraryTypeIcon(fileType);
}

/// 选择面板的一行（**不是**完整视图模型：选择只需要这四个字段）。
class FileLibraryPickRow {
  const FileLibraryPickRow({
    required this.id,
    required this.title,
    required this.fileType,
    required this.archiveStatus,
    this.detail = '',
  });

  final String id;
  final String title;
  final String fileType;
  final String archiveStatus;
  final String detail;

  /// 冷层条目**可以选**（挂引用不等于要读原件），但界面要标出来：
  /// 用户选了它之后点「打开原件」会得到「需还原」。
  bool get isCold => archiveStatus == 'cold';

  /// 文件类型的中文说法（四值闭集，与资料库列表页同一口径）。
  String get typeLabel => switch (fileType) {
    'pdf' => 'PDF',
    'image' => '图片',
    'html' => '网页',
    _ => '文件',
  };
}
