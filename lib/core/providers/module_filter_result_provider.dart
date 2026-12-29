/// 模块筛选结果的 riverpod provider（2026-11-10 迁入）。
///
/// ## 范围
///
/// 旧工程这套筛选体系有四个 provider 协作：
/// `filter_config_provider`（配置持久化）/ `persistedFilterProvider`
/// （读盘）/ `saveFilterStateProvider`（存盘）/ `module_filter_result_provider`
/// （当前生效的筛选值）。
///
/// 拷入的 task UI **只用到最后一层**：`ref.watch(moduleFilterResultProvider('task'))`
/// 与 `ref.read(moduleFilterResultProvider('task').notifier).update(result)`。
/// 也就是说：UI 要的是「当前生效的筛选值 + 一个能改它的入口」，
/// **配置持久化那一层没有被调用**（旧工程的配置页没迁）。
///
/// 所以这里实现一个**内存态**的筛选结果：改了就生效，重启回默认（无筛选）。
/// 这比强行搬配置持久化层诚实：搬过来而没有配置页，等于写了 300 行死代码。
///
/// ## 删除条件
///
/// 设置页做「筛选配置」时，把持久化补上（旧工程的
/// `filter_config_repository.dart` 可作参考），本文件加上读盘即可。
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/models/filter_result.dart';

/// 某模块当前生效的筛选结果（`null` = 无筛选）。
///
/// 每次 `update` 替换整个 `FilterResult`——旧工程也是这个语义
/// （筛选面板一次性给出完整结果，不是逐字段增量）。
class ModuleFilterResultNotifier extends Notifier<FilterResult?> {
  ModuleFilterResultNotifier(this.moduleKey);

  /// 模块 key（当前只有 `'task'`）。
  final String moduleKey;

  @override
  FilterResult? build() => null;

  /// 用筛选面板给出的结果替换当前值。传 `null` 表示清除筛选。
  void update(FilterResult? result) {
    state = result;
  }

  /// 清空筛选（等价 `update(null)`，单独给一个语义明确的方法）。
  void clear() => state = null;
}

/// 某模块的筛选结果 provider（family：一个模块一个实例）。
final moduleFilterResultProvider =
    NotifierProvider.family<ModuleFilterResultNotifier, FilterResult?, String>(
      ModuleFilterResultNotifier.new,
    );
