part of 'task_board_page.dart';

extension _TaskDirectory on _TaskBoardPageState {
  List<DirectoryAction> _checklistLinks(WidgetRef reader) {
    final selected = reader.watch(activeChecklistProvider);
    final listsState = reader.watch(taskListsProvider);
    final lists = listsState.value ?? const <TaskList>[];
    final doneOnly =
        reader.watch(checklistOptionsProvider).status ==
        ChecklistStatus.completed;
    bool organized(String key) =>
        _boardMode == TaskBoardViewMode.checklist && selected == key;
    DirectoryAction scope(String id, {bool done = false}) => DirectoryAction(
      SmartLists.find(id)?.label ?? id,
      AppIcons.list,
      () => _selectScope(ChecklistSelection.smart(id), done: done),
      leading: TaskDirectoryIcon.forList(id),
      key: ValueKey('directory.list.${ChecklistSelection.smart(id)}'),
      group: '我的待办',
      selected: organized(ChecklistSelection.smart(id)) && doneOnly == done,
    );
    DirectoryAction listRow(TaskList list) {
      final key = ChecklistSelection.list(list.id);
      return DirectoryAction(
        list.name,
        AppIcons.folder,
        () => _selectScope(key),
        leading: const TaskDirectoryIcon(TaskDirectoryMark.folder),
        key: ValueKey('directory.list.$key'),
        group: '我的清单',
        selected: organized(key) && !doneOnly,
        trailing: DirectoryTool(
          key: ValueKey('directory.list.$key.more'),
          icon: AppIcons.more,
          tooltip: '管理${list.name}',
          onPressed: () => showTaskListDirectoryMenu(context, ref, list, lists),
        ),
        onLongPress: () => showTaskListDirectoryMenu(context, ref, list, lists),
      );
    }

    return [
      for (final list in reader.watch(visibleSmartListsProvider))
        if (list.id != SmartLists.inbox) scope(list.id),
      DirectoryAction(
        '已完成',
        AppIcons.navChecklist,
        () => _selectScope(
          ChecklistSelection.smart(SmartLists.allOpen),
          done: true,
        ),
        key: const ValueKey('directory.list.done'),
        group: '我的待办',
        selected: organized(selected) && doneOnly,
      ),
      if (reader
          .watch(visibleSmartListsProvider)
          .any((l) => l.id == SmartLists.inbox))
        scope(SmartLists.inbox),
      if (lists.isEmpty && !listsState.hasError)
        DirectoryAction(
          '新建清单',
          AppIcons.add,
          () => createTaskListFromDirectory(context, ref),
          group: '我的清单',
          key: const ValueKey('directory.list.create'),
          closeOnSelect: false,
        ),
      for (final list in lists) listRow(list),
      if (listsState.hasError)
        DirectoryAction(
          '重新读取清单',
          AppIcons.refresh,
          () => ref.invalidate(taskListsProvider),
          group: '我的清单',
        ),
    ];
  }

  void _selectScope(String key, {bool done = false}) {
    _setBoardMode(TaskBoardViewMode.checklist);
    ref.read(activeChecklistProvider.notifier).select(key);
    final options = ref.read(checklistOptionsProvider);
    final status = done ? ChecklistStatus.completed : ChecklistStatus.standard;
    if (options.status != status) {
      ref
          .read(checklistOptionsProvider.notifier)
          .apply(
            sort: options.sort,
            status: status,
            priority: options.priority,
          );
    }
    ref.read(selectionModeProvider('task_board').notifier).exitSelectionMode();
    ref.read(taskBoardViewModelProvider.notifier).selectBucket(null);
    _classicViewKey.currentState?.closeSearch();
  }
}
