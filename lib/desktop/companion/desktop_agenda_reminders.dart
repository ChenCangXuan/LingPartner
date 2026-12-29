part of 'desktop_agenda.dart';

const _grace = Duration(minutes: 5);

/// DesktopTaskRpc.personal 是 DesktopTaskStore 的子类。复用它持有的任务库，
/// 一次读取必要列及单条覆盖，不加载清单目录、正文、步骤或附件。
Future<List<_Item>> _read(
  DesktopPersonalStore personal, {
  DateTime? poll,
  int lead = 0,
  Set<int> taskIds = const {},
  DateTime? from,
  DateTime? until,
}) async {
  if (personal is! DesktopTaskStore) {
    final view = await personal.load();
    return [
      for (final t in view.tasks.values)
        if (t.id > 0 &&
            t.status == 'pending' &&
            t.completedAt == null &&
            t.deletedAt == null &&
            t.plannedStart != null &&
            !(t.plannedEnd?.isBefore(t.plannedStart!) ?? false))
          _Item(
            t.id,
            t.title,
            t.plannedStart!.toLocal(),
            t.plannedEnd?.toLocal(),
            !Recurrence.isNone(t.recurrence),
          ),
    ];
  }
  final db = personal.repository.database;
  final t = db.tasks;
  final r = db.taskReminderOverrides;
  final query = db.selectOnly(t)
    ..addColumns([t.id, t.title, t.plannedStart, t.plannedEnd, t.recurrence])
    ..where(
      t.status.equals('pending') &
          t.deletedAt.isNull() &
          t.completedAt.isNull() &
          t.plannedStart.isNotNull(),
    );
  // SQL 先按宽边界缩小范围，全天与具体时刻的换日差异由 _Scope 处理。
  if (from != null) {
    query.where(
      t.plannedStart.isBiggerOrEqualValue(from) |
          t.plannedEnd.isBiggerOrEqualValue(from),
    );
  }
  if (until != null) {
    query.where(
      t.plannedStart.isSmallerThanValue(
        LogicalDay.boundaryForLogicalDate(until).dayStart,
      ),
    );
  }
  final reminders = poll != null || taskIds.isNotEmpty;
  if (reminders) {
    query
      ..join([leftOuterJoin(r, r.taskId.equalsExp(t.id), useColumns: false)])
      ..addColumns([
        t.version,
        t.updatedAt,
        r.mode,
        r.leadMinutes,
        r.fixedTime,
        r.updatedAt,
      ]);
  }
  if (poll != null) {
    final earliest = poll.subtract(_grace);
    // 延后按新时刻取回原任务，不扩大普通提醒的查询窗口。
    query.where(
      t.id.isIn(taskIds) |
          t.plannedStart.isBetweenValues(
            earliest,
            poll.add(Duration(minutes: lead)),
          ) |
          t.plannedEnd.isBetweenValues(earliest, poll) |
          (r.mode.isIn(const ['lead', 'fixed']) &
              t.plannedStart.isBiggerOrEqualValue(
                LogicalDay.calendarDateOf(earliest),
              )),
    );
  } else if (taskIds.isNotEmpty) {
    query.where(t.id.isIn(taskIds));
  }
  final items = <_Item>[];
  for (final row in await query.get()) {
    final id = row.read(t.id)!;
    final start = row.read(t.plannedStart)!.toLocal();
    final end = row.read(t.plannedEnd)?.toLocal();
    if (id <= 0 || (end != null && end.isBefore(start))) continue;
    final rawMode = reminders ? row.read(r.mode) : null;
    ReminderOverride? reminder;
    if (rawMode != null) {
      final mode = ReminderMode.tryParse(rawMode);
      if (mode == null || mode == ReminderMode.off) continue;
      reminder = ReminderOverride(
        taskId: '$id',
        mode: mode,
        leadMinutes: row.read(r.leadMinutes),
        fixedTime: row.read(r.fixedTime),
        updatedAt: row.read(r.updatedAt),
      );
    }
    final title = row.read(t.title)!;
    final recurrence = row.read(t.recurrence);
    final version = reminders
        ? _snoozeVersion([
            id,
            row.read(t.version),
            row.read(t.updatedAt)!.millisecondsSinceEpoch,
            title,
            start.millisecondsSinceEpoch,
            end?.millisecondsSinceEpoch,
            recurrence,
            reminder?.toJson(),
            reminder?.updatedAt?.millisecondsSinceEpoch,
            if (reminder == null || reminder.mode == ReminderMode.defaultMode)
              lead,
          ])
        : null;
    items.add(
      _Item(
        id,
        title,
        start,
        end,
        !Recurrence.isNone(recurrence),
        reminder,
        version,
      ),
    );
  }
  return items;
}

