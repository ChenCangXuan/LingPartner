import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../devtest/legacy_task_keys.dart';
import '../../../../core/extensions/context_extension.dart';
import '../../../../core/providers/repository_providers.dart';
import '../../../../core/partner/companion_profile.dart';
import '../../../../core/theme/app_icon_size.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/smooth_corner.dart';
import '../../../../data/database/task_database.dart';
import '../../../../data/repositories/tasks_repository_adapter.dart'
    show TasksRepository;
import './checklist_providers.dart';
import '../../../../widgets/common/app_bottom_sheet.dart';
import '../../../../widgets/common/app_center_dialog.dart';
import '../../../../widgets/common/app_dialog_actions.dart';
import '../../../../widgets/common/app_input.dart';
import '../../../../widgets/common/app_sheet_content.dart';
import '../../../../widgets/common/app_confirm_dialog.dart';
import '../../../../widgets/common/app_tap_target.dart';
import '../../../../widgets/common/app_toast.dart';
import '../../../../widgets/common/floating_surface.dart';
import '../../../../widgets/common/primary_page_scaffold.dart';
import '../../../../compat/symnex_names.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

part 'task_move_target_body.dart';

/// 清单视图的组织操作面板：「移动到」两级选择、分组长按浮卡、管理分组页。
///
/// 分组一律用 `AppIcons.layers`（叠层）图标，**禁止文件夹图标**——
/// 与清单行的 `alignJustify`（三横线）、收集箱的 `inbox` 构成同一套
/// 语义符号（参考图 308 的两级结构）。
class TaskOrganizationSheets {
  TaskOrganizationSheets._();

  // ------------------------------------------------------------------
  // 任务五：「移动到」面板（清单 → 分组两级）
  // ------------------------------------------------------------------

  /// 「移动到」面板：清单 → 分组两级选择。
  ///
  /// [currentListId]/[currentGroupId] 用于显示当前归属的两级勾选。
  /// 返回 `(listId: null, groupId: null)` 表示收集箱；
  /// 返回 `(listId: X, groupId: null)` 表示清单（或清单的未分组）；
  /// 返回 `(listId: X, groupId: Y)` 表示清单 X 的分组 Y。返回 null 表示取消。
  /// [listsOnly] = true 时只列清单、不展开分组（分组长按「移动到」用：
  /// 分组不能进分组）。
  static Future<({int? listId, int? groupId})?> showMoveTarget(
    BuildContext context, {
    required WidgetRef ref,
    int? currentListId,
    int? currentGroupId,
    bool listsOnly = false,
  }) {
    return AppBottomSheet.show<({int? listId, int? groupId})>(
      context,
      title: '移动到',
      child: _MoveTargetBody(
        owner: CompanionProfileStore.activePersonaKey,
        repo: ref.read(taskListsRepositoryProvider),
        currentListId: currentListId,
        currentGroupId: currentGroupId,
        listsOnly: listsOnly,
      ),
    );
  }

  /// 把多个任务移到目标清单/分组（一次事务写 listId + listGroupId）。
  ///
  /// 只接受根任务 id（调用方保证）：根任务用 `setTaskList`（会连带子树
  /// listId），然后对每个根任务 `setTaskListGroup(groupId)`。
  /// 不新增仓储方法：已有 setTaskList/setTaskListGroup 足够。
  static Future<void> applyMove(
    WidgetRef ref, {
    required List<int> taskIds,
    required int? listId,
    required int? groupId,
  }) async {
    final tasksRepo = ref.read(tasksRepositoryProvider);
    for (final id in taskIds) {
      await tasksRepo.setTaskList(id, listId);
      await tasksRepo.setTaskListGroup(id, groupId);
    }
  }

  // ------------------------------------------------------------------
  // 任务六：分组长按浮卡 + 管理分组页
  // ------------------------------------------------------------------

