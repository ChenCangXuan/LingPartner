part of 'partner_model_picker.dart';

/// 标题和底部操作独立于目录滚动。键盘占用大部分屏幕时先让标题随目录滚动。
extension _PickerLayout on _PickerState {
  Widget _layout(double height) {
    final book = _book;
    if (_conflict && book != null) return _compare(book);
    final item = book?.find(_draft);
    final hidden = item != null && !_matchesFilter(item);
    final keyboard = MediaQuery.viewInsetsOf(context).bottom > 0;
    final small = height < 410;
    final scrollTitle = height < 310;
    final options = book?.options ?? const <ModelPickerOption>[];
    final search = _query.text.trim().toLowerCase();
    final shortSearch =
        small && keyboard && options.isNotEmpty && _problem == null;
    final names = <String, int>{};
    final sources = <String, String>{};
    final counts = <String, int>{};
    final groups = <String, List<ModelPickerOption>>{};
    for (final m in options) {
      names[m.label] = (names[m.label] ?? 0) + 1;
      sources[m.sourceId] = m.sourceName;
      counts.putIfAbsent(m.sourceId, () => 0);
      if (!_matchesQuery(m, search)) continue;
      counts[m.sourceId] = counts[m.sourceId]! + 1;
      if (_filter == null || _filter == m.sourceId) {
        (groups[m.sourceId] ??= []).add(m);
      }
    }
    final results = groups.values.expand((items) => items).toList();

    final content = CustomScrollView(
      key: const ValueKey('model.picker.catalog'),
      primary: false,
      controller: _scroll,
      shrinkWrap: true,
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      slivers: [
        SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (scrollTitle && !shortSearch) _heading(),
              if (shortSearch && scrollTitle)
                if (height >= 280 || height >= 240 && (hidden || item == null))
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.lg,
                      vertical: AppSpacing.xs,
                    ),
                    child: Text(
                      widget.target?.title ?? '选择伙伴模型',
                      style: context.textTheme.labelMedium,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  )
                else
                  const SizedBox(height: AppSpacing.sm),
              if (!shortSearch) _scope(),
              if (_problem case final problem?) _notice(problem, error: true),
              if (_problem == null)
                if (book?.readOnly case final reason?) _notice(reason),
              if (_problem == null &&
                  book != null &&
                  book.readOnly == null &&
                  book.selection != null &&
                  book.find(book.selection) == null)
                _notice('原模型已不在目录中，请重新选择。'),
              if (book == null && _loading)
                const AppLoadingState(message: '正在读取模型…'),
              if (book != null && widget.target?.isLead == true && !shortSearch)
                _followRow(book),
              if (book != null && options.isEmpty && !_loading)
                _empty()
              else if (options.isNotEmpty) ...[
                _searchBar(
                  compactFilter: shortSearch && sources.length > 1,
                  source: sources[_filter],
                ),
                if (sources.length > 1 && (!shortSearch || _expandedFilters))
                  _sourceFilters(
                    sources,
                    counts,
                    counts.values.fold<int>(0, (a, b) => a + b),
                  )
                else
                  SizedBox(height: shortSearch ? 0 : AppSpacing.sm),
                if (results.isEmpty)
                  Padding(
                    padding: const EdgeInsets.all(AppSpacing.lg),
                    child: Column(
                      children: [
                        const Text('没有匹配的模型'),
                        AppButton(
                          label: '清除筛选',
                          variant: AppButtonVariant.neutralText,
                          onPressed: _resetFilter,
                        ),
                      ],
                    ),
                  ),
              ],
            ],
          ),
        ),
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.sm,
            0,
            AppSpacing.sm,
            AppSpacing.sm,
          ),
          sliver: SliverList.builder(
            itemCount: results.length,
            itemBuilder: (_, i) {
              final m = results[i];
              final showId =
                  m.label != m.modelId &&
                  (names[m.label]! > 1 ||
                      search.isNotEmpty &&
                          m.modelId.toLowerCase().contains(search));
              return _row(m, showId);
            },
          ),
        ),
      ],
    );

    final footer = _footer(
      hidden ? null : item,
      compact: small,
      searching: shortSearch,
      hidden: hidden && results.isNotEmpty,
    );
    if (height < 175) {
      // 横屏键盘几乎占满时，整块可滚动，避免固定区本身溢出。
      return SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              height: kMinInteractiveDimension * 3 + AppSpacing.md,
              child: content,
            ),
            footer,
          ],
        ),
      );
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!scrollTitle) _heading(),
        Flexible(child: content),
        footer,
      ],
    );
  }

  Widget _heading() {
    final title = widget.target?.title ?? '选择伙伴模型';
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.lg,
        AppSpacing.sm,
        AppSpacing.xs,
        AppSpacing.xs,
      ),
      child: Row(
        children: [
          Expanded(
            child: Tooltip(
              message: title,
              child: Text(
                title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: context.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
          if (!_conflict && _canManage && _book?.options.isNotEmpty == true)
            Tooltip(
              message: '管理供应商',
              child: AppButton(
                label: '供应商',
                variant: AppButtonVariant.text,
                size: AppButtonSize.small,
                onPressed: _busy ? null : _manage,
              ),
            ),
          IconButton(
            tooltip: '关闭',
            onPressed: _saving ? null : _cancel,
            icon: const Icon(AppIcons.close, size: 20),
          ),
        ],
      ),
    );
  }

  Widget _scope() => Padding(
    padding: const EdgeInsets.fromLTRB(
      AppSpacing.lg,
      0,
      AppSpacing.lg,
      AppSpacing.md,
    ),
    child: Text(
      widget.target?.scope ?? '手机和电脑共用。应用后，伙伴和跟随伙伴的负责人从下次请求起切换。',
      style: context.textTheme.bodySmall?.copyWith(
        color: context.tokenColors.textSecondary,
      ),
    ),
  );

  Widget _notice(String message, {bool error = false}) {
    final color = error
        ? context.colorScheme.error
        : context.tokenColors.textSecondary;
    return Semantics(
      liveRegion: true,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.lg,
          0,
          AppSpacing.md,
          AppSpacing.sm,
        ),
        child: Row(
          children: [
            Icon(AppIcons.info, size: 16, color: color),
            const SizedBox(width: AppSpacing.sm),
            Expanded(
              child: Text(
                message,
                style: context.textTheme.bodySmall?.copyWith(color: color),
              ),
            ),
            AppButton(
              label: '重新读取',
              variant: AppButtonVariant.text,
              size: AppButtonSize.small,
              onPressed: _busy ? null : _read,
            ),
          ],
        ),
      ),
    );
  }

  Widget _empty() => Padding(
    padding: const EdgeInsets.all(AppSpacing.lg),
    child: Column(
      children: [
        Text(_canManage ? '先连接一家供应商，模型就会出现在这里。' : '这个用途还没有可选的模型。'),
        const SizedBox(height: AppSpacing.sm),
        AppButton(
          label: _canManage ? '添加供应商' : '刷新目录',
          variant: AppButtonVariant.text,
          onPressed: _busy ? null : (_canManage ? _manage : _read),
        ),
      ],
    ),
  );

  Widget _followRow(_PickerBook book) {
    final partner = book.find(book.partner);
    final available = partner != null && partner.restriction == null;
    final label = book.following ? '跟随伙伴' : '恢复跟随伙伴';
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.sm,
        0,
        AppSpacing.sm,
        AppSpacing.sm,
      ),
      child: AppSheetRow(
        key: const ValueKey('model.picker.follow'),
        icon: AppIcons.link,
        title: Text(label),
        selected: _follow,
        subtitle: Text(
          [
            book.describe(book.partner),
            if (!available)
              partner?.hintFor(canManage: _canManage, phone: false) ?? '暂时无法跟随',
          ].join(' · '),
        ),
        onTap: available && _editable
            ? () => _choose(partner, follow: true)
            : null,
      ),
    );
  }

  Widget _searchBar({required bool compactFilter, String? source}) => Padding(
    key: const ValueKey('model.picker.search'),
    padding: const EdgeInsets.symmetric(horizontal: AppSpacing.lg),
    child: Row(
      children: [
        Expanded(
          child: AppInput(
            hint: '搜索模型或供应商',
            prefixIcon: AppIcons.search,
            controller: _query,
            enabled: !_saving,
            isDense: true,
            textInputAction: TextInputAction.search,
            onChanged: (_) => _filterBy(_filter),
            onSubmitted: (_) => FocusScope.of(context).unfocus(),
            suffixIcon: _query.text.isEmpty
                ? null
                : IconButton(
                    tooltip: '清空搜索',
                    icon: const Icon(AppIcons.close, size: 18),
                    onPressed: () {
                      _query.clear();
                      _filterBy(_filter);
                    },
                  ),
          ),
        ),
        if (compactFilter && source != null && !_expandedFilters)
          Padding(
            padding: const EdgeInsets.only(left: AppSpacing.xs),
            child: Tooltip(
              message: '筛选来源',
              child: AppPill(
                label: source,
                labelWidget: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 64),
                  child: Text(
                    source,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: context.textTheme.labelMedium?.copyWith(
                      color: context.tokenColors.pillFilterSelectedFg,
                    ),
                  ),
                ),
                tone: AppPillTone.filterActive,
                onTap: _toggleFilters,
              ),
            ),
          )
        else if (compactFilter)
          IconButton(
            tooltip: '筛选来源',
            onPressed: _toggleFilters,
            icon: Icon(
              AppIcons.filter,
              size: 20,
              color: _filter == null && !_expandedFilters
                  ? null
                  : context.tokenColors.primaryText,
            ),
          ),
      ],
    ),
  );

  Widget _sourceFilters(
    Map<String, String> sources,
    Map<String, int> counts,
    int total,
  ) => Padding(
    padding: const EdgeInsets.symmetric(
      horizontal: AppSpacing.lg,
      vertical: AppSpacing.sm,
    ),
    child: LayoutBuilder(
      builder: (context, bounds) {
        final filters = [
          for (final id in <String?>[null, ...sources.keys])
            AppPill(
              label: id == null ? '全部来源' : sources[id]!,
              count: id == null ? total : counts[id],
              tone: id == _filter
                  ? AppPillTone.filterActive
                  : AppPillTone.filterIdle,
              onTap: _saving ? null : () => _filterBy(id),
            ),
        ];
        // 三家来源在手机上并排两列。更多来源保留横向滚动，给清单留足空间。
        if (filters.length == 4 && bounds.maxWidth < 440) {
          final width = (bounds.maxWidth - AppSpacing.sm) / 2;
          return Wrap(
            spacing: AppSpacing.sm,
            runSpacing: AppSpacing.xs,
            children: [
              for (final filter in filters)
                SizedBox(width: width, child: filter),
            ],
          );
        }
        return SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          primary: false,
          child: Row(spacing: AppSpacing.sm, children: filters),
        );
      },
    ),
  );

  Widget _row(ModelPickerOption item, bool showId) {
    final selected = !_follow && item.matches(_draft);
    final target = widget.target;
    final blocked = item.hintFor(
      canManage: _canManage,
      phone: target?.kind == ModelTargetKind.phone,
    );
    final current = _book?.following == false && item.matches(_book?.selection);
    final detail = [
      item.sourceName,
      if (target == null && item.images) '看图',
      if (target == null && item.tools) '工具',
      if (target != null)
        item.connection == ModelConnection.unchecked && !target.isLead
            ? '手机连接待检测'
            : item.connection.label,
    ].join(' · ');
    return Material(
      key: ValueKey((item.sourceId, item.modelId)),
      color: selected ? context.tokenColors.primaryTint2 : Colors.transparent,
      borderRadius: BorderRadius.circular(context.shape.listItemRadius),
      child: AppSheetRow(
        title: Text(item.label),
        subtitle: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(detail),
            if (showId) Text(item.modelId),
            if (blocked != null)
              Text(blocked, style: TextStyle(color: context.colorScheme.error)),
          ],
        ),
        trailing: blocked != null
            ? const Icon(AppIcons.cloudOff, size: 18)
            : current && !selected
            ? Text('使用中', style: context.textTheme.labelMedium)
            : null,
        selected: selected,
        onTap: !_editable || item.restriction != null
            ? null
            : () => _choose(item),
      ),
    );
  }

  // 发生冲突时换成独立的对照面板。旧提交位置只放保留操作，
  // 避免连续点击或键盘重复确认直接覆盖另一端。
  Widget _compare(_PickerBook book) {
    final mine = [
      if (_follow) '跟随伙伴',
      book.describe(_draft, identify: true),
    ].join(' · ');
    return SingleChildScrollView(
      key: const ValueKey('model.picker.conflict'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _heading(),
          _scope(),
          if (_problem case final problem?) _notice(problem, error: true),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.lg,
              0,
              AppSpacing.lg,
              AppSpacing.lg,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Semantics(
                  liveRegion: true,
                  child: Text(
                    '另一端已更改选择为 ${book.describeSelection(identify: true)}',
                    style: context.textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(height: AppSpacing.sm),
                Text(
                  _changed ? '我的选择 · $mine' : '与我的选择相同，无需再次提交。',
                  style: context.textTheme.bodyMedium,
                ),
                const SizedBox(height: AppSpacing.lg),
                if (_changed) ...[
                  AppButton(
                    key: const ValueKey('model.picker.useMine'),
                    width: AppButtonWidth.fill,
                    corner: AppButtonCorner.dialog,
                    variant: AppButtonVariant.neutral,
                    label: '使用我的选择',
                    loading: _saving,
                    onPressed: _canApply ? () => _apply(useMine: true) : null,
                  ),
                  const SizedBox(height: AppSpacing.sm),
                ],
                AppButton(
                  key: const ValueKey('model.picker.cancel'),
                  width: AppButtonWidth.fill,
                  corner: AppButtonCorner.dialog,
                  label: '保留另一端',
                  onPressed: _saving ? null : _cancel,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _footer(
    ModelPickerOption? item, {
    required bool compact,
    required bool searching,
    required bool hidden,
  }) {
    final adjustable =
        item != null &&
        item.efforts.isNotEmpty &&
        !_follow &&
        item.restriction == null;
    final pending = _edited && _changed;
    final mode = _saving
        ? '等待确认'
        : pending
        ? '未应用'
        : '当前';
    String description({bool identify = false}) => [
      mode,
      if (_follow) '跟随伙伴',
      if (item != null) _book!.describe(_draft, identify: identify),
    ].join(' · ');
    final gap = searching ? AppSpacing.xs : AppSpacing.sm;
    final action = _follow
        ? '应用跟随设置'
        : adjustable
        ? '应用模型与档位'
        : '应用模型';
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Divider(height: AppSpacing.hairline),
        Padding(
          padding: EdgeInsets.fromLTRB(
            AppSpacing.lg,
            gap,
            AppSpacing.lg,
            searching
                ? 0
                : compact
                ? gap
                : AppSpacing.lg,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (hidden) ...[
                Text('请先点选列表中的模型', style: context.textTheme.bodySmall),
                SizedBox(height: gap),
              ],
              if (item != null) ...[
                Semantics(
                  liveRegion: true,
                  child: Tooltip(
                    message: description(identify: true),
                    child: Text(
                      description(),
                      maxLines: searching ? 1 : 2,
                      overflow: TextOverflow.ellipsis,
                      style: context.textTheme.bodySmall?.copyWith(
                        color: pending
                            ? context.tokenColors.primaryText
                            : context.tokenColors.textSecondary,
                        fontWeight: pending ? FontWeight.w600 : null,
                      ),
                    ),
                  ),
                ),
                if (adjustable)
                  Padding(
                    padding: EdgeInsets.only(top: gap),
                    child: Row(
                      children: [
                        Text('思考强度', style: context.textTheme.labelMedium),
                        const SizedBox(width: AppSpacing.sm),
                        Expanded(child: _efforts(item)),
                      ],
                    ),
                  ),
                SizedBox(height: gap),
              ],
              AppDialogActions(
                confirmKey: const ValueKey('model.picker.apply'),
                cancelKey: const ValueKey('model.picker.cancel'),
                confirmLabel: action,
                onConfirm: _canApply ? () => _apply() : null,
                onCancel: _cancel,
                cancelEnabled: !_saving,
                confirmLoading: _saving,
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _efforts(ModelPickerOption item) => SingleChildScrollView(
    key: ValueKey(('efforts', item.sourceId, item.modelId)),
    primary: false,
    scrollDirection: Axis.horizontal,
    child: Row(
      children: [
        for (final effort in <String?>[null, ...item.efforts.toSet()])
          Padding(
            padding: const EdgeInsets.only(right: AppSpacing.xs),
            child: AppPill(
              label: effort == null ? '自动' : _level(effort),
              tone: effort == _draft?.effort
                  ? AppPillTone.filterActive
                  : AppPillTone.filterIdle,
              onTap: _editable ? () => _effort(effort) : null,
            ),
          ),
      ],
    ),
  );
}
