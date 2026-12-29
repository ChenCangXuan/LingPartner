part of 'task_organization_sheets.dart';

/// ------------------------------------------------------------------
/// 「移动到」面板主体（清单 → 分组两级，手风琴）。
/// ------------------------------------------------------------------
class _MoveTargetBody extends ConsumerStatefulWidget {
  final String owner;
  final TasksRepository repo;
  final int? currentListId;
  final int? currentGroupId;

  /// true = 只列清单不展开分组（分组长按「移动到」用：分组不能进分组）。
  final bool listsOnly;

  const _MoveTargetBody({
    required this.owner,
    required this.repo,
    required this.currentListId,
    required this.currentGroupId,
    this.listsOnly = false,
  });

  @override
  ConsumerState<_MoveTargetBody> createState() => _MoveTargetBodyState();
}

class _MoveTargetBodyState extends ConsumerState<_MoveTargetBody> {
  String _query = '';

  /// 当前展开的清单 id（手风琴：同时只展开一个）。
  int? _expandedListId;

  /// 就地添加清单的输入态。
  bool _creatingList = false;
  bool _submittingList = false;
  final _createController = TextEditingController();
  final _createFocus = FocusNode();

  @override
  void dispose() {
    _createController.dispose();
    _createFocus.dispose();
    super.dispose();
  }

  bool get _isOriginalScope =>
      mounted &&
      widget.owner == CompanionProfileStore.activePersonaKey &&
      identical(widget.repo, ref.read(taskListsRepositoryProvider));

  bool _checkScope() {
    if (_isOriginalScope) return true;
    if (mounted) {
      AppToast.show(context, type: ToastType.warning, message: '清单空间已切换，请返回后重新打开');
    }
    return false;
  }

