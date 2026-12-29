import 'package:flutter/material.dart';

import '../business/notes/note_cover_preferences.dart';
import '../business/notes/note_kind_labels.dart';
import '../core/extensions/context_extension.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_typography.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_overflow_menu.dart';
import '../widgets/common/note_cover.dart';
import '../widgets/common/rich_markdown/partner_rich_markdown.dart';

const double _sideBySideMinWidth = 900;
const double _sideBySideMinHeight = 400;
const double _plainMaxWidth = 760;
const double _stackedCoverMaxWidth = 520;

class DesktopNoteReader extends StatelessWidget {
  const DesktopNoteReader({
    super.key,
    required this.title,
    required this.body,
    required this.kind,
    required this.date,
    required this.cover,
    required this.dirty,
    required this.busy,
    required this.onBack,
    required this.onChooseCover,
    this.attachmentBody,
    this.saved = true,
    this.fromEditor = true,
    this.onExport,
  });

  final String title;
  final String body;
  final String kind;
  final DateTime date;
  final NoteCoverArt? cover;
  final bool dirty;
  final bool busy;
  final VoidCallback onBack;
  final VoidCallback onChooseCover;
  final Widget? attachmentBody;
  final bool saved;
  final bool fromEditor;
  final VoidCallback? onExport;

  String get _title => title.trim().isEmpty ? '未命名笔记' : title.trim();
  String get _kindLabel => notesKindLabel(kind);

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    return Column(
      key: const ValueKey<String>('desktop.note.reader'),
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.xl,
            vertical: AppSpacing.sm,
          ),
          child: Row(
            children: <Widget>[
              AppButton(
                key: const ValueKey<String>('desktop.note.edit.back'),
                variant: AppButtonVariant.neutralText,
                iconData: fromEditor ? AppIcons.chevronLeft : AppIcons.edit,
                label: fromEditor ? '返回编辑' : '编辑',
                onPressed: busy ? null : onBack,
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: dirty
                    ? Text(
                        '草稿 · 未保存',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: context.textTheme.labelMedium?.copyWith(
                          color: tokens.primaryText,
                        ),
                      )
                    : const SizedBox.shrink(),
              ),
              if (saved)
                AppButton(
                  key: const ValueKey<String>('desktop.note.cover'),
                  variant: AppButtonVariant.neutralText,
                  label: '题画封面',
                  onPressed: busy ? null : onChooseCover,
                ),
              if (!busy && onExport != null)
                AppOverflowMenu(
                  key: const ValueKey('desktop.note.more'),
                  tooltip: '更多笔记操作',
                  items: [
                    AppOverflowMenuItem(label: '导出 Markdown', onTap: onExport!),
                  ],
                ),
            ],
          ),
        ),
        Container(height: AppSpacing.hairline, color: tokens.dividerLine),
        Expanded(
          child: LayoutBuilder(
            builder: (BuildContext context, BoxConstraints constraints) {
              final bool sideBySide =
                  cover != null &&
                  constraints.maxWidth >= _sideBySideMinWidth &&
                  constraints.maxHeight >= _sideBySideMinHeight;
              if (sideBySide) return _spread(context);
              return _stacked(context, constraints.maxWidth);
            },
          ),
        ),
      ],
    );
  }

  Widget _spread(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.xl,
        AppSpacing.lg,
        AppSpacing.xl,
        AppSpacing.xl,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Expanded(
            flex: 4,
            child: SingleChildScrollView(
              key: const ValueKey<String>('desktop.note.read.coverScroll'),
              primary: false,
              child: NoteCover(
                key: const ValueKey<String>('desktop.note.read.cover'),
                title: _title,
                kindLabel: _kindLabel,
                date: date,
                art: cover!,
              ),
            ),
          ),
          const SizedBox(width: AppSpacing.xl),
          Expanded(
            flex: 7,
            child: SingleChildScrollView(
              key: const ValueKey<String>('desktop.note.read.bodyScroll'),
              primary: false,
              child: _body(context),
            ),
          ),
        ],
      ),
    );
  }

  Widget _stacked(BuildContext context, double width) {
    final double horizontal = width < 600 ? AppSpacing.lg : AppSpacing.xl;
    final Widget top = cover == null
        ? _plainHeading(context)
        : NoteCover(
            key: const ValueKey<String>('desktop.note.read.cover'),
            title: _title,
            kindLabel: _kindLabel,
            date: date,
            art: cover!,
          );
    return SingleChildScrollView(
      key: const ValueKey<String>('desktop.note.read.scroll'),
      padding: EdgeInsets.fromLTRB(
        horizontal,
        AppSpacing.lg,
        horizontal,
        AppSpacing.xl,
      ),
      child: Center(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: cover == null ? _plainMaxWidth : _stackedCoverMaxWidth,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              top,
              const SizedBox(height: AppSpacing.xl),
              _body(context),
            ],
          ),
        ),
      ),
    );
  }

  Widget _plainHeading(BuildContext context) {
    final tokens = context.tokenColors;
    return SelectionArea(
      contextMenuBuilder: AppTextSelectionMenu.region,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            '$_kindLabel · ${noteCoverDateLabel(date)}',
            style: PartnerTypography.monoNum(
              tokens.textSecondary,
              size: PartnerTypography.caption,
              weight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          Semantics(
            header: true,
            child: Text(
              _title,
              key: const ValueKey<String>('desktop.note.read.plainTitle'),
              style: PartnerTypography.readingTitle.copyWith(
                color: tokens.textPrimary,
                fontSize: PartnerTypography.h1,
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          Container(height: AppSpacing.hairline, color: tokens.dividerLine),
        ],
      ),
    );
  }

  Widget _body(BuildContext context) {
    if (attachmentBody != null) {
      return KeyedSubtree(
        key: const ValueKey('desktop.note.read.body'),
        child: attachmentBody!,
      );
    }
    if (body.trim().isEmpty) {
      return SelectionArea(
        contextMenuBuilder: AppTextSelectionMenu.region,
        key: const ValueKey<String>('desktop.note.read.body'),
        child: Text(
          '（正文为空）',
          style: context.textTheme.bodyLarge?.copyWith(
            color: context.tokenColors.textSecondary,
          ),
        ),
      );
    }
    return partnerRichMarkdownText(
      context,
      body,
      key: const ValueKey<String>('desktop.note.read.body'),
      selectable: true,
      style: context.textTheme.bodyLarge,
    );
  }
}