// 只保存排程摘要，同一分钟内改期也能识别。每张原卡只产生一代延后提醒。
String _snoozeVersion(List<Object?> facts) {
  final digest = sha256.convert(utf8.encode(jsonEncode(facts)));
  return ReminderSlot.assignScheduleVersion(1, digest.toString());
}

final class _Delivery {
  _Delivery(this.database);
  final PartnerDatabase database;

  // 只保存已交给本实例调用方的触发点。确认时不接受任意任务号或外部账本键。
  final _offered = <String, ReminderSlot>{};

  // 托盘接受通知后仍能从当前卡片延后。只保留这一张卡的凭据。
  ({String id, ReminderSlot slot, String version})? _card;

  Future<RpcValues?> next(
    DesktopPersonalStore personal,
    DateTime now,
    ReminderDefaults defaults,
  ) async {
    final from = now.subtract(_grace);
    _offered.removeWhere((_, slot) => !slot.at.isAfter(from));
    final store = ReminderOccurrenceStore(database: database);
    final deferred = {
      for (final row in await store.readWindow(from: from, to: now))
        if (row.channel == SlotChannel.singleTask &&
            row.taskId != null &&
            row.snoozeSourceKey != null &&
            row.disposition == null &&
            row.triggerAt.isAfter(from) &&
            !row.triggerAt.isAfter(now))
          row.taskId!: row,
    };
    final items = await _read(
      personal,
      poll: now,
      lead: defaults.timedLeadMinutes,
      taskIds: deferred.keys.toSet(),
    );
    final candidates =
        <({DateTime at, _Item item, DateTime? checkStart, bool again})>[];
    for (final item in items) {
      final input = ReminderEvalInput(
        time: item.time,
        override: item.reminder,
        defaults: defaults,
      );
      // 只有日期的任务未指定时刻时，triggerAt 不会给出单条提醒。
      // 有覆盖按覆盖提醒。无覆盖的时间段若错过开始，可在结束时提示一次。
      final startAt = ReminderEvaluator.triggerAt(input);
      if (startAt == null) continue;
      final end = item.end;
      final later = deferred[item.id];
      if (later != null &&
          later.scheduleVersion != null &&
          later.scheduleVersion == item.scheduleVersion) {
        final source = later.snoozeSourceKey!;
        final wasDeadline =
            item.reminder == null &&
            end != null &&
            source == ReminderSlot.keyForAt(taskId: item.id, at: end);
        final wasStart =
            source == ReminderSlot.keyForAt(taskId: item.id, at: startAt);
        if ((wasStart || wasDeadline) &&
            (await store.readOccurrence(source))?.disposition ==
                DeliveryDisposition.snoozed) {
          candidates.add((
            item: item,
            at: later.triggerAt,
            checkStart: null,
            again: true,
          ));
          continue;
        }
      }
      final deadline =
          item.reminder == null &&
          end != null &&
          !end.isAfter(now) &&
          end.isAfter(from);
      final at = deadline ? item.end! : startAt;
      if (at.isAfter(now) || !at.isAfter(from)) continue;
      if (!deadline && end != null && end.isBefore(now)) continue;
      candidates.add((
        item: item,
        at: at,
        checkStart: deadline ? startAt : null,
        again: false,
      ));
    }
    candidates.sort((a, b) {
      final order = a.at.compareTo(b.at);
      return order != 0 ? order : a.item.id.compareTo(b.item.id);
    });
    for (final candidate in candidates) {
      final item = candidate.item;
      final slot = ReminderSlot(
        at: candidate.at,
        channel: SlotChannel.singleTask,
        taskId: item.id,
        taskIds: {item.id},
        defaultStartMs: item.reminder == null
            ? item.start.millisecondsSinceEpoch
            : null,
      );
      final key = slot.uniqueKey;
      final prior = await store.readOccurrence(key);
      if (prior?.disposition != null ||
          (prior != null && prior.triggerAt.isAfter(now))) {
        continue;
      }
      if (candidate.again &&
          (prior?.snoozeSourceKey == null ||
              prior?.scheduleVersion != item.scheduleVersion)) {
        continue;
      }
      if (item.time.isAllDay) {
        final batch = await store.readOccurrence(
          ReminderSlot.keyForAt(taskId: null, at: slot.at),
        );
        if (batch != null && batch.isShown && batch.taskIds.contains(item.id)) {
          continue;
        }
      }
      if (candidate.checkStart case final start?) {
        // 按真正的开始提醒时刻查重，默认提前量不为零时也不能打断已约定的延后。
        final startKey = ReminderSlot.keyForAt(taskId: item.id, at: start);
        if (startKey != key &&
            (await store.readOccurrence(startKey))?.disposition != null) {
          continue;
        }
      }
      _offered[key] = slot;
      final version = item.scheduleVersion;
      if (candidate.again || version == null) {
        _card = null;
      } else if (_card?.slot.uniqueKey != key || _card?.version != version) {
        _card = (id: const Uuid().v4(), slot: slot, version: version);
      }
      final when = candidate.again
          ? '按约再提醒你一次'
          : candidate.checkStart != null
          ? '计划结束时间是 ${_stamp(candidate.at)}'
          : item.time.isAllDay
          ? '这是 ${_date(item.start)} 的全天安排'
          : '计划开始时间是 ${_stamp(item.start)}';
      return <String, Object?>{
        'id': key,
        if (_card case final card?) 'snoozeId': card.id,
        'taskId': item.id,
        'title': item.title,
        'text': '$when，方便时看一眼吧。',
      };
    }
    return null;
  }

