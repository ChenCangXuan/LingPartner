import 'dart:async';

/// 把「轻量层被展开」这件事接到一次回填动作上（BLK-1 的接线本体）。
///
/// ## 为什么单独抽成函数
///
/// 这段接线此前写在 `lib/main.dart::_wireLightweightLinks` 里，只能靠读源码
/// 文本的静态断言守（`test/present/lightweight_restore_wiring_test.dart`）。
/// 静态断言守得住「那行在不在」，守不住「顺序对不对、会不会触发两次」——
/// 而 BLK-1 的三种失败形态（事件丢、补发多绕一帧、同一轮重复回填）恰好都在
/// 顺序与次数上。抽出来之后行为测试能直接调用**生产用的同一份实现**。
///
/// ## 顺序是硬要求：先订阅，再查状态
///
/// Kotlin 侧 `PartnerHostService.expandComposer` 在窗口 `show()` 成功之后
/// **立刻**发 `onComposerExpanded`，而这里的消费者挂在启动晚期。桥接把
/// 「已展开」记成持久事实（`MethodChannelPresentBridge.composerExpanded`），
/// 所以两条路都能到达：补发与直查。反过来写（先查后订阅）会在两者之间留一个
/// 窗口，正对着要修的那条竞态。
///
/// ## 为什么按「展开代际」去重，而不是按时间窗
///
/// 「订阅前事件已到」这一刻，补发与直查会**都**命中：直查是同步的，补发晚一个
/// 微任务，甚至可能再晚一轮事件投递。用「同一微任务内只跑一次」的闸门挡不住
/// 这种跨轮到达，实测会回填两遍（白读一次库、白算一次投影）。
///
/// 正确的判据是「这次展开处理过没有」，不是「刚才有没有跑过」：桥接每收到一次
/// `onComposerExpanded` 就把 `epoch` 加一，本函数记住已处理到哪一代，同一代
/// 只回填一次；收起再展开是新的一代，照常回填。
void wireComposerExpandTrigger({
  required Stream<void> expands,
  required int Function() epochOf,
  required void Function() onExpand,
}) {
  int handledEpoch = 0;

  void schedule() {
    final int epoch = epochOf();
    if (epoch <= handledEpoch) return;
    handledEpoch = epoch;
    scheduleMicrotask(onExpand);
  }

  expands.listen((_) => schedule());
  schedule();
}
