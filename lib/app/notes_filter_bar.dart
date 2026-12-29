import 'package:flutter/material.dart';

import '../business/notes/note_kind_labels.dart';
import '../business/notes/notes_workbench_controller.dart';
import '../core/extensions/context_extension.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/folio_tokens.dart';
import '../data/db/databases.dart';
import '../devtest/automation_keys.dart';
import '../widgets/common/app_input.dart';
import '../widgets/common/app_segmented_control.dart';
import 'notes_folder_scope.dart';

export '../business/notes/note_kind_labels.dart' show notesKindLabel;

/// 笔记正文检索和过滤选项；无权改变记录/资料库切换或写入记录。
class NotesFilterBar extends StatelessWidget {
  const NotesFilterBar({
    super.key,
    required this.controller,
    required this.searchController,
    this.onOpenFolder,
    required this.isEmbedded,
    required this.showSearch,
    this.searchFocus,
  });

  final NotesWorkbenchController controller;
  final TextEditingController searchController;
  final VoidCallback? onOpenFolder;
  final bool isEmbedded;
  final bool showSearch;
  final FocusNode? searchFocus;

  @override
  Widget build(BuildContext context) {
    final NotesWorkbenchFilter filter = controller.filter;
    final List<RecordTypeV2Row> types = controller.activeTypes;
    final List<String> kinds = controller.kinds;
    final folder = filter.unfiledOnly ? '未归档' : filter.folderPath;

    // 搜索与目录自行留边，分段条由共用组件统一留边。
    const inset = EdgeInsets.symmetric(horizontal: AppSpacing.pageMargin);
    return Padding(
      padding: EdgeInsets.only(
        top: isEmbedded ? AppSpacing.none : AppSpacing.sm,
        bottom: AppSpacing.sm,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (showSearch)
            Padding(
              padding: inset,
              child: AppInput(
                key: AutomationKeys.notesSearch,
                controller: searchController,
                focusNode: searchFocus,
                onChanged: controller.setSearch,
                hint: '搜索标题与正文',
                prefixIcon: AppIcons.search,
                suffixIcon: onOpenFolder == null
                    ? null
                    : NotesFolderButton(path: folder, onPressed: onOpenFolder!),
              ),
            )
          else if (filter.searchQuery.trim().isNotEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.pageMargin,
                vertical: AppSpacing.xs,
              ),
              child: Text(
                '搜索：${filter.searchQuery}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: FolioTokens.caption(context.tokenColors),
              ),
            ),
          if (folder != null)
            Padding(
              padding: inset,
              child: NotesFolderScope(
                path: folder,
                onClear: controller.clearFolder,
              ),
            ),
          if (types.length >= 2)
            AppSegmentedControl.single(
              placement: SegmentedPlacement.groupToolbar,
              segments: [
                for (final type in types)
                  SegmentItem(
                    labelKey: ValueKey(
                      '${AutomationKeys.notesTypeFilterPrefix}${type.typeKey}',
                    ),
                    value: type.typeKey,
                    label: type.label,
                  ),
              ],
              selectedValue: filter.type,
              onValueChanged: (type) {
                if (type == filter.type) return;
                searchController.clear();
                controller.setType(type);
              },
            ),
          if (kinds.isNotEmpty)
            AppSegmentedControl<String?>(
              placement: SegmentedPlacement.groupToolbar,
              segments: [
                for (final kind in <String?>[null, ...kinds])
                  SegmentItem<String?>(
                    labelKey: ValueKey(
                      '${AutomationKeys.notesKindFilterPrefix}${kind ?? 'all'}',
                    ),
                    value: kind,
                    label: kind == null ? '全部' : notesKindLabel(kind),
                  ),
              ],
              // null 是「全部」，仍然有一个选中项。
              selected: {filter.kind},
              onSelectionChanged: (values) => controller.setKind(values.single),
            ),
        ],
      ),
    );
  }
}
