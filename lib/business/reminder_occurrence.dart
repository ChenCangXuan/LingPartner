/// occurrence 账本与处置判定（契约 `12` §12.4.2；验收 T4）。
///
/// ## 契约原文（§12.4.2 末段）
///
/// > 同一触发点旧消息未处理时后续到期只更新事实并记 `coalesced`，
/// > 因规则关闭/改期/取消不再需要的触发记 `not_needed`，**两者不得混用**。
///
/// ## 为什么两个码必须分开
///
/// 它们的**原因**不同，混用会让「用户为什么没被叫」这件事不可回答：
///
/// | 码 | 原因 | 用户视角 |
/// |---|---|---|
/// | `coalesced` | 同一触发点还有一条没被处理，这条并进去 | 「我已经看到那条了」 |
/// | `not_needed` | 规则关了/改期了/取消了，这条不该响 | 「这条本来就不该响」 |
///
/// 如果取消也记 `coalesced`，那么「用户取消了任务」与「用户没理提醒」
/// 在账本里长得一样——而那正是「为什么这个任务一直提醒我」这类问题的
/// 唯一证据来源。
///
/// ## 账本不是排程（§12.4.2 补齐的表形说明）
///
/// 本文件只管「发生过什么」，**不管「下一次什么时候响」**。
/// 排程活在 [ReminderSlot] 的槽模型里，每次重算由求值器重建。
/// 合成一张表会让「清账本」误删待响排程。
///
/// ## 三路重算入口（§12.4.1 幂等纪律）
///
/// > 冷启动、改设置、改任务三路都调 `evaluateAll`
/// > （幂等：**调用方先取消旧排程**）。
///
/// [RecomputeEntry] 把这三路做成**闭集**，[OccurrenceLedger.recompute] 对
/// 三路走同一条代码——「只有两路先清旧槽」这种缺陷因此在结构上不可能出现。
library;

import 'reminder_schedule.dart';

/// 三路重算入口（§12.4.1 幂等纪律的原文枚举）。
enum RecomputeEntry {
  /// 冷启动。
  coldStart('cold-start'),

  /// 用户改了提醒设置（全局默认）。
  settingsChanged('settings-changed'),

  /// 任务事实变了（新建/改期/完成/删除）。
  taskChanged('task-changed');

  const RecomputeEntry(this.wire);

  final String wire;

  /// **全部入口都必须先取消旧排程**（§12.4.1）。本属性是恒真的闭集断言：
  /// 新增第四个入口时，它必须被加进 [all]，而 [all] 里每一条都要过同一条
  /// 先清后落的路径。
  bool get cancelsBeforeInsert => true;

  static const List<String> allWires = <String>[
    'cold-start',
    'settings-changed',
    'task-changed',
  ];
}

/// 一条 occurrence（账本行）。
class ReminderOccurrence {
  const ReminderOccurrence({
    required this.occurrenceKey,
    required this.channel,
    required this.triggerAt,
    required this.disposition,
    this.taskId,
    this.taskIds = const <int>{},
    this.snoozeSourceKey,
    this.defaultStartMs,
    this.attemptCount = 0,
    this.firstPendingAt,
    this.scheduleVersion,
  });

  /// 唯一键：`<taskId 或 batch>@<分钟归一触发时刻>`。
  ///
  /// **它是 §12.4.2 首句的执行点**：「每个任务在每个触发点只允许一条排程」。
  /// 同一任务同一分钟的两条候选，键相同 → 后到的被拒。
  final String occurrenceKey;

  final SlotChannel channel;

  /// 触发时刻（秒级归一到分钟，与 [ReminderSlot] 同一口径）。
  final DateTime triggerAt;

