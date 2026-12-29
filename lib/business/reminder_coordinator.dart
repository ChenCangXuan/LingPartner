/// 提醒求值编排（契约 `12` §12.4.1、§12.4.2；验收 T4、T6、T7）。
///
/// ## 这个文件补的是「零消费者」缺口
///
/// 包 09 前几批把提醒链条做成了四件分离的东西：
///
/// | 件 | 文件 | 它回答什么 |
/// |---|---|---|
/// | 求值规则 | `task_time.dart` 的 `ReminderEvaluator` | 这条任务该不该响、响在几点 |
/// | 槽唯一性 | `reminder_schedule.dart` 的 `ReminderScheduler` | 同一触发点只能有一条槽 |
/// | 处置账本 | `reminder_occurrence.dart` 的 `OccurrenceLedger` | 发生过什么（`coalesced` / `not_needed`） |
/// | 落库 | `reminder_occurrence_store.dart` | 账本行怎么活过重启 |
///
/// 四件都对、都测过，但**没有任何生产调用点**把任务行喂进去，于是
/// 「提醒」这个能力在设备上完全不存在：账本零行、闹钟零个、用户从不被打扰。
///
/// 本文件是那个调用点。它做四件事，且只做这四件：
///
/// 1. **读事实**：任务行 + 覆盖项 + 全局默认（`reminder_defaults.yaml`）；
/// 2. **求值**：逐条任务调 `ReminderEvaluator`，产出候选槽；
/// 3. **定账**：`OccurrenceLedger.recompute`（先清后落 + `not_needed`）；
/// 4. **交付物理排程**：把「新增 / 取消」两批动作交给 [ReminderAlarmSink]。
///
/// ## 为什么时间一律显式传入
///
/// 与 `LogicalDay` 同一纪律（`12` §12.4.1 末段那个实测缺陷）：求值器若自己读
/// 真实时钟，而调用方用注入时刻判「该不该排」，两个时钟会跨零点分叉。
/// 本文件因此**没有任何无参的「现在」**。
library;

import '../core/logging/app_logger.dart';
import '../core/partner/persona_keys.dart';
import '../data/db/databases.dart';
import '../data/db/task_tables_v2.dart';
import '../data/memory/persona_settings_store.dart';
import '../present/lock_screen_redactor.dart';
import 'logical_day.dart';
import 'reminder_plan_identity.dart';
import 'reminder_occurrence.dart';
import 'reminder_schedule.dart';
import 'task_time.dart';

part 'reminder_apply.dart';
part 'reminder_recompute_report.dart';
part 'reminder_trigger_match.dart';

/// 提醒求值的决策原因**闭集**（契约 `10` §10.2.6；P8 缺陷 8）。
///
/// ## 为什么必须是闭集而不是自由字符串
///
/// `日志/reminders-<date>.log` 是外部读者回答「提醒为何触发或沉默」的
/// **唯一**来源（§10.2.6 原文）。一句「做了点什么」等于没答：读者要知道的是
/// **这一条为什么进了 / 没进排程**。自由字符串会让同一种原因在不同分支里
/// 写成 `skip-no-time` / `no_time` / `skipNoTime`，读者只能按前缀猜。
///
/// 所以：**每个决策点恰好对应一个常量**，且 `reason=<>` 的取值只可能是
/// [all] 里的成员。新增分支必须先在这里加一个成员——编译期就会提醒你。
abstract final class ReminderLogReason {
  /// 判定为可排程且已排上。`decision=scheduled`。
  static const String scheduled = 'scheduled';

  /// 老槽被撤销（重算后不再需要 / 任务改期 / 任务完成）。
  static const String cancelled = 'cancelled';

  /// 槽已在账本里且仍然有效：本轮什么都不做（重算的常态）。
  static const String kept = 'kept';

  /// 求值器判定不排（无日期 / 用户关闭 / 覆盖非法）。
  ///
  /// 具体是哪一种由 `detail=` 带求值器的稳定码
  /// （`skip-no-time` / `skip-off` / `invalid-override`）。
  static const String skippedQuiet = 'skipped-quiet';

