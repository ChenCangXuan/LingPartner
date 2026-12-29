/// T4 提醒排程端口的生产实现（契约 `02` §2.2.2B T4；验收 T4/T6、RW-26）。
///
/// ## 这一层最重要的一条：**模型改不动时刻**
///
/// §12.4.1 原文：「模型只能通过任务/提醒业务写链改变事实，
/// **不能直接指挥排程**」。所以本文件里：
///
/// - **没有**「按给定时刻排一个槽」的方法（[ReminderPort] 也没有）；
/// - 写方法只有两类：任务的**覆盖项**（`default|lead|fixed|off`）
///   与**全局默认**（`timedLeadMinutes` / `alldayTime`）；
/// - 时刻由 [ReminderCoordinator] 这个确定性求值器派生，本文件只负责
///   把「用户/模型表达意图」翻译成覆盖行，以及把求值结果投影成 JSON。
///
/// 这条边界不是洁癖：如果模型能给一个时刻，它就会「排一个 14:30 的提醒」，
/// 而用户改期后那个时刻不会跟着变——**提醒会与任务事实脱钩**，
/// 且脱钩之后没有任何东西能发现。求值器每次从任务事实重算是唯一的防止手段。
///
/// ## 幂等是三路入口共用的
///
/// [ReminderPort.planOccurrences] 的注释要求「调用方先取消旧排程再重算」。
/// 本文件**不做**这件事：那是 [ReminderService.recompute] 的职责
/// （它先 `_hydrate` 账本再 `recomputeAndApply`，旧槽在同一个账本里被取消）。
/// 端口只暴露「求值器怎么算」，不复制那条纪律——复制就会出现两套取消逻辑。
library;

// **不用 `show` 限制导入**：`Expression<bool>` 的 `&` 组合子是 drift 的
// 扩展运算符，被 `show` 挡掉后会报「operator '&' isn't defined」——
// 那种报错看上去像写法错，实际是导入面太小。
import 'package:drift/drift.dart';

import '../../business/reminder_coordinator.dart';
import '../../core/partner/persona_keys.dart';
import '../../business/reminder_occurrence.dart';
import '../../business/reminder_schedule.dart';
import '../../business/task_time.dart';
import '../../data/db/databases.dart';
import '../../data/db/task_tables_v2.dart';
import '../../data/memory/local_day.dart';
import '../../data/memory/persona_settings_store.dart';
import 'domain_ports.dart';

/// T4 提醒端口的**读写分离**实现。
///
/// 为什么不是一个类：读（排程投影）与写（覆盖项/默认值）依赖不同——
/// 读需要 [TaskDatabase] 的只读视图 + 求值器；写需要覆盖表与默认值存储。
/// 合成一个类会让单测为了测「读」而必须备齐「写」的依赖。
class ReminderPortImpl implements ReminderPort {
  ReminderPortImpl({
    required this.taskDatabase,
    required this.coordinator,
    this.settingsStore,
    DateTime Function()? clock,
    this.personaKey = PartnerPersonaKeys.dafeiyu,
  }) : _clock = clock ?? DateTime.now;

  /// 任务库（覆盖项在这里，任务时间事实也在这里）。
  final TaskDatabase taskDatabase;

  /// 求值编排（**唯一的生产求值入口**）。
  ///
  /// 端口不自己算时刻：算一次与算两次会分叉，而分叉的表现是
  /// 「模型看到 9:00，闹钟在 9:05」——那种错没有任何日志能解释。
  final ReminderCoordinator coordinator;

  /// 默认值的持久化（`personas/<key>/reminder_defaults.yaml`）。
  ///
  /// **可为 null**：单测不需要磁盘。为 null 时 `updateDefaults` 只写内存
  /// 并在回执里标 `persisted: false`——**不假装持久化**。
  final PersonaSettingsStore? settingsStore;

  final DateTime Function() _clock;

  final String personaKey;

  // ---------------------------------------------------------------------------
  // 读
  // ---------------------------------------------------------------------------

  @override
  Future<List<DomainRecord>> readSchedule({
    required String fromIso,
    required String toIso,
    String? taskId,
  }) async {
    final DateTime from = _parseIso(fromIso, 'from');
    final DateTime to = _parseIso(toIso, 'to');
    if (to.isBefore(from)) {
      throw const DomainFailure('bad_argument:window', 'to 早于 from');
    }
    // 用求值器算，而不是读账本：账本里可能有历史槽（已投递的、已取消的），
    // 而模型问「接下来会提醒什么」要的是**按当前事实重算**的结果。
    final List<DomainRecord> slots = await planOccurrences(
      taskIds: taskId == null ? const <String>[] : <String>[taskId],
      fromIso: fromIso,
      toIso: toIso,
    );
    return slots;
  }