  /// 处置（**可空**：`null` = 已排程、尚未发生任何投递处置）。
  ///
  /// ## 为什么这里必须可空（一处真缺陷的修正记录）
  ///
  /// 首版把新落的行默认标成 `delivered`，于是「从未投递过」的判据永远为假——
  /// 结果是「规则取消 → 记 `not_needed`」这条契约要求**从未生效**：
  /// 每一条被取消的槽都被当成「已投递过」而静默删除，账本里查不到
  /// 「这个任务为什么没响」。单测当场抓到了它。
  ///
  /// 根因是把**闭集的值域**误当成**全状态的值域**：五值闭集描述的是
  /// 「投递处置发生过什么」，而「还没发生」不是一个处置。硬塞一个值进去，
  /// 就是在账本里写一句假话——而账本是这类问题的唯一证据来源。
  final DeliveryDisposition? disposition;

  /// 单任务槽的任务 id；**全天批量槽为 null**。
  final int? taskId;

  /// 该槽覆盖的任务 id 集合。
  final Set<int> taskIds;

  /// 显式「稍后」最初延后的排程键；普通排程为 null。无原键的旧版记空串。
  /// 只用来校验原任务是否已改期，当前投递与合并仍只认 occurrenceKey。
  final String? snoozeSourceKey;

  /// 依赖默认提前量的任务保留原计划时刻，设置更新失败时仍可排除已改期任务。
  final int? defaultStartMs;

  /// 投递尝试次数（**只计数，不含正文**——`09` 证据纪律）。
  final int attemptCount;

  /// 首次待决时刻（`07` §7.13.3 归并要「保留最早」）。
  final DateTime? firstPendingAt;

  /// 本条系统排程的计划版本；旧账本行没有该字段时为 null。
  final String? scheduleVersion;

  /// 是否**曾经投递到用户面前**。
  ///
  /// 四种处置算「送达过」：正常送达、合并投递（`coalesced` 是合并投递，
  /// 不等于完成/忽略/已读，但面确实弹过）、划掉、延后。
  bool get isShown =>
      disposition == DeliveryDisposition.delivered ||
      disposition == DeliveryDisposition.coalesced ||
      disposition == DeliveryDisposition.dismissed ||
      disposition == DeliveryDisposition.snoozed;

  /// 是否**从未投递**（待投，或已被判定不需要）。
  ///
  /// 它是 `not_needed` 的唯一前置条件：只有从未投递的取消才记 `not_needed`
  /// ——已经送达过的取消不能改写，否则「用户看到过」从账本里消失。
  bool get neverShown => !isShown;

  /// 是否**尚未被用户处理**（`07` §7.13.3 的「待决」）。
  ///
  /// 待投（`null`）、送达未处理（`delivered`）、合并未处理（`coalesced`）
  /// 都算未处理——`coalesced` 的语义就是「并进那条未处理的消息，
  /// **它仍然没被处理**」。划掉与延后算已处理：用户明确表态过了。
  ///
  /// **它是 `coalesced` 的前置条件之一**（另一个是 [isShown]）：
  /// §12.4.2 原文是「**旧消息未处理时**后续到期只更新事实」——
  /// 「旧消息」必须是已经弹过的，且用户还没理它。
  bool get isUnhandled =>
      disposition == null ||
      disposition == DeliveryDisposition.delivered ||
      disposition == DeliveryDisposition.coalesced;

  /// 是否是「不再需要」类处置。
  bool get isNotNeeded => disposition == DeliveryDisposition.notNeeded;

  /// 这个槽**是否还活着**（是否仍是一条待响的排程）。
  ///
  /// 只有 `not_needed` 让槽消失：规则关闭/改期/取消之后，这个触发点
  /// 不该再响（§12.4.2）。其余处置（含 `dismissed`）**槽都还在**——
  /// 「划掉只记 dismissed，不完成任务、不改变排程」是契约原文。
  ///
  /// **账本行与活跃槽是两件事**：`not_needed` 的行留在账本里作为历史
  /// （「这个任务这个时刻为什么没响」的唯一证据），但它不再是排程。
  /// 把两者混成一个计数，就会得出「取消了槽但它还在」的错误结论。
  bool get isActive => !isNotNeeded;

  /// 是否是「合并」类处置。
  bool get isCoalesced => disposition == DeliveryDisposition.coalesced;