  /// 任务已完成或已删除：不排是正确结局，不是遗漏。
  static const String skippedDone = 'skipped-done';

  /// 在窗口外（未到提前量 / 已过点 / 超出向前看范围），等下一轮重算。
  static const String deferred = 'deferred';

  /// 账本落库失败：**一个物理闹钟都没排**（§12.4.2 的 fail-closed）。
  static const String persistFailed = 'persist-failed';

  static const List<String> all = <String>[
    scheduled,
    cancelled,
    kept,
    skippedQuiet,
    skippedDone,
    deferred,
    persistFailed,
  ];
}

/// 一次闹钟排程的**种类**闭集（契约 `12` §12.4.2；W3-3 第 4 条）。
///
/// ## 为什么必须分类
///
/// 同一个物理通道（`dshpartner/task_alarm` → `setAlarmClock`）被三种用途共用，
/// 而到点之后**该做什么完全不同**：
///
/// | 值 | 谁排的 | 到点该做什么 |
/// |---|---|---|
/// | [taskReminder] | `ReminderCoordinator`（任务提醒） | 起锁屏卡（`PartnerWakeActivity`） |
/// | [routineWake] | `RoutineScheduler`（例行任务） | 只发通知，不抢前台 |
/// | [promiseWake] | `OutreachPortImpl.scheduleWake`（「十分钟后叫你」） | 只发通知，不抢前台 |
///
/// 修前 Kotlin 侧没有这一维，三种用途到点**一律起 Activity**：用户设的例行任务
/// 到点会把屏幕顶亮，而它其实只需要一条通知。分类落在排程时就定死，到点
/// 只按值分支——不让原生侧再猜一次。
///
/// ## 为什么是 `abstract final class` 而不是 enum
///
/// 值要**原样过 MethodChannel**（Dart → Kotlin 是字符串）。enum 得配一层
/// `name`/`byName` 转换，而转换点正是「未知值怎么办」的漏点；字符串常量
/// 直接比对，未知值就如实是未知值，由 Kotlin 侧拒。
abstract final class AlarmKind {
  /// 任务提醒到点（`task_reminders` 表的槽）。
  static const String taskReminder = 'task_reminder';

  /// 例行任务到点（`routines` 表）。
  static const String routineWake = 'routine_wake';

  /// 「稍后叫你」这类承诺到点（`SpeakPromiseLedger`）。
  static const String promiseWake = 'promise_wake';

  /// 闭集全集（顺序即文档顺序）。
  static const List<String> all = <String>[
    taskReminder,
    routineWake,
    promiseWake,
  ];

  /// 是不是闭集里的值。**只做判定，不做兜底**：未知值不许被静默改成默认。
  static bool isKnown(String? value) => value != null && all.contains(value);
}

/// 物理排程的接收方（生产实现走 MethodChannel；单测用内存假体）。
///
/// **为什么抽成接口**：`setAlarmClock` 必须真机验证，但「求值 → 该排哪些槽」
/// 是纯逻辑。分开后，槽的正确性可以穷举测试，而物理通道只需要一条实测。
abstract class ReminderAlarmSink {
  /// 排一个槽。返回稳定码（`ok` 表示已排上）。
  ///
  /// **返回码而不是抛异常**：一个槽排不上不该让整轮重算失败——
  /// 那会让其余任务的提醒一起消失。
  ///
  /// [alarmKind] **必填**（[AlarmKind] 闭集）：给默认值等于替调用方裁一次
  /// 「这是哪种闹钟」，而三种用途的默认值没有任何一个是显然的。必填让漏传
  /// 在编译期就红，而不是到点才发现例行任务顶亮了屏幕。
  Future<String> schedule({
    required int alarmKey,
    required DateTime triggerAt,
    required String occurrenceId,
    required String title,
    required String body,
    required String alarmKind,
  });

  /// 取消一个槽（取消不存在的槽必须无害）。
  Future<void> cancel({required int alarmKey});
}