  /// 分组长按浮卡：编辑名称 / 左插 / 右插 / 移动到 / 管理分组 / 删除。
  static Future<void> showGroupActions(
    BuildContext context, {
    required WidgetRef ref,
    required TaskListGroup group,
    required int listId,
    required List<TaskListGroup> siblings,
    required Rect anchor,
  }) async {
    await _showGroupActionMenu(
      context,
      anchor: anchor,
      items: [
        _MenuAction(
          key: const ValueKey('${LegacyTaskKeys.taskGroupActionPrefix}rename'),
          icon: AppIcons.edit,
          label: '编辑分组名称',
          onTap: () => _renameGroup(context, ref, group),
        ),
        _MenuAction(
          key: const ValueKey(
            '${LegacyTaskKeys.taskGroupActionPrefix}insert_left',
          ),
          icon: AppIcons.alignStart,
          label: '在左侧添加分组',
          onTap: () =>
              _insertGroup(context, ref, listId, siblings, group, before: true),
        ),
        _MenuAction(
          key: const ValueKey(
            '${LegacyTaskKeys.taskGroupActionPrefix}insert_right',
          ),
          icon: AppIcons.alignEnd,
          label: '在右侧添加分组',
          onTap: () => _insertGroup(
            context,
            ref,
            listId,
            siblings,
            group,
            before: false,
          ),
        ),
        _MenuAction(
          key: const ValueKey('${LegacyTaskKeys.taskGroupActionPrefix}move'),
          icon: AppIcons.cornerUpRight,
          label: '移动到',
          onTap: () => _moveGroupToOtherList(context, ref, group),
        ),
        _MenuAction(
          key: const ValueKey('${LegacyTaskKeys.taskGroupActionPrefix}manage'),
          icon: AppIcons.layers,
          label: '管理分组',
          onTap: () => _openManageGroups(context, ref, listId),
        ),
        _MenuAction(
          key: const ValueKey('${LegacyTaskKeys.taskGroupActionPrefix}delete'),
          icon: AppIcons.delete,
          label: '删除',
          destructive: true,
          onTap: () => _deleteGroup(context, ref, group),
        ),
      ],
    );
  }

  /// 管理分组页（整页）：拖拽排序 + 末尾「添加分组」。
  static Future<void> showManageGroups(
    BuildContext context, {
    required WidgetRef ref,
    required int listId,
    required String listName,
  }) {
    return Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => _ManageGroupsPage(listId: listId, listName: listName),
      ),
    );
  }

  // ---- 浮卡各项的实现 ----

  static Future<void> createGroup(
    BuildContext context,
    WidgetRef ref,
    int listId,
  ) => _showNameSheet(
    context,
    title: '新建分组',
    onSave: (name) async {
      return await ref
              .read(taskListsRepositoryProvider)
              .createGroup(listId, name) !=
          null;
    },
  );

  static Future<void> _renameGroup(
    BuildContext context,
    WidgetRef ref,
    TaskListGroup group,
  ) => _showNameSheet(
    context,
    title: '编辑分组名称',
    initial: group.name,
    onSave: (name) async {
      return name == group.name ||
          await ref
              .read(taskListsRepositoryProvider)
              .renameGroup(group.id, name);
    },
  );

  static Future<void> _insertGroup(
    BuildContext context,
    WidgetRef ref,
    int listId,
    List<TaskListGroup> siblings,
    TaskListGroup group, {
    required bool before,
  }) => _showNameSheet(
    context,
    title: before ? '在左侧添加分组' : '在右侧添加分组',
    onSave: (name) async {
      final index = siblings.indexWhere((g) => g.id == group.id);
      final at = (index < 0 ? siblings.length : index) + (before ? 0 : 1);
      return await ref
              .read(taskListsRepositoryProvider)
              .insertGroupAt(listId, name, at) !=
          null;
    },
  );

  static Future<void> _moveGroupToOtherList(
    BuildContext context,
    WidgetRef ref,
    TaskListGroup group,
  ) async {
    // 分组不能进分组：只列清单，不展开分组。
    final picked = await showMoveTarget(
      context,
      ref: ref,
      currentListId: group.listId,
      currentGroupId: null,
      listsOnly: true,
    );
    if (picked == null) return;
    final targetListId = picked.listId;
    if (targetListId == null) return;
    if (targetListId == group.listId) return; // 目标与源相同，无操作
    await ref
        .read(taskListsRepositoryProvider)
        .moveGroup(group.id, targetListId);
  }

  static Future<void> _openManageGroups(
    BuildContext context,
    WidgetRef ref,
    int listId,
  ) async {
    final lists = ref.read(taskListsProvider).value ?? const <TaskList>[];
    String listName = '分组';
    for (final l in lists) {
      if (l.id == listId) {
        listName = l.name;
        break;
      }
    }
    await showManageGroups(
      context,
      ref: ref,
      listId: listId,
      listName: listName,
    );
  }

  static Future<void> _deleteGroup(
    BuildContext context,
    WidgetRef ref,
    TaskListGroup group,
  ) async {
    final ok = await AppConfirmDialog.show(
      context,
      title: '删除分组',
      content: '确定删除分组「${group.name}」吗？组内任务不会被删除，会移到未分组。',
      confirmLabel: '删除',
      destructive: true,
      irreversible: true,
    );
    if (ok == true) {
      await ref.read(taskListsRepositoryProvider).deleteGroup(group.id);
    }
  }

  static Future<void> _showNameSheet(
    BuildContext context, {
    required String title,
    String initial = '',
    required Future<bool> Function(String) onSave,
  }) => AppCenterDialog.showBuilder<void>(
    context,
    builder: (_) =>
        _GroupNameSheet(title: title, initial: initial, onSave: onSave),
  );
}