  ReminderOccurrence copyWith({
    DeliveryDisposition? disposition,
    int? attemptCount,
    DateTime? firstPendingAt,
  }) => ReminderOccurrence(
    occurrenceKey: occurrenceKey,
    channel: channel,
    triggerAt: triggerAt,
    disposition: disposition ?? this.disposition,
    taskId: taskId,
    taskIds: taskIds,
    snoozeSourceKey: snoozeSourceKey,
    defaultStartMs: defaultStartMs,
    scheduleVersion: scheduleVersion,
    attemptCount: attemptCount ?? this.attemptCount,
    firstPendingAt: firstPendingAt ?? this.firstPendingAt,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'occurrenceKey': occurrenceKey,
    'channel': channel.wire,
    'triggerAt': triggerAt.toIso8601String(),
    // `null` 显式保留在 JSON 里：省略会让读方分不清「没有处置」与「字段缺失」。
    'disposition': disposition?.wire,
    if (taskId != null) 'taskId': taskId,
    'taskIds': taskIds.toList()..sort(),
    'attemptCount': attemptCount,
    if (scheduleVersion != null) 'scheduleVersion': scheduleVersion,
  };
}

/// 一次重算在账本上产生的效果（供调用方执行「先取消、再落」）。
class OccurrencePlan {
  const OccurrencePlan({
    required this.entry,
    required this.cancelledKeys,
    required this.created,
    required this.notNeededRows,
    required this.rejectedDuplicates,
    this.restoreRows = const <ReminderOccurrence>[],
  });

  /// 需要**原样写回**的行（新排程失败后还原旧提醒用）。
  ///
  /// 与 [created] 分开：`created` 只带槽（触发时刻 + 任务集合），而还原旧行
  /// 必须连「稍后来源」一起带回来，否则下一次「稍后」核对会认不出它的出处。
  /// 也不同于 [notNeededRows]：那些是**判定为不需要**的行，这些是**判定为仍
  /// 然有效**的行。
  final List<ReminderOccurrence> restoreRows;

  /// 本次由哪一路入口触发。
  final RecomputeEntry entry;

  /// **先取消**的旧键（顺序在前）。
  final Set<String> cancelledKeys;

  /// **后落**的新槽（槽模型原样保留：调用方拿它去落排程）。
  ///
  /// 注意它是 [ReminderSlot] 而不是 [ReminderOccurrence]：重算的产物是
  /// **待响的槽**，账本行由本类自己维护。两件事不混在一张表里。
  final Map<String, ReminderSlot> created;

  /// 因规则关闭/改期/取消而记 `not_needed` 的**行**（不是键）。
  ///
  /// ## 为什么带行而不是带键（一次易误用 API 的修正）
  ///
  /// 首版只给键，让仓储自己回头去查「那个键现在是什么处置」。
  /// 那要求调用方记得在落库前把行塞回 store（`prepareNotNeeded`），
  /// 而「忘了塞」的后果是**静默丢失 `not_needed` 记录**——账本里查不到
  /// 「这个任务这个时刻为什么没响」，且不报任何错。
  ///
  /// 现在计划自己带着行：仓储拿到的就是完整的待落数据，不存在「还得去问」。
  ///
  /// **与 [cancelledKeys] 不同**：取消是「槽不在了」，`not_needed` 是
  /// 「这件事被明确判定为不需要」——只有后者写进账本作为处置。
  final Map<String, ReminderOccurrence> notNeededRows;

  /// 被拒绝的重复候选（同一键出现多次时后到的被拒）。
  final List<ReminderSlot> rejectedDuplicates;

  bool get isClean => rejectedDuplicates.isEmpty;

  int get createdCount => created.length;
  int get cancelledCount => cancelledKeys.length;

  /// 记 `not_needed` 的键（`notNeededRows` 的键视图）。
  Set<String> get notNeededKeys => notNeededRows.keys.toSet();

  Map<String, Object?> toJson() => <String, Object?>{
    'entry': entry.wire,
    'cancelledKeys': cancelledKeys.toList()..sort(),
    'created': created.keys.toList()..sort(),
    'notNeededKeys': notNeededKeys.toList()..sort(),
    'rejectedDuplicates': rejectedDuplicates.length,
  };
}

