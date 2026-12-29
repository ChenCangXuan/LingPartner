/// `RoutinePort` 的生产实现（契约 `06` §6.2.4、`02` §2.9；M6 W3-1）。
///
/// ## 为什么落 `lib/present/` 而不是 `lib/router/tools/`
///
/// 这个实现要同时接两侧：`lib/data/`（`RoutineStore` 落库）与 `lib/present/`
/// （`WakeScheduler` 排下一次唤醒）。而 `lib/router/tools/` 是 Router 的工具面，
/// **不许 import `lib/data/` 之外的执行侧与 `lib/present/`**——它连
/// `lib/worker/` 都不能碰（契约 `01` 的依赖方向）。把本类塞进工具层，
/// 等于让 Router 的每次工具调用都可能去开数据库、排系统闹钟。
///
/// 因此分工是：接口（`RoutinePort`）留在 `lib/router/tools/routine_tools.dart`，
/// 实现落 `lib/present/routine_port_impl.dart`，由装配层在启动时注入
/// （`lib/present/routine_assembly.dart::buildRoutinePort`）。下一波挪它进工具层
/// 之前请先看这段：挪过去就得让工具层 import 数据层与调度层。
///
/// ## 排程失败为什么不算失败
///
/// `routines` 表是**真源**：到没到点、该不该跑，都以库里那行 `next_occurrence_utc`
/// 为准。系统闹钟（[RoutineWakeSink]）只是**让 App 在没开着的时候被叫醒**的加速器，
/// 调度 tick 仍是兜底（App 活着就会扫到）。所以排一次唤醒失败的实际后果只有一条：
/// **这条例行任务只在 App 活着时才会触发**。它不该让 `routine_create` 返回失败——
/// 用户设了任务、库里也确实写进去了，报错反而会让人以为没建成。
/// 失败只记一行日志 + 交给 `onWakeFailure` 上报，并留一个可钉的缝给单测
/// （[RoutineToolPortImpl.lastWakeOutcome]，照 `lib/worker/host_kit_probe_impl.dart::resolveAppVersion`
/// 那种「把不确定的外部结果抽成可观测字段」的写法）。
///
/// ## 返回体是契约的一部分
///
/// `create` 严格三键、`run_now` 严格三键（施工计划 C-3）：工具层只取这三键，
/// 多一个键就等于绕开契约偷传状态；而「排程成没成」属于诊断面，不进业务返回体。
library;

import 'package:flutter/foundation.dart';

import '../core/domain/routine/rrule.dart';
import '../core/logging/app_logger.dart';
import '../data/db/databases.dart';
import '../data/db/routine_store.dart';
import '../data/memory/local_day.dart';
import '../router/tools/domain_ports.dart';
import '../router/tools/routine_tools.dart';

/// 下一次唤醒的排程口（系统闹钟侧）。
///
/// 抽象放在消费侧（本文件）而不是 `lib/present/routine_assembly.dart`：端口只依赖
/// 「有人能把某个时刻排成一个唤醒」这件事，不需要知道它走的是
/// `WakeScheduler` + `MethodChannelReminderAlarmSink`。单测因此可以塞一个记录型替身，
/// 不必碰 MethodChannel。
abstract class RoutineWakeSink {
  /// 把 `routineId` 的下一次触发排到 `atUtc`。返回码 `'ok'` 之外一律视为没排上。
  Future<RoutineWakeOutcome> scheduleNext({
    required String routineId,
    required DateTime atUtc,
  });

  /// 撤销这条例行任务已排的唤醒（取消 / 重排前都要调）。
  Future<void> cancel(String routineId);
}

/// 一次排程尝试的结果。
///
/// `code` 只有 `'ok'` 与 `'wake-not-scheduled'` 两种（**不新造失败码**，
/// 契约 `06` §6.2.4 的失败码是闭集）；底层真实原因（`past-time`、`sink:*`、
/// `missing-plugin` 等）走 `onWakeFailure` 与日志，不进业务返回体。
class RoutineWakeOutcome {
  const RoutineWakeOutcome({required this.code, this.alarmKey = 0});

  /// `'ok'` 或 `'wake-not-scheduled'`。
  final String code;

