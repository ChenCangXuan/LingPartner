/// 选择模式状态（契约 `12` §12.8；迁入的任务板/日历/资料库共用）。
///
/// ## 为什么手写而不是照搬 riverpod 版本
///
/// 旧工程的这个类用 `Notifier<SelectionModeState>` + `NotifierProvider.family`
/// 做状态容器。**本工程不引入 riverpod**（用户裁定 2026-11-03）。
///
/// 所以本文件用 `ChangeNotifier` 重写，**对外行为逐条对齐**：
/// - 七个状态方法（进入/无选中进入/退出/切换/全选切换）语义不变；
/// - `SelectionModeState` 的成员（`isSelectionMode`/`selectedIds`/
///   `copyWith`/`selectedCount`/`isSelected`/`isAllSelected`）签名不变；
/// - 「取消最后一个选中项时自动退出选择模式」这条隐式行为保留。
///
/// ## 2026-11-03 泛型化（一处必须记的改动）
///
/// 首版把 id 类型写死成 `int`——任务板的 id 确实是 `int`，所以那时没问题。
/// 但资料库的 id 是 **`String`**（记录域用稳定字符串 id：跨库引用与导出
/// 往返需要它，而 `int` 自增主键做不到）。
///
/// 两条路当时摆在面前：
/// 1. 把资料库 id 改成 `int` —— **动表**，且与笔记/记录域不一致；
/// 2. 把选择模式泛型化 —— **动这一个文件**，任务板 `SelectionModeController<int>`
///    照旧，资料库 `SelectionModeController<String>`。
///
/// 选 2。理由：id 的形状是**数据域的事实**，不该为了迁就一个界面组件的
/// 旧签名而改；而泛型化是组件的正常演进，改动面小且类型安全。
library;

import 'package:flutter/foundation.dart';

/// 选择模式的状态快照（`T` 是 id 类型：任务域 `int`、记录域 `String`）。
@immutable
class SelectionModeState<T> {
  /// 空集默认值的**正确写法**（一处踩过的坑，两次）。
  ///
  /// 坑一：首版写 `const <Never>{}`。`Never` 是所有类型的子类型，于是
  /// `const SelectionModeState()` 在泛型上下文里被推断成
  /// `SelectionModeState<Never>`，而 `Set<Never>` 装不进 `String`。
  /// 运行时抛 `String is not a subtype of type 'Never' of 'id'`，
  /// **编译期完全不报**——只在真机渲染时炸（本批实测抓到）。
  ///
  /// 坑二：改成 `const <T>{}` 也不行——Dart 明令「const 集合字面量不能用
  /// 类型参数作类型实参」（`invalid_type_argument_in_const_literal`）。
  ///
  /// 正解：**去掉 const 构造**，默认值写 `const <T>{}` 的等价形式——
  /// 用可空参数 + 构造体里 `?? <T>{}`。`<T>{}` 是非 const 字面量，
  /// 允许用类型参数，且每次都新建（空集本来就是不可变的，代价可忽略）。
  SelectionModeState({
    this.isSelectionMode = false,
    Set<T>? selectedIds,
  }) : selectedIds = selectedIds ?? <T>{};

  final bool isSelectionMode;
  final Set<T> selectedIds;

  SelectionModeState<T> copyWith({
    bool? isSelectionMode,
    Set<T>? selectedIds,
  }) => SelectionModeState<T>(
    isSelectionMode: isSelectionMode ?? this.isSelectionMode,
    selectedIds: selectedIds ?? this.selectedIds,
  );

  int get selectedCount => selectedIds.length;

  bool isSelected(T id) => selectedIds.contains(id);

  /// 是否全选（空列表返回 false——「没有可选项」不等于「已全选」）。
  bool isAllSelected(List<T> allIds) {
    if (allIds.isEmpty) return false;
    final Set<T> allIdsSet = allIds.toSet();
    return selectedIds.length == allIdsSet.length &&
        allIdsSet.every(selectedIds.contains);
  }

  @override
  bool operator ==(Object other) =>
      other is SelectionModeState<T> &&
      other.isSelectionMode == isSelectionMode &&
      setEquals(other.selectedIds, selectedIds);

  @override
  int get hashCode => Object.hash(isSelectionMode, selectedIds.length);
}

/// 选择模式的控制器（`ChangeNotifier` 版本，id 类型泛型）。
class SelectionModeController<T> extends ChangeNotifier {
  SelectionModeState<T> _state = SelectionModeState<T>();

  SelectionModeState<T> get state => _state;

  void _set(SelectionModeState<T> next) {
    if (next == _state) return;
    _state = next;
    notifyListeners();
  }

  /// 进入选择模式并选中一条。
  void enterSelectionMode(T id) {
    _set(_state.copyWith(isSelectionMode: true, selectedIds: <T>{id}));
  }

  /// 进入选择模式但不选中任何一条（用于「长按空白区进入多选」）。
  void enterSelectionModeWithoutSelection() {
    _set(_state.copyWith(isSelectionMode: true, selectedIds: <T>{}));
  }

  /// 退出选择模式。
  void exitSelectionMode() {
    _set(SelectionModeState<T>());
  }

  /// 切换一条的选中态。
  ///
  /// **取消最后一个选中项时自动退出选择模式**——这条隐式行为来自
  /// 旧工程的原实现，保留它：用户取消掉唯一选中的那条时，
  /// 他想要的是「不选了」，而不是「留在多选模式但一条都没选」。
  void toggleSelection(T id) {
    final Set<T> newIds = Set<T>.from(_state.selectedIds);
    if (newIds.contains(id)) {
      newIds.remove(id);
      if (newIds.isEmpty) {
        _set(SelectionModeState<T>());
        return;
      }
    } else {
      newIds.add(id);
    }
    _set(_state.copyWith(isSelectionMode: true, selectedIds: newIds));
  }

  /// 切换全选/全不选。
  void toggleSelectAll(List<T> allIds) {
    if (allIds.isEmpty) return;
    if (_state.isAllSelected(allIds)) {
      _set(SelectionModeState<T>());
    } else {
      _set(
        SelectionModeState<T>(
          isSelectionMode: true,
          selectedIds: Set<T>.from(allIds),
        ),
      );
    }
  }
}