/// 提醒默认值的读取口（`personas/<personaKey>/reminder_defaults.yaml`）。
///
/// 契约 §12.4.1 的「物理归属定案」：默认值归伙伴域 MD 体系，
/// 不是任务列、也不是设置项的数据库行。
abstract class ReminderDefaultsReader {
  Future<ReminderDefaults> read(String personaKey);
}

/// 逻辑日设置的读取口（与提醒默认值同源：都归伙伴域设置）。
abstract class LogicalDaySettingsReader {
  Future<LogicalDaySettings> read(String personaKey);
}

/// 空实现：**缺省不猜**。
///
/// 读不到默认值时用 `ReminderDefaults.standard`（准点 + 09:00），
/// 那是契约给的缺省结构，不是编出来的值。读不到逻辑日设置时用「关闭」——
/// 关闭意味着按物理日批量，这是行为上最保守的一侧（不会把昨天的事算到今天）。
class AbsentReminderDefaultsReader implements ReminderDefaultsReader {
  const AbsentReminderDefaultsReader();

  @override
  Future<ReminderDefaults> read(String personaKey) async =>
      ReminderDefaults.standard;
}

class AbsentLogicalDaySettingsReader implements LogicalDaySettingsReader {
  const AbsentLogicalDaySettingsReader();

  @override
  Future<LogicalDaySettings> read(String personaKey) async =>
      const LogicalDaySettings();
}

/// 真读磁盘的提醒默认值读取口（`personas/<personaKey>/reminder_defaults.yaml`）。
///
/// ## 为什么包一层而不是让协调器直接读文件
///
/// 协调器是纯求值器（时间一律显式传入、零 IO）。把文件 IO 塞进去会让
/// 「同一个 now 求两次结果不同」变成可能，也让它的测试必须准备文件系统。
/// 这一层只做一件事：把 [PersonaSettingsStore] 的读取结果交给协调器。
///
/// ## 读失败不抛
///
/// 存储层已经回落并留了日志；这里再包一层 try 是防「存储层之外的意外」
/// （路径监狱实现换了、根目录不可达）把整轮提醒求值打断——提醒失败不该
/// 让任务列表也刷不出来。
class FileReminderDefaultsReader implements ReminderDefaultsReader {
  const FileReminderDefaultsReader(this.store);

  final PersonaSettingsStore store;

  @override
  Future<ReminderDefaults> read(String personaKey) async {
    try {
      return await store.readReminderDefaults(personaKey);
    } catch (error) {
      AppLogger.instance.w(
        '提醒默认值读取异常 kind=${AppLogger.summarizeError(error)}',
        tag: LogTag.ui,
      );
      return ReminderDefaults.standard;
    }
  }
}

/// 真读磁盘的逻辑日设置读取口（与提醒默认值同文件）。
///
/// 读不到时回落「关闭 + 4 点」：关闭意味着按物理日批量，这是行为上
/// 最保守的一侧（不会把昨天的事算到今天）。
class FileLogicalDaySettingsReader implements LogicalDaySettingsReader {
  const FileLogicalDaySettingsReader(this.store);

  final PersonaSettingsStore store;

  @override
  Future<LogicalDaySettings> read(String personaKey) async {
    try {
      return await store.readLogicalDay(personaKey);
    } catch (error) {
      AppLogger.instance.w(
        '逻辑日设置读取异常 kind=${AppLogger.summarizeError(error)}',
        tag: LogTag.ui,
      );
      return const LogicalDaySettings();
    }
  }
}

/// 提醒编排器（**唯一的生产求值入口**）。
class ReminderCoordinator {
  ReminderCoordinator({
    required this.taskDatabase,
    required this.ledger,
    required this.defaultsReader,
    required this.logicalDayReader,
    required this.sink,
    this.personaKey = PartnerPersonaKeys.dafeiyu,
    this.maxLookahead = const Duration(days: 7),
  });

  final TaskDatabase taskDatabase;

  /// 内存账本（唯一性 + 处置语义的判定体）。
  final OccurrenceLedger ledger;

  final ReminderDefaultsReader defaultsReader;
  final LogicalDaySettingsReader logicalDayReader;
  final ReminderAlarmSink sink;

