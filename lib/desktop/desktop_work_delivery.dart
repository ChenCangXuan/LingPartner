part of 'desktop_works_page.dart';

/// The work summary and its selected document run expose one file action.
class DesktopWorkResult extends StatelessWidget {
  const DesktopWorkResult({
    super.key,
    required this.files,
    required this.open,
    this.revision,
  });

  final List<String> files;
  final VoidCallback open;
  final int? revision;

  @override
  Widget build(BuildContext context) {
    final colors = context.tokenColors;
    return Material(
      color: colors.surfaceSunken,
      borderRadius: BorderRadius.circular(context.shape.button),
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.sm),
        child: PartnerActionRow(
          title: files.isEmpty ? '交办成果' : files.first,
          subtitle: files.length > 1
              ? '共 ${files.length} 个文件'
              : revision == null
              ? null
              : '第 $revision 版',
          icon: files.length > 1 ? AppIcons.folder : AppIcons.fileDoc,
          directoryEntry: true,
          onTap: open,
          trailing: AppButton(
            label: '查看成果',
            size: AppButtonSize.small,
            onPressed: open,
          ),
        ),
      ),
    );
  }
}

extension _WorkDelivery on DesktopWorksPageState {
  Widget _delivery(
    BuildContext context,
    RpcValues detail,
    DesktopWorkLinks links,
  ) {
    final files = links.resultNames;
    final open = links.onOpenResults!;
    final entries = (detail['requirementItems'] as List? ?? const [])
        .whereType<RpcValues>();
    final singleGoal =
        entries.length == 1 && entries.first['text'] == detail['text'];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: AppSpacing.xl),
        DesktopWorkResult(
          files: files,
          open: open,
          revision: detail['rev'] as int?,
        ),
        if (entries.isNotEmpty &&
            (!singleGoal || entries.first['state'] != 'verified'))
          _materials(context, detail, links),
      ],
    );
  }

  Widget _materials(
    BuildContext context,
    RpcValues detail,
    DesktopWorkLinks links,
  ) {
    final entries = (detail['requirementItems'] as List? ?? const [])
        .whereType<RpcValues>()
        .toList();
    final checked = entries.where((e) => e['state'] == 'verified').length;
    final colors = context.tokenColors;
    final type = Theme.of(context).textTheme;
    final compact =
        entries.length == 1 &&
        entries.first['text'] == detail['text'] &&
        entries.first['state'] == 'missing' &&
        links.onAdopt == null;
    final section = PartnerSection(
      title: compact ? '核实进度' : '交付材料',
      trailing: links.onAdopt != null
          ? AppButton(
              label: '采纳本机成品',
              icon: AppIcons.fileDoc,
              variant: AppButtonVariant.neutralText,
              size: AppButtonSize.small,
              onPressed: _busy || _drafts.containsKey(_selectedId)
                  ? null
                  : links.onAdopt,
            )
          : entries.isEmpty
          ? null
          : Text(
              '已核实 $checked / ${entries.length}',
              style: type.bodySmall?.copyWith(color: colors.textSecondary),
            ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (entries.isEmpty)
            Text(
              '还没有列明交付要求。',
              style: type.bodyMedium?.copyWith(color: colors.textSecondary),
            ),
          for (final (index, entry) in entries.indexed)
            _materialRow(
              context,
              entry,
              index,
              entries.length == 1 && entry['text'] == detail['text'],
            ),
        ],
      ),
    );
    if (!compact) return section;
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.lg),
      child: PartnerDisclosure(
        key: ValueKey(('materials', detail['workId'], detail['rev'])),
        title: '交付材料',
        icon: AppIcons.fileDoc,
        child: section,
      ),
    );
  }

  Widget _materialRow(
    BuildContext context,
    RpcValues entry,
    int index,
    bool sameAsGoal,
  ) {
    final colors = context.tokenColors;
    final type = Theme.of(context).textTheme;
    final (icon, label, color) = switch (entry['state']) {
      'verified' => (AppIcons.checkCircle, '已核实', colors.textSecondary),
      'checking' => (AppIcons.clock, '待核对', colors.textSecondary),
      'rejected' => (AppIcons.info, '未通过', colors.statusError),
      _ => (AppIcons.uncheckedCircle, '缺材料', colors.textSecondary),
    };
    final text = (entry['text'] as String?)?.trim() ?? '';
    final description = sameAsGoal
        ? '按交办约定交付'
        : text.isEmpty
        ? '第 ${index + 1} 项要求'
        : text;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: color, size: AppIconSize.md),
          const SizedBox(width: AppSpacing.md),
          Expanded(
            child: SelectableText(
              description,
              contextMenuBuilder: AppTextSelectionMenu.editable,
              style: type.bodyMedium,
            ),
          ),
          const SizedBox(width: AppSpacing.md),
          Text(label, style: type.bodySmall?.copyWith(color: color)),
        ],
      ),
    );
  }
}
