/// 动作落地面（SPEC §2.5、§6.5；批 IDLE-IMPL 改为消费 PlaybackDecision）。
///
/// ## 为什么需要这一层
///
/// 调度器只决定「播哪条、停多久」，不该知道这条是送到 Flutter widget、
/// MethodChannel 到 Kotlin 窗口、还是拼成文本 span：
///
/// | 消费端 | 传输 | 现状落点 |
/// |---|---|---|
/// | 席位（完整页 Flutter） | 一个 ValueListenable | lib/ui/partner/seat_extra_playback.dart |
/// | 浮窗（Kotlin） | MethodChannel + playExtra / showSlot | ChannelExtraAnimationSink |
/// | 行内表情 | 纯文本字形 | PartnerEmotionGlyph |
///
/// 若调度器直接调 playExtra，它就绑死在一条通道上，席位那条路径永远拿不到
/// 动作——**这正是「链路全绿、用户看不见」的形态**。
///
/// ## 三个决策分支各落到哪
///
/// | 决策 | 浮窗 | 席位 |
/// |---|---|---|
/// | PlayDecision | playExtra(actionId, roundMs) | onPlay(action) |
/// | RestDecision | **showSlot**(slot, 槽动画路径, 时长) | onRest(decision) |
/// | StopDecision | 什么都不做（等下一次换图） | onStop() |
///
/// RestDecision 在浮窗侧走 showSlot 而不是 playExtra：playExtra 的语义是
/// 「播一条动作，播完回当时的槽」，它必然排一个回槽定时器；而停顿要的是
/// 「就停在槽的循环动画上」，**不能有回槽表**（那会变成第二个节奏真源）。
///
/// ## 交接期为什么由 sink 丢弃，而不是给调度器加规则
///
/// handoffActive 期间席位与浮窗要共用同一个「当前形象」语义，任何动作都会
/// 与 enter 抢同一个 ImageView（SPEC §5.2.4）。但这不是调度器的规则——
/// 调度器没有「交接」这个概念。丢一个送不到的动作本来就是**送达方自己的
/// 职责范围**（§6.5 末段原话）。所以判据是「交接窗口内 playExtra / showSlot
/// 调用数为 0」，而实现点在 sink。
///
/// **不排队、不补播**：交接结束后调度器在下一个 boundary 按最新状态 pick
/// （§6.5 三条纪律第 1 条）。本文件因此没有任何缓冲结构。
library;

import 'active_action.dart';
import 'bridge_protocol.dart';
import 'playback_decision.dart';

/// 一个动作落地面。**一个实例只服务一个表面**（surface 由构造时固定）。
///
/// 为什么 stop() 不带 surface 参数：传参版本会让「传错表面」变成一类
/// 可编译通过的运行时 bug；而一个 sink 本来就只服务一个表面。
abstract class ActionSink {
  /// 落一条决策。
  ///
  /// **失败不抛**：窗口没起 / 动作未声明都是表现层的正常结果。
  Future<void> play(PlaybackDecision decision);

  /// 停止当前叠加演出（无动作可播 / 表面收起 / 切到另一表面）。
  Future<void> stop();
}

/// 浮窗落地：经 ExtraAnimationSink 下行到 Kotlin 窗口。
///
/// 三条生产纪律都在这里：
/// 1. **交接期丢弃**（§6.5）：handoffActive() 为真时直接返回，不调用
///    playExtra / showSlot，也不记录待补播——丢弃就是丢弃；
/// 2. **时长必须原样传**：Kotlin 读不到 ANMF（SPEC 8.4 K4），漏传 roundMs
///    等于那边永远不播；
/// 3. **停顿不排回槽表**：RestDecision 走 showSlot，Kotlin 侧不设任何
///    restore timer（设计 §2.3.5 / G3）。
class OverlayActionSink implements ActionSink {
  OverlayActionSink({required this.sink, this.handoffActive});

  final ExtraAnimationSink sink;

  /// 交接窗口判定。null 视为「没有交接机制」（单测/未接线）。
  final bool Function()? handoffActive;

  /// 被丢弃的次数（诊断/单测；**不是队列**）。
  int discardedDuringHandoff = 0;

