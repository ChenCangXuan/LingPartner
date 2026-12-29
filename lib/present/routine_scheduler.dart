/// 例行任务的到点扫描与派活（契约 `01` §1.4.2、`02` §2.9 与 §2.9.2、
/// `06` §6.2.4；M6 W4-1）。
///
/// ## 这一层只给两个事实
///
/// 「到点没有」与「迟了多久」（契约 `02` §2.9.2）。事实段由端口层写进派活
/// 描述，**调度层不写措辞、不写建议、也不决定要不要跟用户说**：措辞策略随
/// 人格变，写死在调度层就等于养出第二套「说话的人」。
///
/// ## 补跑只补最近一次
///
/// App 关了很久时，库里可能压着好几条到点的例行。调度 tick **只派
/// `nextOccurrenceUtc` 最大的那一条**（契约 `01` §1.4.2：补跑错过的例行
/// 任务只补最近一次，不补全部历史），其余到点行一律推进到下一次。
/// 理由：一次把积压全倒给宿主，派活队列会被历史淹没；只补最近一次、其余推到
/// 未来，是「不丢」与「不炸」之间的取舍。
///
/// ## tick 顺序写死
///
/// 1. 重入保护（上一拍没跑完就跳过这一拍）；
/// 2. `dueBefore(now)` 为空 → 空转一拍（`skippedEmpty`）；
/// 3. 取 `nextOccurrenceUtc` 最大的那条派活，其余到点行推进到未来并重排唤醒；
/// 4. 派活结果三路分派（见 [_dispatch]）。
///
/// ## 退避是逐条的
///
/// 退避粒度是**每条 routineId**（`_backoffByRoutine` + `_backoffUntil`），
/// 不是全局闸门：一条被宿主拒收（key-busy / capacity）时，别的到点行照跑。
/// 全局闸门只在「tick 自身抛异常」时用——那说明是环境坏了，不是某一条任务
/// 的问题。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../core/domain/routine/rrule.dart';
import '../core/logging/app_logger.dart';
import '../data/db/databases.dart';
import '../data/db/routine_store.dart';
import '../router/tools/domain_ports.dart';
import '../router/tools/routine_tools.dart';
import 'routine_port_impl.dart';

/// 调度 tick 的默认周期。
const Duration kRoutineTickInterval = Duration(seconds: 30);

/// 退避上限（秒）。
const int kRoutineBackoffMaxSeconds = 60;

/// `lastStateByRoutine` 最多留多少条（多了就把最旧的挤掉）。
const int kRoutineLastStateHistoryLimit = 50;

/// 兜底周期（秒）：规则推不出下一次时用它把行推到未来。
///
/// **这不是用户设定的节奏**，只是「别再卡在到点队列里」的兜底。
const int kRoutineFallbackPeriodSeconds = 3600;

/// 例行任务的到点调度器。
///
/// 装配由启动层做（见 `lib/main.dart` 的启动群）；调度语义全在本文件，
/// 端口只负责「派一次活」并回 `queued` / `rejected`。
///
/// 多人格进程里 [shared] 不是可靠入口：只在恰好装配了一个人格时才有值。
/// 取某人格的调度器一律用 [forPersona]，[ensureStarted] 按 personaKey 分桶、
/// 同键幂等，不同键各得一个独立实例。
class RoutineScheduler {
  /// 装配一个调度器（**不起定时器**：起定时器是 [start] 的事）。
  ///
  /// 用工厂 + 私有构造，是为了把「时钟可注入」这件事留在参数面上：私有构造
  /// 用位置初始化形参，字段名与参数名不必同名。
  factory RoutineScheduler({
    required RoutinePort port,
    required RoutineStore store,
    required String personaKey,
    RoutineWakeSink? wakes,
    DateTime Function()? clock,
    Duration interval = kRoutineTickInterval,
  }) => RoutineScheduler._(
    port,
    store,
    personaKey,
    wakes,
    clock ?? DateTime.now,
    interval,
  );

