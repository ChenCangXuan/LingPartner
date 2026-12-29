part of 'desktop_works_page.dart';

enum _WorkFilter {
  current('当前'),
  decisions('等我决定'),
  risk('需留意'),
  history('历史');

  const _WorkFilter(this.label);
  final String label;
}

extension _WorkList on DesktopWorksPageState {
  bool _inScope(RpcValues item) => _filter == _WorkFilter.current
      ? item['group'] != 'history'
      : item['group'] == _filter.name;

  bool _matches(RpcValues item) {
    if (!_inScope(item)) return false;
    final query = _search.text.trim().toLowerCase();
    return query.isEmpty ||
        (item['title'] as String).toLowerCase().contains(query) ||
        _workLabel(item).toLowerCase().contains(query);
  }

  // Explicit filtering belongs to the user. A work changing state while open
  // instead moves its selection with it, including direct links outside page 1.
  void _followWork(RpcValues detail) {
    final id = detail['workId'];
    final index = _items.indexWhere((item) => item['workId'] == id);
    final row = <String, Object?>{
      for (final key in [
        'workId',
        'title',
        'topic',
        'group',
        'stage',
        'phase',
        'version',
        'updatedAt',
        'dueAt',
        'blocked',
        'questions',
        'pendingOperations',
        'missing',
        'checking',
        'rejected',
      ])
        key: detail[key],
    };
    if (index < 0) {
      _items.insert(0, row);
    } else {
      _items[index] = row;
    }
    if (!_inScope(detail)) {
      _filter = detail['group'] == 'history'
          ? _WorkFilter.history
          : _WorkFilter.current;
    }
    if (!_matches(detail)) _search.clear();
  }

  bool get _pendingDraft =>
      _creatingDraft.trim().isNotEmpty || _parkedDrafts.isNotEmpty;

