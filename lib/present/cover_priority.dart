/// 覆盖优先级表与仲裁（批 IDLE-LAND；设计 §3.1 / §3.3 / §3.5 / §3.6）。
///
/// ## 覆盖是什么
///
/// 「此刻有别的事在发生，画面必须让给它」。它与三层待机的区别不是优先级
/// 高低，而是**来源不同**：三层由待机调度器自己抽，覆盖由外部事件驱动
/// （模型、用户、后台任务、宿主）。
///
/// ## 13 键闭集，一个不多一个不少
///
/// 设计 §3.1 的对照表把任务书的 12 项术语映射成 13 键：`speaking` /
/// `executing` / `waiting_confirmation` 是**槽位 id**，不是情景，
/// 不得作覆盖键；「有汇报」拆成 `replying`（正在输出）与 `completed`
/// （刚完成 8 秒窗）；「呈现态强制」拆成 `unavailable` 与 `waking`。
/// `drowsy` / `idle` 是待机层自己的深浅两档，**不是覆盖**。
///
/// ## 为什么另立一张表而不复用 PresentationState.priority
///
/// 旧表的 `listening` = 5 低于 `thinking` 10、`working` 20——在它自己的
/// 问题域（谁是更强的业务信号）里是对的；但「谁该占画面」里 `listening`
/// 是「她注意到你了」的即时反馈，让位给 `working` 不损失任何信息。
/// 两套排序都对，只是问的不是同一件事（设计 §3.4）。
/// 门禁 G7 锁住：`lib/present/` 内不得有代码读 `PresentationState.priority`
/// 做判断。
library;

/// 覆盖键闭集：**13 项**（设计 §3.1）。
enum CoverKey {
  /// 报错（`SceneId.error` / `PresentationState.blocked`）。
  error('error'),

  /// 呈现不可用（`PresentationState.unavailable`）。
  unavailable('unavailable'),

  /// 等审批。
  waitingApproval('waiting-approval'),

  /// 等回答。
  waitingQuestion('waiting-question'),

  /// 在听（用户正在说话）。
  listening('listening'),

  /// 汇报（正在输出回复）。
  replying('replying'),

  /// 思考。
  thinking('thinking'),

  /// 工作（后台任务在跑）。
  working('working'),

  /// 唤醒（刚被唤起，短暂）。
  waking('waking'),

  /// 完成提示（8 秒窗）。
  completed('completed'),

  /// 情绪表达（模型点名，短）。
  emotion('emotion'),

  /// 手势反馈（点击 / 拖拽，短）。
  gesture('gesture'),

  /// 跨表面交接（短）。
  handoff('handoff');

  const CoverKey(this.wire);

  /// 稳定 wire 值（日志与门禁按它筛，不按 `name`）。
  final String wire;
}

/// 覆盖优先级表（设计 §3.3，数值越大越优先）。
///
/// **本表是本批新造的运行时仲裁依据**，与 `PresentationState.priority`
/// 无关（见文件头）。改一个数值等于改用户看到的画面归属，必须同步改设计。
abstract final class CoverPriority {
  /// 13 键 → 优先级。**每键恰好一条**（G6）。
  static const Map<CoverKey, int> table = <CoverKey, int>{
    // 报错必须让用户看见，不能被任何东西盖。
    CoverKey.error: 100,
    // 呈现不可用是降级事实，优先于一切内容态。
    CoverKey.unavailable: 95,
    // 卡在等人，用户必须知道；审批与提问同级（两者互斥）。
    CoverKey.waitingApproval: 90,
    CoverKey.waitingQuestion: 90,
    // 即时反馈：晚 2 秒出现即失去意义（设计 §3.4 的论证）。
    CoverKey.listening: 85,
    // 汇报是「有话说」，高于纯计算态。
    CoverKey.replying: 80,
    // 中间态，可被 listening / replying 盖。
    CoverKey.thinking: 60,
    // 后台在跑，是长任务降级的主要对象（设计 §3.7）。
    CoverKey.working: 55,
    // 唤醒是过场，不该压住真实工作态。
    CoverKey.waking: 50,
    // 完成提示，弱于进行中的工作。
    CoverKey.completed: 45,
    // 模型点名或短事件的表情 / 小动作。
    CoverKey.emotion: 40,
    // 用户点击反馈，最弱的内容态。
    CoverKey.gesture: 35,
    // 交接期两个 sink 都在丢弃，画面本就该稳住。
    CoverKey.handoff: 30,
  };

  /// 表内全部键（G6 的完整性断言入口）。
  static Iterable<CoverKey> get keys => table.keys;

  /// 取某键的优先级；键不在表里抛错（表是闭集，缺项即设计被改坏）。
  static int priorityOf(CoverKey key) {
    final int? p = table[key];
    if (p == null) {
      throw ArgumentError.value(key, 'key', '覆盖键不在优先级表内');
    }
    return p;
  }

  /// 从「当前有效覆盖集合」里选持有画面者（设计 §3.3 / §3.6）。
  ///
  /// 规则两条：
  /// 1. 取优先级最高者；
  /// 2. **同级先到者持有**——[held] 若仍在集合内且与最高分并列，继续由它持有，
  ///    不因同权重的另一条出现而抖动（`waitingApproval` 与 `waitingQuestion`
  ///    是唯一一对同级，见 G6）。
  ///
  /// 返回 `null` 表示集合为空：此时回落目标是 L1 呼吸（§3.6 第 1 条）。
  static CoverKey? resolve(Iterable<CoverKey> active, {CoverKey? held}) {
    CoverKey? best;
    int bestPriority = -1;
    for (final CoverKey key in active) {
      final int p = priorityOf(key);
      if (p > bestPriority) {
        best = key;
        bestPriority = p;
      }
    }
    if (best == null) return null;
    if (held != null &&
        priorityOf(held) == bestPriority &&
        active.contains(held)) {
      return held;
    }
    return best;
  }
}
