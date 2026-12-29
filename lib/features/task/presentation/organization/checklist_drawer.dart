import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show CustomSemanticsAction;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/extensions/context_extension.dart';
import '../../../../core/theme/app_icon_size.dart';
import '../../../../core/theme/app_icons.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/palette/oklch.dart';
import '../../../../core/theme/partner_theme.dart';
import '../../../../core/theme/partner_typography.dart';
import '../../../../core/theme/semantic_colors.dart';
import '../../../../core/theme/smooth_corner.dart';
import '../../../../data/database/task_database.dart';
import '../../../../devtest/legacy_task_keys.dart';
import '../../../../widgets/common/app_confirm_dialog.dart';
import '../../../../widgets/common/app_input.dart';
import '../../../../widgets/common/app_tap_target.dart';
import '../../../../widgets/common/app_toast.dart';
import '../../../../widgets/common/app_top_bar.dart';
import '../../domain/smart_lists.dart';
import 'checklist_providers.dart'
    show checklistDefaultProvider, kChecklistRememberLast;

/// 当前选中的清单键：智能清单 id 或真实清单 id（以 `list:` 前缀区分）。
///
/// 用一个字符串键而不是两个字段，是为了让「选择」这件事在 UI 层只有一种
/// 表达（`TaskBoardState` 只存一个 key），避免出现「选了智能清单但
/// activeListId 还留着旧值」的歧义。
class ChecklistSelection {
  ChecklistSelection._();

  static const String smartPrefix = 'smart:';
  static const String listPrefix = 'list:';

  /// 出厂默认落点「近三日」（锁定项，保证任何时候都有有效选择）。
  static String get defaultKey => '$smartPrefix${SmartLists.next3d}';

  static String smart(String id) => '$smartPrefix$id';
  static String list(int id) => '$listPrefix$id';

  static bool isSmart(String key) => key.startsWith(smartPrefix);

  /// 智能清单 id（非智能返回 null）。
  static String? smartIdOf(String key) =>
      isSmart(key) ? key.substring(smartPrefix.length) : null;

  /// 真实清单 id（非真实清单返回 null）。
  static int? listIdOf(String key) {
    if (!key.startsWith(listPrefix)) return null;
    return int.tryParse(key.substring(listPrefix.length));
  }
}

/// 清单纸面目录。宿主负责整页手势，本组件只负责行内动作和读写反馈。
class ChecklistDrawerPanel extends ConsumerStatefulWidget {
  const ChecklistDrawerPanel({
    super.key,
    required this.selectedKey,
    required this.onSelect,
    required this.smartLists,
    required this.smartCounts,
    required this.listCounts,
    required this.lists,
    required this.groups,
    required this.activeListId,
    required this.onCreateList,
    required this.onDeleteList,
    required this.onReorderLists,
    this.onClose,
    this.canSelect,
    this.onManageSmartLists,
    this.onDragDelta,
    this.loadingLists = false,
    this.listsUnavailable = false,
  });

  final String selectedKey;
  final ValueChanged<String> onSelect;
  final List<SmartListDef> smartLists;
  final Map<String, int> smartCounts;
  final Map<int, int> listCounts;
  final List<TaskList> lists;
  final List<TaskListGroup> groups;
  final int? activeListId;
  final Future<void> Function(String name) onCreateList;
  final Future<void> Function(int listId) onDeleteList;
  final Future<void> Function(List<int> orderedIds) onReorderLists;
  final VoidCallback? onClose;
  final bool Function()? canSelect;
  final VoidCallback? onManageSmartLists;
  final ValueChanged<double?>? onDragDelta;
  final bool loadingLists;
  final bool listsUnavailable;

  @override
  ConsumerState<ChecklistDrawerPanel> createState() =>
      _ChecklistDrawerPanelState();
}

class _ChecklistDrawerPanelState extends ConsumerState<ChecklistDrawerPanel> {
  final _scroll = ScrollController();
  final _viewport = GlobalKey();
  final _rowAnchors = <int, GlobalKey>{};
  final _createController = TextEditingController();
  final _createFocus = FocusNode();
  bool _creating = false;
  bool _busyWriting = false;
  bool _busyDefault = false;
  List<int>? _dragOrder;
  ({int id, double top})? _pendingAnchor;