  Widget _listPane(BuildContext context) {
    final colors = context.tokenColors;
    final type = Theme.of(context).textTheme;
    final query = _search.text.trim().toLowerCase();
    final matches = _items.where(_matches).toList();
    final count = matches.length;
    final decisions = matches
        .where((item) => item['group'] == 'decisions')
        .length;
    final risks = matches.where((item) => item['group'] == 'risk').length;
    final sections = <String, List<RpcValues>>{
      for (final name in const [
        'decisions',
        'risk',
        'active',
        'waiting',
        'history',
      ])
        name: matches.where((item) => item['group'] == name).toList(),
    };
    final summary = query.isNotEmpty
        ? '找到 $count 件'
        : switch (_filter) {
            _WorkFilter.current => '$count 件未完',
            _WorkFilter.history => '历史 $count 件',
            _WorkFilter.risk => '$count 件需留意',
            _WorkFilter.decisions => '$count 件待决定',
          };
    final attention = [
      if (decisions > 0) '$decisions 件等你决定',
      if (risks > 0) '$risks 件需留意',
    ].join('  ·  ');
    return ColoredBox(
      key: const ValueKey<String>('desktop.work.list'),
      color: colors.surfaceBase,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.lg,
              AppSpacing.md,
              AppSpacing.lg,
              AppSpacing.xs,
            ),
            child: LayoutBuilder(
              builder: (context, bounds) {
                Widget shortcut(
                  String name,
                  IconData icon,
                  VoidCallback action,
                ) {
                  if (bounds.maxWidth < 262) {
                    return AppButton.iconButton(
                      semanticLabel: name,
                      iconData: icon,
                      onPressed: action,
                    );
                  }
                  return AppButton(
                    label: name,
                    icon: bounds.maxWidth >= 300 ? icon : null,
                    variant: AppButtonVariant.neutralText,
                    size: AppButtonSize.small,
                    onPressed: action,
                  );
                }

                return Row(
                  spacing: AppSpacing.sm,
                  children: [
                    if (widget.onWorkspaces != null)
                      shortcut('工作区', AppIcons.folder, widget.onWorkspaces!),
                    if (widget.onLeads != null)
                      shortcut('负责人', AppIcons.users, widget.onLeads!),
                    const Spacer(),
                    IconButton(
                      key: const ValueKey<String>('desktop.work.refresh'),
                      tooltip: '刷新交办',
                      icon: const Icon(AppIcons.refresh, size: AppIconSize.md),
                      onPressed: _busy ? null : () => _loadList(silent: true),
                    ),
                    AppButton(
                      key: const ValueKey<String>('desktop.work.create'),
                      size: AppButtonSize.small,
                      variant: _selectedId == null && !_creating
                          ? AppButtonVariant.primary
                          : AppButtonVariant.neutral,
                      label: _pendingDraft ? '继续写' : '新交办',
                      onPressed: _busy ? null : _startCreating,
                    ),
                  ],
                );
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.lg,
              vertical: AppSpacing.sm,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (!_offline &&
                    !_loading &&
                    (count > 0 || query.isNotEmpty)) ...[
                  Text(
                    [
                      if (_cursor == null) summary else '已加载 $count 件',
                      if (_filter == _WorkFilter.current &&
                          attention.isNotEmpty)
                        attention,
                    ].join('  ·  '),
                    style: type.bodySmall?.copyWith(
                      color: colors.textSecondary,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.sm),
                ],
                if (_offline)
                  Text(
                    _items.isEmpty ? '暂时读不到工作' : '连接中断，显示上次读取的工作',
                    style: type.bodyMedium?.copyWith(
                      color: colors.statusWarning,
                    ),
                  ),
                AppInput(
                  key: const ValueKey<String>('desktop.work.search'),
                  controller: _search,
                  focusNode: _searchFocus,
                  enabled: !_busy,
                  onChanged: (_) => _changeFilter(_filter),
                  hint: '查找交办',
                  isDense: true,
                  prefixIcon: AppIcons.search,
                  suffixIcon: _search.text.isEmpty
                      ? null
                      : AppButton.iconButton(
                          semanticLabel: '清除搜索',
                          iconData: AppIcons.close,
                          onPressed: () {
                            _search.clear();
                            _redraw();
                          },
                        ),
                ),
              ],
            ),
          ),
          AppSegmentedControl.singleValue<_WorkFilter>(
            placement: SegmentedPlacement.groupToolbar,
            segments: [
              for (final filter in _WorkFilter.values)
                SegmentItem(
                  value: filter,
                  label: filter.label,
                  labelKey: ValueKey('desktop.work.filter.${filter.name}'),
                ),
            ],
            selectedValue: _filter,
            onValueChanged: _changeFilter,
          ),
          if (_error != null && _selectedId == null && !_creating)
            Padding(
              padding: const EdgeInsets.all(AppSpacing.md),
              child: Text(
                _error!,
                style: type.bodyMedium?.copyWith(color: colors.statusError),
              ),
            ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator())
                : ListView(
                    key: PageStorageKey('work-${_filter.name}'),
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.md,
                      vertical: AppSpacing.sm,
                    ),
                    children: [
                      if (!_offline && matches.isEmpty)
                        _emptyList(context, query),
                      for (final entry in sections.entries)
                        if (entry.value.isNotEmpty) ...[
                          if (_filter == _WorkFilter.current)
                            _groupHeading(
                              context,
                              entry.key,
                              entry.value.length,
                            ),
                          for (final item in entry.value)
                            _workRow(context, item),
                        ],
                      if (_cursor != null)
                        AppButton(
                          label: '加载更多',
                          variant: AppButtonVariant.neutralText,
                          onPressed: _busy ? null : () => _loadList(more: true),
                        ),
                    ],
                  ),
          ),
        ],
      ),
    );
  }

  Widget _groupHeading(BuildContext context, String group, int count) {
    final label = switch (group) {
      'decisions' => '等我决定',
      'risk' => '需要留意',
      'waiting' => '等待与暂停',
      _ => '进行中',
    };
    final colors = context.tokenColors;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.md,
        AppSpacing.lg,
        AppSpacing.md,
        AppSpacing.xs,
      ),
      child: Text(
        '$label　$count',
        style: Theme.of(context).textTheme.labelLarge?.copyWith(
          color: group == 'decisions'
              ? colors.primaryText
              : colors.textSecondary,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  Widget _emptyList(BuildContext context, String query) {
    final first =
        _items.isEmpty && query.isEmpty && _filter == _WorkFilter.current;
    return Padding(
      padding: const EdgeInsets.symmetric(
        vertical: AppSpacing.section,
        horizontal: AppSpacing.md,
      ),
      child: Column(
        children: [
          Text(
            query.isNotEmpty
                ? '没有找到符合条件的交办'
                : first
                ? '还没有交办的事'
                : switch (_filter) {
                    _WorkFilter.current => '当前没有未完成的事',
                    _WorkFilter.decisions => '暂时没有需要你决定的事',
                    _WorkFilter.risk => '暂时没有需要留意的事',
                    _WorkFilter.history => '还没有历史交办',
                  },
            style: Theme.of(context).textTheme.titleMedium,
          ),
          if (first) ...[
            const SizedBox(height: AppSpacing.sm),
            Text(
              '点「新交办」，写下你想要的结果。',
              style: TextStyle(color: context.tokenColors.textSecondary),
            ),
          ],
        ],
      ),
    );
  }

  Widget _workRow(BuildContext context, RpcValues item) {
    final colors = context.tokenColors;
    final type = Theme.of(context).textTheme;
    final id = item['workId'] as String;
    final selected = id == _selectedId && !_creating;
    final threads = _links(id).threads;
    final expanded = _expanded.contains(id);
    final date = _workDate(item['dueAt'] ?? item['updatedAt'], short: true);
    final tint = switch (item['group']) {
      'decisions' => colors.primaryText,
      'risk' => colors.primaryText,
      _ => colors.textSecondary,
    };
    final radius = BorderRadius.circular(context.shape.button);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          selected: selected,
          button: true,
          child: Material(
            color: selected ? colors.primaryTint2 : Colors.transparent,
            borderRadius: radius,
            child: InkWell(
              key: ValueKey('desktop.work.item.$id'),
              borderRadius: radius,
              onTap: _busy ? null : () => _select(id),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.md,
                  vertical: AppSpacing.md,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  _workLabel(item),
                                  key: selected
                                      ? const ValueKey('desktop.work.selected')
                                      : null,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: type.titleMedium?.copyWith(
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              if (_drafts.containsKey(id))
                                const Tooltip(
                                  message: '有未保存的修改',
                                  child: Icon(
                                    AppIcons.edit,
                                    size: AppIconSize.sm,
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(height: AppSpacing.xs),
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  _progress(item),
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: type.bodySmall?.copyWith(color: tint),
                                ),
                              ),
                              if (date != null && threads.isEmpty) ...[
                                const SizedBox(width: AppSpacing.sm),
                                Text(
                                  item['dueAt'] == null ? date : '$date 到期',
                                  style: type.bodySmall?.copyWith(
                                    color: colors.textSecondary,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ],
                      ),
                    ),
                    if (threads.isNotEmpty)
                      AppButton(
                        key: ValueKey('desktop.work.expand.$id'),
                        label: '${threads.length} 场',
                        icon: DesktopDirectoryStyle.disclosure(expanded),
                        variant: AppButtonVariant.ghost,
                        size: AppButtonSize.small,
                        onPressed: _busy ? null : () => _toggleThreads(id),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
        if (expanded && threads.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(left: AppSpacing.xl),
            child: DecoratedBox(
              decoration: BoxDecoration(
                border: Border(left: BorderSide(color: colors.dividerLine)),
              ),
              child: WorkThreadList(
                threads: threads,
                compact: true,
                selectedId: selected ? _threadId : null,
                onOpen: (thread) => _select(id, threadId: thread),
              ),
            ),
          ),
      ],
    );
  }
}

String _progress(RpcValues item) {
  final summary = desktopWorkSummary(item).replaceFirst('等你决定', '等我决定');
  if (item['blocked'] == true && item['group'] != 'history') {
    return '$summary · 受阻';
  }
  return summary;
}

String? _workDate(Object? value, {bool short = false}) {
  if (value is! int || value <= 0 || value > 8640000000000000) return null;
  final d = DateTime.fromMillisecondsSinceEpoch(value);
  final now = DateTime.now();
  final day = '${d.month} 月 ${d.day} 日';
  final date = d.year == now.year ? day : '${d.year} 年 $day';
  if (short) {
    return d.year == now.year
        ? '${d.month}/${d.day}'
        : '${d.year}/${d.month}/${d.day}';
  }
  return '$date ${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
}

String _workLabel(RpcValues item) =>
    desktopWorkHeading((item['topic'] ?? item['title']) as String);
