/// occurrence 账本的落库实现（契约 `12` §12.4.2 补齐段；验收 T4）。
///
/// ## 为什么账本要落库，而不是只在内存里
///
/// `OccurrenceLedger` 是纯内存的（好测试），但它记的是**投递历史**：
/// 「这个任务这个时刻已经被叫过一次了」必须活过进程重启，否则冷启动重算
/// 会把同一触发点再响一次——而用户无法解释「为什么刚响过又响」。
///
/// ## 三条纪律
///
/// 1. **先取消、后落**（§12.4.1）：同一事务里先删旧键再插新行。
///    顺序反了会在中间留下「新旧两条同时在」的窗口。
/// 2. **唯一索引兜底**（§12.4.2 首句）：`occurrence_key` 有唯一索引，
///    绕过本类直写库也会在 INSERT 时被拒。本类不依赖调用方记得去重。
/// 3. **`coalesced` 与 `not_needed` 的产地分离**：本类只**写**处置，
///    判定由 `OccurrenceLedger` 的两条分离路径产出（见该文件注释）。
///    仓储层不做语义判断，那会让同一判据有两份实现。
library;

import 'package:drift/drift.dart';

import '../../business/reminder_occurrence.dart';
import '../../business/reminder_schedule.dart';
import '../db/databases.dart';
import '../db/reminder_tables.dart';

/// 一次账本重算的落库结果。
class OccurrencePersistResult {
  const OccurrencePersistResult({
    required this.cancelled,
    required this.inserted,
    required this.notNeeded,
    this.error,
  });

  /// 被取消的旧键数量。
  final int cancelled;

  /// 新落的行数。
  final int inserted;

  /// 记 `not_needed` 的行数。
  final int notNeeded;

  /// 落库失败时的异常类型名（**不记正文**，`09` 证据纪律）。
  final String? error;

  bool get ok => error == null;

  Map<String, Object?> toJson() => <String, Object?>{
    'cancelled': cancelled,
    'inserted': inserted,
    'notNeeded': notNeeded,
    if (error != null) 'error': error,
  };
}

/// occurrence 账本仓储（**唯一写入口**）。
class ReminderOccurrenceStore {
  ReminderOccurrenceStore({required this.database});

  final PartnerDatabase database;

