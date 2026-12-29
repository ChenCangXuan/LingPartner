/// 四类短事件的发布器（契约 `07` §7.5.7、`03` §3.10.3a；W6-1）。
///
/// ## 契约原文要点
///
/// `07` §7.5.7：
/// > 成功、失败、提醒和打招呼是**短事件反应**，播完回当前槽。
/// >
/// > **成功表现只能由 committed 回执触发**（`06` 章 §回执三级）；
/// > `shown` / `dismissed` / `alive` 不得渲染成已读、已同意或已完成。
///
/// `03` §3.10.3a：
/// > `extraAnimations` 不进 `stateSlots`，不参与槽位优先级。它是「叠加在某个
/// > 槽之上的短演出」：播完回到**当时**的槽，不改变槽位判定。
/// >
/// > 渲染层必须能处理「声明了但当前版本不认识的动作名」，按忽略处理而不是报错。
///
/// ## 三件事，只在这里做
///
/// 1. **事件 → 动作名的映射**（[ShortEvent.action]）：这是**唯一实现处**。
///    契约 `07` §7.5.5 要求「映射表在 Dart 侧唯一实现，Kotlin 只消费槽位资源
///    key」——短事件同理，Kotlin 侧只按动作名取资源，不做语义解释。
/// 2. **发布**（[ShortEventPublisher.publish]）：经 [ExtraAnimationSink] 下行
///    `playExtra`。失败不抛（该动作在 pack 里没声明是常态，§3.10.3a 第 2 条）。
/// 3. **成功闸门**（[publishAfterCommit]）：`success` 只能由 committed 回执调用。
///
/// ## 不做什么
///
/// - **不推导呈现状态**：短事件是「叠加演出」，不是状态迁移（§7.5.1 的方向纪律）。
///   它不写快照、不递增 generation、不改 `desired`。
/// - **不判断写链结果**：谁算 committed 由调用方按 `WriteChainResult` 判
///   （唯一判据见 [publishAfterCommit] 的注释），这里只执行「该发就发」。
/// - **不碰已读/已同意/已完成**：`shown` / `dismissed` / `alive` 是**展示回执**，
///   不是业务事实；它们不得渲染成已读、已同意或已完成（§7.5.7 后半）。
///   成功演出只能由 committed 回执触发。
library;

import '../core/logging/app_logger.dart';
import 'bridge_protocol.dart';
import 'short_event_bus.dart';

/// 四类短事件（契约 `07` §7.5.7 原文的四类）。
enum ShortEvent {
  /// 成功：**只由 committed 回执触发**（见 [ShortEventPublisher.publishAfterCommit]）。
  success('cheering'),

  /// 失败：写链停止 / 域批提交失败。
  failure('error'),

  /// 提醒：到点提醒的短反应（不是通知本身，通知走通知面）。
  reminder('notification'),

  /// 打招呼：唤醒 / 久别重逢的开场反应。
  greeting('waking');

  const ShortEvent(this.action);

  /// 对应的动作池动作名（`03` §3.10.3a 的动作池 key）。
  ///
  /// **这就是那张映射表的唯一实现**——本文件之外不得再写第二份。
  final String action;
}

/// 短事件发布器。
///
/// [sink] 是动作池的下行口（生产注入 `ChannelExtraAnimationSink`，
/// 测试注入记录替身）。它只需要 `playExtra`，不需要整个 [PresentBridgeWriter]。
class ShortEventPublisher {
  const ShortEventPublisher({required this.sink, this.bus});

  final ExtraAnimationSink sink;

  /// 进程内总线（W6-2A）。**非必填**：不给就只有通道一条路。
  ///
  /// 生产装配点（`PartnerWriteFlow` 的默认值）传 [ShortEventBus.instance]，
  /// 让完整对话页的席位也能收到同一个 cue——浮层在完整页可见时已收起，
  /// 只走通道等于「用户什么也看不见」（`STATE.md` §0.33.5-1）。
  final ShortEventBus? bus;

