/// 提醒 occurrence 账本表（契约 `12` §12.4.2 的 2026-11-03 补齐段；验收 T4）。
///
/// ## 它是什么、不是什么
///
/// **是**：`旧契约:65` 归属行判给 `PartnerDatabase` 的「提醒 occurrence/attempt
/// 与投递处置」账本——追加流水，回答「这件事发生过什么」。
///
/// **不是**：排程。槽活在 `business/reminder_schedule.dart` 的内存模型里，
/// 每次重算由求值器重建。把两者合成一张表会让「清账本」误删待响排程。
///
/// ## 唯一性落在库层，不只是代码层
///
/// §12.4.2 首句「每个任务在每个触发点只允许一条排程」如果是纯代码判据，
/// 那么「绕过 service 直写库」就能造出第二条——而那正是这类缺陷的历史形态
/// （旧工程 `task_alarms` 与通知双通道各记一份，同一任务响两次）。
/// 所以 `occurrence_key` 必须带**唯一索引**，让第二条在 INSERT 时就被拒。
///
/// ## 处置闭集（五值）
///
/// `delivered` / `coalesced` / `not_needed` / `dismissed` / `snoozed`
/// （与 `DeliveryDisposition` 逐字一致，见 `business/reminder_schedule.dart`）。
///
/// **`coalesced` 与 `not_needed` 不得混用**（§12.4.2 原文）——CHECK 只保证
/// 值在闭集内，「哪个场景产出哪个码」由 `OccurrenceLedger` 的两条分离路径保证。
library;

import 'package:drift/drift.dart';

/// `reminder_occurrences`：提醒 occurrence 账本（§12.4.2 补齐段）。
///
/// **落在 `dshpartner_partner`**（伙伴域）：`旧契约:65` 的归属行明写
/// 「G 起由 PartnerDatabase 伙伴排程持有」，与 §12.4.1 把提醒默认值
/// 定案归伙伴域是同一条理由——提醒是伙伴的行为，不是任务的属性。
///
/// **数据类叫 `ReminderOccurrenceRow` 而不是默认的 `ReminderOccurrence`**：
/// 后者已被业务层的 occurrence 模型占用（`business/reminder_occurrence.dart`），
/// 同名会让「库行」与「领域对象」在 import 处二义。两者是不同东西——
/// 行是存储形态（秒级 int、JSON 串），领域对象是判定形态（`DateTime`、`Set<int>`）。
@DataClassName('ReminderOccurrenceRow')
class ReminderOccurrences extends Table {
  /// occurrence 身份（主键）。
  TextColumn get id => text()();

  /// **唯一键**：`<taskId 或 batch>@<分钟归一触发时刻>`。
  ///
  /// 唯一索引在 `databases.dart` 的 `onCreate` 里建（Drift 表定义表达不出
  /// 「单列唯一」，与 `worker_assignments.session_id` 同一处手法）。
  TextColumn get occurrenceKey => text()();

  /// 单任务槽的任务 id；**全天批量槽为 null**（槽模型同 §12.4.1）。
  IntColumn get taskId => integer().nullable()();

  /// 该槽覆盖的任务 id 集合（JSON 数组）。
  ///
  /// **为什么批量槽要存集合而不是只存 channel**：`07` §7.13.3 的归并判据是
  /// 「同 kind 且同 sourceId」；批量槽的 sourceId 就是「当天覆盖了哪些任务」，
  /// 只存 channel 会让两个不同批次被误判成同一 source。
  TextColumn get taskIdsJson => text().withDefault(const Constant('[]'))();

  /// `single-task` / `all-day-batch`（§12.4.1 的 `channel` 列）。
  TextColumn get channel => text()();

  /// 触发时刻（UTC 秒）。**分钟归一是唯一性的一部分**：
  /// 同一分钟内的两次到期是同一个触发点。
  IntColumn get triggerAt => integer()();

  /// 处置闭集五值。**可空**：`NULL` = 已排程、尚未发生任何投递处置。
  ///
  /// **可空不是松懈**：五值闭集描述「处置发生过什么」，而「还没发生」
  /// 不是一个处置。硬塞一个值进去（首版塞了 `delivered`）会让
  /// 「规则取消 → 记 `not_needed`」这条契约判据永远失效——单测当场抓到。
  TextColumn get disposition => text().nullable()();

  /// 投递尝试次数（**只计数，不含正文**——`09` 证据纪律）。
  IntColumn get attemptCount => integer().withDefault(const Constant(0))();

  /// 首次待决时刻（`07` §7.13.3 归并要「保留最早 `firstPendingAt`」）。
  IntColumn get firstPendingAt => integer().nullable()();

  /// 事实最后一次更新时刻。
  IntColumn get lastUpdatedAt => integer()();

  /// 落账时刻。
  IntColumn get createdAt => integer()();

  @override
  Set<Column<Object>> get primaryKey => <Column<Object>>{id};

  @override
  List<String> get customConstraints => <String>[
    // 处置五值闭集（与 DeliveryDisposition 逐字一致）；NULL 合法（未处置）。
    "CHECK (disposition IS NULL OR disposition IN ('delivered','coalesced',"
        "'not_needed','dismissed','snoozed'))",
    // 通道二值闭集（与 SlotChannel 逐字一致）。
    "CHECK (channel IN ('single-task','all-day-batch'))",
    // 单任务槽必须有 taskId；批量槽必须没有（槽模型 §12.4.1 的形态约束）。
    "CHECK ((channel = 'single-task' AND task_id IS NOT NULL) "
        "OR (channel = 'all-day-batch' AND task_id IS NULL))",
    'CHECK (attempt_count >= 0)',
  ];
}
