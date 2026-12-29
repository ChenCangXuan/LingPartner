import 'package:flutter/material.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_typography.dart';
import '../../features/remote_workbench/preview/preview_format_classifier.dart';
import 'partner_card_parts.dart';
import 'partner_collection_state.dart';

export 'partner_collection_state.dart';

/// 同名文件优先沿用宿主给出的用途/来源，仍有重名时显示原附件序号。
class CollectionFileLine extends StatelessWidget {
  const CollectionFileLine({
    super.key,
    required this.entry,
    required this.all,
    this.hideSummary = false,
  });

  final CollectionEntry entry;
  final List<CollectionEntry> all;
  final bool hideSummary;

  @override
  Widget build(BuildContext context) {
    final info = hideSummary ? null : entry.item.visibleSummary;
    final index = '附件 ${entry.slot}';
    if (info == null) return PartnerCardEntry(title: index);
    final origin = info.origin.trim();
    final subset = all.any((item) => item.slot > all.length);
    final duplicated = all.any((other) {
      final summary = other.item.visibleSummary;
      return other.slot != entry.slot &&
          summary?.name.trim().toLowerCase() ==
              info.name.trim().toLowerCase() &&
          summary?.origin.trim() == origin;
    });
    final format = switch (classifyPreviewFormat(info.name)) {
      PreviewFormat.image => '图片',
      PreviewFormat.pdf => 'PDF',
      PreviewFormat.spreadsheet || PreviewFormat.csv => '表格',
      PreviewFormat.html => '网页',
      PreviewFormat.audio => '音频',
      PreviewFormat.video => '视频',
      _ => '文件',
    };
    final size = formatPreviewFileSize(info.bytes);
    return PartnerCardEntry(
      title: info.name,
      detail: Text(
        [
          if (origin.isNotEmpty) origin,
          if (duplicated || subset) index,
          format,
          if (size.isNotEmpty) size,
        ].join(' · '),
        style: PartnerTypography.monoNum(
          context.tokenColors.textSecondary,
          size: PartnerTypography.bodySmall,
        ),
      ),
    );
  }
}

class CollectionDivider extends StatelessWidget {
  const CollectionDivider({super.key});
  @override
  Widget build(BuildContext context) => Divider(
    indent: AppSpacing.md,
    endIndent: AppSpacing.md,
    height: AppSpacing.hairline,
    thickness: AppSpacing.dividerWidth,
    color: context.tokenColors.borderHairline,
  );
}
