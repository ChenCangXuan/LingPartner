/// 工作线状态条投影（契约 `08` §8.4.4）。
///
/// ## 为什么是纯函数
///
/// 状态条要**原地更新**（不追加气泡、不弹通知），所以它的输入必须是可重算的事实：
/// 库里的 activity / stop_state / 最近报告的 state、有没有待答的 ask、最后活动时刻。
/// 把这些事实丢掉、去渲染一个「当前状态」字符串，就没有第二次计算的底座了。
///
/// 本文件**不碰 IO**：不读库、不读时钟（`now` 由调用方给），因此可以单测到每一个优先级分支。
///
/// ## 八值闭集与优先级（高 → 低）
///
/// 已完成 → 失败 → 已停 → 等你回答 → 等你批准 → 卡在条件上 → 长时间无进展 → 进行中。
/// 两种**结局**（完成、失败）压在「已停」之上：一条线先失败再被收拾停当，说的是
/// 结局不是「它停了」，所以终态报告与 error 必须先判——顺序反了就把「失败了」说成
/// 「已停」，用户会以为是自己停的、没什么事。
/// **不做进度百分比**：契约给的是状态词，不是比例；编一个百分比等于凭空造事实。
library;

import '../data/db/worker_assignment_store.dart'
    show kDispatchFailureDeliveryFailed, kDispatchFailureHostUnreachable;
import '../worker/local_row_reconcile.dart' show kLocalProcessGoneCode;

/// 状态词的八值闭集（契约 `08` §8.4.4）。
enum WorklineStateWord {
  // **声明顺序即契约判定的优先级（高 → 低）**：契约 `08` §8.4.4 的状态词表
  // 就是按这个顺序排的，别按字母或历史顺序重排。

  /// 已完成：最近一条报告 `state='completed'`。压过失败与已停。
  completed('completed', '已完成'),

  /// 失败：`activity='error'` 或最近报告 `state='failed'`。压过已停。
  failed('failed', '失败'),

  /// 已停：`stop_state='stopped'` 或 `activity='idle'`。只在没有结局时成立。
  stopped('stopped', '已停'),

  /// 等你回答：有未解决的 ask。
  needsAnswer('needs-answer', '等你回答'),

  /// 等你批准：有未解决的审批类 ask。
  needsApproval('needs-approval', '等你批准'),

  /// 卡在条件上：最近报告 `state='blocked'`。
  blocked('blocked', '卡在条件上'),

  /// 长时间无进展：`activity='working'` 且超过阈值没有更新。
  stale('stale', '长时间无进展'),

  /// 进行中：`activity='working'` 且不 stale。
  working('working', '进行中');
  
  const WorklineStateWord(this.wire, this.label);

  /// 稳定 wire 值（落盘/断言用，不要改字面量）。
  final String wire;

  /// 用户看到的状态词。
  final String label;
}

/// 一次投影的结果——状态条那一行要渲染的全部内容。
class WorklineStatus {
  const WorklineStatus({
    required this.word,
    required this.lastActivityAt,
    this.currentAction,
    this.canStop = false,
    this.canInspect = true,
  });

  /// 状态词（八值之一）。
  final WorklineStateWord word;

  /// 一句当前动作（取执行日志最近一步标题；没有就是 null，不编）。
  final String? currentAction;

  /// 最后活动时刻。
  final DateTime lastActivityAt;

  /// 「停」是否可用：已停/已完成/失败是终局，不再给停（给了就是假按钮）。
  final bool canStop;

  /// 「看」是否可用：恒为真（详情页总能打开，哪怕里面写着「没有留下执行步骤」）。
  final bool canInspect;
}

/// 投影入口。
abstract final class PartnerWorklineStatus {
  /// 默认 stale 阈值（契约 `02` §2.4.6 与 `08` §8.4.4 同一个 30 分钟）。
  static const Duration defaultStaleThreshold = Duration(minutes: 30);