  /// 系统闹钟键（`WakeScheduler.keyFor` 给的负值区间）；没排上时为 0。
  final int alarmKey;

  bool get ok => code == 'ok';
}

/// `RoutinePort` 的生产实现（`routines` 表的唯一业务入口）。
class RoutineToolPortImpl implements RoutinePort {
  RoutineToolPortImpl({
    required this.store,
    required this.personaKey,
    this.assignments,
    this.wakes,
    required this.clock,
    this.onWakeFailure,
  });

  final RoutineStore store;
  final String personaKey;

  /// 派活口（T8）。为 null 时 `run_now` 抛 `no_port:T8`——不是静默什么都不做。
  final AssignmentPort? assignments;

  /// 系统闹钟口。为 null 时 `create` 不排唤醒，只靠调度 tick 兜底。
  final RoutineWakeSink? wakes;

  /// 排程失败的上报口（底层稳定码）。生产装配时接日志/诊断，单测可用来断言。
  final void Function(String code)? onWakeFailure;

  /// 时钟（单测注入固定时刻；生产传 `DateTime.now`）。
  final DateTime Function() clock;

  /// 最近一次排程结果（`wakes == null` 或从未 `create` 过时为 null）。
  ///
  /// 存在的理由与 `lib/worker/host_kit_probe_impl.dart::resolveAppVersion` 同类：
  /// 「排程成没成」依赖 MethodChannel 与系统闹钟，单测无法从业务返回体里看出来
  /// （三键里不许有它），于是把它抽成一个可直接读的字段，测试钉它、生产读日志。
  @visibleForTesting
  RoutineWakeOutcome? lastWakeOutcome;

  @override
  Future<DomainRecord> create({
    required String title,
    required String prompt,
    required String rrule,
    required String target,
    required bool enabled,
  }) async {
    final DateTime now = clock();
    final RoutineRrule parsed;
    try {
      parsed = RoutineRrule.parse(rrule);
    } on RoutineRruleException catch (error) {
      // rrule 的稳定码原样进 detail：工具层会拼成 `bad_argument:rrule_*`，
      // 模型能据此改参数，比笼统一句「格式不对」有用。
      throw DomainFailure('bad_argument', error.code);
    }
    final DateTime? next = parsed.nextAfter(now.toUtc());
    if (next == null) {
      // COUNT 用尽：规则本身合法，但按它排不出下一次。
      throw const DomainFailure('bad_argument', 'rrule_count_exhausted');
    }
    final String routineId = await _allocateRoutineId(now);
    final String nextIso = RoutineStore.isoUtc(next);
    await store.insert(
      RoutineRow(
        id: routineId,
        personaKey: personaKey,
        title: title,
        prompt: prompt,
        rrule: rrule,
        target: target,
        enabled: enabled ? 1 : 0,
        active: 1,
        nextOccurrenceUtc: nextIso,
        createdAt: RoutineStore.isoUtc(now),
        cancelledAt: null,
        cancelReason: '',
        lastRunAt: null,
        runCount: 0,
      ),
    );

    final RoutineWakeSink? sink = wakes;
    if (sink != null) {
      lastWakeOutcome = await _scheduleWake(sink, routineId, next);
    }

    // 严格三键（C-3）：排程结果不进这里。
    return <String, Object?>{
      'routineId': routineId,
      'nextOccurrenceUtc': nextIso,
      'nextOccurrenceLocal': IsoTime.local(next),
    };
  }

  @override
  Future<DomainRecord> list({
    required bool activeOnly,
    required int limit,
    String? cursor,
  }) async {
    final int offset = _parseCursor(cursor);
    final List<RoutineRow> rows = await store.listPage(
      personaKey: personaKey,
      activeOnly: activeOnly,
      limit: limit,
      offset: offset,
    );
    // 六键与契约 §6.2.4 的清单项一一对应（工具层按这六个键取值）。
    final List<Object?> items = <Object?>[
      for (final RoutineRow row in rows)
        <String, Object?>{
          'routineId': row.id,
          'title': row.title,
          'rrule': row.rrule,
          'target': row.target,
          'active': row.active == 1,
          'nextOccurrenceUtc': row.nextOccurrenceUtc,
        },
    ];
    // 空页也按整页步进：列出来却读不回来（脏行被过滤）时游标不能原地打转。
    final int step = items.isEmpty ? limit : items.length;
    final String? nextCursor =
        items.length < limit ? null : 'o:${offset + step}';
    return <String, Object?>{
      'routines': items,
      'nextCursor': nextCursor,
    };
  }