  /// 当前 persona（提醒默认值按 persona 隔离）。
  final String personaKey;

  /// 向前看多远。默认 7 天：
  ///
  /// 太短会让「下周三的会议」永远排不上；太长会让系统闹钟与实际不符
  /// （用户改期后要等到重算才发现）。7 天覆盖了绝大多数现实提醒，
  /// 且每次任务写、改设置、冷启动都会重算（§12.4.1 三路入口）。
  final Duration maxLookahead;

  bool get _carriesScheduleVersion => sink is ReminderVersionedAlarmSink;

  /// 重算一次（三路入口共用）。
  ///
  /// [now] 必须显式传入（见文件头「为什么时间一律显式传入」）。
  ///
  /// 返回的报告里同时给出「该排哪些」「该取消哪些」——**物理动作由调用方执行**，
  /// 这样本方法可以在单测里逐条断言而不碰系统闹钟。
  Future<ReminderRecomputeReport> recompute({
    required RecomputeEntry entry,
    required DateTime now,
  }) async {
    final ReminderDefaults defaults = await defaultsReader.read(personaKey);
    final LogicalDaySettings logical = await logicalDayReader.read(personaKey);

    final List<TaskRow> tasks = await _liveTasks();

    final Map<String, PlannedReminder> planned = <String, PlannedReminder>{};
    final Map<String, int> skipped = <String, int>{};
    final List<ReminderSlot> candidates = <ReminderSlot>[];
    final List<TaskRow> allDay = <TaskRow>[];
    // Android 每个任务只有一个物理闹钟。已成功排入的延期留在候选中，
    // 此处不重新排钟；删除、完成、关闭或改期后不再保留，统一走撤销路径。
    final Map<int, ReminderOccurrence> snoozes = <int, ReminderOccurrence>{
      for (final ReminderOccurrence row in ledger.rows.values)
        if (row.snoozeSourceKey != null &&
            row.disposition == null &&
            row.triggerAt.isAfter(now))
          row.taskId ?? 0: row,
    };

    for (final TaskRow t in tasks) {
      // **终态任务也要过一遍决策点**（P8 缺陷 8）：旧实现在 SQL 里就把它们
      // 过滤掉了，于是「这条任务为什么不响」在日志里根本没有对应行——
      // 读者无法区分「任务已完成所以不响」与「导出漏了那条求值」。
      if (t.status != 'pending') {
        _bump(skipped, 'task-terminal');
        _logReminder(
          reason: ReminderLogReason.skippedDone,
          entry: entry,
          at: now,
          taskId: t.id,
          detail: 'status=${t.status}',
        );
        continue;
      }
      final TaskTime time = timeOf(t);
      final ReminderOverride? override = await _overrideOf(t.id);
      final ReminderEvalInput input = ReminderEvalInput(
        time: time,
        override: override,
        defaults: defaults,
      );
      final ReminderDecision decision = ReminderEvaluator.decide(input);
      if (decision != ReminderDecision.schedule) {
        _bump(skipped, decision.wire);
        _logReminder(
          reason: ReminderLogReason.skippedQuiet,
          entry: entry,
          at: now,
          taskId: t.id,
          detail: decision.wire,
        );
        continue;
      }
      switch (time.kind) {
        case TaskTimeKind.allDay:
          allDay.add(t);
        case TaskTimeKind.timed:
        case TaskTimeKind.range:
          // ---- 有具体时刻：一条任务一个槽 ----
          final DateTime? at = ReminderEvaluator.triggerAt(input);
          if (at == null) {
            _bump(skipped, 'trigger-at-null');
            _logReminder(
              reason: ReminderLogReason.skippedQuiet,
              entry: entry,
              at: now,
              taskId: t.id,
              detail: 'trigger-at-null',
            );
            break;
          }
          final ReminderOccurrence? snooze = snoozes[t.id];
          if (snooze != null &&
              (snooze.snoozeSourceKey ==
                      ReminderSlot.keyForAt(taskId: t.id, at: at) ||
                  (snooze.snoozeSourceKey!.isEmpty && !at.isAfter(now)))) {
            candidates.add(
              ReminderSlot(
                at: snooze.triggerAt,
                channel: snooze.channel,
                taskId: t.id,
                taskIds: <int>{t.id},
              ),
            );
            break;
          }
          if (!_withinWindow(at, now)) {
            final String why = _windowReason(at, now);
            _bump(skipped, why);
            _logReminder(
              reason: ReminderLogReason.deferred,
              entry: entry,
              at: now,
              taskId: t.id,
              detail: why,
              triggerAt: at,
            );
            break;
          }
          final ReminderSlot slot = ReminderSlot(
            defaultStartMs: override == null
                ? t.plannedStart?.millisecondsSinceEpoch
                : null,
            at: at,
            channel: SlotChannel.singleTask,
            taskId: t.id,
            taskIds: <int>{t.id},
            scheduleVersion: _carriesScheduleVersion
                ? ReminderPlanFingerprint.timed(
                    task: t,
                    override: override,
                    defaults: defaults,
                    logical: logical,
                    at: at,
                  )
                : null,
          );
          candidates.add(slot);
          // **锁屏脱敏前置**（契约 `07` §7.8.5 PR2；审计 A8-01 P0）。
          //
          // 修前这里直接 `title: _titleOf(t)` —— 用户任务标题原文一路
          // 传到 `TaskAlarmChannel` → `AlarmReceiver.kt` →
          // `PartnerWakeActivity.EXTRA_TITLE`，**明文上锁屏**。
          // 任务名叫「密码是 abc123」就会出现在锁屏卡上。
          //
          // 而 `LockScreenRedactor` 当时只在 `WakeScheduler`
          // 被调用——那是唤醒链，不是提醒主路径。所以脱敏对主路径从未生效。
          //
          // 契约原文：「occurrence 快照写入时必须已脱敏（redaction 前置）；
          // 锁屏侧**不做二次判断**」。这里就是写入侧。
          final ({RedactedText title, RedactedText body}) redacted =
              LockScreenRedactor.redactOccurrence(
                title: _titleOf(t),
                body: _bodyOf(t),
              );
          planned[slot.uniqueKey] = PlannedReminder(
            slot: slot,
            title: redacted.title.text,
            body: redacted.body.text,
          );
        case TaskTimeKind.none:
          _bump(skipped, ReminderDecision.skipNoTime.wire);
          _logReminder(
            reason: ReminderLogReason.skippedQuiet,
            entry: entry,
            at: now,
            taskId: t.id,
            detail: ReminderDecision.skipNoTime.wire,
          );
      }
    }

    // ---- 全天任务：一条批量槽（按逻辑日）----
    final ReminderOccurrence? batchSnooze = snoozes[0];
    if (batchSnooze != null &&
        allDay.any((TaskRow task) => batchSnooze.taskIds.contains(task.id))) {
      candidates.add(
        ReminderSlot(
          at: batchSnooze.triggerAt,
          channel: SlotChannel.allDayBatch,
          taskIds: batchSnooze.taskIds,
          scheduleVersion:
              batchSnooze.scheduleVersion ??
              (_carriesScheduleVersion
                  ? ReminderPlanFingerprint.batch(
                      tasks: <TaskRow>[
                        for (final TaskRow task in allDay)
                          if (batchSnooze.taskIds.contains(task.id)) task,
                      ],
                      defaults: defaults,
                      logical: logical,
                      at: batchSnooze.triggerAt,
                    )
                  : null),
        ),
      );
    } else if (allDay.isNotEmpty) {
      final DateTime? batchMoment = _batchMomentFor(
        allDay: allDay,
        now: now,
        logical: logical,
        defaults: defaults,
      );
      if (batchMoment == null) {
        _bump(skipped, 'batch-day-resolved-to-none');
        _logReminder(
          reason: ReminderLogReason.skippedDone,
          entry: entry,
          at: now,
          detail: 'batch-day-resolved-to-none',
          count: allDay.length,
        );
      } else if (!_withinWindow(batchMoment, now)) {
        final String why = _windowReason(batchMoment, now);
        _bump(skipped, why);
        _logReminder(
          reason: ReminderLogReason.deferred,
          entry: entry,
          at: now,
          detail: why,
          triggerAt: batchMoment,
          count: allDay.length,
        );
      } else {
        // **批量槽只覆盖真正落在这一逻辑日的任务**：把所有全天任务塞进任何
        // 一条批量槽，会让「明天的生日」在今天早上被叫一次。
        final List<TaskRow> today = <TaskRow>[
          for (final TaskRow t in allDay)
            if (_sameDay(_allDayDateOf(t, logical), batchMoment)) t,
        ];
        if (today.isEmpty) {
          _bump(skipped, 'no-all-day-task-in-batch-day');
          _logReminder(
            reason: ReminderLogReason.skippedDone,
            entry: entry,
            at: now,
            detail: 'no-all-day-task-in-batch-day',
            triggerAt: batchMoment,
            count: allDay.length,
          );
        } else {
          final ReminderSlot slot = ReminderSlot(
            at: batchMoment,
            channel: SlotChannel.allDayBatch,
            taskIds: <int>{for (final TaskRow t in today) t.id},
            scheduleVersion: _carriesScheduleVersion
                ? ReminderPlanFingerprint.batch(
                    tasks: today,
                    defaults: defaults,
                    logical: logical,
                    at: batchMoment,
                  )
                : null,
          );
          candidates.add(slot);
          planned[slot.uniqueKey] = PlannedReminder(
            slot: slot,
            title: '今天的安排',
            body: '有 ${today.length} 个全天任务',
          );
        }
      }
    }

    // ---- 账本重算（先清后落 + not_needed）----
    final OccurrencePlan occurrencePlan = ledger.recompute(
      entry: entry,
      candidates: candidates,
      now: now,
    );

    // **计划里被账本丢弃的槽也不能排**：账本才是唯一性的裁决者，
    // 排程侧若照自己的 candidates 排，就等于绕过唯一性。
    final Map<String, PlannedReminder> effective = <String, PlannedReminder>{
      for (final MapEntry<String, PlannedReminder> e in planned.entries)
        if (occurrencePlan.created[e.key] case final ReminderSlot slot)
          e.key: PlannedReminder(
            slot: slot,
            title: e.value.title,
            body: e.value.body,
          ),
    };

    // ---- 账本裁决的结局各记一行（缺陷 8 的「决策点」在这里）----
    //
    // **`scheduled` 不在这里记**：本方法只算「该排哪些」，物理排程与落库
    // 在 [recomputeAndApply]。在这记 `scheduled` 会让「只重算没应用」的
    // 调用方也留下一行「已排程」——日志与事实不符比没有日志更坏。
    for (final String key in occurrencePlan.cancelledKeys) {
      _logReminder(
        reason: ReminderLogReason.cancelled,
        entry: entry,
        at: now,
        occurrenceKey: key,
        detail: occurrencePlan.notNeededKeys.contains(key)
            ? 'not-needed'
            : 'no-longer-candidate',
      );
    }
    // 候选里没进 `created` 但在账本里仍然活跃的那些：本轮既没排也没取消。
    for (final String key in planned.keys) {
      if (occurrencePlan.created.containsKey(key)) continue;
      if (occurrencePlan.cancelledKeys.contains(key)) continue;
      _logReminder(
        reason: ReminderLogReason.kept,
        entry: entry,
        at: now,
        occurrenceKey: key,
      );
    }

    return ReminderRecomputeReport(
      entry: entry,
      scheduled: effective,
      cancelledKeys: occurrencePlan.cancelledKeys,
      notNeededKeys: occurrencePlan.notNeededKeys,
      skipped: skipped,
      rejectedDuplicates: occurrencePlan.rejectedDuplicates.length,
      persistError: null,
    );
  }

