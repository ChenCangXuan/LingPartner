/// 表情 id 按出现顺序逐条投递（W5-1 第 3 笔 3a 从 lib/main.dart 下沉）。
///
/// 数据源是调用方已经解析好的结果（页面 segments 或轻量层的 markerIds）：
/// 按序逐条、不去重、不随机。可播性由接收端 ActionScheduler.onEmotion 的
/// catalog.preferred(id)==null 早退门过滤，调用方不另写第二份闭集。
library;

import './app_runtime_container.dart';

int dispatchEmotionIds(
  Iterable<String> actionIds, {
  void Function(String)? emit,
}) {
  final void Function(String) sink =
      emit ??
      (String id) => AppRuntimeContainer.instance.presenceCoordinator?.onEmotion(id);
  var count = 0;
  for (final String id in actionIds) {
    sink(id);
    count++;
  }
  return count;
}
