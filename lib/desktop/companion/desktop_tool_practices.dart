import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../widgets/common/app_choice_field.dart';
import '../../widgets/common/partner_row_surface.dart';
import '../../widgets/common/partner_surface.dart';

typedef DesktopToolPractice = ({
  String id,
  String title,
  String text,
  String? source,
});

class DesktopToolPractices extends StatefulWidget {
  const DesktopToolPractices({
    super.key,
    required this.items,
    required this.onSelectionChanged,
  });

  final List<DesktopToolPractice> items;
  final ValueChanged<Set<String>> onSelectionChanged;

  @override
  State<DesktopToolPractices> createState() => _DesktopToolPracticesState();
}

class _DesktopToolPracticesState extends State<DesktopToolPractices> {
  static const _toggleKey = ValueKey<String>('desktop.tool.practices.toggle');
  static const _summaryKey = ValueKey<String>('desktop.tool.practices.summary');

  final Set<String> _selected = <String>{};
  bool _expanded = false;
  bool _emptyNotificationScheduled = false;

  bool _sameItems(
    List<DesktopToolPractice> previous,
    List<DesktopToolPractice> next,
  ) {
    if (identical(previous, next)) return true;
    if (previous.length != next.length) return false;
    for (var index = 0; index < previous.length; index++) {
      final before = previous[index];
      final after = next[index];
      if (before.id != after.id ||
          before.title != after.title ||
          before.text != after.text ||
          before.source != after.source) {
        return false;
      }
    }
    return true;
  }

  Set<String> _snapshot() => Set<String>.unmodifiable(_selected);

  @override
  void didUpdateWidget(covariant DesktopToolPractices oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_sameItems(oldWidget.items, widget.items)) return;
    final hadSelection = _selected.isNotEmpty;
    _selected.clear();
    _expanded = false;
    if (!hadSelection || _emptyNotificationScheduled) return;
    _emptyNotificationScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _emptyNotificationScheduled = false;
      if (!mounted) return;
      widget.onSelectionChanged(_snapshot());
    });
  }

  void _toggleItem(String id) {
    setState(() {
      if (!_selected.remove(id)) _selected.add(id);
    });
    widget.onSelectionChanged(_snapshot());
  }

  Widget? _source(DesktopToolPractice item) {
    final source = item.source;
    if (source == null || source.trim().isEmpty) return null;
    return Text('来源：$source');
  }

  @override
  Widget build(BuildContext context) {
    if (widget.items.isEmpty) return const SizedBox.shrink();
    final type = context.textTheme;
    final tokens = context.tokenColors;
    final selectedItems = [
      for (final item in widget.items)
        if (_selected.contains(item.id)) item,
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Semantics(
          expanded: _expanded,
          child: PartnerActionRow(
            key: _toggleKey,
            title: '可带上 ${widget.items.length} 条相关约定',
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  _expanded ? '收起' : '展开',
                  style: type.bodySmall?.copyWith(color: tokens.textSecondary),
                ),
                const SizedBox(width: AppSpacing.xs),
                Icon(
                  _expanded ? AppIcons.chevronDown : AppIcons.chevronRight,
                  size: AppIconSize.md,
                  color: tokens.textSecondary,
                ),
              ],
            ),
            onTap: () => setState(() => _expanded = !_expanded),
          ),
        ),
        if (_expanded)
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.sm),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final (index, item) in widget.items.indexed) ...[
                  if (index > 0) const SizedBox(height: AppSpacing.xs),
                  AppCheckRow(
                    key: ValueKey<String>(
                      'desktop.tool.practices.item.${item.id}',
                    ),
                    value: _selected.contains(item.id),
                    onChanged: (_) => _toggleItem(item.id),
                    title: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          item.title,
                          style: type.bodyMedium?.copyWith(
                            color: tokens.textPrimary,
                            fontWeight: FontWeight.w600,
                            height: PartnerLayout.rowLeading,
                          ),
                        ),
                        const SizedBox(height: AppSpacing.xs),
                        Text(
                          '原话：${item.text}',
                          style: type.bodyMedium?.copyWith(
                            color: tokens.textPrimary,
                            height: PartnerLayout.rowLeading,
                          ),
                        ),
                      ],
                    ),
                    subtitle: _source(item),
                  ),
                ],
              ],
            ),
          ),
        if (selectedItems.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.sm),
            child: _OutgoingSummary(key: _summaryKey, items: selectedItems),
          ),
      ],
    );
  }
}

class _OutgoingSummary extends StatelessWidget {
  const _OutgoingSummary({super.key, required this.items});

  final List<DesktopToolPractice> items;

  @override
  Widget build(BuildContext context) {
    final type = context.textTheme;
    final tokens = context.tokenColors;
    return PartnerRowSurface(
      selected: true,
      padding: const EdgeInsets.all(AppSpacing.md),
      child: Semantics(
        liveRegion: true,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '将随本次交办发送给当前外部工具（${items.length} 条）',
              style: type.labelMedium?.copyWith(
                color: tokens.primaryText,
                fontWeight: FontWeight.w600,
              ),
            ),
            for (final (index, item) in items.indexed) ...[
              SizedBox(height: index == 0 ? AppSpacing.sm : AppSpacing.md),
              Text(
                item.title,
                style: type.bodyMedium?.copyWith(
                  color: tokens.textPrimary,
                  fontWeight: FontWeight.w600,
                  height: PartnerLayout.rowLeading,
                ),
              ),
              const SizedBox(height: AppSpacing.xs),
              Text(
                item.text,
                style: type.bodySmall?.copyWith(
                  color: tokens.textPrimary,
                  height: AppSpacing.textLineHeightCompact,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