  // ---------------------------------------------------------------------------
  // 内部
  // ---------------------------------------------------------------------------

  /// 全部未删任务（**含已完成**）。
  ///
  /// 不在 SQL 里过滤 `status='pending'`：那样「已完成所以不响」这条决策
  /// 在 `reminders-<date>.log` 里没有任何对应行（P8 缺陷 8），读者只能靠
  /// 「tasks.md 里它完成了」反推。终态判定挪到求值循环里，走同一个
  /// `reason=skipped-done` 记录点。
  Future<List<TaskRow>> _liveTasks() => (taskDatabase.select(
    taskDatabase.tasks,
  )..where((Tasks t) => t.deletedAt.isNull())).get();

  /// 往 `日志/reminders-<date>.log` 追加一行（契约 `10` §10.2.6；P8 缺陷 8）。
  ///
  /// ## 字段口径
  ///
  /// | 字段 | 含义 |
  /// |---|---|
  /// | `reason` | [ReminderLogReason] 的闭集成员——**这个决策点的结论** |
  /// | `entry` | 本次重算的入口（`cold-start` / `settings-changed` / `task-changed`） |
  /// | `taskId` / `occurrenceKey` | 稳定 ID（不含标题、不含正文） |
  /// | `detail` | 求值器/账本的稳定码（`skip-off`、`trigger-at-past`…） |
  /// | `triggerAt` | 该槽的应响时刻（带偏移，与行时间戳同形） |
  /// | `count` | 覆盖任务数（批量槽用） |
  ///
  /// ## 为什么时间戳用调用方给的 [at] 而不是 `DateTime.now()`
  ///
  /// 本文件整条纪律是「**没有任何无参的现在**」（见文件头）：求值、窗口判断、
  /// 账本时刻全部由调用方注入，否则「补算」与「实时算」会跨零点分叉。
  /// 日志的时间戳与**文件名日期戳**同属这条链——用 `DateTime.now()` 会让
  /// 「重算的是 11-06 的窗口、写进 11-07 的文件」：导出按窗口取 11-06 的
  /// 文件，取到的却是空文件。
  ///
  /// ## 不记什么
  ///
  /// **不记标题与正文**（`AGENTS` §9、契约 `13` §13.5 L1）。提醒文案是
  /// 用户内容，日志要能整份外传。
  void _logReminder({
    required String reason,
    required RecomputeEntry entry,
    required DateTime at,
    int? taskId,
    String? occurrenceKey,
    String? detail,
    DateTime? triggerAt,
    int? count,
  }) {
    assert(
      ReminderLogReason.all.contains(reason),
      'reason=$reason 不在闭集内（见 ReminderLogReason.all）',
    );
    AppLogger.instance.audit(
      AuditLogChannel.reminders,
      'reminder.decide',
      <String, String>{
        'reason': reason,
        'entry': entry.wire,
        'occurrenceKey': ?occurrenceKey,
        if (taskId != null) 'taskId': '$taskId',
        'detail': ?detail,
        if (triggerAt != null)
          'triggerAt': AppLogger.formatLogTimestamp(triggerAt),
        if (count != null) 'count': '$count',
      },
      at: at,
    );
  }