  void _pick(int? listId, int? groupId) {
    if (!_isOriginalScope) {
      Navigator.of(context).pop();
      return;
    }
    Navigator.of(context).pop((listId: listId, groupId: groupId));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final lists = (ref.watch(taskListsProvider).value ?? const <TaskList>[])
        .where((l) => l.deletedAt == null)
        .toList();
    final allGroups =
        ref.watch(allTaskListGroupsProvider).value ?? const <TaskListGroup>[];
    final counts = ref.watch(listTaskCountsProvider);

    // 搜索：同时过滤清单名与分组名；命中分组时自动展开其父清单。
    final q = _query.trim();
    final visibleLists = q.isEmpty
        ? lists
        : lists
            .where((l) =>
                l.name.contains(q) ||
                allGroups.any((g) => g.listId == l.id && g.name.contains(q)))
            .toList();
    int? expandedId;
    if (!widget.listsOnly) {
      if (q.isNotEmpty) {
        for (final l in visibleLists) {
          if (allGroups
              .any((g) => g.listId == l.id && g.name.contains(q))) {
            expandedId = l.id;
            break;
          }
        }
      } else {
        expandedId = _expandedListId;
      }
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        TextField(
          key: const ValueKey('move_target_search'),
          onChanged: (v) => setState(() => _query = v),
          decoration: const InputDecoration(
            hintText: '搜索清单或分组',
            isDense: true,
            prefixIcon: Icon(AppIcons.search, size: 16),
          ),
        ),
        const SizedBox(height: AppSpacing.sm),
        Flexible(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                // 第一行「收集箱」：返回 (null, null)。
                _row(
                  key: const ValueKey('move_target_inbox'),
                  icon: AppIcons.inbox,
                  label: '收集箱',
                  checked: widget.currentListId == null &&
                      widget.currentGroupId == null,
                  onTap: () => _pick(null, null),
                ),
                for (final list in visibleLists) ...[
                  _row(
                    key: ValueKey('move_target_list_${list.id}'),
                    icon: AppIcons.alignJustify,
                    label: list.name,
                    count: counts[list.id],
                    checked: widget.currentListId == list.id &&
                        widget.currentGroupId == null,
                    expanded: expandedId == list.id,
                    onExpand: widget.listsOnly
                        ? null
                        : () => setState(() {
                              _expandedListId =
                                  expandedId == list.id ? null : list.id;
                            }),
                    onTap: () => _pick(list.id, null),
                  ),
                  if (expandedId == list.id) ...[
                    // 展开后第一个分组行之前插入「未分组」。
                    _groupRow(
                      key: ValueKey('move_target_ungrouped_${list.id}'),
                      listId: list.id,
                      groupId: null,
                      label: '未分组',
                      faded: true,
                      selected: widget.currentListId == list.id &&
                          widget.currentGroupId == null,
                    ),
                    for (final g in _groupsOf(allGroups, list.id, q))
                      _groupRow(
                        key: ValueKey('move_target_group_${g.id}'),
                        listId: list.id,
                        groupId: g.id,
                        label: g.name,
                        faded: false,
                        selected: widget.currentGroupId == g.id,
                      ),
                  ],
                ],
                Padding(
                  padding: const EdgeInsets.only(top: AppSpacing.xs),
                  child: _row(
                    key: const ValueKey('move_target_add_list'),
                    icon: AppIcons.add,
                    label: '添加清单',
                    accent: true,
                    onTap: () {
                      if (!_creatingList) {
                        setState(() => _creatingList = true);
                        WidgetsBinding.instance.addPostFrameCallback((_) {
                          if (mounted) _createFocus.requestFocus();
                        });
                      }
                    },
                  ),
                ),
                if (_creatingList)
                  Padding(
                    padding: const EdgeInsets.only(
                      left: AppSpacing.xl,
                      top: AppSpacing.xs,
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: TextField(
                            key: const ValueKey('move_target_add_list_field'),
                            controller: _createController,
                            focusNode: _createFocus,
                            autofocus: true,
                            textInputAction: TextInputAction.done,
                            onSubmitted: (_) => _submitCreateList(),
                            style: theme.textTheme.bodyMedium,
                            decoration: const InputDecoration(
                              hintText: '清单名称',
                              isDense: true,
                            ),
                          ),
                        ),
                        IconButton(
                          icon: const Icon(AppIcons.check,
                              size: AppIconSize.sm),
                          onPressed: _submitCreateList,
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  List<TaskListGroup> _groupsOf(
    List<TaskListGroup> allGroups,
    int listId,
    String query,
  ) {
    final groups = allGroups
        .where((g) =>
            g.listId == listId &&
            (query.isEmpty || g.name.contains(query)))
        .toList()
      ..sort((a, b) => a.sortOrder.compareTo(b.sortOrder));
    return groups;
  }

  Future<void> _submitCreateList() async {
    if (_submittingList || !_checkScope()) return;
    final name = _createController.text.trim();
    if (name.isEmpty) {
      setState(() => _creatingList = false);
      return;
    }
    _submittingList = true;
    try {
      final created = await widget.repo.createList(name);
      if (!mounted || !_isOriginalScope) return;
      if (created == null) {
        AppToast.show(context, type: ToastType.warning, message: '清单没有创建，名称还在');
        return;
      }
      _createController.clear();
      setState(() {
        _creatingList = false;
        _expandedListId = created.id;
      });
    } finally {
      _submittingList = false;
    }
  }

  Widget _row({
    Key? key,
    required IconData icon,
    required String label,
    int? count,
    bool checked = false,
    bool expanded = false,
    bool accent = false,
    required VoidCallback onTap,
    VoidCallback? onExpand,
  }) {
    final theme = Theme.of(context);
    final shape = context.shape;
    final tokens = theme.extension<SymNexTokenColors>()!;
    final color = accent ? context.tokenColors.primaryText : tokens.textPrimary;
    return AppTapTarget(
      key: key,
      borderRadius: BorderRadius.circular(shape.dialogInnerBlock),
      onTap: onTap,
      child: Container(
        height: AppSpacing.dateFieldRowHeight,
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
        child: Row(
          children: [
            Icon(icon, size: AppIconSize.sm, color: color),
            const SizedBox(width: AppSpacing.md),
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: color,
                  fontWeight: checked ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ),
            if (count != null && count > 0)
              Padding(
                padding: const EdgeInsets.only(left: AppSpacing.sm),
                child: Text(
                  '$count',
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontSize: SymNexTypography.uiSmall,
                    fontFamily: SymNexTypography.fontFamilySans,
                    color: tokens.textTertiary,
                  ),
                ),
              ),
            if (checked)
              Padding(
                padding: const EdgeInsets.only(left: AppSpacing.sm),
                child: Icon(AppIcons.check,
                    size: AppIconSize.sm, color: context.tokenColors.primaryText),
              ),
            if (onExpand != null)
              AppTapTarget(
                key: ValueKey('${key?.toString() ?? ''}_expand'),
                borderRadius: BorderRadius.circular(shape.button),
                onTap: onExpand,
                child: Padding(
                  padding: const EdgeInsets.all(AppSpacing.sm),
                  child: Icon(
                    expanded ? AppIcons.chevronUp : AppIcons.chevronDown,
                    size: AppIconSize.sm,
                    color: tokens.textSecondary,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _groupRow({
    Key? key,
    required int listId,
    required int? groupId,
    required String label,
    required bool faded,
    required bool selected,
  }) {
    final theme = Theme.of(context);
    final shape = context.shape;
    final tokens = theme.extension<SymNexTokenColors>()!;
    return AppTapTarget(
      key: key,
      borderRadius: BorderRadius.circular(shape.dialogInnerBlock),
      onTap: () => _pick(listId, groupId),
      child: Container(
        height: AppSpacing.dateFieldRowHeight,
        // 缩进 40：行内边距(12) + 图标(16) + 间距(12)。
        padding: const EdgeInsets.only(
          left: AppSpacing.md + AppIconSize.sm + AppSpacing.md,
          right: AppSpacing.md,
        ),
        child: Row(
          children: [
            // 分组一律 layers 叠层图标（禁止文件夹图标）。
            Icon(
              AppIcons.layers,
              size: AppIconSize.sm,
              color: faded ? tokens.textTertiary : tokens.textSecondary,
            ),
            const SizedBox(width: AppSpacing.md),
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: faded ? tokens.textTertiary : tokens.textPrimary,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
            ),
            if (selected)
              Icon(AppIcons.check,
                  size: AppIconSize.sm, color: context.tokenColors.primaryText),
          ],
        ),
      ),
    );
  }
}