  @override
  Future<DomainRecord> cancel(String routineId, {String? reason}) async {
    final RoutineRow? row = await store.findById(routineId);
    if (row == null) {
      throw const DomainFailure('not_found', 'routine');
    }
    if (row.active == 0) {
      // 幂等：已取消的再取消一次仍然成功，且**保留首次 cancelledAt**——
      // 覆盖会让「什么时候被取消的」变成最后一次点击的时间。
      return <String, Object?>{
        'routineId': routineId,
        'active': false,
        'cancelledAt': row.cancelledAt,
      };
    }
    final DateTime now = clock();
    final String atIso = RoutineStore.isoUtc(now);
    await store.markCancelled(id: routineId, atUtc: now, reason: reason ?? '');
    final RoutineWakeSink? sink = wakes;
    if (sink != null) {
      await _cancelWake(sink, routineId);
    }
    // 读回首次落库值：写方法内部吞错只记日志，读回才知道真写没写进去。
    final RoutineRow? after = await store.findById(routineId);
    return <String, Object?>{
      'routineId': routineId,
      'active': false,
      'cancelledAt': after?.cancelledAt ?? atIso,
    };
  }

  @override
  Future<DomainRecord> runNow(String routineId, {int? maxGoalRounds}) async {
    final RoutineRow? row = await store.findById(routineId);
    if (row == null) {
      throw const DomainFailure('not_found', 'routine');
    }
    if (row.active == 0) {
      throw const DomainFailure('bad_argument', 'routine_inactive');
    }
    // 落点必须在契约枚举内（`kRoutineTargets`）。
    //
    // 为什么在这里判而不是只在 `routine_create` 判：`target` 是库里的列，
    // 库里的值可能来自旧版本、手改或迁移，建的时候合法不等于跑的时候还合法。
    // 空串与未知值给不同的码：空串是「没填」，未知值是「填了个不认识的」，
    // 现场据此判断是用户漏填还是版本错位。
    final String target = row.target.trim();
    if (target.isEmpty) {
      throw const DomainFailure('bad_argument', 'routine_target_empty');
    }
    if (!kRoutineTargets.contains(target)) {
      throw DomainFailure('bad_argument', 'routine_target_unknown:$target');
    }
    final AssignmentPort? port = assignments;
    if (port == null) {
      // 宿主未连（T8 缺席）：显式失败，不冒充「已排队」。
      throw const DomainFailure('no_port:T8');
    }
    final DateTime now = clock();
    final String runId = 'run_${routineId}_${now.millisecondsSinceEpoch}';
    final DomainRecord record = await port.createAssignment(
      title: row.title,
      description: '${row.prompt}${_routineFactLine(row, now)}',
      continuityKey: 'routine:$routineId',
      // 例行任务都跑在手机 Worker 上（`target` 决定的是跑完把结果投到哪，
      // 不是在哪台机器上跑），所以轮数预算这一维确实用得上。
      kind: 'local',
      maxRounds: maxGoalRounds,
      now: now,
    );
    final String outcome = record['outcome']?.toString() ?? '';
    final String state;
    switch (outcome) {
      case 'created':
      case 'reused':
        state = 'queued';
        // 只有真排上才算「跑过一次」。rejected 记 lastRunAt 会把退避重试
        // 说成已运行，读数直接失真。
        await store.bumpRun(id: routineId, atUtc: now);
      case 'key-busy':
      case 'capacity':
        state = 'rejected';
      default:
        state = 'rejected';
        // 其余 outcome（含宿主侧新加的）保底 rejected，并把原值记进日志：
        // 不新造失败码（§6.2.4 的失败码是闭集），但不许把原因丢掉。
        // 键集里的 `outcome` 缺失有两种真实来源：宿主配套包未就绪
        // （`06` §6.2.9 的四码按契约**不进** outcome 闭集，只带
        // `dispatchFailureCode`），以及以后宿主侧新加的 outcome。
        // 两种都得让现场查得动：码与消息原样进日志，不塞进返回体。
        AppLogger.instance.w(
          'routine run_now 未预期 outcome=$outcome id=$routineId '
          'code=${record['dispatchFailureCode'] ?? record['code'] ?? '-'} '
          'msg=${record['message'] ?? '-'}',
          tag: LogTag.router,
        );
    }
    // run_now **不推进** nextOccurrenceUtc：手动跑一次不改计划，推进责任只在
    // 调度 tick 与 cancel 两处（否则「手动点一下」会把明早的定时吞掉）。
    return <String, Object?>{
      'runId': runId,
      'routineId': routineId,
      'state': state,
    };
  }