  /// 重算并落库（**先取消、后落，同一事务**）。
  ///
  /// [plan] 来自 `OccurrenceLedger.recompute`。
  ///
  /// **事务失败时两侧都不落**（与 §12.4.1 的「完成续环」同一条纪律）：
  /// 取消与插入要么都成、要么都不成，不留「旧槽删了、新槽没落」的空窗。
  Future<OccurrencePersistResult> persistPlan(
    OccurrencePlan plan, {
    required DateTime now,
  }) async {
    final int nowMs = now.millisecondsSinceEpoch;
    int cancelledCount = 0;
    int insertedCount = 0;
    int notNeededCount = 0;
    try {
      await database.transaction(() async {
        // ---- 步骤 1：先取消（删旧键） ----
        for (final String key in plan.cancelledKeys) {
          await (database.delete(database.reminderOccurrences)
                ..where((ReminderOccurrences t) => t.occurrenceKey.equals(key)))
              .go();
          cancelledCount++;
        }
        // ---- 步骤 2：记 not_needed 的处置（重新插入一行，保留处置码） ----
        //
        // **行由 plan 自带**（`notNeededRows`），仓储不必回头去查。
        // 首版要求调用方先 `prepareNotNeeded`，忘了就静默丢记录——已改掉。
        for (final MapEntry<String, ReminderOccurrence> e
            in plan.notNeededRows.entries) {
          await _insertRow(e.value, nowMs: nowMs);
          notNeededCount++;
        }
        // ---- 步骤 2.5：还原仍然有效的旧行（新排程失败时用）----
        //
        // 原样写回，连处置一起：这些行是「判定为仍然有效」的提醒，
        // 系统里那条旧闹钟也还在，账本必须与它一致。
        for (final ReminderOccurrence row in plan.restoreRows) {
          await (database.delete(database.reminderOccurrences)..where(
                (t) =>
                    t.occurrenceKey.equals(row.occurrenceKey) &
                    t.disposition.equals(DeliveryDisposition.notNeeded.wire),
              ))
              .go();
          await _insertRow(row, nowMs: nowMs);
          insertedCount++;
        }
        // ---- 步骤 3：后落新行 ----
        for (final MapEntry<String, ReminderSlot> e in plan.created.entries) {
          final ReminderSlot slot = e.value;
          // 带版本的新计划可以替换同键旧计划；旧接入不携版本时只替换
          // not_needed 历史行，真实主键碰撞仍由唯一索引拒绝。
          final delete = database.delete(database.reminderOccurrences)
            ..where(
              slot.scheduleVersion != null
                  ? (t) => t.occurrenceKey.equals(e.key)
                  : (t) =>
                        t.occurrenceKey.equals(e.key) &
                        t.disposition.equals(
                          DeliveryDisposition.notNeeded.wire,
                        ),
            );
          await delete.go();
          await _insertRow(
            ReminderOccurrence(
              occurrenceKey: e.key,
              channel: slot.channel,
              triggerAt: slot.at,
              // **新落行不带处置**（`null` = 已排程、尚未投递）。
              //
              // 这里曾经写 `DeliveryDisposition.delivered`，与
              // `OccurrenceLedger.recompute` 的口径不一致，后果是
              // **`not_needed` 在落库路径上永远不可达**：任何被取消的槽
              // 都已经是「已投递过」，账本里查不到「这个任务为什么没响」。
              // 内存账本那边改对了、存储这边漏改，是一个「两处同一判据」
              // 的典型漂移——现在两侧同源（都取自 plan 的语义）。
              disposition: null,
              taskId: slot.taskId,
              defaultStartMs: slot.defaultStartMs,
              taskIds: slot.taskIds,
              attemptCount: 0,
              firstPendingAt: now,
              scheduleVersion: slot.scheduleVersion,
            ),
            nowMs: nowMs,
          );
          insertedCount++;
        }
      });
    } catch (error) {
      // 只记异常类型名，不记 toString（异常文本常带用户内容与路径）。
      return OccurrencePersistResult(
        cancelled: 0,
        inserted: 0,
        notNeeded: 0,
        error: error.runtimeType.toString(),
      );
    }
    return OccurrencePersistResult(
      cancelled: cancelledCount,
      inserted: insertedCount,
      notNeeded: notNeededCount,
    );
  }

  /// `not_needed` 行的暂存（**已废弃**：行现在由 [OccurrencePlan.notNeededRows]
  /// 自带）。保留这个方法只为不破坏既有调用点；新代码不应使用。
  @Deprecated('行由 OccurrencePlan.notNeededRows 自带，不需要预登记')
  void prepareNotNeeded(ReminderOccurrence row) {
    _pendingNotNeeded[row.occurrenceKey] = row;
  }

  /// 清空暂存（已废弃，见 [prepareNotNeeded]）。
  @Deprecated('行由 OccurrencePlan.notNeededRows 自带，不需要清暂存')
  void resetNotNeeded() => _pendingNotNeeded.clear();

  /// 已废弃的暂存容器（只为让 [prepareNotNeeded] 的兼容签名可编译）。
  final Map<String, ReminderOccurrence> _pendingNotNeeded =
      <String, ReminderOccurrence>{};

  // 行主键用于区分来源，业务唯一键仍为 ReminderSlot.keyForAt。
  // 只保存校验过的排程键，不把标题或任意外部字符串写入行身份。
  static String _snoozePrefix(String key) => 'snooze:$key/';