  /// 发布一个短事件（播一条动作，播完 Kotlin 回当时的槽）。
  ///
  /// **顺序是判据**：先 `bus?.emit(...)`，再 `sink.playExtra(...)`。
  /// 通道失败（窗口没起 / 平台不认）不影响席位可见，反之亦然——两条消费
  /// 路径各自独立，谁也不给谁当门卫。
  ///
  /// ## 为什么不传 `roundMs`（W2-B 裁定）
  ///
  /// 本类**只认识动作名，不认识路径**（映射表给的是 `event.action`），
  /// 所以它无从解析 ANMF 一圈时长。按「API 只在这一层能给出真值时才收参数」
  /// 的口径，这里**不传**——由 sink 层自己补解析：
  ///
  /// - `ChannelExtraAnimationSink`（生产）：从动作池投影查路径后
  ///   `WebpRound.resolve`，**它是下行侧唯一知道路径的一方**；
  /// - `SeatExtraPlayback`（席位叠加层）：它本来就有路径，自己解析。
  ///
  /// 若真拿不到时长，`roundMs` 就是 `null`，Kotlin 侧**拒绝播放**——
  /// 那是正确的降级（「拿不到时长」= 不该播），而不是本类该替它猜一个值。
  ///
  /// **不抛**：下层实现自己吞掉平台异常；这里再兜一层是为了让
  /// 「短事件失败」永远不会变成写链的失败——表现层的问题不该升级成业务事实。
  ///
  /// 返回是否**已交给通道**。`false` 只说明没发出去（没注入 sink / 抛异常），
  /// **不说明播了或没播**——「真的显示了」只能由窗口事件证明（§7.5.2）。
  Future<bool> publish(ShortEvent event) async {
    bus?.emit(ShortEventCue(event: event, at: DateTime.now().toUtc()));
    try {
      await sink.playExtra(event.action);
      AppLogger.instance.d(
        '短事件已下发 event=${event.name} action=${event.action}',
        tag: LogTag.ui,
      );
      return true;
    } catch (error) {
      // 只记异常类型（`09` 证据纪律：不记正文、不记路径）。
      AppLogger.instance.w(
        '短事件下发失败 event=${event.name} error=${error.runtimeType}',
        tag: LogTag.ui,
      );
      return false;
    }
  }

  /// **提醒闸门**：投递真的成功之后才发布 [ShortEvent.reminder]（W6-2）。
  ///
  /// ## 为什么要有这个入口（而不是让接线方直接写 `publish(ShortEvent.reminder)`）
  ///
  /// 1. **第四类短事件此前没有触发源**：`ShortEvent.reminder` 在 `lib/` 下
  ///    零命中，只有枚举定义。映射表写得再对，没有调用点它就不存在。
  ///    这里给一个具名入口，让「谁该发 reminder」在代码里可 grep、可断言。
  /// 2. 与 [publishAfterCommit] 对称：成功与提醒各有一个具名入口，
  ///    调用点不会退化成「随手 publish 一个枚举」。
  ///
  /// ## 判据不在本方法里（与成功闸门的关键差别）
  ///
  /// [publishAfterCommit] 自己判 `ok && committedSteps > 0`；本方法**不判**
  /// 「这一次投递算不算成功」——那条判据的唯一实现在
  /// `DispatchReport.deliveredAnything`（`outreach_dispatcher.dart`），
  /// 由投递轮次自己算好再决定要不要调这里。两处判一次必然分叉：
  /// 分叉的方向通常是「端口新增一个投递码时只改了一处」。
  ///
  /// 于是本方法只做语义着色：**调用它 = 已经确认「真的提醒了」**。
  Future<bool> publishReminder() => publish(ShortEvent.reminder);

  /// **成功闸门**：只有 committed 回执才发布 [ShortEvent.success]。
  ///
  /// ## 判据（唯一实现，调用方不得各自另判）
  ///
  /// 两个条件**同时**成立才发：
  /// 1. `ok == true`——写链整体不是 `stopped`；
  /// 2. `committedSteps > 0`——确实有步骤落进了域账本与业务行。
  ///
  /// 为什么第 2 条不能省：`ok=true` 但零步提交是可能的（计划里已无可执行步），
  /// 那时发「成功」等于对一个**什么都没发生**的路径宣称已完成——正是
  /// §7.5.7 禁止的那类假成功。
  ///
  /// **`cancelled` / 预校验失败 / 部分失败一律不发**：取消不是成功；
  /// 预校验拒绝是「没开始」；部分失败是 `ok=false`（哪怕已有几步提交）。
  ///
  /// 返回是否发布了。
  Future<bool> publishAfterCommit({
    required bool ok,
    required int committedSteps,
  }) async {
    if (!ok || committedSteps <= 0) {
      AppLogger.instance.d(
        '短事件 success 未发布 ok=$ok committedSteps=$committedSteps',
        tag: LogTag.ui,
      );
      return false;
    }
    return publish(ShortEvent.success);
  }
}