  RoutineScheduler._(
    this._port,
    this._store,
    this._personaKey,
    this._wakes,
    this._clock,
    this._interval,
  );

  final RoutinePort _port;
  final RoutineStore _store;
  final String _personaKey;
  final RoutineWakeSink? _wakes;
  final DateTime Function() _clock;
  final Duration _interval;

  Timer? _timer;
  bool _ticking = false;

  int _ticks = 0;
  int _fired = 0;
  int _skippedEmpty = 0;
  int _skippedBusy = 0;

  /// 到点但 `enabled = 0` 被挡下的行数（用户自己关掉的例行）。
  ///
  /// 与 `_skippedBusy` 分开记：那个是「环境暂时不让跑」，这个是「用户不让跑」，
  /// 混在一个读数里会让验收分不清是系统卡了还是用户关了。
  int _skippedDisabled = 0;
  int _failures = 0;

  /// 逐条退避的连续失败次数。
  final Map<String, int> _backoffByRoutine = <String, int>{};

  /// 逐条退避的到期时刻。
  final Map<String, DateTime> _backoffUntil = <String, DateTime>{};

  /// tick 自身连续失败次数（只在 tick 抛异常时用）。
  int _consecutiveTickFailures = 0;

  /// tick 级闸门：环境坏了时先歇一会儿，别把同一拍的错误放大成风暴。
  DateTime? _tickBackoffUntil;

  /// 最近一次派活结果（`queued` / `rejected` / `no_port:T8` …）。
  String? _lastState;

  /// 每条例行最近一次的派活结果（只留最近若干条）。
  final Map<String, String> _lastStateByRoutine = <String, String>{};

  /// 最近一次真正跑起来的时刻（从库里那一行复读，不自己记）。
  String? _lastRunAtUtc;

  /// personaKey → 进程级实例（按人格分桶，未装配的键不在表里）。
  static final Map<String, RoutineScheduler> _shared =
      <String, RoutineScheduler>{};

  /// 只有一个桶时返回该实例；零个或多个桶时返回 null。
  ///
  /// 多人格进程里这不是可靠入口，取某人格的调度器请用 [forPersona]。
  static RoutineScheduler? get shared =>
      _shared.length == 1 ? _shared.values.single : null;

  /// 纯查询：取某人格已装配的调度器，不新建、不 start。
  static RoutineScheduler? forPersona(String personaKey) => _shared[personaKey];

  /// 装配并启动指定人格的进程级实例。**同键幂等**：同一 personaKey 重复调用
  /// 直接返回已有实例，不再新建、不再重复 start；不同键各得一个独立实例。
  ///
  /// 已有实例时直接复用：**端口与仓储是启动期单例**，第二个实例只会造出
  /// 第二个扫描者，对同一条到点行派两次活。
  static RoutineScheduler ensureStarted({
    required RoutinePort port,
    required RoutineStore store,
    required String personaKey,
    RoutineWakeSink? wakes,
    DateTime Function()? clock,
    Duration interval = kRoutineTickInterval,
  }) {
    final RoutineScheduler? existing = _shared[personaKey];
    if (existing != null) {
      // 停过又装配（重连）时要让它重新走起来，`start` 自己是幂等的。
      existing.start();
      return existing;
    }
    final RoutineScheduler created = RoutineScheduler(
      port: port,
      store: store,
      personaKey: personaKey,
      wakes: wakes,
      clock: clock,
      interval: interval,
    );
    _shared[personaKey] = created;
    created.start();
    return created;
  }

  /// 停掉并丢弃全部分桶实例（测试隔离与重连用）。
  static void resetShared() {
    for (final RoutineScheduler scheduler in _shared.values) {
      scheduler.stop();
    }
    _shared.clear();
  }

  /// 启动定时扫描。**幂等**（重复调用不会造出第二个 Timer）。
  void start() {
    _timer ??= Timer.periodic(_interval, (Timer _) {
      unawaited(tick());
    });
  }