/// occurrence 账本（**纯内存**，不碰数据库）。
///
/// 与 [ReminderScheduler] 的分工：调度器管「槽在不在」，账本管「发生过什么」。
/// 两个都纯内存，所以唯一性与处置语义都能穷举测试。
class OccurrenceLedger {
  OccurrenceLedger();

  /// 账本行（键 → occurrence）。**Map 的键就是唯一性约束本身**。
  final Map<String, ReminderOccurrence> _rows = <String, ReminderOccurrence>{};
  final Set<String> _forceRearm = <String>{};

  void requireReschedule(Iterable<String> keys) {
    _forceRearm.addAll(keys);
  }

  /// 账本全部行（只读快照）。
  Map<String, ReminderOccurrence> get rows =>
      Map<String, ReminderOccurrence>.unmodifiable(_rows);

  int get rowCount => _rows.length;

  /// 只退回受影响的键，保留等待系统返回期间已经投递的记录。
  void rollbackPlan(
    Iterable<String> keys,
    Map<String, ReminderOccurrence> before,
  ) {
    for (final key in keys) {
      if (_rows[key]?.isShown == true) continue;
      final previous = before[key];
      if (previous == null) {
        _rows.remove(key);
      } else {
        _rows[key] = previous;
      }
    }
  }

  /// 把**已经落库的历史行**灌回内存账本。
  ///
  /// ## 为什么必须能灌回来
  ///
  /// `recompute` 的「先清后落」靠的是「内存里知道有哪些旧槽」。进程重启后
  /// 内存是空的，若直接重算，`cancelledKeys` 恒为空 → **旧槽永远清不掉** →
  /// 同一触发点在系统里堆两条闹钟（用户被叫两次）。
  ///
  /// 所以生产路径的顺序是：读库 → [hydrate] → `recompute` → 落库 + 排程。
  /// 这不是「可选优化」，是「冷启动不重响」成立的唯一前提。
  ///
  /// 已取消的行也要灌入，用于识别重启后迟到的旧闹钟。
  /// 重算时仍只取消活动槽；只有明确重新排到原时刻才能重新启用。
  ///
  /// ## 为什么灌进来时要「保留更靠后的处置」
  ///
  /// 灌库的行是**上一次落库那一刻**的事实，而内存账本里可能已经记着这一辈子
  /// 更晚的处置：到点投递记的 `delivered`、用户划掉记的 `dismissed`。
  /// 若这里无条件覆盖，刚投过的那一行会被洗回 `disposition == null`
  /// （= 已排程未投递），紧接着 `_offerDueReminders` 又看见「已到点且未处置」，
  /// 于是**同一条提醒再投一次**——这正是「同一次触发被提醒两次」的成因之一。
  ///
  /// 判据只认一件事：库里这一辈子已经记过处置就以库为准（那是落过盘的权威事实，
  /// 且 [ReminderOccurrenceStore] 现在会把投递处置写回去）；库里还没有处置而
  /// 内存里已经有，则保留内存的，不让一次灌库把已发生的投递抹掉。
  void hydrate(Iterable<ReminderOccurrence> rows) {
    for (final ReminderOccurrence row in rows) {
      final ReminderOccurrence? inMemory = _rows[row.occurrenceKey];
      // 库里这一辈子还没记过处置（`null` = 已排程未投递），而内存里已经记了
      // 投递/划掉/延后——那是**更晚发生的事实**，不能被一份更早的快照洗掉。
      if (inMemory != null && row.disposition == null && inMemory.isShown) {
        _rows[row.occurrenceKey] = row.copyWith(
          disposition: inMemory.disposition,
          attemptCount: inMemory.attemptCount,
          firstPendingAt: inMemory.firstPendingAt,
        );
        continue;
      }
      // 其余情况以库为准：库里有处置就是权威（它落过盘），库里也没有就照灌。
      _rows[row.occurrenceKey] = row;
    }
  }

