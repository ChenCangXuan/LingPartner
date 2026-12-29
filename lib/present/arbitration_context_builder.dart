/// 仲裁上下文的生产构建器（契约 `07` §7.13.3；验收 T11 后半条）。
///
/// ## 这个文件补的是什么
///
/// `OutreachArbiter`（`present/outreach_arbiter.dart`）与 `DeliveryGates`
/// （`observe/outreach_gates.dart`）都是**纯函数**：给定 `ArbitrationContext` /
/// `GateInputs`，回答「这条该不该被抑制」。判据齐全、单测齐全。
///
/// 但它们**没有任何生产调用点**——`grep -rn "OutreachArbiter" lib/` 只命中定义
/// 文件自己。也就是说：判定器写好了，没人喂输入，也没人消费输出。
/// 「专注运行中抑制触达」这条在验收上的形态，长期是「有实现、无输入」。
///
/// 本文件只补**输入侧**：把当前环境事实（含专注是否在跑）组装成一个
/// `ArbitrationContext`。**它不投递、不建队、不改 item 状态**——那些归
/// `07` 的触达投递链路，本批不碰。
///
/// ## 为什么专注事实要在这里读，而不是让调用方传 bool
///
/// 「专注运行中」的真源是伙伴域 `focus_sessions` 表（`12` §12.5）。
/// 若让调用方传一个 `isFocusSession: true`，那么它就得自己读库——
/// 每个调用点各读一次，判据就会漂移（同一个时刻两个调用点拿到不同答案）。
/// 收在这里之后，**只有一处知道「专注在跑」怎么判**。
///
/// ## 一条硬约束：读失败不得放行
///
/// 读库异常时**按「专注可能在跑」处理**（返回 true），而不是 false。
/// 理由：抑制的代价是「这条触达晚几分钟」；放行的代价是「用户在专注时被弹卡」。
/// 两害相权，前者可接受。**但要在 [lastFocusProbeFailed] 留痕**，
/// 否则「抑制一直生效」会变成一个查不出原因的静默故障。
library;

import '../data/db/databases.dart';
import '../data/db/focus_session_store.dart';
import 'outreach_arbiter.dart';

/// 仲裁上下文的**生产构建器**。
class ArbitrationContextBuilder {
  ArbitrationContextBuilder({
    required this.partnerDatabase,
    required this.clock,
    this.silenceWindow = const Duration(minutes: 10),
  });

  final PartnerDatabase? partnerDatabase;
  final DateTime Function() clock;

  /// 静默窗（`07` §7.13.3：距上一次打扰 < N 分钟即抑制；N 由配置给）。
  final Duration silenceWindow;

  /// 上一次专注探测是否失败（**诊断用**，见文件头「读失败不得放行」）。
  bool lastFocusProbeFailed = false;

