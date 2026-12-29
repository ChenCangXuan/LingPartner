/// 附件引用区（契约 `09` §9.6.3「附件引用的往返」）。
///
/// ## 这里现在是真的了
///
/// 2026-11-10 迁入 task UI 时本文件是空实现：本工程没有「把文件挂到某条
/// 记录上」这一层，搬旧工程那 491 行只会得到一个点了没反应的附件区，所以
/// 那时它只如实说「本工程还没做」。包 09 起引用层已成立
/// （`AttachmentRefs` 表 + [AttachmentRefsRepository] + 资料库选择器），
/// 本文件随之换成真实实现，**构造签名一字未改**——`task_sheet.dart` 的
/// 调用点不用动。
///
/// ## 锚点怎么算
///
/// `record_id` 的形态由模块决定：任务侧是 `task:<本机任务 id>`（本项目自有
/// 设计，不为任务域改表结构），记录侧直接用记录 id 本身。所以这里统一做
/// 一次换算，调用方只传模块名与裸 id。
///
/// ## 三态都要说清楚
///
/// | 状态 | 显示 |
/// |---|---|
/// | 读不出来 | 「附件读不出来」——不说「暂无附件」，那会被读成「我没传过」 |
/// | 读出来了但是空的 | 「还没有挂文件」 |
/// | 有行 | 每行标题 + 「摘掉」 |
///
/// 加载中单独一态（「正在读附件…」）：异步读库期间显示空态会闪一下
/// 「还没有挂文件」，那是假信息。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../business/file_library_item.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/logging/app_logger.dart';
import '../../core/providers/repository_providers.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_typography.dart';
import '../../data/db/databases.dart';
import '../../data/db/record_tables_v2.dart';
import '../../data/repositories/attachment_refs_repository.dart';
import '../../features/task/presentation/task_sheet/file_library_picker.dart';
import 'app_button.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
/// 附件引用区。
class AttachmentRefsSection extends ConsumerStatefulWidget {
  const AttachmentRefsSection({
    super.key,
    required this.module,
    required this.recordId,
  });

  /// 记录所属模块（如 `'task'`）。
  final String module;

  /// 记录 id（字符串形态，与资料库主键一致）。
  final String recordId;

  @override
  ConsumerState<AttachmentRefsSection> createState() =>
      _AttachmentRefsSectionState();
}

class _AttachmentRefsSectionState extends ConsumerState<AttachmentRefsSection> {
  /// 引用锚：任务侧带 `task:` 前缀，其余模块原样用记录 id。
  String get _anchor =>
      widget.module == 'task' ? 'task:${widget.recordId}' : widget.recordId;

  bool _loading = true;
  bool _failed = false;
  List<FileLibraryItem> _items = const <FileLibraryItem>[];

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(AttachmentRefsSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.module != widget.module ||
        oldWidget.recordId != widget.recordId) {
      _load();
    }
  }

  /// 读引用行 → 读资料库行 → 拼成 [FileLibraryItem]。
  ///
  /// 引用指向一个已不存在的资料库行时**跳过该行**：那是孤儿引用，
  /// 界面上留一行点不开的空壳比不显示更糟。
  Future<void> _load() async {
    final RecordsDatabase db = ref.read(recordsDatabaseProvider);
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final List<String> ids = await AttachmentRefsRepository(db).listFor(_anchor);
      final List<FileLibraryItem> items = <FileLibraryItem>[];
      if (ids.isNotEmpty) {
        final List<FileLibraryEntryV2Row> rows =
            await (db.select(db.fileLibraryEntriesV2)..where(
                  (FileLibraryEntriesV2 t) => t.id.isIn(ids),
                ))
                .get();
        final Map<String, FileLibraryEntryV2Row> byId =
            <String, FileLibraryEntryV2Row>{
              for (final FileLibraryEntryV2Row row in rows) row.id: row,
            };
        for (final String id in ids) {
          final FileLibraryEntryV2Row? row = byId[id];
          if (row == null) continue;
          items.add(FileLibraryItem.fromRow(row));
        }
      }
      if (!mounted) return;
      setState(() {
        _items = items;
        _loading = false;
      });
    } catch (error, stack) {
      AppLogger.instance.e(
        '附件引用读取失败 anchor=$_anchor error=$error',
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

  /// 「挂一个文件」：选完立刻写引用行，写成功才刷新列表。
  Future<void> _pickAndAttach() async {
    final RecordsDatabase db = ref.read(recordsDatabaseProvider);
    final String? fileId = await showFileLibraryPicker(context, db);
    if (fileId == null) return;
    final bool linked = await AttachmentRefsRepository(
      db,
    ).attach(recordId: _anchor, attachmentId: fileId);
    if (!linked) {
      // 资料库里没有这个 id（选完到写之间被删掉了）：不写引用行，如实说。
      AppLogger.instance.w(
        '[AttachmentRefsSection] stage=attach_missing_file anchor=$_anchor file=$fileId',
        tag: LogTag.ui,
      );
    }
    if (!mounted) return;
    await _load();
  }

  Future<void> _detach(FileLibraryItem item) async {
    final RecordsDatabase db = ref.read(recordsDatabaseProvider);
    await AttachmentRefsRepository(
      db,
    ).detach(recordId: _anchor, attachmentId: item.id);
    if (!mounted) return;
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final TextStyle caption = TextStyle(
      fontSize: PartnerTypography.caption,
      height: 1.5,
      color: tokens.textTertiary,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(AppIcons.paperclip, size: 16, color: tokens.textTertiary),
              const SizedBox(width: AppSpacing.xs),
              Text('附件与引用', style: caption),
            ],
          ),
          const SizedBox(height: AppSpacing.sm),
          if (_loading)
            Text('正在读附件…', style: caption)
          else if (_failed)
            Text('附件读不出来', style: caption)
          else if (_items.isEmpty)
            Text('还没有挂文件', style: caption)
          else
            for (final FileLibraryItem item in _items)
              Padding(
                padding: const EdgeInsets.only(bottom: AppSpacing.xs),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        item.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: PartnerTypography.bodyMedium,
                          color: tokens.textPrimary,
                        ),
                      ),
                    ),
                    AppButton(
                      label: '摘掉',
                      variant: AppButtonVariant.text,
                      size: AppButtonSize.small,
                      onPressed: () => _detach(item),
                    ),
                  ],
                ),
              ),
          const SizedBox(height: AppSpacing.sm),
          AppButton(
            label: '挂一个文件',
            variant: AppButtonVariant.text,
            size: AppButtonSize.small,
            // 「挂一个文件」是挂载语义，用回形针；加号只留给新建。
            iconData: AppIcons.paperclip,
            onPressed: _pickAndAttach,
          ),
        ],
      ),
    );
  }
}