  /// 停止定时扫描。
  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  /// 跑一拍。返回本拍是否**真的派活成功**（只有 `queued` 算）。
  ///
  /// 返回值不是「本拍有没有干活」：`rejected` / 无宿主也算干了活，但没派成，
  /// 混成 true 会让读数把失败冒充成成功。
  Future<bool> tick() async {
    if (_ticking) {
      // 重入保护：上一拍还在派活（等宿主应答）时再来一拍，会对同一条到点行
      // 派两次活。
      _skippedBusy++;
      return false;
    }
    _ticking = true;
    _ticks++;
    final DateTime now = _clock().toUtc();
    try {
      final DateTime? gate = _tickBackoffUntil;
      if (gate != null && now.isBefore(gate)) {
        _skippedBusy++;
        return false;
      }
      final List<RoutineRow> due = await _store.dueBefore(
        personaKey: _personaKey,
        nowUtc: now,
      );
      if (due.isEmpty) {
        _skippedEmpty++;
        return false;
      }
      // 这一拍读库成功，说明环境是好的：清掉 tick 级退避。
      _consecutiveTickFailures = 0;
      _tickBackoffUntil = null;

      // 退避中的行本拍不碰：它们要么在等宿主腾出位置，要么上次尝试失败。
      final List<RoutineRow> eligible = <RoutineRow>[
        for (final RoutineRow row in due)
          if (!_isBackedOff(row.id, now)) row,
      ];
      if (eligible.isEmpty) {
        _skippedBusy++;
        return false;
      }

      // 用户关掉的例行不派活，**也不推进 next**。
      //
      // `routine_store.dueBefore` 只筛 `active = 1`，注释里写死了「enabled 不
      // 在这里筛」——所以「到点」不等于「该跑」，这个判断必须落在调度器这一层。
      // 为什么不推进 next：用户关掉再打开，下一次该在哪个时刻跑取决于原来的
      // rrule；把 next 推到未来等于替用户改了计划。等重新打开时，下一次 tick
      // 自然会把压着的那次补跑（补跑只补最近一次，见下）。
      final List<RoutineRow> runnable = <RoutineRow>[
        for (final RoutineRow row in eligible)
          if (row.enabled == 1) row,
      ];
      if (runnable.length != eligible.length) {
        _skippedDisabled += eligible.length - runnable.length;
      }
      if (runnable.isEmpty) {
        return false;
      }

      // 补跑只补最近一次：取 nextOccurrenceUtc 最大的那条派活。
      RoutineRow selected = runnable.first;
      for (final RoutineRow row in runnable) {
        if (_occurrenceOf(row).isAfter(_occurrenceOf(selected))) {
          selected = row;
        }
      }

      // 其余到点行：推进到未来并重排唤醒（它们不排队、不追补）。
      for (final RoutineRow row in runnable) {
        if (row.id == selected.id) continue;
        await _advance(row, now);
      }

      return await _dispatch(selected, now);
    } catch (error) {
      // tick 自身抛异常：只记失败与退避，**不动任何行**（半推一半不推会让
      // 库里出现既没跑也没排上的幽灵状态）。
      _failures++;
      _consecutiveTickFailures++;
      _tickBackoffUntil = now.add(
        Duration(seconds: _backoffSeconds(_consecutiveTickFailures)),
      );
      AppLogger.instance.w(
        'routine tick 失败 连续=$_consecutiveTickFailures '
        'type=${error.runtimeType}',
        tag: LogTag.router,
      );
      return false;
    } finally {
      _ticking = false;
    }
  }

  /// 单拍入口（测试用；不走定时器）。
  @visibleForTesting
  Future<void> tickOnce() async {
    await tick();
  }

