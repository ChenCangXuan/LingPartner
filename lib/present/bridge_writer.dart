/// 呈现快照写通道的薄封装（契约 `07` §7.2、§7.3.3、§7.5.1）。
///
/// ## 主体在哪
///
/// **唯一主体是 `lib/present/bridge_impl.dart`**：
/// - `MethodChannelPresentBridge` 持有 `dshpartner/present` 通道、`applySnapshot`
///   等下行方法与 `windowEvents`/`composerSubmits` 上行流；
/// - `PresentationPublisher` 是「推导 → generation 递增 → 下发」的唯一串接点
///   （那文件的注释写明它是唯一允许调 `apply` 的地方）。
///
/// 本文件**不开新通道、不建第二个 generation 序列、不重复实现 MethodChannel 调用**。
/// 它只做一件事：给触达投递链路（`outreach_port_impl.dart`）一个**可注入的写入口类型**，
/// 让端口能在单测里换掉原生通道。
///
/// ## 为什么不直接用 `PresentBridgeWriter`
///
/// 接口本身确实可以直接注入。但触达侧必须区分**「已投递」与「已证明显示」**
/// （§7.5.2：只有 `actual` 能证明 shown）。`appendPartnerBubble` 返回 `void` 且
/// 内部吞掉 `PlatformException`——轻量层已关闭时那是常态不是错误。于是
/// 「调用返回成功」在触达语义里**不等于**「气泡出现在屏上」。
/// 本封装把这件事收敛成显式返回码，避免每个调用方各自猜。
///
/// ## 不做什么
///
/// - 不判「该不该发」（那是 `OutreachArbiter`：两套抑制判定必分叉）；
/// - 不推导快照、不管 generation、不做 desired/actual 对账（都在 `bridge_impl`）；
/// - 不声称 `provenShown`——证明只能来自窗口事件。
///
/// ## 返回码闭集
///
/// | 码 | 含义 |
/// |---|---|
/// | `issued` | 已交给通道，**未证明**显示 |
/// | `empty-text` | 正文为空，没发（空气泡是界面事故） |
/// | `failed:<类型>` | 通道抛异常（真原生实现不会走到这里，它内部吞异常） |
library;

import 'bridge_protocol.dart';

/// 气泡正文的投递码（见文件头表）。
abstract final class BubbleWriteCodes {
  static const String issued = 'issued';
  static const String emptyText = 'empty-text';

  static String failed(String errorKind) => 'failed:$errorKind';
}

/// 一次气泡写入的结果。
class BubbleWriteResult {
  const BubbleWriteResult({required this.code, required this.text});

  /// 写入码。
  final String code;

  final String text;

  bool get isIssued => code == BubbleWriteCodes.issued;

  /// 是否**证明**显示了。本封装永远给 false——
  /// 证明只能来自 `windowEvents` 的 `actual`（§7.5.2、S6）。
  bool get provenShown => false;

  Map<String, Object?> toJson() => <String, Object?>{
    'bubbleCode': code,
    'provenShown': provenShown,
  };
}

/// 呈现写通道适配器（**薄**：只做参数校验 + 结果码化）。
class BridgeWriter {
  BridgeWriter({required this.resolveSink});

  /// 下行实现的**惰性解析**（生产是 `() => presentBridge!`，
  /// 因为桥接在 `main.dart` 里是启动后期才建好的全局；单测直接返回假写入器）。
  ///
  /// 为什么惰性：装配触达管道时桥接可能还不存在（宿主服务没起来、
  /// 悬浮窗权限没给）。构造期就把管道建死会让「触达能力」整条永久缺失——
  /// 那正是 C12 要防的形态（组件都在、没接上）。解析不到就本轮不投，
  /// 下一轮再试。
  final PresentBridgeWriter Function() resolveSink;

  /// 往轻量层追加一条伙伴气泡（§7.3.3 的下行方法）。
  ///
  /// [emotions] 是行内小表情的有序资源路径表（`07` §7.6.6），语义与
  /// `PresentBridgeWriter.appendPartnerBubble` 完全一致。触达文案目前不写
  /// 标记，所以默认空表；留这个口是为了让「触达说一句带表情的话」不需要
  /// 再改一次协议。
  Future<BubbleWriteResult> appendBubble(
    String text, {
    List<String> emotions = const <String>[],
  }) async {
    if (text.trim().isEmpty) {
      return const BubbleWriteResult(
        code: BubbleWriteCodes.emptyText,
        text: '',
      );
    }
    try {
      await resolveSink().appendPartnerBubble(text, emotions: emotions);
      return BubbleWriteResult(
        code: BubbleWriteCodes.issued,
        text: text,
      );
    } catch (error) {
      // 只记异常**类型**，不记正文与消息（`09` 证据纪律）。
      return BubbleWriteResult(
        code: BubbleWriteCodes.failed(error.runtimeType.toString()),
        text: text,
      );
    }
  }

  /// 发送增强气泡卡片：若通道支持 [EnhancedBubbleSink] 走结构化气泡；
  /// 否则平滑退回 [appendBubble] 纯文本气泡（兼容单测替身与旧版通道）。
  Future<BubbleWriteResult> showEnhancedBubble(
    EnhancedBubblePayload payload,
  ) async {
    if (payload.text.trim().isEmpty) {
      return const BubbleWriteResult(
        code: BubbleWriteCodes.emptyText,
        text: '',
      );
    }
    try {
      final PresentBridgeWriter sink = resolveSink();
      if (sink is EnhancedBubbleSink) {
        await (sink as EnhancedBubbleSink).showEnhancedBubble(payload);
      } else {
        await sink.appendPartnerBubble(
          payload.text,
          emotions: payload.emotions,
        );
      }
      return BubbleWriteResult(
        code: BubbleWriteCodes.issued,
        text: payload.text,
      );
    } catch (error) {
      return BubbleWriteResult(
        code: BubbleWriteCodes.failed(error.runtimeType.toString()),
        text: payload.text,
      );
    }
  }

  /// 下发一张呈现快照（**纯转调**，不自己推导）。
  ///
  /// 触达链路正常不需要它；留这个口是为了让注入假写入器的测试
  /// 也能断言「触达投递没有顺手改在场状态」。
  Future<SnapshotAppliedReport> applySnapshot(
    PresentSnapshotPayload payload,
  ) async {
    try {
      return await resolveSink().apply(payload);
    } catch (error) {
      return SnapshotAppliedReport(
        generation: payload.snapshot.generation,
        applied: false,
        rejectedReason: 'writer:${error.runtimeType}',
      );
    }
  }
}
