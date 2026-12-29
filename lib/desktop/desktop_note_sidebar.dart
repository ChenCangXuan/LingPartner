import 'package:flutter/material.dart';

import '../core/theme/app_icons.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/partner_surface.dart';
import 'desktop_panes.dart';
import 'local_rpc_types.dart';

/// 笔记与资料库共享目录标题、列表和选中态。
class DesktopNoteSidebar extends StatelessWidget {
  const DesktopNoteSidebar({
    super.key,
    required this.items,
    required this.selectedId,
    required this.busy,
    required this.hasMore,
    required this.hasError,
    required this.onRefresh,
    required this.onNew,
    required this.onSelect,
    required this.onMore,
  });

  final List<RpcValues> items;
  final String? selectedId;
  final bool busy;
  final bool hasMore;
  final bool hasError;
  final VoidCallback onRefresh;
  final VoidCallback onNew;
  final ValueChanged<String> onSelect;
  final VoidCallback onMore;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        DesktopDirectoryHeading(
          title: '本机笔记',
          actions: [
            IconButton(
              tooltip: '刷新',
              onPressed: busy ? null : onRefresh,
              icon: const Icon(AppIcons.refresh),
            ),
            IconButton(
              tooltip: '新建笔记',
              onPressed: busy ? null : onNew,
              icon: const Icon(AppIcons.add),
            ),
          ],
        ),
        Expanded(
          child: items.isEmpty && !hasMore && !busy && !hasError
              ? const Center(child: Text('还没有笔记'))
              : ListView(
                  padding: DesktopDirectoryStyle.listPadding,
                  children: [
                    for (final note in items) _entry(note),
                    if (hasMore)
                      AppButton(
                        variant: AppButtonVariant.text,
                        label: '加载更多',
                        onPressed: busy ? null : onMore,
                      ),
                  ],
                ),
        ),
      ],
    );
  }

  Widget _entry(RpcValues note) {
    final id = note['noteId'] as String;
    final selected = id == selectedId;
    final updated = DateTime.fromMillisecondsSinceEpoch(
      note['updatedAt'] as int,
    );
    return PartnerActionRow(
      key: ValueKey('desktop.note.item.$id'),
      title: note['title'] as String,
      subtitle: '${updated.year}年${updated.month}月${updated.day}日',
      icon: AppIcons.noteDoc,
      selected: selected,
      directoryEntry: true,
      onTap: busy ? null : () => onSelect(id),
    );
  }
}