  /// 派活并按结果分派（**三路写死**）。
  ///
  /// - `queued`：端口内部已经 `bumpRun`（跑过几次由端口维护），调度器只
  ///   负责算下一次、推进计划并重排唤醒；`fired` +1。
  /// - `rejected`（key-busy / capacity，瞬时）：**不推进 next**，逐条退避后
  ///   重试。理由：推进等于把用户设定的这次运行静默吞掉——「这次没排上」
  ///   不等于「这次不需要跑」。
  /// - 不可恢复的失败码（`no_port:T8` / `not_found` / `routine_inactive`）：
  ///   **推进 next 到未来并重排唤醒**。理由：无宿主不是暂时状态，无限重试
  ///   只会让到点队列永远堵着，那条例行从此再也轮不到。
  Future<bool> _dispatch(RoutineRow row, DateTime now) async {
    final DomainRecord result;
    try {
      result = await _port.runNow(row.id);
    } on DomainFailure catch (failure) {
      final String? unrecoverable = _unrecoverableState(failure);
      if (unrecoverable != null) {
        _failures++;
        _recordState(row.id, unrecoverable);
        await _advance(row, now);
        return false;
      }
      // 其它失败码：按瞬时处理（不推进 next，逐条退避重试）。
      _failures++;
      _recordState(row.id, failure.code);
      _backoffRoutine(row.id, now);
      return false;
    } catch (error) {
      _failures++;
      _recordState(row.id, 'dispatch_error');
      _backoffRoutine(row.id, now);
      AppLogger.instance.w(
        'routine 派活异常 routine=${row.id} type=${error.runtimeType}',
        tag: LogTag.router,
      );
      return false;
    }

    final String state = result['state']?.toString() ?? '';
    if (state == 'queued') {
      _fired++;
      _recordState(row.id, 'queued');
      _clearBackoff(row.id);
      await _advance(row, now);
      // 「上次真正跑起来」的时刻从库里那一行复读：端口 bumpRun 写进去的值
      // 才是事实，调度器自己记一份只会和库分叉。
      final RoutineRow? after = await _store.findById(row.id);
      _lastRunAtUtc = after?.lastRunAt;
      return true;
    }
    if (state == 'rejected') {
      _failures++;
      _recordState(row.id, 'rejected');
      _backoffRoutine(row.id, now);
      return false;
    }
    // 未知 state：按瞬时处理，不推进（宁可重试，也不把计划推掉）。
    _failures++;
    _recordState(row.id, state.isEmpty ? 'unknown_state' : state);
    _backoffRoutine(row.id, now);
    return false;
  }

  /// 推进一条例行的下一次触发时刻，并重排唤醒。
  Future<void> _advance(RoutineRow row, DateTime now) async {
    final DateTime next = _nextOccurrence(row, now);
    await _store.updateNextOccurrence(id: row.id, nextUtc: next);
    _clearBackoff(row.id);
    await _scheduleWake(row.id, next);
  }

  /// 下一次触发时刻：按 rrule 推；推不出就用兜底周期推到未来。
  DateTime _nextOccurrence(RoutineRow row, DateTime now) {
    RoutineRrule? rule;
    try {
      rule = RoutineRrule.parse(row.rrule);
    } on RoutineRruleException {
      rule = null;
    }
    if (rule != null) {
      final DateTime? next = rule.nextAfter(now);
      if (next != null) return next;
    }
    // 兜底（规则非法或 COUNT 用尽）：**必须落到未来**，否则这一行会永远卡在
    // 到点队列里，把后面的到点行一起堵住。
    final DateTime base = _occurrenceOf(row).isAfter(now) ? _occurrenceOf(row) : now;
    return base.add(_fallbackPeriod(rule));
  }

  /// 兜底周期（按频率粗估；只是兜底，不是用户设定的节奏）。
  Duration _fallbackPeriod(RoutineRrule? rule) {
    if (rule == null) {
      return const Duration(seconds: kRoutineFallbackPeriodSeconds);
    }
    switch (rule.freq) {
      case 'DAILY':
        return const Duration(days: 1);
      case 'WEEKLY':
        return const Duration(days: 7);
      case 'MONTHLY':
        return const Duration(days: 30);
      case 'YEARLY':
        return const Duration(days: 365);
      default:
        return const Duration(seconds: kRoutineFallbackPeriodSeconds);
    }
  }