  List<int> get _ids => <int>[for (final list in widget.lists) list.id];

  @override
  void didUpdateWidget(ChecklistDrawerPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    final ids = _ids.toSet();
    final anchor = _pendingAnchor;
    _rowAnchors.removeWhere((id, _) => !ids.contains(id));
    if (anchor != null &&
        !listEquals(oldWidget.lists.map((list) => list.id).toList(), _ids)) {
      _pendingAnchor = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_scroll.hasClients) return;
        final row = _rowAnchors[anchor.id]?.currentContext?.findRenderObject();
        if (row is! RenderBox || !row.attached || !row.hasSize) return;
        final dy = row.localToGlobal(Offset.zero).dy - anchor.top;
        if (dy.abs() <= .5) return;
        final position = _scroll.position;
        _scroll.jumpTo(
          (position.pixels + dy).clamp(
            position.minScrollExtent,
            position.maxScrollExtent,
          ),
        );
      });
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    _createController.dispose();
    _createFocus.dispose();
    super.dispose();
  }

  void _captureAnchor({required int except}) {
    final view = _viewport.currentContext?.findRenderObject();
    if (view is! RenderBox || !view.hasSize || !view.attached) return;
    final minY = view.localToGlobal(Offset.zero).dy;
    final maxY = minY + view.size.height;
    for (final id in _ids) {
      if (id == except) continue;
      final box = _rowAnchors[id]?.currentContext?.findRenderObject();
      if (box is! RenderBox || !box.hasSize || !box.attached) continue;
      final top = box.localToGlobal(Offset.zero).dy;
      if (top + box.size.height > minY && top < maxY) {
        _pendingAnchor = (id: id, top: top);
        break;
      }
    }
  }

  void _select(String key) {
    // Closing is synchronous in the host even if the animation takes longer.
    // Reopening mid-animation also re-enables a new selection immediately.
    if (widget.canSelect?.call() == false) return;
    widget.onSelect(key);
  }

  void _startCreate() {
    setState(() => _creating = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _creating) _createFocus.requestFocus();
    });
  }

  void _endCreate() {
    _createFocus.unfocus();
    _createController.clear();
    setState(() => _creating = false);
  }

  Future<void> _setDefault(String key) async {
    if (_busyDefault) return;
    setState(() => _busyDefault = true);
    try {
      final ok = await ref
          .read(checklistDefaultProvider.notifier)
          .setDefault(key, selection: widget.selectedKey);
      if (mounted && !ok) _problem('没能保存默认清单，请重试');
    } finally {
      if (mounted) setState(() => _busyDefault = false);
    }
  }

  void _problem(String message) =>
      AppToast.show(context, message: message, type: ToastType.warning);

  Future<void> _submitCreate() async {
    final name = _createController.text.trim();
    if (name.isEmpty || _busyWriting) return;
    setState(() => _busyWriting = true);
    try {
      await widget.onCreateList(name);
      if (mounted) _endCreate();
    } catch (_) {
      if (mounted) _problem('没有新建清单，你输入的名称还在。请重试。');
    } finally {
      if (mounted) setState(() => _busyWriting = false);
    }
  }

  Future<void> _move(List<int> source, int oldIndex, int newIndex) async {
    if (_busyWriting || oldIndex == newIndex) return;
    if (!listEquals(source, _ids) ||
        oldIndex < 0 ||
        oldIndex >= source.length ||
        newIndex < 0 ||
        newIndex >= source.length) {
      _problem('清单已经变化，请重新排序');
      return;
    }
    final updated = source.toList();
    final moved = updated.removeAt(oldIndex);
    updated.insert(newIndex, moved);
    _captureAnchor(except: moved);
    setState(() => _busyWriting = true);
    try {
      await widget.onReorderLists(updated);
    } catch (_) {
      _pendingAnchor = null;
      if (mounted) _problem('没有保存这次排序，请重试');
    } finally {
      if (mounted) setState(() => _busyWriting = false);
    }
  }

  Future<bool> _confirmDeleteList(TaskList list) async {
    if (_busyWriting) return false;
    setState(() => _busyWriting = true);
    try {
      final ok = await AppConfirmDialog.show(
        context,
        title: '删除清单',
        content:
            '删除「${list.name}」会一并删除它的分组，但任务会保留。'
            '未完成的任务可以在「收集箱」查看。',
        confirmLabel: '删除',
        destructive: true,
        irreversible: true,
      );
      if (ok == true && mounted) {
        _captureAnchor(except: list.id);
        await widget.onDeleteList(list.id);
      }
    } catch (_) {
      _pendingAnchor = null;
      if (mounted) _problem('没有删除清单，原位置不变。请重试。');
    } finally {
      if (mounted) setState(() => _busyWriting = false);
    }
    return false; // 只依赖持久化流，绝不提前把清单从视图移走。
  }

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final radius = context.shape.overlay;
    final configured = ref.watch(checklistDefaultProvider);
    final remember = configured == kChecklistRememberLast;
    final canSetDefault =
        widget.smartLists.any(
          (def) => ChecklistSelection.smart(def.id) == widget.selectedKey,
        ) ||
        widget.lists.any(
          (list) => ChecklistSelection.list(list.id) == widget.selectedKey,
        );

    return ClipSmoothRect(
      borderRadius: BorderRadius.only(
        topRight: Radius.circular(radius),
        bottomRight: Radius.circular(radius),
      ),
      child: Semantics(
        label: '清单导航',
        explicitChildNodes: true,
        child: Material(
          key: const ValueKey(LegacyTaskKeys.taskDrawerPanel),
          color: tokens.drawerSurface,
          child: SafeArea(
            right: false,
            child: LayoutBuilder(
              builder: (context, bounds) {
                final em = MediaQuery.textScalerOf(context)
                    .scale(PartnerTypography.uiSmall);
                final shortHeight =
                    bounds.maxHeight <
                    PartnerTheme.sizeTouchTarget *
                        6 *
                        em /
                        PartnerTypography.uiSmall;
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    if (!shortHeight) _header(),
                    Expanded(
                      child: CustomScrollView(
                        key: _viewport,
                        controller: _scroll,
                        slivers: <Widget>[
                          if (shortHeight) SliverToBoxAdapter(child: _header()),
                          if (widget.smartLists.isNotEmpty) ...<Widget>[
                            SliverToBoxAdapter(
                              child: _section(
                                '快捷视图',
                                action: widget.onManageSmartLists == null
                                    ? null
                                    : AppTopBarButton(
                                        key: const ValueKey(
                                          LegacyTaskKeys.taskListManage,
                                        ),
                                        icon: AppIcons.sliders,
                                        tooltip: '管理快捷视图',
                                        onPressed: widget.onManageSmartLists,
                                      ),
                              ),
                            ),
                            SliverList.list(
                              children: <Widget>[
                                for (final def in widget.smartLists)
                                  _smartRow(def),
                              ],
                            ),
                            SliverToBoxAdapter(child: _rule()),
                          ],
                          SliverToBoxAdapter(
                            child: _section(
                              '我的清单',
                              action: AppTopBarButton(
                                key: const ValueKey(
                                  LegacyTaskKeys.taskListCreate,
                                ),
                                icon: AppIcons.add,
                                tooltip: '添加清单',
                                onPressed: _creating || _busyWriting
                                    ? null
                                    : _startCreate,
                              ),
                            ),
                          ),
                          if (widget.lists.isNotEmpty)
                            _listRows()
                          else
                            SliverToBoxAdapter(
                              child: _subtext(
                                widget.loadingLists
                                    ? '正在读取清单'
                                    : widget.listsUnavailable
                                    ? '暂时读不到清单，请稍后再试'
                                    : '还没有自己的清单。点「＋」新建。',
                              ),
                            ),
                          const SliverToBoxAdapter(
                            child: SizedBox(height: AppSpacing.md),
                          ),
                          if (shortHeight && !_creating)
                            SliverToBoxAdapter(
                              child: _preferences(
                                canSetDefault,
                                remember,
                                configured,
                              ),
                            ),
                        ],
                      ),
                    ),
                    if (_creating)
                      _createField(compact: shortHeight)
                    else if (!shortHeight)
                      _preferences(canSetDefault, remember, configured),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _header() => Padding(
    padding: const EdgeInsets.fromLTRB(
      AppSpacing.pageMargin,
      AppSpacing.sm,
      AppSpacing.md,
      AppSpacing.xs,
    ),
    child: Row(
      children: <Widget>[
        Expanded(
          child: Semantics(
            header: true,
            child: Text(
              '清单',
              style: PartnerTypography.cardTitle(
                context.tokenColors,
                size: PartnerTypography.titleLarge,
              ),
            ),
          ),
        ),
        if (widget.onClose != null)
          AppTopBarButton(
            icon: AppIcons.close,
            tooltip: '关闭清单导航',
            onPressed: widget.onClose,
          ),
      ],
    ),
  );

  Widget _section(String title, {Widget? action}) => Padding(
    padding: const EdgeInsets.symmetric(
      horizontal: AppSpacing.pageMargin,
      vertical: AppSpacing.xs,
    ),
    child: Row(
      children: <Widget>[
        Expanded(
          child: Semantics(
            header: true,
            child: Text(
              title,
              style: PartnerTypography.sectionTitleOf(
                context.tokenColors,
                size: PartnerTypography.bodySmall,
                color: context.tokenColors.textSecondary,
              ),
            ),
          ),
        ),
        ?action,
      ],
    ),
  );

  Widget _rule() => Padding(
    padding: const EdgeInsets.symmetric(
      horizontal: AppSpacing.pageMargin,
      vertical: AppSpacing.sm,
    ),
    child: Divider(
      color: context.tokenColors.dividerSubtle,
      height: AppSpacing.dividerWidth,
      thickness: AppSpacing.dividerWidth,
    ),
  );

  Widget _subtext(String text, {int? maxLines}) => Padding(
    padding: const EdgeInsets.symmetric(
      horizontal: AppSpacing.pageMargin,
      vertical: AppSpacing.sm,
    ),
    child: Text(
      text,
      maxLines: maxLines,
      overflow: maxLines == null ? null : TextOverflow.ellipsis,
      style: PartnerTypography.monoNum(
        context.tokenColors.textSecondary,
        size: PartnerTypography.uiSmall,
      ),
    ),
  );

  Widget _preferences(bool canSetCurrent, bool remember, String configured) {
    final fixed =
        !remember && configured == widget.selectedKey && canSetCurrent;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        _rule(),
        if (!remember && !fixed)
          Tooltip(
            message: '默认：${_configuredName(configured)}',
            excludeFromSemantics: true,
            child: _subtext('默认：${_configuredName(configured)}', maxLines: 2),
          ),
        _preference(
          key: const ValueKey('checklist_set_default_button'),
          label: fixed ? '当前清单为默认' : '将当前清单设为默认',
          icon: AppIcons.list,
          selected: fixed,
          onTap: !canSetCurrent || _busyDefault || fixed
              ? null
              : () => unawaited(_setDefault(widget.selectedKey)),
        ),
        _preference(
          key: const ValueKey('checklist_remember_last_button'),
          label: '记住上次停留',
          icon: AppIcons.clock,
          selected: remember,
          onTap: _busyDefault
              ? null
              : () => unawaited(
                  _setDefault(
                    remember
                        ? ChecklistSelection.defaultKey
                        : kChecklistRememberLast,
                  ),
                ),
        ),
      ],
    );
  }

  String _configuredName(String key) {
    for (final def in widget.smartLists) {
      if (ChecklistSelection.smart(def.id) == key) return def.label;
    }
    for (final list in widget.lists) {
      if (ChecklistSelection.list(list.id) == key) return list.name;
    }
    return widget.loadingLists || widget.listsUnavailable ? '待读取' : '近三日';
  }

  Widget _preference({
    required Key key,
    required String label,
    required IconData icon,
    required bool selected,
    required VoidCallback? onTap,
  }) => _row(
    key: key,
    label: label,
    icon: icon,
    iconColor: context.tokenColors.textSecondary,
    selected: selected,
    onTap: onTap,
  );

  static IconData _smartIcon(String id) => switch (id) {
    SmartLists.next3d || SmartLists.week => AppIcons.calendarDays,
    SmartLists.today => AppIcons.calendar,
    SmartLists.tomorrow => AppIcons.sunrise,
    SmartLists.allOpen => AppIcons.listTree,
    SmartLists.last7d || SmartLists.last30d => AppIcons.clock,
    SmartLists.inbox => AppIcons.inbox,
    _ => AppIcons.list,
  };

  Widget _smartRow(SmartListDef def) {
    final key = ChecklistSelection.smart(def.id);
    return _row(
      key: ValueKey('${LegacyTaskKeys.smartListPrefix}${def.id}'),
      iconKey: ValueKey('${LegacyTaskKeys.taskListRowIconPrefix}${def.id}'),
      icon: _smartIcon(def.id),
      iconColor: SemanticColors.categoryColorForKey(
        def.id,
        Theme.of(context).brightness == Brightness.dark,
      ),
      label: def.label,
      count: widget.smartCounts[def.id],
      countMeaning: '命中任务',
      selected: widget.selectedKey == key,
      onTap: () => _select(key),
    );
  }

  Widget _listRows() {
    final ids = _ids;
    int? indexOf(Key key) {
      if (key is! ValueKey<String>) return null;
      final index = ids.indexWhere(
        (id) => key.value == '${LegacyTaskKeys.customListPrefix}$id',
      );
      return index < 0 ? null : index;
    }

    return SliverReorderableList(
      itemCount: ids.length,
      findChildIndexCallback: indexOf,
      onReorderStart: (_) => _dragOrder = _ids,
      onReorderItem: (oldIndex, newIndex) {
        final before = _dragOrder;
        _dragOrder = null;
        if (before != null) unawaited(_move(before, oldIndex, newIndex));
      },
      itemBuilder: (context, index) {
        final list = widget.lists[index];
        final key = ChecklistSelection.list(list.id);
        return ReorderableDelayedDragStartListener(
          key: ValueKey('${LegacyTaskKeys.customListPrefix}${list.id}'),
          enabled: !_busyWriting,
          index: index,
          child: Dismissible(
            key: ValueKey('dismiss_${list.id}'),
            direction: DismissDirection.endToStart,
            confirmDismiss: (_) => _confirmDeleteList(list),
            background: Container(
              alignment: AlignmentDirectional.centerEnd,
              padding: const EdgeInsetsDirectional.only(
                end: AppSpacing.pageMargin,
              ),
              color: Theme.of(context).colorScheme.error,
              child: Icon(
                AppIcons.delete,
                size: AppIconSize.sm,
                color: Theme.of(context).colorScheme.onError,
              ),
            ),
            child: KeyedSubtree(
              key: _rowAnchors.putIfAbsent(list.id, GlobalKey.new),
              child: _row(
                icon: AppIcons.list,
                iconColor:
                    _parseColor(list.color) ??
                    context.tokenColors.textSecondary,
                label: list.name,
                count: widget.listCounts[list.id],
                selected: widget.selectedKey == key,
                onTap: () => _select(key),
                actions: !_busyWriting
                    ? <CustomSemanticsAction, VoidCallback>{
                        if (index > 0)
                          const CustomSemanticsAction(label: '上移清单'): () =>
                              unawaited(_move(ids, index, index - 1)),
                        if (index < ids.length - 1)
                          const CustomSemanticsAction(label: '下移清单'): () =>
                              unawaited(_move(ids, index, index + 1)),
                        const CustomSemanticsAction(label: '删除清单'): () =>
                            unawaited(_confirmDeleteList(list)),
                      }
                    : null,
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _row({
    Key? key,
    Key? iconKey,
    required IconData icon,
    required Color iconColor,
    required String label,
    int? count,
    String countMeaning = '项任务',
    required bool selected,
    required VoidCallback? onTap,
    Map<CustomSemanticsAction, VoidCallback>? actions,
  }) {
    final tokens = context.tokenColors;
    final radius = BorderRadius.circular(context.shape.dialogInnerBlock);
    final hasCount = count != null && count > 0;
    final selectedSurface = selected
        ? SemanticColors.selectionSurface(context)
        : Colors.transparent;
    final background = Color.alphaBlend(
      selectedSurface,
      Color.alphaBlend(tokens.drawerSurface, tokens.surfaceBase),
    );
    final legibleIcon = _legibleIcon(iconColor, background);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
      child: Semantics(
        selected: selected,
        label: hasCount ? '$label，$count $countMeaning' : label,
        customSemanticsActions: actions,
        child: AppTapTarget(
          key: key,
          borderRadius: radius,
          onTap: onTap,
          child: ExcludeSemantics(
            child: Container(
              constraints: const BoxConstraints(
                minHeight: PartnerTheme.sizeTouchTarget,
              ),
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.sm,
                vertical: AppSpacing.xs,
              ),
              decoration: smoothDecoration(
                color: selectedSurface,
                borderRadius: radius,
              ),
              child: Row(
                children: <Widget>[
                  Icon(
                    icon,
                    key: iconKey,
                    size: AppIconSize.sm,
                    color: legibleIcon,
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  Expanded(
                    child: Text(
                      label,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: tokens.textPrimary,
                        fontSize: PartnerTypography.bodyMedium,
                        fontWeight: selected
                            ? FontWeight.w600
                            : FontWeight.w400,
                      ),
                    ),
                  ),
                  if (hasCount) ...<Widget>[
                    const SizedBox(width: AppSpacing.xs),
                    Text(
                      count > 9999 ? '9999+' : '$count',
                      style: PartnerTypography.monoNum(
                        tokens.textSecondary,
                        size: PartnerTypography.uiSmall,
                      ),
                    ),
                  ],
                  const SizedBox(width: AppSpacing.xs),
                  SizedBox(
                    width: AppIconSize.sm,
                    child: selected
                        ? Icon(
                            AppIcons.check,
                            size: AppIconSize.sm,
                            color: tokens.textSecondary,
                          )
                        : null,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _createField({required bool compact}) {
    final input = AppInput(
      key: const ValueKey(LegacyTaskKeys.taskListCreateField),
      controller: _createController,
      focusNode: _createFocus,
      enabled: !_busyWriting,
      hint: '清单名称',
      onSubmitted: (_) => unawaited(_submitCreate()),
      suffixIcon: IconButton(
        tooltip: '保存新清单',
        icon: const Icon(AppIcons.check, size: AppIconSize.sm),
        onPressed: _busyWriting ? null : () => unawaited(_submitCreate()),
      ),
    );
    final cancel = AppTopBarButton(
      icon: AppIcons.close,
      tooltip: '取消新建',
      onPressed: _busyWriting ? null : _endCreate,
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.md,
        AppSpacing.xs,
        AppSpacing.md,
        AppSpacing.sm,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (!compact)
            Semantics(
              header: true,
              child: Text(
                '新建清单',
                style: PartnerTypography.sectionTitleOf(
                  context.tokenColors,
                  size: PartnerTypography.uiSmall,
                  color: context.tokenColors.textSecondary,
                ),
              ),
            ),
          if (!compact) const SizedBox(height: AppSpacing.xs),
          Row(
            children: <Widget>[
              Expanded(child: input),
              const SizedBox(width: AppSpacing.xs),
              cancel,
            ],
          ),
        ],
      ),
    );
  }

  Color _legibleIcon(Color hue, Color background) {
    const iconContrast = 3.0;
    if (Oklch.contrastRatio(hue, background) >= iconContrast) return hue;
    final variant = Oklch.clampToContrast(
      base: Oklch.fromColor(hue),
      background: background,
      minRatio: iconContrast,
    );
    if (variant != null) {
      final color = Oklch.toColor(variant);
      if (Oklch.contrastRatio(color, background) >= iconContrast) return color;
    }
    final tokens = context.tokenColors;
    return Oklch.contrastRatio(tokens.textSecondary, background) >= iconContrast
        ? tokens.textSecondary
        : tokens.textPrimary;
  }

  static Color? _parseColor(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    final hex = raw.replaceFirst('#', '');
    if (hex.length != 6 && hex.length != 8) return null;
    final value = int.tryParse(hex, radix: 16);
    if (value == null || value < 0) return null;
    return Color(hex.length == 6 ? value | 0xFF000000 : value);
  }
}