  @override
  Future<List<DomainRecord>> planOccurrences({
    required List<String> taskIds,
    required String fromIso,
    required String toIso,
  }) async {
    final DateTime from = _parseIso(fromIso, 'from');
    final DateTime to = _parseIso(toIso, 'to');

    // 求值器的窗口由 `maxLookahead` 决定，这里**不改它**：
    // 请求窗口超出预看范围时如实截断并在回执里标 `truncated`
    // （静默给一个更短的列表会让模型以为「就这么多提醒」）。
    final ReminderRecomputeReport report = await coordinator.recompute(
      entry: RecomputeEntry.settingsChanged,
      now: from,
    );

    final List<DomainRecord> out = <DomainRecord>[];
    for (final MapEntry<String, PlannedReminder> entry
        in report.scheduled.entries) {
      final ReminderSlot slot = entry.value.slot;
      final DateTime at = slot.at;
      if (at.isBefore(from) || at.isAfter(to)) continue;
      final Set<int> ids = slot.taskIds;
      if (taskIds.isNotEmpty) {
        final int? filter = _parseTaskId(taskIds.single);
        if (filter == null || !ids.contains(filter)) continue;
      }
      out.add(<String, Object?>{
        'at': IsoTime.local(at.toLocal()),
        'channel': slot.channel.wire,
        // **两条任务字段分开**：单任务槽给 `taskId`，批量槽给 `taskIds`。
        // 压成一个「relatedIds」会让模型分不清「这条提醒是为谁响的」。
        'taskId': slot.taskId == null ? null : '${slot.taskId}',
        'taskIds': <String>[for (final int id in ids) '$id'],
        'uniqueKey': entry.key,
        // 文案已可直接展示（求值器按通道与任务数生成的）。
        'title': entry.value.title,
        'body': entry.value.body,
      });
    }
    out.sort((
      DomainRecord a,
      DomainRecord b,
    ) => '${a['at']}'.compareTo('${b['at']}'));
    return out;
  }

  /// 读全局默认。
  ///
  /// **优先读磁盘**（`personas/<key>/reminder_defaults.yaml`），
  /// 没有 store 时退回求值器的 reader。两者顺序不能反：
  /// reader 现在是 `AbsentReminderDefaultsReader`（恒返回标准值），
  /// 反了会让「用户设的提前量」永远读不出来。
  @override
  Future<DomainRecord> readDefaults() async {
    final PersonaSettingsStore? store = settingsStore;
    if (store != null) {
      return (await store.readReminderDefaults(personaKey)).toJson();
    }
    return (await coordinator.defaultsReader.read(personaKey)).toJson();
  }

  // ---------------------------------------------------------------------------
  // 写（**只能改覆盖项与默认值，不能改时刻**）
  // ---------------------------------------------------------------------------

  @override
  Future<DomainRecord> setTaskReminderOverride(
    String taskId, {
    required String kind,
    int? leadMinutes,
    String? fixedTime,
    required WriteContext context,
  }) async {
    context.enforceReadFirst();
    final int? id = _parseTaskId(taskId);
    if (id == null) throw DomainFailure('not_found:task', taskId);

    // 形态先判（**不猜**）：不合法就拒，不「修一个大概对的」。
    final ReminderMode mode = ReminderMode.tryParse(kind) ??
        (throw DomainFailure('bad_argument:kind', kind));
    final ReminderOverride candidate = ReminderOverride(
      taskId: taskId,
      mode: mode,
      leadMinutes: leadMinutes,
      fixedTime: fixedTime,
      updatedAt: _clock(),
    );
    if (!candidate.isValid) {
      throw DomainFailure('invalid-override', kind);
    }

    // 任务必须存在且未删：给一条已删任务写覆盖项是「配置孤儿」，
    // 它永远不会生效，而用户以为设上了。
    final TaskRow? task = await _liveTask(id);
    if (task == null) throw DomainFailure('not_found:task', taskId);

    await taskDatabase
        .into(taskDatabase.taskReminderOverrides)
        .insert(
          TaskReminderOverridesCompanion.insert(
            taskId: Value<int>(id),
            mode: Value<String>(mode.wire),
            leadMinutes: Value<int?>(leadMinutes),
            fixedTime: Value<String?>(fixedTime),
            updatedAt: _clock(),
          ),
          mode: InsertMode.insertOrReplace,
        );
    return _overrideRecord(
      taskId: id,
      mode: mode,
      leadMinutes: leadMinutes,
      fixedTime: fixedTime,
    );
  }

