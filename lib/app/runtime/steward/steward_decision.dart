/// 轴二：事件性质与风险分级，以及「这一条该走哪条出口」的唯一判据。
///
/// ## 为什么判据要单独一个纯函数
///
/// 出口有四个（静默记账 / 只刷看板 / 系统通知 / 进收件箱唤醒伙伴），再叠上
/// 在场三态与两个用户开关，组合数已经超过靠肉眼维护的限度。把它们收成一处
/// 纯函数之后，「A 态不投、C 态才投、开关关掉不投、通知与入箱不双发」这四条
/// 全部变成可以逐条断言的输入输出，而不是散在装配点的 if。
///
/// ## 出口的含义（一个判定只对应一个出口）
///
/// - [StewardDecision.silent]：什么都不做，连看板都不用刷（会话状态由镜像自己更新）。
/// - [StewardDecision.boardOnly]：只刷新掌控看板与伙伴只读视野，**不发通知、不入箱**。
/// - [StewardDecision.notifyOnly]：发一条原生系统通知，**不入箱**。
/// - [StewardDecision.enqueue]：进注意力收件箱唤醒伙伴，**不再发通知**——否则同一
///   件事用户会先看到一条通知、再被伙伴说一遍。
/// - [StewardDecision.askUser]：把利弊与选项交用户拍板（系统通知 + 主对话）。
/// - [StewardDecision.autoAnswerable]：低风险常规澄清，允许伙伴受控代答并透明报备。
library;

import 'steward_presence.dart';

/// 轴二的四类事件（方案 2134 §1.3 轴二表格的四行）。
enum StewardEventClass {
  /// 1. 轻量短问答 / 闲聊：无工具调用、无正式交付、耗时短。
  lightChat,

  /// 2. 实质任务推进中：中间进度汇报。
  progress,

  /// 3. 实质任务完成 / 异常失败：调过工具、有交付件，或显式终态。
  terminal,

  /// 4. 澄清提问 / 阻塞待裁定 / 审批。
  ask,
}

/// 拍板风险档（三层漏斗的输入）。
enum StewardRisk {
  /// 不涉高风险、不改用户看得见的方向，且有明确依据可代答。
  low,

  /// 代码级硬禁止代答：执行审批、删数据、资金、对外发信、权限变更、不可逆操作。
  high,

  /// 拿不准：既不明确低风险，也不能证明踩红线。
  undecided,
}

/// 一条事件的处置出口（闭集：出口只有这六个）。
enum StewardDecision {
  silent('silent'),
  boardOnly('board_only'),
  notifyOnly('notify_only'),
  enqueue('enqueue'),
  askUser('ask_user'),
  autoAnswerable('auto_answerable');

  const StewardDecision(this.wire);

  /// 落日志与诊断用的稳定值。
  final String wire;

  /// 这条判定要不要往收件箱投。
  bool get deliversToInbox => this == StewardDecision.enqueue;
}

/// 判据的全部输入（在场态 + 事件类别 + 风险 + 两个用户开关）。
class StewardDecisionInput {
  const StewardDecisionInput({
    required this.presence,
    required this.eventClass,
    this.risk = StewardRisk.low,
    this.summarizeHostTasks = true,
    this.planChanged = false,
  });

  final StewardPresence presence;
  final StewardEventClass eventClass;
  final StewardRisk risk;

  /// 设置页「电脑手动任务成果由伙伴汇总汇报」开关（默认开）。
  final bool summarizeHostTasks;

  /// 类别 2 的提醒触发源之一：计划有实质变化（不是单纯推进）。
  final bool planChanged;
}

/// 判据本体。
abstract final class StewardDecisionRule {
  /// 给定输入返回唯一出口。
  static StewardDecision decide(StewardDecisionInput input) {
    switch (input.presence) {
      // B 态：用户主动叫停，永久只记账。伙伴绝不重启、不催促、不继续派活。
      case StewardPresence.humanAborted:
        return StewardDecision.silent;
      // A 态：人在电脑上亲自开着这条会话，伙伴让出方向盘。
      case StewardPresence.humanActive:
        return _decideHumanActive(input);
      // C 态：人工已静止满窗，按轴二分级处置。
      case StewardPresence.partnerSteward:
        return _decidePartnerSteward(input);
    }
  }

  /// A 态：只让看板跟上，唯一例外是「要人拍板」——那件事等不了五分钟。
  static StewardDecision _decideHumanActive(StewardDecisionInput input) {
    switch (input.eventClass) {
      case StewardEventClass.lightChat:
        return StewardDecision.silent;
      case StewardEventClass.progress:
        return StewardDecision.boardOnly;
      case StewardEventClass.terminal:
        // 收尾先挂进静止窗：满窗未发送才升级进右侧通道（由在场态翻成 C 实现）。
        return StewardDecision.boardOnly;
      case StewardEventClass.ask:
        // 电脑桌面本来就弹了窗；手机这边只补一条通知，不抢先替人答。
        return StewardDecision.notifyOnly;
    }
  }

  /// C 态：静默记账 / 汇总进主对话 / 受控代答 / 提请用户拍板。
  static StewardDecision _decidePartnerSteward(StewardDecisionInput input) {
    switch (input.eventClass) {
      case StewardEventClass.lightChat:
        return StewardDecision.silent;
      case StewardEventClass.progress:
        // 常规进展不话痨；只有计划有实质变化才提醒一次。
        return input.planChanged
            ? StewardDecision.notifyOnly
            : StewardDecision.boardOnly;
      case StewardEventClass.terminal:
        // 汇总开关关掉：只发系统通知，不进主对话（用户把电脑当纯执行器用）。
        return input.summarizeHostTasks
            ? StewardDecision.enqueue
            : StewardDecision.notifyOnly;
      case StewardEventClass.ask:
        switch (input.risk) {
          case StewardRisk.low:
            return StewardDecision.autoAnswerable;
          case StewardRisk.high:
          case StewardRisk.undecided:
            // 高风险与拿不准一律交用户拍板，伙伴不猜。
            return StewardDecision.askUser;
        }
    }
  }
}