class _GroupNameSheet extends StatefulWidget {
  const _GroupNameSheet({
    required this.title,
    required this.initial,
    required this.onSave,
  });

  final String title;
  final String initial;
  final Future<bool> Function(String) onSave;

  @override
  State<_GroupNameSheet> createState() => _GroupNameSheetState();
}

class _GroupNameSheetState extends State<_GroupNameSheet> {
  late final _name = TextEditingController(text: widget.initial);
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final name = _name.text.trim();
    if (_saving || name.isEmpty) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    var saved = false;
    var failure = '分组名称未保存，请重试';
    try {
      saved = await widget.onSave(name);
    } on Object {
      // 插入可能已建好分组但未完成排序，不自动重试写入。
      failure = '未能确认保存结果，请先检查清单';
    }
    if (!mounted) return;
    if (!saved) {
      setState(() {
        _saving = false;
        _error = failure;
      });
      return;
    }
    final route = ModalRoute.of(context);
    if (route?.isCurrent == true) {
      Navigator.pop(context);
    } else if (route != null && route.isActive) {
      route.navigator!.removeRoute(route);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope<void>(
    canPop: !_saving,
    child: AppCenterDialog(
      title: widget.title,
      enableDrag: !_saving,
      showClose: !_saving,
      actions: AppDialogActions(
        confirmLabel: '保存',
        confirmLoading: _saving,
        onConfirm: _saving || _name.text.trim().isEmpty ? null : _submit,
        onCancel: () => Navigator.pop(context),
        cancelEnabled: !_saving,
      ),
      child: AppInput(
        key: const ValueKey(LegacyTaskKeys.taskGroupCreateField),
        controller: _name,
        autofocus: true,
        enabled: !_saving,
        textInputAction: TextInputAction.done,
        onSubmitted: (_) => _submit(),
        onChanged: (_) => setState(() => _error = null),
        hint: '分组名称',
        errorText: _error,
      ),
    ),
  );
}

/// 浮卡动作项（内部模型：带稳定 key 供自动化定位）。
class _MenuAction {
  final Key key;
  final IconData icon;
  final String label;
  final Future<void> Function() onTap;
  final bool destructive;