  /// 按 `08` §8.4.4 的优先级把事实投成一行状态。
  static WorklineStatus project({
    required String activity,
    required String stopState,
    required String? latestReportState,
    required DateTime lastActivityAt,
    required DateTime now,
    bool hasOpenQuestion = false,
    bool hasOpenApproval = false,
    Duration staleThreshold = defaultStaleThreshold,
    String? currentAction,
  }) {
    final WorklineStateWord word = _wordOf(
      activity: activity,
      stopState: stopState,
      latestReportState: latestReportState,
      lastActivityAt: lastActivityAt,
      now: now,
      hasOpenQuestion: hasOpenQuestion,
      hasOpenApproval: hasOpenApproval,
      staleThreshold: staleThreshold,
    );
    return WorklineStatus(
      word: word,
      lastActivityAt: lastActivityAt,
      currentAction: currentAction,
      canStop: _canStop(word),
    );
  }

  /// 优先级判定（顺序即契约顺序，不可调换）。
  static WorklineStateWord _wordOf({
    required String activity,
    required String stopState,
    required String? latestReportState,
    required DateTime lastActivityAt,
    required DateTime now,
    required bool hasOpenQuestion,
    required bool hasOpenApproval,
    required Duration staleThreshold,
  }) {
    // 两种结局先判：error 与终态报告是**锁存**的事实，收拾停当（stop_state
    // 改成 stopped）之后仍然成立，所以压在「已停」之上。
    if (latestReportState == 'completed') {
      return WorklineStateWord.completed;
    }
    if (activity == 'error' || latestReportState == 'failed') {
      return WorklineStateWord.failed;
    }
    if (stopState == 'stopped' || activity == 'idle') {
      return WorklineStateWord.stopped;
    }
    if (hasOpenQuestion) return WorklineStateWord.needsAnswer;
    if (hasOpenApproval) return WorklineStateWord.needsApproval;
    if (latestReportState == 'blocked') return WorklineStateWord.blocked;
    if (activity == 'working') {
      return now.difference(lastActivityAt) > staleThreshold
          ? WorklineStateWord.stale
          : WorklineStateWord.working;
    }
    // 兜底：既没停、没终态报告、也不是 working/error 的活动值。
    // 这里**不猜「进行中」**——那会让一条坏行永远显示在跑。
    return WorklineStateWord.stopped;
  }

  /// 派活失败码 → 一句人话，占状态条里「一句当前动作」的位置。
  ///
  /// 库里早就记了 `dispatch_failure_code`（写侧在 `WorkerAssignmentStore.markDispatchFailed`），
  /// 但读侧一个字都不显示：用户只看到红字「失败」加一句「还没有执行步骤」，
  /// 等于告诉他坏了、不告诉他坏在哪。这两个码是**链路态**失败，跟电脑在不在线
  /// 直接相关，说清楚用户才知道该去连电脑还是该重派。
  ///
  /// 未知码返回 null（不编），界面退回原本文案。
  static String? dispatchFailureReasonLabel(String? code) {
    if (code == null || code.isEmpty) return null;
    return switch (code) {
      kDispatchFailureHostUnreachable => '没连上电脑，这活没派出去',
      kDispatchFailureDeliveryFailed => '电脑那边没收到，这活没派出去',
      // 本机行专有：它在手机上跑到一半，进程被杀或后台被系统冻结了。与上面
      // 两条不同——不是「没派出去」，是「派出去了、跑一半没了」，所以得让人
      // 知道可以重开再跑一次。
      kLocalProcessGoneCode => '这条本机任务中途断了，没留下汇报',
      _ => null,
    };
  }

  static bool _canStop(WorklineStateWord word) => switch (word) {
    WorklineStateWord.working ||
    WorklineStateWord.stale ||
    WorklineStateWord.blocked ||
    WorklineStateWord.needsAnswer ||
    WorklineStateWord.needsApproval => true,
    WorklineStateWord.stopped ||
    WorklineStateWord.completed ||
    WorklineStateWord.failed => false,
  };
}
