/// 筛选配置 provider（2026-11-10 迁入，**最小实现**）。
///
/// ## 为什么是「最小实现」而不是照搬旧文件 59 行
///
/// 旧文件依赖三个本工程没有的东西：`module_filter_config.dart`（配置模型）、
/// `filter_config_service.dart`（读写服务）、`filter_config_repository.dart`
/// （持久化仓储）。整条链是「筛选面板 → 配置 → 存盘」。
///
/// 而拷入的 task UI 对 `saveFilterStateProvider` 只有 3 处调用，且都在
/// 「筛选面板保存」路径上——那条路径本身依赖 `app_filter_sheet`（A 档，另有人搬）。
/// 真正被 task 看板消费的是 `moduleFilterResultProvider`（已实现，内存态）。
///
/// 所以这里只提供 `saveFilterStateProvider` 的**签名**：把结果收下、记日志、
/// 不做持久化。**不假装持久化**——不写盘就不写到盘，重启后筛选会重置，
/// 这是当前范围的真实能力。
///
/// ## 删除条件
///
/// 设置页做「筛选配置」时，补上配置模型 + 仓储，把这里换成真实现。
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/logging/app_logger.dart';
import '../../data/models/filter_result.dart';
import 'module_filter_result_provider.dart';

/// 保存某模块的筛选状态。
///
/// 当前实现：**只写内存态**（转给 [moduleFilterResultProvider]），不持久化。
class SaveFilterStateNotifier extends Notifier<void> {
  @override
  void build() {}

  /// 清除某模块的筛选（等价 `save(moduleKey, null)`）。
  Future<void> clear(String moduleKey) => save(moduleKey, null);

  /// 保存筛选结果。
  ///
  /// [moduleKey] 是模块 key（当前只有 `'task'`）。
  Future<void> save(String moduleKey, FilterResult? result) async {
    // 生效到内存态：这是用户下一步最直接想看到的效果（筛选立刻作用到看板）。
    ref.read(moduleFilterResultProvider(moduleKey).notifier).update(result);
    // 持久化未实现：明确记一条，避免下一个会话以为「已经存了」。
    AppLogger.instance.i(
      '筛选结果已生效（内存态）：本工程尚未实现筛选配置持久化 module=$moduleKey',
      tag: LogTag.ui,
    );
  }
}

/// 保存筛选状态的入口。
final saveFilterStateProvider = NotifierProvider<SaveFilterStateNotifier, void>(
  SaveFilterStateNotifier.new,
);

/// 已持久化的筛选（读盘结果）。
///
/// 本工程尚无持久化，恒 `AsyncData(null)`（= 无已存筛选）。
/// 保留这个 provider 是因为拷入的 `module_filter_result_provider` 旧实现 listen 它；
/// 本工程的新实现不再 listen（直接内存态），但 UI 层可能仍有 `ref.watch`，
/// 所以给一个稳定返回。
final persistedFilterProvider = FutureProvider.family<FilterResult?, String>((
  Ref ref,
  String moduleKey,
) async {
  return null;
});