  /// 已下发的停顿决策（诊断与 G3 / G9 对账用；**不是队列**）。
  final List<RestDecision> rests = <RestDecision>[];

  bool get isHandoffActive => handoffActive?.call() ?? false;

  @override
  Future<void> play(PlaybackDecision decision) async {
    if (isHandoffActive) {
      // 丢弃：不排队、不补播（SPEC §6.5 第 1 条）。
      discardedDuringHandoff++;
      return;
    }
    switch (decision) {
      case PlayDecision(:final action):
        if (sink case final CrossFadeExtraAnimationSink fadeSink) {
          await fadeSink.playExtra(
            action.actionId,
            roundMs: action.roundMs,
            fadeMs: decision.fadeMs,
          );
        } else {
          await sink.playExtra(action.actionId, roundMs: action.roundMs);
        }
      case RestDecision():
        rests.add(decision);
        if (sink case final CrossFadeExtraAnimationSink fadeSink) {
          await fadeSink.showSlot(
            slotWire: decision.slotWire,
            assetPath: decision.slotAnimatedPath,
            durationMs: decision.durationMs,
            stillAssetPath: decision.stillAssetPath,
            degraded: decision.degraded,
            fadeMs: decision.fadeMs,
          );
        } else {
          await sink.showSlot(
            slotWire: decision.slotWire,
            assetPath: decision.slotAnimatedPath,
            durationMs: decision.durationMs,
            stillAssetPath: decision.stillAssetPath,
            degraded: decision.degraded,
          );
        }
      case StopDecision():
        // Kotlin 侧没有独立的 stop 通道：换图由下一次 applySnapshot 或回槽
        // 定时器完成（PartnerOverlayWindow.cancelExtraRestore）。这里保持
        // 什么都不做是**故意的**——凭空发明一个通道名会让 Kotlin 收到未知
        // 方法名并记错误日志。
        break;
    }
  }

  @override
  Future<void> stop() async {
    // 同 StopDecision：Kotlin 没有独立的 stop 通道。真正的「停」在席位侧
    // 由置空路径完成（SeatExtraPlayback._clear）。
  }
}

/// 席位落地：把决策交给 Flutter 侧的叠加层。
///
/// 席位不是通道，是一个 widget 状态：PlayDecision 进来后由 widget 自己
/// 解码播放、按 roundMs 排一次「播完回槽」；RestDecision 进来后它回到槽的
/// 循环动画并**不再排回槽表**（停顿的结束由调度器的 _restTimer 决定）。
///
/// 为什么注入回调而不是直接依赖 SeatExtraPlayback：那个文件在 ui/ 层，
/// 而 present/ 反向依赖 ui/ 会让依赖方向倒过来（与 action_path.dart 里
/// 「不 import UI 层」是同一条纪律）。
class SeatActionSink implements ActionSink {
  SeatActionSink({
    required this.onPlay,
    required this.onStop,
    this.onRest,
    this.onPlayDecision,
    this.handoffActive,
  });

  final void Function(ActiveAction action) onPlay;

  /// 批 PLAY-2：保留完整决策（含 fadeMs）的可选回调；给定时优先于 [onPlay]。
  final void Function(PlayDecision decision)? onPlayDecision;
  final void Function() onStop;
  final void Function(RestDecision decision)? onRest;
  final bool Function()? handoffActive;

  int discardedDuringHandoff = 0;

  /// 已下发的停顿决策（诊断与 G3 / G9 对账用；**不是队列**）。
  final List<RestDecision> rests = <RestDecision>[];

  @override
  Future<void> play(PlaybackDecision decision) async {
    if (handoffActive?.call() ?? false) {
      discardedDuringHandoff++;
      return;
    }
    switch (decision) {
      case PlayDecision(:final action):
        if (onPlayDecision != null) {
          onPlayDecision!(decision);
        } else {
          onPlay(action);
        }
      case RestDecision():
        rests.add(decision);
        onRest?.call(decision);
      case StopDecision():
        onStop();
    }
  }

  @override
  Future<void> stop() async => onStop();
}
