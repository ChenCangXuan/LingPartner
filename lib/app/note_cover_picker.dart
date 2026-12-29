import 'package:flutter/material.dart';

import '../business/notes/note_cover_preferences.dart';
import '../core/extensions/context_extension.dart';
import '../core/theme/app_icon_size.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/partner_theme.dart';
import '../widgets/common/app_center_dialog.dart';
import '../widgets/common/app_dialog_actions.dart';
import '../widgets/common/app_tap_target.dart';
import '../widgets/common/note_cover.dart';
import '../widgets/common/page_illustration.dart';

final class NoteCoverDecision {
  const NoteCoverDecision(this.art);
  final NoteCoverArt? art;
}

/// 从笔记现有「更多」入口打开：先看真封面，再选用、取消或移除。
Future<NoteCoverDecision?> showNoteCoverPicker(
  BuildContext context, {
  required String title,
  required String kindLabel,
  required DateTime date,
  required NoteCoverArt? current,
}) => AppCenterDialog.showBuilder<NoteCoverDecision>(
  context,
  builder: (BuildContext dialogContext) => _NoteCoverPickerDialog(
    title: title,
    kindLabel: kindLabel,
    date: date,
    current: current,
  ),
);

class _NoteCoverPickerDialog extends StatefulWidget {
  const _NoteCoverPickerDialog({
    required this.title,
    required this.kindLabel,
    required this.date,
    required this.current,
  });

  final String title;
  final String kindLabel;
  final DateTime date;
  final NoteCoverArt? current;

  @override
  State<_NoteCoverPickerDialog> createState() => _NoteCoverPickerDialogState();
}

class _NoteCoverPickerDialogState extends State<_NoteCoverPickerDialog> {
  NoteCoverArt? _pending;

  @override
  void initState() {
    super.initState();
    _pending = widget.current;
  }

  @override
  Widget build(BuildContext context) {
    final bool changed = _pending != widget.current;
    final String confirmLabel = _pending == null
        ? (widget.current == null ? '不用封面' : '移除封面')
        : (_pending == widget.current ? '正在使用' : '使用封面');
    return AppCenterDialog(
      title: '题画封面',
      subtitle: '只用于这篇笔记，不改正文。',
      maxHeightFraction: AppCenterDialog.heightTall,
      actions: AppDialogActions(
        confirmLabel: confirmLabel,
        confirmKey: const ValueKey<String>('notes.cover.confirm'),
        cancelKey: const ValueKey<String>('notes.cover.cancel'),
        onConfirm: changed
            ? () => Navigator.of(context).pop(NoteCoverDecision(_pending))
            : null,
        onCancel: () => Navigator.of(context).pop(),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            '预览',
            style: context.textTheme.labelMedium?.copyWith(
              color: context.tokenColors.textSecondary,
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          if (_pending == null)
            const _PlainPreview()
          else
            NoteCover(
              key: const ValueKey<String>('notes.cover.picker.preview'),
              title: widget.title,
              kindLabel: widget.kindLabel,
              date: widget.date,
              art: _pending!,
            ),
          const SizedBox(height: AppSpacing.lg),
          Text(
            '选择题画',
            style: context.textTheme.labelMedium?.copyWith(
              color: context.tokenColors.textSecondary,
            ),
          ),
          const SizedBox(height: AppSpacing.xs),
          _CoverOption(
            key: const ValueKey<String>('notes.cover.option.none'),
            label: widget.current == null ? '不用封面' : '移除题画封面',
            selected: _pending == null,
            leading: Icon(
              AppIcons.closePlain,
              size: AppIconSize.md,
              color: context.tokenColors.iconSecondary,
            ),
            onTap: () => setState(() => _pending = null),
          ),
          for (final NoteCoverArt art in NoteCoverArt.values)
            _CoverOption(
              key: ValueKey<String>('notes.cover.option.${art.wire}'),
              label: noteCoverLabel(art),
              selected: _pending == art,
              leading: SizedBox(
                width: AppSpacing.space12,
                height: AppSpacing.xxl,
                child: Center(
                  child: PageIllustration(
                    noteCoverScene(art),
                    width: AppSpacing.space12,
                  ),
                ),
              ),
              onTap: () => setState(() => _pending = art),
            ),
        ],
      ),
    );
  }
}

class _PlainPreview extends StatelessWidget {
  const _PlainPreview();

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    return Container(
      key: const ValueKey<String>('notes.cover.picker.plainPreview'),
      padding: const EdgeInsets.all(AppSpacing.lg),
      decoration: BoxDecoration(
        color: tokens.surfaceSunken,
        borderRadius: BorderRadius.circular(context.shape.radiusMd),
      ),
      child: Text(
        '不设封面，正文按平常阅读显示，不增加空位。',
        style: context.textTheme.bodySmall?.copyWith(
          color: tokens.textSecondary,
        ),
      ),
    );
  }
}

class _CoverOption extends StatelessWidget {
  const _CoverOption({
    super.key,
    required this.label,
    required this.selected,
    required this.leading,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final Widget leading;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final BorderRadius radius = BorderRadius.circular(context.shape.radiusXs);
    return Semantics(
      button: true,
      selected: selected,
      child: AppTapTarget(
        onTap: onTap,
        borderRadius: radius,
        child: Container(
          constraints: const BoxConstraints(
            minHeight: PartnerTheme.sizeTouchTarget,
          ),
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.sm,
            vertical: AppSpacing.xs,
          ),
          decoration: BoxDecoration(
            color: selected ? tokens.surfaceSunken : Colors.transparent,
            borderRadius: radius,
          ),
          child: Row(
            children: <Widget>[
              leading,
              const SizedBox(width: AppSpacing.md),
              Expanded(
                child: Text(
                  label,
                  style: context.textTheme.bodyMedium?.copyWith(
                    color: tokens.textPrimary,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
              ),
              if (selected)
                Icon(
                  AppIcons.check,
                  size: AppIconSize.md,
                  color: tokens.primaryText,
                ),
            ],
          ),
        ),
      ),
    );
  }
}
