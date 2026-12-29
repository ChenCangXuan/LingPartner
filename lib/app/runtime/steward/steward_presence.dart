/// 轴一：会话在场状态（方案 2134 §1.3；契约同步由主控跟进，本文件不引条款号）。
///
/// 三态全部由事件推断，**没有任何手动切换按钮**：用户不需要决定「现在该谁开
/// 车」，他只管在电脑上干活；伙伴看见人工在场就让出方向盘，看见静止满窗才接管。
///
/// 本文件是**纯函数**：不读时钟、不碰存储、不碰定时器，所以迁移规则可以逐条
/// 单测。谁在什么时候把哪个信号递进来，由 `StewardGate` 负责。
library;

/// 会话在场状态（轴一三态）。
enum StewardPresence {
  /// A. 人工亲管态：用户正在电脑桌面发消息、敲输入框、批审批或答提问。
  humanActive('human_active'),

  /// B. 人工叫停态：用户主动点了停止。**永久**，直到用户再主动说一句。
  humanAborted('human_aborted'),

  /// C. 管家护航态：人工已退出亲管且静止满窗，由伙伴按轴二分级处置。
  partnerSteward('partner_steward');

  const StewardPresence(this.wire);

  /// 落日志与诊断用的稳定值（不是界面文案）。
  final String wire;
}

/// 推动在场态迁移的信号（闭集：多一种都要先改方案再进代码）。
enum StewardSignal {
  /// 电脑桌面或手机远控页发出一条正式消息。
  humanMessage,

  /// 输入框编辑（本波只有手机本机信号；电脑侧心跳属下一波）。
  composerTyping,

  /// 用户亲自批了审批或答了提问。
  approvalAnswered,

  /// 用户主动点停止。
  humanAborted,

  /// 本轮已收尾（或挂起待答/卡点）。**它只负责开窗，不改在场态**。
  turnSettled,

  /// 静止窗口到点。
  silenceElapsed,
}

/// 迁移规则本体：给定当前状态与一个信号，返回下一个状态。
abstract final class StewardPresenceRule {
  /// 从 [current] 收到 [signal] 之后的在场态。
  ///
  /// 三条要点：
  /// - 人工的任何动作（发消息 / 敲字 / 批审批）**立即**把方向盘拿回去，
  ///   哪怕上一秒还是管家态；
  /// - 叫停是**永久**的：静止到点也不会自动接管，只有用户再开口才退回 A；
  /// - 收尾本身不改在场态，只由 `StewardWindow` 记下开窗时刻——「本轮结束了」
  ///   不等于「用户已经离开」。
  static StewardPresence next(StewardPresence current, StewardSignal signal) {
    switch (signal) {
      case StewardSignal.humanMessage:
      case StewardSignal.composerTyping:
      case StewardSignal.approvalAnswered:
        return StewardPresence.humanActive;
      case StewardSignal.humanAborted:
        return StewardPresence.humanAborted;
      case StewardSignal.turnSettled:
        return current;
      case StewardSignal.silenceElapsed:
        return current == StewardPresence.humanAborted
            ? StewardPresence.humanAborted
            : StewardPresence.partnerSteward;
    }
  }
}
