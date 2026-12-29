import 'package:flutter/material.dart';

import '../business/notes/note_cover_preferences.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/app_spacing.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_overflow_menu.dart';
import '../widgets/common/note_cover.dart' show noteCoverLabel;

class DesktopNoteEditorHeader extends StatelessWidget {
  const DesktopNoteEditorHeader({
    super.key,
    required this.narrow,
    required this.busy,
    required this.pending,
    required this.dirty,
    required this.version,
    required this.cover,
    required this.onBack,
    required this.onChooseCover,
    required this.onOpenReading,
    required this.onSave,
    required this.onInsert,
    required this.onExport,
    required this.hasDraftFiles,
  });

  final bool narrow;
  final bool busy;
  final bool pending;
  final bool dirty;
  final int version;
  final NoteCoverArt? cover;
  final VoidCallback onBack;
  final VoidCallback onChooseCover;
  final VoidCallback onOpenReading;
  final VoidCallback onSave;
  final VoidCallback onInsert;
  final VoidCallback onExport;
  final bool hasDraftFiles;

  @override
  Widget build(BuildContext context) {
    final bool saved = version > 0;
    final bool secondaryEnabled = !busy && !pending;
    final Widget status = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          dirty
              ? '尚未保存'
              : version == 0
              ? '新笔记'
              : '已保存到本机',
        ),
        if (cover case final NoteCoverArt art)
          Text(
            '题画封面 · ${noteCoverLabel(art)}',
            key: const ValueKey<String>('desktop.note.cover.status'),
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
      ],
    );
    final Widget actions = Wrap(
      alignment: WrapAlignment.end,
      spacing: AppSpacing.buttonGap,
      runSpacing: AppSpacing.sm,
      children: <Widget>[
        if (saved)
          AppButton(
            key: const ValueKey<String>('desktop.note.cover'),
            variant: AppButtonVariant.neutralText,
            label: '题画封面',
            onPressed: secondaryEnabled ? onChooseCover : null,
          ),
        if (saved || hasDraftFiles)
          AppButton(
            key: const ValueKey<String>('desktop.note.read'),
            variant: AppButtonVariant.secondary,
            label: '阅读',
            onPressed: secondaryEnabled ? onOpenReading : null,
          ),
        AppButton(
          label: pending ? '重试保存' : '保存',
          onPressed: dirty && !busy ? onSave : null,
        ),
        if (secondaryEnabled)
          AppOverflowMenu(
            key: const ValueKey('desktop.note.more'),
            tooltip: '更多笔记操作',
            items: [
              AppOverflowMenuItem(label: '插入附件', onTap: onInsert),
              if (saved)
                AppOverflowMenuItem(label: '导出 Markdown', onTap: onExport),
            ],
          ),
      ],
    );
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        if (narrow || constraints.maxWidth < 620) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  if (narrow)
                    IconButton(
                      onPressed: busy ? null : onBack,
                      tooltip: '返回笔记列表',
                      icon: const Icon(AppIcons.chevronLeft),
                    ),
                  Expanded(child: status),
                ],
              ),
              const SizedBox(height: AppSpacing.sm),
              Align(alignment: Alignment.centerRight, child: actions),
            ],
          );
        }
        return Row(
          children: <Widget>[
            Expanded(child: status),
            const SizedBox(width: AppSpacing.sm),
            actions,
          ],
        );
      },
    );
  }
}
