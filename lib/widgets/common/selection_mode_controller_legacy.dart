/// 多选模式（旧形态，2026-11-10 迁入）。
///
/// ## 为什么与本工程 `selection_mode_controller.dart` 并存
///
/// 两个同名文件不是同一套东西：
///
/// | | 本工程（`selection_mode_controller.dart`） | 旧工程（本文件） |
/// |---|---|---|
/// | 类型 | `SelectionModeState<T>` 泛型 | 非泛型 `SelectionModeState` |
/// | 载体 | `SelectionModeController<T> extends ChangeNotifier` | `SelectionModeNotifier extends Notifier<…>` |
/// | 入口 | 构造注入 | `selectionModeProvider('task_board')` family |
///
/// 拷入的 task UI 层按旧形态写（`ref.watch(selectionModeProvider('task_board'))`），
/// 共 12 处。改造成泛型形态等于重写多选逻辑——那正是本轮要避免的事。
///
/// 所以这里**另建一份旧形态**，文件名带 `_legacy` 后缀避免与本工程那个撞名。
/// 两套的多选语义各自独立（本工程那套服务记录网格与老任务卡，本文件服务新搬入的
/// task 层），**不要互相调用**。
///
/// ## 删除条件
///
/// task 层与本工程旧组件合并成一套路多选时，删掉其中一套。
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';

/// 多选状态（旧形态）。
class SelectionModeState {
  const SelectionModeState({
    this.isSelectionMode = false,
    this.selectedIds = const <int>{},
  });

  /// 是否处于多选模式。
  final bool isSelectionMode;

  /// 已选中的 id 集合。
  final Set<int> selectedIds;

  /// 已选数量。
  int get count => selectedIds.length;

  /// 已选数量（旧工程叫 `selectedCount`，拷入 UI 用这个名字，逐字保留）。
  int get selectedCount => selectedIds.length;

  /// 某一项是否已选。
  bool isSelected(int id) => selectedIds.contains(id);

  /// 是否已全选（[all] 为空时视为未全选）。
  bool isAllSelected(Iterable<int> all) {
    final Set<int> set = all.toSet();
    return set.isNotEmpty && set.difference(selectedIds).isEmpty;
  }

  /// 是否有选中项。
  bool get hasSelection => selectedIds.isNotEmpty;

  SelectionModeState copyWith({
    bool? isSelectionMode,
    Set<int>? selectedIds,
  }) => SelectionModeState(
    isSelectionMode: isSelectionMode ?? this.isSelectionMode,
    selectedIds: selectedIds ?? this.selectedIds,
  );
}

/// 多选状态 notifier（旧形态）。
class SelectionModeNotifier extends Notifier<SelectionModeState> {
  @override
  SelectionModeState build() => const SelectionModeState();

  /// 进入多选模式（不带初始选中）。
  ///
  /// 这是拷入的 `calendar_app_bar.dart` 调用的方法名，逐字保留。
  void enterSelectionModeWithoutSelection() {
    state = state.copyWith(isSelectionMode: true, selectedIds: const <int>{});
  }

  /// 进入多选模式（旧工程有带参/不带参两种；拷入 UI 两个名字都在用）。
  ///
  /// [initial] 为空时等同 `enterSelectionModeWithoutSelection`。
  void enterSelectionMode([Iterable<int>? initial]) {
    state = SelectionModeState(
      isSelectionMode: true,
      selectedIds: initial?.toSet() ?? const <int>{},
    );
  }

  /// 切换一项的选中态（旧工程叫 `toggleSelection`）。
  void toggleSelection(int id) => toggle(id);

  /// 全选/取消全选之间切换（旧工程叫 `toggleSelectAll`）。
  void toggleSelectAll(Iterable<int> all) {
    setAll(all, selected: !state.isAllSelected(all));
  }

  /// 进入多选模式并选中一项。
  void enterSelectionModeWith(int id) {
    state = const SelectionModeState(isSelectionMode: true).copyWith(
      selectedIds: <int>{id},
    );
  }

  /// 退出多选模式。
  void exitSelectionMode() {
    state = const SelectionModeState();
  }

  /// 切换某一项的选中态。
  ///
  /// 取消**最后一项**时直接退出多选（旧工程 `toggleSelection` 同语义）：
  /// 空选中集仍留在多选模式只会让顶栏显示「已选 0 项」并继续占着底栏，
  /// 而「进多选但不带选中」已有 [enterSelectionModeWithoutSelection] 这个
  /// 明确入口，两种状态不需要在 toggle 里混起来。
  void toggle(int id) {
    final Set<int> next = <int>{...state.selectedIds};
    if (!next.remove(id)) {
      next.add(id);
      state = state.copyWith(isSelectionMode: true, selectedIds: next);
      return;
    }
    state = next.isEmpty
        ? const SelectionModeState()
        : state.copyWith(selectedIds: next);
  }

  /// 全选/全不选。
  void setAll(Iterable<int> ids, {required bool selected}) {
    state = state.copyWith(
      selectedIds: selected ? ids.toSet() : const <int>{},
    );
  }

  /// 只清空选中项、保留多选模式。
  void clearSelection() {
    state = state.copyWith(selectedIds: const <int>{});
  }
}

/// 多选状态 provider（按用途 key 区分，旧工程用 `'task_board'`）。
///
/// `NotifierProvider.family` 的构造器要收 family 参数（这里是那个 key 字符串），
/// 所以传闭包而不是 tear-off：`(_) => SelectionModeNotifier()`。
/// 用法 key 在 provider 内部**不参与状态计算**（每个 key 各自一份状态，
/// 这正是 family 的语义），所以参数名用 `_` 表示「刻意不用」。
final selectionModeProvider =
    NotifierProvider.family<SelectionModeNotifier, SelectionModeState, String>(
      (String _) => SelectionModeNotifier(),
    );
