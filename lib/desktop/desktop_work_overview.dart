part of 'desktop_works_page.dart';

extension _WorkOverview on DesktopWorksPageState {
  Widget _overview(BuildContext context) {
    final colors = context.tokenColors;
    final type = Theme.of(context).textTheme;
    if (_loading) return const SizedBox.shrink();
    final first = _items.isEmpty;
    final wide = _filter == _WorkFilter.current;
    final query = _search.text.trim().toLowerCase();
    final visible = _items.where(_matches).toList();
    final decisions = visible.where((e) => e['group'] == 'decisions').toList();
    final risks = visible.where((e) => e['group'] == 'risk').toList();
    final waiting = visible.where((e) => e['group'] == 'waiting').toList();
    final active = visible.where((e) => e['group'] == 'active').toList();
    final completed = visible.where((e) => e['stage'] == 'done').length;
    final cancelled = visible.where((e) => e['stage'] == 'cancelled').length;
    final focus = decisions.isNotEmpty || risks.isNotEmpty;
    final title = _offline
        ? '暂时无法更新交办'
        : first
        ? '想交代一件什么事？'
        : query.isNotEmpty
        ? '查找结果'
        : !wide
        ? _filter.label
        : focus
        ? '先看这 ${decisions.length + risks.length} 件事'
        : active.isEmpty && waiting.isEmpty
        ? '当前没有在办的事'
        : '交办进展';
    Widget section(String label, List<RpcValues> items) => PartnerSection(
      title: '$label　${items.length}',
      child: Column(
        children: [
          for (final item in items)
            PartnerActionRow(
              title: _workLabel(item),
              subtitle: _progress(item),
              leading: Icon(
                switch (item['group']) {
                  'decisions' => AppIcons.help,
                  'risk' => AppIcons.info,
                  'waiting' => AppIcons.clock,
                  'history' => AppIcons.partnerArchive,
                  _ => AppIcons.partnerWorkline,
                },
                color: switch (item['group']) {
                  'decisions' => colors.primaryText,
                  'risk' => colors.primaryText,
                  _ => colors.iconSecondary,
                },
                size: AppIconSize.lg,
              ),
              trailing: const Icon(AppIcons.chevronRight, size: AppIconSize.md),
              onTap: () => _select(item['workId'] as String),
            ),
        ],
      ),
    );
    return ColoredBox(
      color: colors.surfaceBase,
      child: SingleChildScrollView(
        key: PageStorageKey('work-overview-${_filter.name}'),
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.section),
        child: PartnerReadingPane(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                title,
                style: type.headlineMedium?.copyWith(
                  fontSize: PartnerTypography.h1,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: AppSpacing.sm),
              Text(
                _offline
                    ? '请检查本机连接后重新读取。'
                    : first
                    ? '写下想要的结果和需要注意的地方，之后可以回来核对材料。'
                    : query.isNotEmpty
                    ? '当前范围找到 ${visible.length} 件事'
                    : wide && focus
                    ? '打开一件事，查看需要确认的内容。'
                    : visible.isEmpty
                    ? '可以换个范围看看。'
                    : '打开一件事，查看约定、进展和交付材料。',
                style: type.bodyLarge?.copyWith(color: colors.textSecondary),
              ),
              if (_offline ||
                  first ||
                  _pendingDraft ||
                  (wide && visible.isEmpty && query.isEmpty)) ...[
                const SizedBox(height: AppSpacing.xl),
                Wrap(
                  spacing: AppSpacing.sm,
                  runSpacing: AppSpacing.sm,
                  children: [
                    if (_offline)
                      AppButton(
                        label: '重新读取',
                        icon: AppIcons.refresh,
                        onPressed: () => _loadList(),
                      ),
                    if (!_offline && (first || _pendingDraft))
                      AppButton(
                        label: _pendingDraft ? '继续写草稿' : '写下交办目标',
                        icon: AppIcons.editSquare,
                        onPressed: _startCreating,
                      ),
                    if (!_offline &&
                        !first &&
                        wide &&
                        visible.isEmpty &&
                        query.isEmpty)
                      AppButton(
                        label: '查看历史',
                        icon: AppIcons.clock,
                        onPressed: () => _changeFilter(_WorkFilter.history),
                      ),
                  ],
                ),
              ],
              if (decisions.isNotEmpty) section('等我决定', decisions),
              if (risks.isNotEmpty) section('需要留意', risks),
              if (wide &&
                  focus &&
                  query.isEmpty &&
                  (active.isNotEmpty || waiting.isNotEmpty))
                PartnerSection(
                  title: '其他交办',
                  child: Text(
                    [
                      if (active.isNotEmpty) '${active.length} 件进行中',
                      if (waiting.isNotEmpty) '${waiting.length} 件在等待或暂停',
                    ].join('，'),
                    style: type.bodyMedium?.copyWith(
                      color: colors.textSecondary,
                    ),
                  ),
                ),
              if (active.isNotEmpty && (!focus || query.isNotEmpty))
                section('进行中', active),
              if (waiting.isNotEmpty && (!focus || query.isNotEmpty))
                section('等待与暂停', waiting),
              if (_filter == _WorkFilter.history && visible.isNotEmpty)
                PartnerSection(
                  title: '过往交办',
                  child: Column(
                    children: [
                      for (final group in ['done', 'cancelled'])
                        if ((group == 'done' ? completed : cancelled) > 0)
                          PartnerActionRow(
                            title: group == 'done'
                                ? '已完成 · $completed 件'
                                : '已取消 · $cancelled 件',
                            icon: group == 'done'
                                ? AppIcons.checkCircle
                                : AppIcons.close,
                            subtitle: '打开列表中的第一件',
                            onTap: () => _select(
                              visible.firstWhere(
                                    (e) => e['stage'] == group,
                                  )['workId']
                                  as String,
                            ),
                          ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