  /// 仅在物理「稍后」排程已成功后调用。旧槽和新槽在同一事务切换。
  ///
  /// [taskIds] 只给批量槽用：来源记录里那一批任务在当前仍然有效的那部分。
  /// 不给时按单任务处理（批量槽没有单条任务可推）。
  ///
  /// 返回 `null` 表示这一笔真的落上了；否则返回稳定码，**调用方不得报成功**：
  ///
  /// | 码 | 含义 |
  /// |---|---|
  /// | `already-snoozed` | 同一来源已经延后过一次（重复点击 / 超时重试） |
  /// | `source-cancelled` | 来源行已被判不需要（任务完成、删除或改期） |
  /// | `target-taken` | 目标时刻那一条已经投递过，不能覆盖 |
  /// | `no-task-set` | 批量槽拿不到任何活任务（不能虚构集合） |
  ///
  /// 为什么要返回码而不是 `void`：写入失败与「本来就不该写」在调用方看来
  /// 都是「没记上」，但一个是故障、一个是正确的拒绝，混成一句日志就查不出
  /// 「为什么点了稍后没反应」。事务内重新读一遍来源行，是因为校验到写入之间
  /// 还隔着一次物理排程调用。
  Future<String?> recordSnooze({
    required int taskId,
    required DateTime triggerAt,
    required DateTime now,
    required String sourceKey,
    Set<int>? taskIds,
    String? scheduleVersion,
  }) async {
    if (taskId < 0 || !triggerAt.isAfter(now)) return 'target-taken';
    final int? owner = taskId == 0 ? null : taskId;
    final String key = ReminderSlot.keyForAt(taskId: owner, at: triggerAt);
    final String sourceBase = ReminderSlot.ledgerKeyOf(sourceKey.trim());
    final String source =
        ReminderSlot.isLedgerKey(sourceKey) &&
            ReminderSlot.taskIdOfKey(sourceBase) == owner
        ? sourceBase
        : '';
    if (key == source) return null;
    String? failure;
    try {
      await database.transaction(() async {
        final ReminderOccurrence? previous = source.isEmpty
            ? null
            : await readOccurrence(source);
        // 同一来源已经响起时，它自己的 disposition 是 delivered；若又被
        // 连续稍后流程标成 not_needed，那是同槽的旧延期，不是来源失效。
        if (previous?.isNotNeeded == true &&
            previous?.snoozeSourceKey != source) {
          failure = 'source-cancelled';
          return;
        }
        // **重复点击 / 超时重试的拦截点**：来源行已经是 `snoozed` 说明这一下
        // 不是新的一轮，再往后推就是「点两次多延十分钟」。
        if (previous?.disposition == DeliveryDisposition.snoozed) {
          failure = 'already-snoozed';
          return;
        }
        // **批量槽的任务集合来自调用方核对过的那一批**：没有来源记录时不能
        // 凭空虚构（旧版批量提醒根本没有集合），调用方核对过的活任务优先。
        final Set<int> ids = owner == null
            ? (taskIds ?? previous?.taskIds ?? const <int>{})
            : <int>{owner};
        if (ids.isEmpty) {
          failure = 'no-task-set';
          return;
        }
        final ReminderOccurrence? target = await readOccurrence(key);
        if (target?.isShown == true) {
          failure = 'target-taken';
          return;
        }

        final int nowMs = now.millisecondsSinceEpoch;
        if (previous != null) {
          await (database.update(database.reminderOccurrences)..where(
                (ReminderOccurrences t) => t.occurrenceKey.equals(source),
              ))
              .write(
                ReminderOccurrencesCompanion(
                  disposition: Value<String>(DeliveryDisposition.snoozed.wire),
                  lastUpdatedAt: Value<int>(nowMs),
                ),
              );
        }
        // 同一物理槽只能有一次待响延期。连续点稍后以最后一次为准。
        await (database.update(database.reminderOccurrences)..where(
              (ReminderOccurrences t) =>
                  (owner == null ? t.taskId.isNull() : t.taskId.equals(owner)) &
                  t.disposition.isNull() &
                  (t.id.like('snooze:%') | t.id.like('%|snooze:%')),
            ))
            .write(
              ReminderOccurrencesCompanion.custom(
                disposition: Variable<String>(
                  DeliveryDisposition.notNeeded.wire,
                ),
                lastUpdatedAt: Variable<int>(nowMs),
              ),
            );
        if (target != null) {
          await (database.delete(database.reminderOccurrences)
                ..where((ReminderOccurrences t) => t.occurrenceKey.equals(key)))
              .go();
        }
        final ReminderOccurrence snoozeRow = ReminderOccurrence(
          occurrenceKey: key,
          channel: owner == null
              ? SlotChannel.allDayBatch
              : SlotChannel.singleTask,
          triggerAt: triggerAt,
          disposition: null,
          taskId: owner,
          taskIds: ids,
          snoozeSourceKey: previous?.snoozeSourceKey ?? source,
          firstPendingAt: now,
          scheduleVersion: scheduleVersion,
        );
        // 同一分钟可能由连续稍后得到同键：覆盖是合法业务语义。覆盖后仍回读
        // 校验来源和触发时刻，避免驱动异常时把“没写成”伪装成成功。
        await _insertRow(snoozeRow, nowMs: nowMs);
        if (await readOccurrence(key) == null) {
          throw StateError('snooze-row-not-written');
        }
        final ReminderOccurrence? written = await readOccurrence(key);
        if (written?.snoozeSourceKey != snoozeRow.snoozeSourceKey ||
            written?.triggerAt.millisecondsSinceEpoch !=
                triggerAt.millisecondsSinceEpoch ~/ 1000 * 1000) {
          throw StateError('snooze-row-mismatch');
        }
      });
    } catch (error) {
      // 只记异常类型名，不记 toString（异常文本常带用户内容与路径）。
      _lastWriteError = error.runtimeType.toString();
      return 'snooze-write-failed';
    }
    if (failure != null) return failure;
    _lastWriteError = null;
    return null;
  }