  /// 某一行下一次触发的时刻（解析不了就当此刻，等价于「已经到点」）。
  DateTime _occurrenceOf(RoutineRow row) =>
      DateTime.tryParse(row.nextOccurrenceUtc)?.toUtc() ?? DateTime.utc(1970);

  /// 不可恢复的失败码 → 读数用的状态名；不是不可恢复就返回 null。
  String? _unrecoverableState(DomainFailure failure) {
    if (failure.code == 'no_port:T8') return 'no_port:T8';
    if (failure.code == 'not_found') return 'not_found';
    if (failure.code == 'routine_inactive') return 'routine_inactive';
    if (failure.detail == 'routine_inactive') return 'routine_inactive';
    return null;
  }

  /// 排下一次唤醒。**排不上不算失败**：库里那行才是真源，下一拍还会扫到。
  Future<void> _scheduleWake(String routineId, DateTime atUtc) async {
    final RoutineWakeSink? sink = _wakes;
    if (sink == null) return;
    try {
      await sink.scheduleNext(routineId: routineId, atUtc: atUtc);
    } catch (error) {
      AppLogger.instance.w(
        'routine 排唤醒失败 routine=$routineId type=${error.runtimeType}',
        tag: LogTag.router,
      );
    }
  }

  /// 退避秒数：下限一个 tick 周期，上限 60 秒。
  int _backoffSeconds(int consecutiveFailures) {
    final int factor = 1 << (consecutiveFailures - 1).clamp(0, 6);
    final int capped =
        factor > kRoutineBackoffMaxSeconds ? kRoutineBackoffMaxSeconds : factor;
    final int floor = kRoutineTickInterval.inSeconds;
    return capped < floor ? floor : capped;
  }

  /// 某条是否处于退避中。
  bool _isBackedOff(String routineId, DateTime now) {
    final DateTime? until = _backoffUntil[routineId];
    return until != null && now.isBefore(until);
  }

  /// 记一次逐条退避。
  void _backoffRoutine(String routineId, DateTime now) {
    final int count = (_backoffByRoutine[routineId] ?? 0) + 1;
    _backoffByRoutine[routineId] = count;
    _backoffUntil[routineId] = now.add(
      Duration(seconds: _backoffSeconds(count)),
    );
  }

  /// 清掉某条的退避（成功或推进到未来后调用）。
  void _clearBackoff(String routineId) {
    _backoffByRoutine.remove(routineId);
    _backoffUntil.remove(routineId);
  }

  /// 记一次派活结果（同时更新总状态与逐条状态）。
  void _recordState(String routineId, String state) {
    _lastState = state;
    _lastStateByRoutine[routineId] = state;
    while (_lastStateByRoutine.length > kRoutineLastStateHistoryLimit) {
      _lastStateByRoutine.remove(_lastStateByRoutine.keys.first);
    }
  }

  /// 当前生效的退避秒数（逐条与全局闸门里最大的那个；没有则为 0）。
  int _currentBackoffSeconds() {
    int max = 0;
    for (final MapEntry<String, int> entry in _backoffByRoutine.entries) {
      if (!_backoffUntil.containsKey(entry.key)) continue;
      final int seconds = _backoffSeconds(entry.value);
      if (seconds > max) max = seconds;
    }
    final DateTime? gate = _tickBackoffUntil;
    if (gate != null) {
      final int seconds = _backoffSeconds(_consecutiveTickFailures);
      if (seconds > max) max = seconds;
    }
    return max;
  }

  /// 诊断导出（键集写死，探针与验收都按这套键读数）。
  Map<String, Object?> diagnostics() {
    return <String, Object?>{
      'ticks': _ticks,
      'fired': _fired,
      'skippedEmpty': _skippedEmpty,
      'skippedBusy': _skippedBusy,
      'skippedDisabled': _skippedDisabled,
      'failures': _failures,
      'backoffSeconds': _currentBackoffSeconds(),
      'lastState': _lastState,
      'lastStateByRoutine': Map<String, String>.unmodifiable(
        _lastStateByRoutine,
      ),
      'lastRunAtUtc': _lastRunAtUtc,
    };
  }
}