  /// **活跃槽**的数量（`not_needed` 的不算：它已经不再是排程）。
  ///
  /// 与 [rowCount] 分开的理由：账本要留 `not_needed` 的历史行
  /// （「这个任务这个时刻为什么没响」的唯一证据），但它不再是一条待响排程。
  /// 用 `rowCount` 判「槽清干净了没有」会把历史行算成残留。
  int get activeSlotCount =>
      _rows.values.where((ReminderOccurrence r) => r.isActive).length;

  /// 某任务的**活跃槽**条数（供唯一性对账）。
  int activeSlotsForTask(int taskId) => _rows.values
      .where((ReminderOccurrence r) => r.taskIds.contains(taskId) && r.isActive)
      .length;

  /// 某任务在账本里的 occurrence 总条数（含历史 `not_needed` 行）。
  int countForTask(int taskId) => _rows.values
      .where((ReminderOccurrence r) => r.taskIds.contains(taskId))
      .length;

  /// 某任务在某触发点（分钟归一）的**活跃** occurrence 条数。
  ///
  /// **契约判据的直接读法**：「同一任务同触发点只一条」。恒为 0 或 1。
  /// 用活跃而不是全部：历史 `not_needed` 行与新的同键槽并存是合法的
  /// （取消后又重新排上），那不算「两条排程」。
  int countForTaskAt(int taskId, DateTime at) {
    final String minuteKey = _minuteKey(at);
    return _rows.values
        .where(
          (ReminderOccurrence r) =>
              r.isActive &&
              r.taskIds.contains(taskId) &&
              _minuteKey(r.triggerAt) == minuteKey,
        )
        .length;
  }