  Future<void> acknowledge(String id, DateTime now) async {
    final slot = _offered[id];
    if (slot == null) return;
    // 在同一事务中复核和写入，不能覆盖其他入口已处理或取消的提醒。
    await database.transaction(() async {
      final store = ReminderOccurrenceStore(database: database);
      final prior = await store.readOccurrence(id);
      if (prior?.disposition != null) return;
      await _markShown(store, slot, prior, now);
    });
    _offered.remove(id);
  }

  Future<void> _markShown(
    ReminderOccurrenceStore store,
    ReminderSlot slot,
    ReminderOccurrence? prior,
    DateTime now,
  ) async {
    final id = slot.uniqueKey;
    final ledger = OccurrenceLedger();
    if (prior == null) {
      // 只重算刚刚送达的一个触发点，不取消或重排其他任务。
      final plan = ledger.recompute(
        entry: RecomputeEntry.coldStart,
        candidates: [slot],
        now: now,
      );
      final saved = await store.persistPlan(plan, now: now);
      if (!saved.ok || saved.inserted != 1) {
        throw StateError('agenda-receipt-failed');
      }
    } else {
      ledger.hydrate([prior]);
    }
    final disposition = ledger.markTriggered(occurrenceKey: id, now: now);
    final row = ledger.rows[id]!;
    await store.writeDisposition(
      occurrenceKey: id,
      disposition: disposition,
      attemptCount: row.attemptCount,
      firstPendingAt: row.firstPendingAt,
      now: now,
    );
    if (store.lastWriteError != null ||
        (await store.readOccurrence(id))?.disposition != disposition) {
      throw StateError('agenda-receipt-failed');
    }
  }

  Future<DateTime?> snooze(
    String reminderId,
    DesktopPersonalStore personal,
    DateTime now,
    ReminderDefaults defaults,
  ) async {
    final card = _card;
    if (card == null || card.id != reminderId) return null;
    final slot = card.slot;
    final taskId = slot.taskId!;
    final items = await _read(
      personal,
      taskIds: {taskId},
      lead: defaults.timedLeadMinutes,
    );
    if (items.length != 1 || items.single.scheduleVersion != card.version) {
      return null;
    }
    final key = slot.uniqueKey;
    final target = now.add(const Duration(minutes: 10));
    final saved = await database.transaction<DateTime?>(() async {
      if (_card != card) return null;
      final store = ReminderOccurrenceStore(database: database);
      final prior = await store.readOccurrence(key);
      if (prior?.snoozeSourceKey != null ||
          (prior?.disposition != null &&
              prior?.disposition != DeliveryDisposition.delivered)) {
        return null;
      }
      // 前台未回执时，同一事务确认原卡和登记新时刻。后者失败也要回滚前者。
      if (prior?.disposition == null) {
        await _markShown(store, slot, prior, now);
      }
      final error = await store.recordSnooze(
        taskId: taskId,
        triggerAt: target,
        now: now,
        sourceKey: key,
        scheduleVersion: card.version,
      );
      if (error != null) throw StateError('agenda-snooze-failed');
      final row = await store.readOccurrence(
        ReminderSlot.keyForAt(taskId: taskId, at: target),
      );
      if (row == null ||
          row.snoozeSourceKey != key ||
          row.scheduleVersion != card.version ||
          row.disposition != null) {
        throw StateError('agenda-snooze-failed');
      }
      return row.triggerAt;
    });
    if (saved != null) {
      _offered.remove(key);
      if (_card == card) _card = null;
    }
    return saved;
  }
}