  const _MenuAction({
    required this.key,
    required this.icon,
    required this.label,
    required this.onTap,
    this.destructive = false,
  });
}

/// 分组长按使用稳定的动作键，短屏按可用区域滚动。
Future<void> _showGroupActionMenu(
  BuildContext context, {
  required Rect anchor,
  required List<_MenuAction> items,
}) {
  final ordered = [
    ...items.where((item) => !item.destructive),
    ...items.where((item) => item.destructive),
  ];
  return showGeneralDialog<void>(
    context: context,
    useRootNavigator: false,
    barrierDismissible: true,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: Colors.transparent,
    transitionDuration: const Duration(milliseconds: 160),
    pageBuilder: (dialogContext, animation, secondaryAnimation) {
      final media = MediaQuery.of(dialogContext);
      final safe = EdgeInsets.fromLTRB(
        media.padding.left + AppSpacing.sm,
        media.padding.top + AppSpacing.sm,
        media.padding.right + AppSpacing.sm,
        media.padding.bottom + media.viewInsets.bottom + AppSpacing.sm,
      );
      return Padding(
        padding: safe,
        child: CustomSingleChildLayout(
          delegate: _GroupMenuLayout(anchor.shift(-safe.topLeft)),
          child: IntrinsicWidth(
            child: FloatingSurface(
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final item in ordered) ...[
                      if (item.destructive)
                        const SizedBox(height: AppSpacing.sm),
                      AppSheetRow(
                        key: item.key,
                        icon: item.icon,
                        title: Text(item.label),
                        onTap: () {
                          if (!context.mounted ||
                              ModalRoute.isCurrentOf(dialogContext) != true) {
                            return;
                          }
                          Navigator.of(dialogContext).pop();
                          item.onTap();
                        },
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}

class _GroupMenuLayout extends SingleChildLayoutDelegate {
  const _GroupMenuLayout(this.anchor);
  final Rect anchor;

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final below = anchor.bottom + AppSpacing.xs;
    final maxTop = size.height - childSize.height;
    final top = below <= maxTop
        ? below
        : anchor.top - AppSpacing.xs - childSize.height;
    return Offset(
      (anchor.right - childSize.width).clamp(0.0, size.width - childSize.width),
      top.clamp(0.0, maxTop),
    );
  }

  @override
  bool shouldRelayout(_GroupMenuLayout oldDelegate) =>
      anchor != oldDelegate.anchor;
}

/// ------------------------------------------------------------------
/// 管理分组页（整页）：未分组（固定首行）+ 可拖拽分组 + 末尾添加。
/// ------------------------------------------------------------------
class _ManageGroupsPage extends ConsumerStatefulWidget {
  final int listId;
  final String listName;

  const _ManageGroupsPage({required this.listId, required this.listName});

  @override
  ConsumerState<_ManageGroupsPage> createState() => _ManageGroupsPageState();
}

class _ManageGroupsPageState extends ConsumerState<_ManageGroupsPage> {
  bool _creating = false;
  final _createController = TextEditingController();
  final _createFocus = FocusNode();

  @override
  void dispose() {
    _createController.dispose();
    _createFocus.dispose();
    super.dispose();
  }

  List<TaskListGroup> _sortedGroups(List<TaskListGroup> all) {
    final groups = all.where((g) => g.listId == widget.listId).toList()
      ..sort((a, b) => a.sortOrder.compareTo(b.sortOrder));
    return groups;
  }

  Future<void> _submitCreate() async {
    final name = _createController.text.trim();
    if (name.isEmpty) {
      setState(() => _creating = false);
      return;
    }
    final groups = _sortedGroups(
      ref.read(allTaskListGroupsProvider).value ?? const <TaskListGroup>[],
    );
    await ref
        .read(taskListsRepositoryProvider)
        .insertGroupAt(widget.listId, name, groups.length);
    if (!mounted) return;
    _createController.clear();
    setState(() => _creating = false);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final shape = context.shape;
    final tokens = theme.extension<SymNexTokenColors>()!;
    final allGroups =
        ref.watch(allTaskListGroupsProvider).value ?? const <TaskListGroup>[];
    final groups = _sortedGroups(allGroups);

    return PrimaryPageScaffold(
      showBack: true,
      title: widget.listName,
      // 内容型页面：左右页边距交给骨架，body 只留纵向节奏（契约 08 §8.12）。
      contentPadding: PageInset.pageMargin,
      body: ListView(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.pageMargin),
        children: [
          Text(
            '你可以创建不同的分组来管理任务。分组只出现在清单视图顶部的分组条里。',
            style: theme.textTheme.bodySmall?.copyWith(
              fontSize: SymNexTypography.uiSmall,
              color: tokens.textTertiary,
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          Container(
            decoration: smoothDecoration(
              color: tokens.surfaceCard,
              borderRadius: BorderRadius.circular(shape.radiusXl),
            ),
            clipBehavior: Clip.antiAlias,
            child: Column(
              children: [
                // 首行「未分组」：无握把、不可拖。
                SizedBox(
                  height: 44,
                  child: Row(
                    children: [
                      const SizedBox(width: AppSpacing.lg),
                      Icon(
                        AppIcons.layers,
                        size: AppIconSize.sm,
                        color: tokens.textTertiary,
                      ),
                      const SizedBox(width: AppSpacing.md),
                      Expanded(
                        child: Text(
                          '未分组',
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: tokens.textTertiary,
                          ),
                        ),
                      ),
                      const SizedBox(width: AppSpacing.lg),
                    ],
                  ),
                ),
                Divider(height: 1, color: tokens.dividerSubtle),
                // 可拖拽分组区。
                ReorderableListView.builder(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  buildDefaultDragHandles: false,
                  itemCount: groups.length,
                  // `onReorderItem` 的 newIndex 已按移除后位置修正，不再手动减 1。
                  onReorderItem: (oldIndex, newIndex) async {
                    final ids = groups.map((g) => g.id).toList();
                    final moved = ids.removeAt(oldIndex);
                    ids.insert(newIndex, moved);
                    await ref
                        .read(taskListsRepositoryProvider)
                        .reorderGroups(widget.listId, ids);
                  },
                  itemBuilder: (context, i) {
                    final g = groups[i];
                    return ReorderableDelayedDragStartListener(
                      key: ValueKey(
                        '${LegacyTaskKeys.taskGroupManageRowPrefix}${g.id}',
                      ),
                      index: i,
                      child: Semantics(
                        button: true,
                        label: '分组 ${g.name}，第 ${i + 1} 项',
                        child: SizedBox(
                          height: 44,
                          child: Row(
                            children: [
                              const SizedBox(width: AppSpacing.lg),
                              Icon(
                                AppIcons.layers,
                                size: AppIconSize.sm,
                                color: tokens.textSecondary,
                              ),
                              const SizedBox(width: AppSpacing.md),
                              Expanded(
                                child: Text(
                                  g.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.bodyMedium,
                                ),
                              ),
                              // 握把：长按延迟拖拽的视觉载体。
                              Icon(
                                AppIcons.grip,
                                size: AppIconSize.sm,
                                color: tokens.textTertiary,
                              ),
                              const SizedBox(width: AppSpacing.lg),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
                Divider(height: 1, color: tokens.dividerSubtle),
                // 末行「添加分组」。
                if (_creating)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.lg,
                      vertical: AppSpacing.xs,
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: TextField(
                            key: const ValueKey(
                              LegacyTaskKeys.taskGroupCreateField,
                            ),
                            controller: _createController,
                            focusNode: _createFocus,
                            autofocus: true,
                            textInputAction: TextInputAction.done,
                            onSubmitted: (_) => _submitCreate(),
                            decoration: const InputDecoration(
                              hintText: '分组名称',
                              isDense: true,
                            ),
                          ),
                        ),
                        IconButton(
                          icon: const Icon(
                            AppIcons.check,
                            size: AppIconSize.sm,
                          ),
                          onPressed: _submitCreate,
                        ),
                      ],
                    ),
                  )
                else
                  AppTapTarget(
                    key: const ValueKey(
                      '${LegacyTaskKeys.taskGroupManageRowPrefix}add',
                    ),
                    borderRadius: BorderRadius.circular(shape.card),
                    onTap: () {
                      setState(() => _creating = true);
                      WidgetsBinding.instance.addPostFrameCallback((_) {
                        if (mounted) _createFocus.requestFocus();
                      });
                    },
                    child: Container(
                      height: 44,
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpacing.lg,
                      ),
                      child: Row(
                        children: [
                          Icon(
                            AppIcons.add,
                            size: AppIconSize.sm,
                            color: context.tokenColors.primaryText,
                          ),
                          const SizedBox(width: AppSpacing.md),
                          Text(
                            '添加分组',
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: context.tokenColors.primaryText,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