  @override
  DateTime now() => clock();

  /// 事实段（契约 §2.9.2）：只给「计划哪一刻」与「迟了多久」，不写措辞、不写建议。
  String _routineFactLine(RoutineRow row, DateTime now) {
    final DateTime? scheduled = DateTime.tryParse(row.nextOccurrenceUtc)?.toUtc();
    int lateSeconds = 0;
    if (scheduled != null) {
      final int diff = now.toUtc().difference(scheduled).inSeconds;
      lateSeconds = diff > 0 ? diff : 0;
    }
    return '\n\n[routine] scheduled_utc=${row.nextOccurrenceUtc}; '
        'late_by_seconds=$lateSeconds; late=${lateSeconds > 0}';
  }

  Future<String> _allocateRoutineId(DateTime now) async {
    final int millis = now.millisecondsSinceEpoch;
    String candidate = '$kRoutineIdPrefix$millis';
    int suffix = 1;
    // 同毫秒内连续创建（或跨重启撞上同一毫秒）时补 `_n` 后缀，
    // 避免第二次 insert 被主键冲突吞掉（写方法内部只记日志不抛）。
    while (await store.findById(candidate) != null) {
      suffix++;
      candidate = '$kRoutineIdPrefix${millis}_$suffix';
    }
    return candidate;
  }

  int _parseCursor(String? cursor) {
    if (cursor == null || cursor.isEmpty) return 0;
    final RegExpMatch? match = RegExp(r'^o:(\d+)$').firstMatch(cursor);
    if (match == null) {
      throw const DomainFailure('bad_argument', 'cursor');
    }
    return int.parse(match.group(1)!);
  }

  Future<RoutineWakeOutcome> _scheduleWake(
    RoutineWakeSink sink,
    String routineId,
    DateTime atUtc,
  ) async {
    RoutineWakeOutcome raw;
    try {
      raw = await sink.scheduleNext(routineId: routineId, atUtc: atUtc);
    } catch (error) {
      AppLogger.instance.w(
        'wake-not-scheduled routine=$routineId code=exception '
        '${AppLogger.summarizeError(error)}',
        tag: LogTag.router,
      );
      onWakeFailure?.call('wake-not-scheduled');
      return const RoutineWakeOutcome(code: 'wake-not-scheduled');
    }
    if (raw.ok) {
      return raw;
    }
    // 底层码只进日志与上报口；对外的 outcome 一律折成 wake-not-scheduled。
    AppLogger.instance.w(
      'wake-not-scheduled routine=$routineId code=${raw.code}',
      tag: LogTag.router,
    );
    onWakeFailure?.call(raw.code);
    return RoutineWakeOutcome(code: 'wake-not-scheduled', alarmKey: raw.alarmKey);
  }

  Future<void> _cancelWake(RoutineWakeSink sink, String routineId) async {
    try {
      await sink.cancel(routineId);
    } catch (error) {
      // 取消失败不清库：库里 active=0 才是真源，闹钟侧最多多叫一次，
      // 那次也会被调度器按 inactive 丢掉。
      AppLogger.instance.w(
        'routine wake-cancel 失败 routine=$routineId ${AppLogger.summarizeError(error)}',
        tag: LogTag.router,
      );
    }
  }
}