  /// 落一行（**同键覆盖，不是纯 insert**）。
  ///
  /// 为什么必须是 `insertOnConflictUpdate`：`occurrence_key` 是主键，而同一个键
  /// 在账本里合法地存在两辈子——
  ///
  /// 1. 排上 → 取消（记 `not_needed`，**历史行留在库里**，那是「为什么没响」的唯一证据）
  /// 2. 用户把提醒改回来 → 同一触发点重新满足条件 → 同键要再排一次
  ///
  /// 第 2 步若走纯 `insert`，撞主键 → 整轮事务回滚 → `persistError` 非空 →
  /// 编排器按纪律不排任何物理闹钟。表现是**用户关一次提醒再开，提醒就再也不响**。
  ///
  /// 覆盖时把 `disposition` 写回 `null`（= 已排程未投递）是对的：新一辈的槽
  /// 确实还没响过，沿用上一辈的 `not_needed` 会让账本说「它被取消了」。
  Future<void> _insertRow(ReminderOccurrence row, {required int nowMs}) =>
      database
          .into(database.reminderOccurrences)
          .insertOnConflictUpdate(
            ReminderOccurrencesCompanion.insert(
              id: _storageId(row),
              occurrenceKey: row.occurrenceKey,
              taskId: Value<int?>(row.taskId),
              // **集合按升序序列化**：两条覆盖相同任务的批量槽必须得到同一个串，
              // 否则「同一 source」的归并判据会因为顺序不同而失效。
              taskIdsJson: Value<String>(_encodeTaskIds(row.taskIds)),
              channel: row.channel.wire,
              // 秒级存储（与 `outreach.occurrenceAt` 同一口径）；分钟归一在键里。
              triggerAt: row.triggerAt.millisecondsSinceEpoch ~/ 1000,
              // **处置可空**：null = 已排程、尚未投递（见 ReminderOccurrences.disposition）。
              disposition: Value<String?>(row.disposition?.wire),
              attemptCount: Value<int>(row.attemptCount),
              firstPendingAt: Value<int?>(
                row.firstPendingAt?.millisecondsSinceEpoch,
              ),
              lastUpdatedAt: nowMs,
              createdAt: nowMs,
            ),
          );