  Future<ReminderOverride?> _overrideOf(int taskId) async {
    final TaskReminderOverrideRow? row =
        await (taskDatabase.select(taskDatabase.taskReminderOverrides)
              ..where((TaskReminderOverrides t) => t.taskId.equals(taskId)))
            .getSingleOrNull();
    if (row == null) return null;
    final ReminderMode? mode = ReminderMode.tryParse(row.mode);
    if (mode == null) {
      // 库层 CHECK 保证了不会走到这里；真走到说明数据被外部改过。
      // 返回一个**形态非法**的覆盖（而不是 null），让求值器按
      // `invalid-override` 拒绝——「配置读不懂」不该被当成「没配置」。
      return ReminderOverride(
        taskId: '$taskId',
        mode: ReminderMode.defaultMode,
        leadMinutes: 1,
      );
    }
    return ReminderOverride(
      taskId: '$taskId',
      mode: mode,
      leadMinutes: row.leadMinutes,
      fixedTime: row.fixedTime,
      updatedAt: row.updatedAt,
    );
  }

  static TaskTime timeOf(TaskRow t) => TaskTime(
    plannedStart: t.plannedStart?.toIso8601String(),
    plannedEnd: t.plannedEnd?.toIso8601String(),
    isRecurring: t.recurrence != null,
  );