  /// 组装当前环境快照。
  ///
  /// 调用方只提供它自己知道的事实（是否锁屏、overlay 是否可交互等）；
  /// **专注状态由本类自己读库**——那是这张表的真源。
  Future<ArbitrationContext> build({
    bool isTyping = false,
    bool hasActiveTurn = false,
    DateTime? lastInterruptionAt,
    String presentationState = 'idle',
    String? unavailableReason,
    bool isLockScreen = false,
    bool overlayShown = false,
    bool isFullPageVisible = false,
    bool exactAlarmAvailable = true,
    bool overlayInteractive = true,
    DateTime? engineApprovalSla,
    // ---- §8.10.2 三道闸的现场事实（2026-11-08 补，审核 R4 的缺口）----
    //
    // 三项都由**调用方采集**（`OutreachDispatcher` 那一层才知道
    // 「本窗口已发几条」「系统勿扰开没开」「用户刚才回来过没」）。
    // 本类不查库：查库会让「同一事实有两个读点」，而两处必然漂移。
    //
    // 默认值的方向都是**保守**（已发 0 条 = 不因预算抑制；
    // 免打扰 false = 不因它抑制；回来 null = 不因它抑制）。
    // 这不是「安全默认」——恰恰相反，默认值让三道闸**不生效**。
    // 所以生产装配必须显式传，见 `outreach_dispatcher.dart` 的说明。
    int sentInCurrentWindow = 0,
    int maxPerWindow = 3,
    bool isDoNotDisturb = false,
    DateTime? userReturnedAt,
  }) async {
    return ArbitrationContext(
      now: clock(),
      isTyping: isTyping,
      hasActiveTurn: hasActiveTurn,
      lastInterruptionAt: lastInterruptionAt,
      silenceWindow: silenceWindow,
      presentationState: presentationState,
      unavailableReason: unavailableReason,
      isLockScreen: isLockScreen,
      isFocusSession: await isFocusSessionActive(),
      overlayShown: overlayShown,
      isFullPageVisible: isFullPageVisible,
      exactAlarmAvailable: exactAlarmAvailable,
      overlayInteractive: overlayInteractive,
      engineApprovalSla: engineApprovalSla,
      sentInCurrentWindow: sentInCurrentWindow,
      maxPerWindow: maxPerWindow,
      isDoNotDisturb: isDoNotDisturb,
      userReturnedAt: userReturnedAt,
    );
  }

  /// 当前是否有专注在跑（`running` 或 `paused` 都算）。
  ///
  /// ## 为什么 `paused` 也算运行中
  ///
  /// 契约原文（`12` §12.5）：`paused` 也 `blocksOutreach`——用户只是先停一下，
  /// 不该趁这个空隙推消息。判据本体在 `FocusSessionState.blocksOutreach`，
  /// 这里**复用它**而不是重写一遍 `state == running || state == paused`：
  /// 两份判据会漂移，而漂移的方向通常是「新加的状态忘了算进去」。
  Future<bool> isFocusSessionActive() async {
    final PartnerDatabase? db = partnerDatabase;
    // 没有伙伴库 = 专注能力根本不可用（不该抑制任何东西）。
    // 这与「读失败」不同：这是**确定的**「没有专注」，不是「不知道」。
    if (db == null) {
      lastFocusProbeFailed = false;
      return false;
    }
    try {
      final FocusSessionStore store = FocusSessionStore(
        partnerDatabase: db,
        // 任务库不参与「有没有活跃会话」的判定（那条查询只读伙伴库）。
        // 传一个空实现的替代品会掩盖真实依赖，所以这里构造 store 时
        // 复用同一个 db 占位——`hasActiveFocus` 不碰 taskDatabase。
        taskDatabase: _NoTaskDatabaseAccess(db),
        clock: clock,
      );
      final bool active = await store.hasActiveFocus();
      lastFocusProbeFailed = false;
      return active;
    } catch (_) {
      // 读失败 → 按「可能在跑」处理（见文件头）。
      lastFocusProbeFailed = true;
      return true;
    }
  }
}

/// 一个**只用于构造 store 的占位**，任何任务库访问都立刻抛错。
///
/// 存在的理由：`FocusSessionStore` 的构造函数强制要 `taskDatabase`，
/// 而「有没有活跃会话」这条查询**只碰伙伴库**。给一个真实任务库会让调用方
/// 以为这里依赖任务域；给这个占位则让「越界访问」在第一次就炸出来，
/// 而不是静默读到不该读的东西。
///
/// 它永远不该被用到。用到即说明 `hasActiveFocus` 的实现改了——
/// 那时应该重新设计这一层，而不是让占位继续兜着。
class _NoTaskDatabaseAccess implements TaskDatabase {
  _NoTaskDatabaseAccess(this._partner);

  // ignore: unused_field
  final PartnerDatabase _partner;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    throw UnsupportedError(
      'ArbitrationContextBuilder 不应访问任务库（'
      '${invocation.memberName}）。hasActiveFocus 依赖变了需要重新设计这一层。',
    );
  }
}
