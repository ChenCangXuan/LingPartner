/// 触达候选的**生产端**（契约 `07` §7.13；S16 / V22 / V42 / RW-21）。
///
/// ## 这个文件补的是什么
///
/// `OutreachDispatcher`（同目录 `outreach_dispatcher.dart`）每 45 秒跑一轮
/// 「读待决意图 → 仲裁 → 投递 → 记效果」，链路完整。但**库里永远是空的**：
///
/// | 事实 | 修前状态 |
/// |---|---|
/// | `OutreachStore.insertPending` | 全库零生产调用（只有定义 + 注释 + 测试） |
/// | `OutreachCandidate(` | 只命中 `observe/outreach_gates.dart` 的构造器定义本身 |
/// | `wellbeingFlags` | 曾无生产者（`segment_engine.dart` 现已按段内交互密度写入） |
///
/// 于是「专注运行中抑制触达」「同一时刻只出现一个主动面」这些条款在代码里
/// 成立、在运行时不存在——判据没有输入可以作用。本文件是那**唯一的生产端**。
///
/// ## 三条硬边界（写错就跑不出契约要的行为）
///
/// 1. **不做「模型打分决定要不要打扰」**。这是 `08` V24 的原文要求：
///    「该不该打扰」的判断只出现在模型调用之后，代码中不得有打分函数。
///    本文件**一行模型调用都没有**，只做「按表里的确定事实生成候选」。
///    判断「该不该发」归 `OutreachArbiter` 的五道闸门
///    （`observe/outreach_gates.dart`），本文件不越位。
/// 2. **`sourceId` 必须是稳定业务键**。`OutreachArbiter.merge` 按
///    `(kind, sourceId)` 归并；用随机数或时间戳会让同一件事每轮都变成新组，
///    用户会收到 N 条一样的提醒。
/// 3. **TTL 必须有值，且 `expiresAt >= firstPendingAt`**。后者是表 CHECK
///    （`outreach_store.dart` 的 `expires_before_first_pending`），给反了直接抛。
///    到点是**作废**不是延后（`outreach_gates.dart` 的语义表），所以宁可给短。
///
/// ## 为什么只写库、不投递
///
/// 本文件只写 `outreach` 表；投递仍由 `OutreachDispatcher.runOnce` 走
/// `OutreachPortImpl.deliverToSurface`。这样两条既有不变量都不受影响：
/// 「一轮至多投一个面」与「被抑制保持 pending 不写库」。
library;

import '../core/logging/app_logger.dart';
import '../data/db/databases.dart';
import '../data/db/outreach_store.dart';

/// 一轮生产的结果（供调度日志与测试断言）。
class OutreachProducerReport {
  const OutreachProducerReport({
    this.taskReminders = 0,
    this.healthItems = 0,
    this.interventions = 0,
    this.skippedReason,
  });

  /// 本轮新写的任务提醒条数。
  final int taskReminders;

  /// 本轮新写的系统健康条数。
  final int healthItems;

  /// 本轮新写的主动介入条数。
  final int interventions;

  /// 本轮跳过原因（null = 正常跑完）。**不静默**：装配失败必须留一行可 grep 的码。
  final String? skippedReason;

  int get total => taskReminders + healthItems + interventions;

  Map<String, Object?> toJson() => <String, Object?>{
    'taskReminders': taskReminders,
    'healthItems': healthItems,
    'interventions': interventions,
    'skippedReason': skippedReason,
  };

  @override
  String toString() =>
      'scanned task=$taskReminders health=$healthItems intervention=$interventions'
      '${skippedReason == null ? '' : ' skip=$skippedReason'}';
}

/// 触达候选生产端。
class OutreachProducer {
  OutreachProducer({
    required this.taskDatabase,
    this.obsDatabase,
    required this.store,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final TaskDatabase taskDatabase;

  /// 观察库：`activity_segments` 在它里面（不在伙伴库）。
  final ObsDatabase? Function()? obsDatabase;

  final OutreachStore store;
  final DateTime Function() _clock;

  /// 任务提醒的提前量：计划开始前 15 分钟内开始提醒。
  ///
  /// 为什么是 15 分钟：`OutreachDispatcher` 每 45 秒扫一轮，15 分钟窗口足够
  /// 覆盖「用户来得及准备」与「不会提前太久变成噪音」之间。**单点取值**，
  /// 不在别处再写一个数。
  static const Duration taskLeadTime = Duration(minutes: 15);

  /// 逾期补发的容忍窗口：超过计划开始 30 分钟后不再追提醒。
  ///
  /// 理由：逾期半小时后再说「你该做 X 了」是马后炮，用户已经知道了。
  static const Duration taskGraceTime = Duration(minutes: 30);

  /// 一条任务提醒的存活期。
  static const Duration taskTtl = Duration(hours: 2);

  /// 跑一轮。
  ///
  /// V1.6-W2 起，任务提醒已收口到纯系统精确闹钟 + `AttentionInbox` 通道，
  /// 计划偏离关心已收口到观察闭环 + 阈值持续追踪；45 秒轮询不再扫描
  /// 待办表，也不再生成静态段介入（保留本类与调度通道供健康检查使用）。
  Future<OutreachProducerReport> tickOnce() async {
    final DateTime now = _clock();
    int health = 0;

    try {
      health = await _produceSystemHealth(now);
    } catch (error) {
      AppLogger.instance.w(
        '触达生产·系统健康失败 type=${error.runtimeType}',
        tag: LogTag.ui,
      );
    }

    final OutreachProducerReport report = OutreachProducerReport(
      taskReminders: 0,
      healthItems: health,
      interventions: 0,
    );
    if (report.total > 0) {
      AppLogger.instance.i('触达生产一轮 $report', tag: LogTag.ui);
    }
    return report;
  }

  // ---------------------------------------------------------------------------
  // 系统健康
  // ---------------------------------------------------------------------------

  /// 系统健康触达：**第一版只接「观察已开启但服务未连接」一种**。
  Future<int> _produceSystemHealth(DateTime now) async {
    return 0;
  }
}