  /// 全部任务的批量时刻：取**最早那条仍在未来的**那一个逻辑日的批量时刻。
  ///
  /// 只排一个批量槽的理由：契约说「一次批量提醒当天所有未到点任务」。
  /// 多天各排一条会让同一个早晨响多次，而用户只想要一句「今天有 3 件事」。
  ///
  /// **批量时刻已经过去时返回 null，不补投**（§12.4.1：批量时刻之后
  /// 新建/改期的全天任务在下一批或按专属时刻补投，**不追溯弹旧批**）。
  /// 补投的后果是用户下午 3 点收到一句「今天早上 9 点你有 3 件事」，
  /// 而那三件事现在只能算逾期——那不是提醒，是指责。
  DateTime? _batchMomentFor({
    required List<TaskRow> allDay,
    required DateTime now,
    required LogicalDaySettings logical,
    required ReminderDefaults defaults,
  }) {
    final List<DateTime> days = <DateTime>[
      for (final TaskRow t in allDay) _allDayDateOf(t, logical),
    ]..sort();
    for (final DateTime day in days) {
      final DateTime moment = LogicalDay.batchMomentFor(
        now: DateTime(day.year, day.month, day.day, 12),
        settings: logical,
        alldayTime: defaults.alldayTime,
      );
      if (moment.isAfter(now)) return moment;
    }
    return null;
  }