  static String _storageId(ReminderOccurrence row) {
    final String base = row.snoozeSourceKey != null && row.disposition == null
        ? '${_snoozePrefix(row.occurrenceKey)}${row.snoozeSourceKey}'
        : row.defaultStartMs == null
        ? row.occurrenceKey
        : 'timed:${row.occurrenceKey}/${row.defaultStartMs}';
    final String? version = row.scheduleVersion;
    return version == null || version.isEmpty ? base : 'plan:$version|$base';
  }

  /// 把一条 occurrence 的**处置**写回库（投递 / 划掉 / 延后）。
  ///
  /// ## 为什么必须有这条写回
  ///
  /// 修前本仓储只有 `persistPlan`：它删取消行、写 `not_needed` 行、插新行，
  /// **从不把已发生的处置写回去**。于是库里那一行的 `disposition` 永远是
  /// `null`（= 已排程未投递），而 `ReminderService.recompute` 每拍都先
  /// `_hydrate` 把库里的行灌回内存账本——刚记下的 `delivered` 被洗成 `null`，
  /// 紧接着 `_offerDueReminders` 又看见「已到点且未处置」，**同一条提醒再投一次**。
  ///
  /// 同进程内这条重投会被 `AttentionInbox` 的 id 幂等挡住（同键拒绝），所以
  /// 它表现为「偶发」：进程重启后 `_seen` 清空、或键被挤出后，同一触发点再响。
  ///
  /// 只更新处置与计数三列：排程事实（触发时刻、通道、任务集合）是重算的产物，
  /// 投递侧无权改写。行不存在时静默跳过——账本里有行、库里没有，说明那一拍
  /// 还没落盘或已被取消，此时补插一行反而会造出「从未排程的 occurrence」。
  Future<void> writeDisposition({
    required String occurrenceKey,
    required DeliveryDisposition? disposition,
    int? attemptCount,
    DateTime? firstPendingAt,
    required DateTime now,
  }) async {
    occurrenceKey = ReminderSlot.ledgerKeyOf(occurrenceKey);
    if (occurrenceKey.isEmpty) return;
    try {
      await (database.update(database.reminderOccurrences)..where(
            (ReminderOccurrences t) => t.occurrenceKey.equals(occurrenceKey),
          ))
          .write(
            ReminderOccurrencesCompanion(
              disposition: Value<String?>(disposition?.wire),
              attemptCount: attemptCount == null
                  ? const Value<int>.absent()
                  : Value<int>(attemptCount),
              firstPendingAt: firstPendingAt == null
                  ? const Value<int>.absent()
                  : Value<int>(firstPendingAt.millisecondsSinceEpoch),
              lastUpdatedAt: Value<int>(now.millisecondsSinceEpoch),
            ),
          );
      _lastWriteError = null;
    } catch (error) {
      // 只记异常类型名，不记 toString（异常文本常带用户内容与路径）。
      _lastWriteError = error.runtimeType.toString();
    }
  }

  /// 最近一次 [writeDisposition] 的异常类型名（成功时为 null，供诊断与测试读）。
  String? get lastWriteError => _lastWriteError;
  String? _lastWriteError;

  /// 集合 → `[1,2,3]`（升序）。
  static String _encodeTaskIds(Set<int> ids) {
    final List<int> sorted = ids.toList()..sort();
    return '[${sorted.join(',')}]';
  }

  /// 系统闹钟可能早于冷启动重算到达；按原键查历史，不能过滤掉已取消的槽。
  Future<ReminderOccurrence?> readOccurrence(String key) async {
    key = ReminderSlot.ledgerKeyOf(key);
    if (key.isEmpty) return null;
    final ReminderOccurrenceRow? row =
        await (database.select(database.reminderOccurrences)
              ..where((ReminderOccurrences t) => t.occurrenceKey.equals(key)))
            .getSingleOrNull();
    return row == null ? null : _toModel(row);
  }