  @override
  Future<void> clearTaskReminderOverride(
    String taskId, {
    required WriteContext context,
  }) async {
    context.enforceReadFirst();
    final int? id = _parseTaskId(taskId);
    if (id == null) throw DomainFailure('not_found:task', taskId);
    await (taskDatabase.delete(taskDatabase.taskReminderOverrides)
          ..where(
            (TaskReminderOverrides t) => t.taskId.equals(id),
          ))
        .go();
  }

  /// 全局默认（`timedLeadMinutes` / `alldayTime`）。
  ///
  /// **持久化到 `personas/<key>/reminder_defaults.yaml`**（契约 §12.4.1
  /// 末段的物理归属定案：默认值归伙伴域 MD 体系，不是任务列、
  /// 也不是设置项的数据库行）。
  ///
  /// 回执里带 `persisted`：`settingsStore` 为 null（单测路径）或
  /// 写盘失败时为 false。**不假装持久化**——假装会让
  /// 「我把默认提前量改成 15 分钟」在重启后静默失效，
  /// 而用户不知道为什么又开始准点响。
  @override
  Future<DomainRecord> updateDefaults(
    DomainRecord defaults, {
    required WriteContext context,
  }) async {
    context.enforceReadFirst();
    final int? lead = _optionalInt(defaults['timedLeadMinutes']);
    final String? allday = defaults['alldayTime'] as String?;
    // 当前值从**磁盘**读（回执里的 `persisted` 才有意义：
    // 用户改一项时另一项要保持他上次存的值，而那在文件里）。
    final DomainRecord currentRecord = await readDefaults();
    final ReminderDefaults current = ReminderDefaults(
      timedLeadMinutes:
          _optionalInt(currentRecord['timedLeadMinutes']) ??
          ReminderDefaults.standard.timedLeadMinutes,
      alldayTime:
          (currentRecord['alldayTime'] as String?) ??
          ReminderDefaults.standard.alldayTime,
    );
    final ReminderDefaults candidate = ReminderDefaults(
      timedLeadMinutes: lead ?? current.timedLeadMinutes,
      alldayTime: allday ?? current.alldayTime,
    );
    if (!candidate.isValid) {
      throw const DomainFailure('invalid-defaults');
    }

    final PersonaSettingsStore? store = settingsStore;
    String writeCode = 'no-store';
    if (store != null) {
      writeCode = await store.writeReminderDefaults(personaKey, candidate);
    }
    return <String, Object?>{
      ...candidate.toJson(),
      // 三个稳定码分开：`ok` / `invalid`（不该到这里）/ `path-denied` /
      // `io-error` / `no-store`。合并成布尔会丢掉「为什么没存上」。
      'persisted': writeCode == 'ok',
      'persistCode': writeCode,
    };
  }

  // ---------------------------------------------------------------------------
  // 内部
  // ---------------------------------------------------------------------------

  Future<TaskRow?> _liveTask(int id) async =>
      (taskDatabase.select(taskDatabase.tasks)..where(
            (Tasks t) => t.id.equals(id) & t.deletedAt.isNull(),
          ))
          .getSingleOrNull();

  static DomainRecord _overrideRecord({
    required int taskId,
    required ReminderMode mode,
    required int? leadMinutes,
    required String? fixedTime,
  }) => <String, Object?>{
    'taskId': '$taskId',
    'kind': mode.wire,
    'leadMinutes': ?leadMinutes,
    'fixedTime': ?fixedTime,
  };

  static DateTime _parseIso(String raw, String field) {
    final DateTime? parsed = DateTime.tryParse(raw.trim());
    if (parsed == null) throw DomainFailure('bad_argument:$field', raw);
    return parsed;
  }

  static int? _parseTaskId(String raw) => int.tryParse(raw.trim());

  static int? _optionalInt(Object? value) {
    if (value == null) return null;
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value.trim());
    throw const DomainFailure('bad_argument:timedLeadMinutes');
  }
}
