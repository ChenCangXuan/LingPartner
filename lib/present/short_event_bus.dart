/// 短事件的**进程内总线**（契约 `07` §7.5.7、`03` §3.10.3a；W6-2A）。
///
/// ## 为什么需要它
///
/// `ShortEventPublisher` 只把动作名下行到 Kotlin 浮层（`playExtra`）。可是
/// **完整对话页一打开，浮层就收起**（`presenceCoordinator.setFullPageVisible(true)`
/// → `desired=false` → 窗口 `hide()` → `petView=null`），`playExtra` 必然落空。
/// 于是链路、闸门、单测全绿，用户却什么也看不见（`STATE.md` §0.33.5-1）。
///
/// 这条总线把同一个 cue 也在 **Flutter 侧**广播一次，让对话页席位上的
/// 叠加层（`SeatExtraPlayback`）能就地播。它**不是第二条生产链**：
/// - 不写快照、不递增 generation、不改 `desired`；
/// - 通道（Kotlin）与席位的消费互相独立，一边失败不影响另一边
///   —— 这正是「通道失败不影响席位可见」的判据。
///
/// ## 映射不在这里
///
/// 事件 → 动作名只有一张表：[ShortEvent.action]。本文件只搬运 cue，
/// 不解释动作名，也不做任何字面量映射。
library;

import 'dart:async';

import 'short_event_publisher.dart';

/// 一次短事件 cue（事件 + 发生时刻）。
///
/// [at] 只用于诊断与排序；渲染层不按它判时长（时长来自 manifest 的
/// 素材的一圈实测时长，契约 `03` §3.10.3a「播完回到当时的槽」）。
class ShortEventCue {
  const ShortEventCue({required this.event, required this.at});

  final ShortEvent event;
  final DateTime at;

  @override
  String toString() => 'ShortEventCue(${event.name}, ${at.toIso8601String()})';
}

/// 进程内唯一的总线（broadcast）。
///
/// **广播流是刻意的**：对话页只有一个席位，但测试/诊断可以并行订阅；
/// 用单订阅流会让「第二个订阅者」把第一个顶掉，且订阅顺序决定谁能收到。
class ShortEventBus {
  /// 公开构造：测试要能造**互不干扰**的总线（共用一个单例会让用例互相
  /// 串 cue）。生产一律用 [instance]。
  ShortEventBus();

  static ShortEventBus? _instance;

  /// 进程内单例（懒建）。
  static ShortEventBus get instance => _instance ??= ShortEventBus();

  final StreamController<ShortEventCue> _controller =
      StreamController<ShortEventCue>.broadcast();

  /// 动作池 cue 的控制器（不是四类短事件，见 [emitAction]）。
  final StreamController<String> _actionController =
      StreamController<String>.broadcast();

  /// cue 流（broadcast；**无听众时 cue 直接丢弃**，不缓存）。
  ///
  /// 不缓存是有意的：短事件是「此刻的演出」，晚到的订阅者补播一条
  /// 过期的打招呼只会让用户困惑。
  Stream<ShortEventCue> get cues => _controller.stream;

  /// 动作池 cue 流：**只有动作名**，不经过四类短事件的枚举。
  ///
  /// ## 为什么需要第二条流
  ///
  /// 四类短事件是**事件驱动**的（写链成功、失败、提醒、打招呼），它们的
  /// 枚举是闭集。但待机变体轮播（`03` §3.10.3a）是**时间驱动**的自主行为，
  /// 它不属于任何一类短事件——硬塞进 [ShortEvent] 会让「短事件闭集」失真。
  ///
  /// 两条流共用同一个总线实例，因为**扇出点必须唯一**：席位只订阅一处，
  /// 多一个总线就多一处「谁先到」的竞态。
  Stream<String> get actionCues => _actionController.stream;

  /// 发一条动作池 cue（只给席位叠加层用）。
  ///
  /// 与 [emit] 同样的失败纪律：总线坏了不能升级成业务失败。
  void emitAction(String action) {
    if (action.isEmpty) return;
    if (_actionController.isClosed) return;
    try {
      _actionController.add(action);
    } catch (_) {
      // 见 [emit]：表现层设施不得把异常抛给调用方。
    }
  }

  /// 发一条 cue。**不抛**：总线是表现层设施，坏了也不能升级成业务失败。
  ///
  /// `dispose()` 之后再 emit 是静默忽略——页面重建与 dispose 竞态时，
  /// 不能因为一条已无听众的 cue 让调用方（写链）看到异常。
  void emit(ShortEventCue cue) {
    if (_controller.isClosed) return;
    try {
      _controller.add(cue);
    } catch (_) {
      // 见上：表现层设施不得把异常抛给调用方。
    }
  }

  /// 关闭并解除单例绑定。
  ///
  /// **解除绑定是必须的**：`dispose()` 之后 `instance` 再被访问时必须拿到
  /// 一个可用实例；否则一次测试/一次页面销毁就会让后续短事件永远静默。
  ///
  /// **同步完成**（不是 `Future`）：调用点常在 `tearDown` / `dispose` 里，
  /// 那时没有可等待的时机；`StreamController.close()` 对无听众的 broadcast
  /// 流是同步生效的，多等的那个 Future 没有观察价值。
  void dispose() {
    if (identical(_instance, this)) _instance = null;
    if (!_controller.isClosed) unawaited(_controller.close());
    if (!_actionController.isClosed) unawaited(_actionController.close());
  }
}