  /// 一条全天任务的归属日（按逻辑日归一）。
  static DateTime _allDayDateOf(TaskRow t, LogicalDaySettings logical) {
    final DateTime? start = t.plannedStart;
    if (start == null) return DateTime(1970);
    return LogicalDay.logicalTodayAt(
      DateTime(start.year, start.month, start.day, 12),
      logical,
    );
  }

  bool _withinWindow(DateTime at, DateTime now) =>
      at.isAfter(now) && at.isBefore(now.add(maxLookahead));

  static String _windowReason(DateTime at, DateTime now) {
    if (!at.isAfter(now)) return 'trigger-at-past';
    return 'beyond-lookahead';
  }

  static bool _sameDay(DateTime a, DateTime b) =>
      a.year == b.year && a.month == b.month && a.day == b.day;

  static void _bump(Map<String, int> map, String key) =>
      map[key] = (map[key] ?? 0) + 1;

  /// 文案：**标题原样，正文只放时间形态**（不放用户正文）。
  ///
  /// 锁屏/通知上出现用户正文是隐私事故（`07` §7.8.5）。正文只给
  /// 「今天 09:00」这类由事实推出的描述。
  static String _titleOf(TaskRow t) =>
      t.title.trim().isEmpty ? '未命名任务' : t.title.trim();

  /// 到点卡与稍后重排共用的事实正文（只由时间形态推出，不含用户正文）。
  ///
  /// 稍后重排走的是另一条入口（锁屏卡点「稍后」），它拿不到这里的
  /// [PlannedReminder]，所以必须能单独算出同一句话；两处各写一遍的后果是
  /// 首响有「14:00 开始」、续响只剩标题。
  static String factOf(TaskRow t) => _bodyOf(t);

  static String _bodyOf(TaskRow t) {
    final TaskTime time = timeOf(t);
    switch (time.kind) {
      case TaskTimeKind.allDay:
        return '今天（全天）';
      case TaskTimeKind.timed:
        final DateTime? start = time.parsedStart;
        if (start == null) return '到点了';
        return '${_two(start.hour)}:${_two(start.minute)} 开始';
      case TaskTimeKind.range:
        final DateTime? start = time.parsedStart;
        final DateTime? end = time.parsedEnd;
        if (start == null || end == null) return '到点了';
        return '${_two(start.hour)}:${_two(start.minute)}–'
            '${_two(end.hour)}:${_two(end.minute)}';
      case TaskTimeKind.none:
        return '到点了';
    }
  }

  static String _two(int v) => v.toString().padLeft(2, '0');
}