  /// 读一个窗口内的 occurrence（按触发时刻升序）。
  Future<List<ReminderOccurrence>> readWindow({
    required DateTime from,
    required DateTime to,
  }) async {
    final List<ReminderOccurrenceRow> rows =
        await (database.select(database.reminderOccurrences)
              ..where(
                (ReminderOccurrences t) =>
                    t.triggerAt.isBiggerOrEqualValue(
                      from.millisecondsSinceEpoch ~/ 1000,
                    ) &
                    t.triggerAt.isSmallerOrEqualValue(
                      to.millisecondsSinceEpoch ~/ 1000,
                    ),
              )
              ..orderBy(<OrderingTerm Function(ReminderOccurrences)>[
                (ReminderOccurrences t) => OrderingTerm.asc(t.triggerAt),
              ]))
            .get();
    return <ReminderOccurrence>[
      for (final ReminderOccurrenceRow r in rows) _toModel(r),
    ];
  }

  /// 某任务在库里的 occurrence 条数（**唯一性对账的直接读法**）。
  Future<int> countForTask(int taskId) async {
    final List<ReminderOccurrenceRow> rows = await (database.select(
      database.reminderOccurrences,
    )..where((ReminderOccurrences t) => t.taskId.equals(taskId))).get();
    return rows.length;
  }

  /// 某任务在某触发点（**分钟归一**）的 occurrence 条数。
  ///
  /// 契约判据「同一任务同触发点只一条」的直接读法：恒为 0 或 1。
  /// 若出现 2，说明唯一索引失效——这条读法本身就是那条判据。
  Future<int> countForTaskAt(int taskId, DateTime at) async {
    final int fromSec =
        DateTime(
          at.year,
          at.month,
          at.day,
          at.hour,
          at.minute,
        ).millisecondsSinceEpoch ~/
        1000;
    final int toSec = fromSec + 59;
    final List<ReminderOccurrenceRow> rows =
        await (database.select(database.reminderOccurrences)..where(
              (ReminderOccurrences t) =>
                  t.taskId.equals(taskId) &
                  t.triggerAt.isBiggerOrEqualValue(fromSec) &
                  t.triggerAt.isSmallerOrEqualValue(toSec),
            ))
            .get();
    return rows.length;
  }

  static ReminderOccurrence _toModel(ReminderOccurrenceRow r) {
    String storedId = r.id;
    String? scheduleVersion;
    if (storedId.startsWith('plan:')) {
      final int separator = storedId.indexOf('|');
      if (separator > 5) {
        scheduleVersion = storedId.substring(5, separator);
        storedId = storedId.substring(separator + 1);
      }
    }
    return ReminderOccurrence(
      occurrenceKey: r.occurrenceKey,
      defaultStartMs: storedId.startsWith('timed:${r.occurrenceKey}/')
          ? int.tryParse(storedId.split('/').last)
          : null,
      snoozeSourceKey: storedId.startsWith(_snoozePrefix(r.occurrenceKey))
          ? storedId.substring(_snoozePrefix(r.occurrenceKey).length)
          : null,
      channel: SlotChannel.values.firstWhere(
        (SlotChannel c) => c.wire == r.channel,
        orElse: () => SlotChannel.singleTask,
      ),
      triggerAt: DateTime.fromMillisecondsSinceEpoch(r.triggerAt * 1000),
      disposition: r.disposition == null
          ? null
          : DeliveryDisposition.values.firstWhere(
              (DeliveryDisposition d) => d.wire == r.disposition,
              orElse: () => DeliveryDisposition.delivered,
            ),
      taskId: r.taskId,
      taskIds: _parseTaskIds(r.taskIdsJson),
      attemptCount: r.attemptCount,
      firstPendingAt: r.firstPendingAt == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(r.firstPendingAt!),
      scheduleVersion: scheduleVersion,
    );
  }

  /// 解析 `[1,2,3]` 形态的 id 集合（容错：坏串返回空集，不抛）。
  static Set<int> _parseTaskIds(String raw) {
    final String text = raw.trim();
    if (text.isEmpty || text == '[]') return <int>{};
    final Iterable<String> parts = text
        .replaceAll('[', '')
        .replaceAll(']', '')
        .split(',');
    return <int>{
      for (final String p in parts)
        if (int.tryParse(p.trim()) != null) int.parse(p.trim()),
    };
  }
}