  /// **重算**：三路入口共用这一条路径（§12.4.1）。
  ///
  /// 顺序（**不可换**）：
  /// 1. 计算新槽集合（同键去重，后到的被拒）；
  /// 2. 找出「旧有新无」的键 → **先取消**；
  /// 3. 对「取消且从未投递过」的键记 `not_needed`（§12.4.2 末段）；
  /// 4. 落新行。
  ///
  /// 第 3 步的限定词「**从未投递过**」是 `coalesced` 与 `not_needed` 的分界：
  /// 已经投递过又不再需要的，是用户已经看到的东西，不能改写成 `not_needed`
  /// ——那会让「用户看到过」从账本里消失。
  OccurrencePlan recompute({
    required RecomputeEntry entry,
    required List<ReminderSlot> candidates,
    required DateTime now,
  }) {
    final Set<String> forced = _forceRearm.toSet();
    final Map<String, ReminderSlot> next = <String, ReminderSlot>{};
    final List<ReminderSlot> rejected = <ReminderSlot>[];

    for (final ReminderSlot slot in candidates) {
      if (!slot.isValid) continue;
      final String key = slot.uniqueKey;
      if (next.containsKey(key)) {
        // 同一键的第二条被拒——§12.4.2 首句的执行点。
        rejected.add(slot);
        continue;
      }
      next[key] = slot;
    }

    final bool versionedPlan = next.values.any(
      (ReminderSlot slot) => slot.scheduleVersion != null,
    );
    if (!versionedPlan) {
      // 旧接入口不携带排程身份，保持既有账本行为。
    } else {
      final Map<String, ReminderSlot> assigned = <String, ReminderSlot>{};
      final Map<int, int> taskGeneration = <int, int>{};
      int batchGeneration = 0;
      int maxFor(ReminderSlot slot) {
        if (slot.channel == SlotChannel.allDayBatch) {
          if (batchGeneration == 0) {
            for (final ReminderOccurrence row in _rows.values) {
              if (row.channel != SlotChannel.allDayBatch) continue;
              final int value =
                  ReminderSlot.generationOf(row.scheduleVersion) ?? 0;
              if (value > batchGeneration) batchGeneration = value;
            }
          }
          return batchGeneration;
        }
        final int taskId = slot.taskId!;
        if (!taskGeneration.containsKey(taskId)) {
          int value = 0;
          for (final ReminderOccurrence row in _rows.values) {
            if (!row.taskIds.contains(taskId) && row.taskId != taskId) continue;
            final int generation =
                ReminderSlot.generationOf(row.scheduleVersion) ?? 0;
            if (generation > value) value = generation;
          }
          taskGeneration[taskId] = value;
        }
        return taskGeneration[taskId]!;
      }

      for (final MapEntry<String, ReminderSlot> entry in next.entries) {
        final ReminderSlot slot = entry.value;
        final String? requested = slot.scheduleVersion;
        if (requested == null) {
          assigned[entry.key] = slot;
          continue;
        }
        final String fingerprint =
            ReminderSlot.fingerprintOf(requested) ?? requested;
        final int generation = maxFor(slot) + 1;
        if (slot.channel == SlotChannel.allDayBatch) {
          batchGeneration = generation;
        } else {
          taskGeneration[slot.taskId!] = generation;
        }
        assigned[entry.key] = slot.copyWith(
          scheduleVersion: ReminderSlot.assignScheduleVersion(
            generation,
            fingerprint,
          ),
        );
      }
      next
        ..clear()
        ..addAll(assigned);
    }
    _forceRearm.removeAll(forced);

    final Map<String, ReminderOccurrence> notNeeded =
        <String, ReminderOccurrence>{};
    final Set<String> cancelled = <String>{};
    // 已经响过的旧槽只退出本轮内存排程，不删数据库里的投递历史。
    _rows.removeWhere(
      (String key, ReminderOccurrence row) =>
          row.isShown && !next.containsKey(key),
    );
    for (final MapEntry<String, ReminderOccurrence> e in _rows.entries) {
      if (e.value.disposition == null && !next.containsKey(e.key)) {
        final ReminderOccurrence changed = e.value.copyWith(
          disposition: DeliveryDisposition.notNeeded,
        );
        notNeeded[e.key] = changed;
        _rows[e.key] = changed;
        cancelled.add(e.key);
      }
    }

    // 只落「账本里原本没有」的键；同事实重算不重排、不抖动。
    final Map<String, ReminderSlot> created = <String, ReminderSlot>{};
    for (final MapEntry<String, ReminderSlot> e in next.entries) {
      final ReminderSlot slot = e.value;
      final ReminderOccurrence? existing = _rows[e.key];
      if (existing != null && existing.isActive && !forced.contains(e.key)) {
        if (!existing.isShown ||
            existing.scheduleVersion == slot.scheduleVersion) {
          continue;
        }
      }
      created[e.key] = slot;
      _rows[e.key] = ReminderOccurrence(
        occurrenceKey: e.key,
        channel: slot.channel,
        triggerAt: slot.at,
        // 取消后又改回原时刻，与持久化层一致：按一次新排程重新待投递。
        disposition: null,
        taskId: slot.taskId,
        defaultStartMs: slot.defaultStartMs,
        taskIds: slot.taskIds,
        firstPendingAt: now,
        scheduleVersion: slot.scheduleVersion,
      );
    }

    return OccurrencePlan(
      entry: entry,
      cancelledKeys: cancelled,
      created: created,
      notNeededRows: notNeeded,
      rejectedDuplicates: rejected,
    );
  }

  /// 一条触发到点：决定它的处置（`delivered` / `coalesced`）。
  ///
  /// ## 判据（§12.4.2 末段）
  ///
  /// > 同一触发点旧消息未处理时后续到期只更新事实并记 `coalesced`
  ///
  /// 两个条件必须同时成立：
  /// 1. **同一触发点**（分钟归一后相同）；
  /// 2. **旧消息未处理**（[isUnhandled]：还没被用户划掉/延后）。
  ///
  /// ## 同一触发点为什么会有两条（唯一性不矛盾）
  ///
  /// 唯一性是 `(taskId, 分钟)`——**同一任务同一分钟只有一条**。
  /// 但同一任务在同一分钟仍可能被**两条不同通道**各排一次：
  /// 一条单任务槽（`mode=lead`/准点）+ 一条全天批量槽（批量时刻恰好同分钟）。
  /// 两者键不同、都合法，可它们指向**同一个任务同一个时刻**——
  /// 若不合并，用户会被叫两次。这正是 `coalesced` 存在的唯一理由。
  ///
  /// **它绝不会产出 `not_needed`**——那是重算的产物，不是投递的产物。
  /// 两个码的产地在代码里是分开的，这就是「不得混用」的执行形式。
  DeliveryDisposition markTriggered({
    required String occurrenceKey,
    required DateTime now,
  }) {
    final ReminderOccurrence? row = _rows[occurrenceKey];
    // 账本里没有这条：调用方拿了一个没排过的键。按「首次送达」记，
    // 但不造行——造行会让账本里出现一条从未被排程的 occurrence。
    if (row == null) return DeliveryDisposition.delivered;

    // 原始处置不可因重复广播被改写。这里返回合并仅表示本次不再展示，
    // 不是把上一次的 delivered / dismissed / snoozed / not_needed 改成合并。
    if (row.disposition != null) return DeliveryDisposition.coalesced;

    final bool hasUnhandledSibling = _rows.values.any(
      (ReminderOccurrence other) =>
          other.occurrenceKey != occurrenceKey &&
          _minuteKey(other.triggerAt) == _minuteKey(row.triggerAt) &&
          _coversSameTask(other, row) &&
          // 「旧消息」必须是**已经弹过**且**用户还没理它**的
          // （§12.4.2 原文「旧消息未处理时」的两个条件）。
          other.isShown &&
          other.isUnhandled,
    );

    if (hasUnhandledSibling) {
      // **只更新事实，不产生第二个主动面**。
      _rows[occurrenceKey] = row.copyWith(
        disposition: DeliveryDisposition.coalesced,
        attemptCount: row.attemptCount + 1,
      );
      return DeliveryDisposition.coalesced;
    }

    _rows[occurrenceKey] = row.copyWith(
      disposition: DeliveryDisposition.delivered,
      attemptCount: row.attemptCount + 1,
      firstPendingAt: row.firstPendingAt ?? now,
    );
    return DeliveryDisposition.delivered;
  }

  /// 用户划掉：只记 `dismissed`，**不完成任务、不改排程**（§12.4.2）。
  bool markDismissed(String occurrenceKey) {
    final ReminderOccurrence? row = _rows[occurrenceKey];
    if (row == null) return false;
    _rows[occurrenceKey] = row.copyWith(
      disposition: DeliveryDisposition.dismissed,
    );
    return true;
  }

  /// 用户延后：记 `snoozed`（到期重评）。
  bool markSnoozed(String occurrenceKey) {
    final ReminderOccurrence? row = _rows[occurrenceKey];
    if (row == null) return false;
    _rows[occurrenceKey] = row.copyWith(
      disposition: DeliveryDisposition.snoozed,
    );
    return true;
  }

  /// 两条 occurrence 是否**覆盖了同一个任务**（归并判据）。
  ///
  /// ## 为什么不是「同 sourceId」而是「覆盖同一任务」
  ///
  /// §12.4.2 的判据原文是「**同一触发点**旧消息未处理时后续到期只更新事实」，
  /// 主语是「同一触发点」，不是「同一 sourceId」。而同一任务在同一分钟
  /// 可以由**两条不同通道**各排一次（单任务槽 + 批量槽），
  /// 它们是不同的 source、不同的键（唯一性不冲突），但指向**同一个
  /// 任务同一个时刻**——若不合并，用户会被叫两次。
  ///
  /// 这正是 `coalesced` 存在的唯一理由，也是本判据用「覆盖集合相交」
  /// 而不是「sourceId 相等」的原因。
  static bool _coversSameTask(ReminderOccurrence a, ReminderOccurrence b) {
    final Set<int> idsA = a.taskId != null ? <int>{a.taskId!} : a.taskIds;
    final Set<int> idsB = b.taskId != null ? <int>{b.taskId!} : b.taskIds;
    return idsA.intersection(idsB).isNotEmpty;
  }

  static String _minuteKey(DateTime t) =>
      '${t.year}-${t.month.toString().padLeft(2, '0')}-'
      '${t.day.toString().padLeft(2, '0')}T'
      '${t.hour.toString().padLeft(2, '0')}:'
      '${t.minute.toString().padLeft(2, '0')}';
}
