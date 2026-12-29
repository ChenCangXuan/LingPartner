/// 全应用唯一的单串行日结协调器（§5.1）。
///
/// 合并原先分散的 3 个独立 `DayBoundaryTimer`（巩固/备份/巡检）与 30 分钟周期轮询，
/// 统一由本协调器按 `LogicalDay` 换日点驱动：
/// - 前台对话让路闸：正在流式输出或近 5 分钟内有对话活动时延后 5 分钟重试，
///   最长累计延后 45 分钟（到上限后待当前 HTTP 流结束立即推进）；
/// - 串行补跑缺失生活日，每个生活日严格按「步骤 1 抽提/转正/日汇总 →
///   步骤 2 L1/L2/索引 → 步骤 3 跨伙伴共享画像（显式锚定已结算生活日）」执行，
///   单步均包硬超时预算，避免单次超时拖死整条管线；
/// - `finally` 阶段（0 模型调用）无条件保证执行步骤 4 记忆巡检与步骤 5 同日幂等备份；
/// - 清晨补跑落地后触发单日一次静默热刷新，使同一代际内下一轮自动加载最新昨日摘要。
library;

import 'dart:async';
import 'dart:convert';

import '../../business/logical_day.dart';
import '../../core/logging/app_logger.dart';
import '../../data/memory/day_boundary_timer.dart';
import '../../data/memory/portrait_types.dart'
    show portraitDateKey, tryParsePortraitDateKey;
import '../../router/partner_runner_pool.dart';
import '../../router/session_rotation.dart' show PartnerActivityClock;
import '../../router/watermark.dart';
import '../../worker/portrait_stage.dart';

/// 单步对话抽取的最小读数。
class DayCloseExtractStepResult {
  const DayCloseExtractStepResult({
    required this.scannedTurns,
    this.reason = 'ok',
  });

  final int scannedTurns;
  final String reason;
}

/// 一次日结协调运行的汇总结果（供日志与回归测试断言）。
class DayCloseRunReport {
  const DayCloseRunReport({
    required this.trigger,
    this.deferred = false,
    this.completedDays = const <DateTime>[],
    this.llmStepsFailed = false,
    this.inspectorRan = false,
    this.backupRan = false,
    this.morningHotRefreshed = false,
  });

  final String trigger;
  final bool deferred;
  final List<DateTime> completedDays;
  final bool llmStepsFailed;
  final bool inspectorRan;
  final bool backupRan;
  final bool morningHotRefreshed;
}

/// 共享画像阶段是否已经完成，或确认此前已有有效快照。
///
/// `written: true` 且无失败码包括正常生成、承接旧正文和无历史的空草稿；
/// `shared-daily-already-done` 只在磁盘上的 active 非空非结转快照仍有效时算完成。
/// 权限拒绝、模型/解析失败、回读缺失、`carried_stale` 等未写入结果都必须保留
/// 待补状态，不能被当成成功。
bool isSharedPortraitStageSettled(PortraitStageResult? result) {
  if (result == null || result.failureCode != null) return false;
  if (result.written) return result.snapshot != null;
  if (result.reason != 'shared-daily-already-done') return false;
  final snapshot = result.snapshot;
  return snapshot != null &&
      snapshot.status == 'active' &&
      !snapshot.isEmptyGrid &&
      !snapshot.carried;
}

/// 缺失生活日补跑委托。
typedef DayCloseCatchupRunner =
    Future<List<DateTime>> Function({
      required String personaKey,
      required DateTime now,
      required Future<bool> Function(
        DateTime boundary, {
        required int catchUpIndex,
      })
      runDay,
    });

/// 进程内唯一串行日结协调器。
class DayClosePipelineCoordinator {
  DayClosePipelineCoordinator({
    required this.personaKeys,
    required this.extractPendingBatch,
    required this.promoteCandidates,
    required this.runDailyRollup,
    required this.runPersonaConsolidation,
    required this.rebuildSelfState,
    required this.rebuildMemoryIndex,
    required this.runSharedPortrait,
    required this.runCatchupForPersona,
    this.markDayCompleted,
    this.runInspector,
    this.runBackupIfMissing,
    this.onMorningCatchupLanded,
    this.isChatBusy,
    this.isStreamInFlight,
    this.lastUserActivityAt,
    this.checkpointKv,
    DateTime Function()? clock,
    Timer Function(Duration delay, void Function() callback)? timerFactory,
    this.yieldDelay = const Duration(minutes: 5),
    this.recentActivityWindow = const Duration(minutes: 5),
    this.maxDeferral = const Duration(minutes: 45),
    this.extractBatchTimeout = const Duration(seconds: 60),
    this.stepTimeout = const Duration(seconds: 90),
    this.maxExtractBatchesPerDay = 50,
  }) : _clock = clock ?? DateTime.now,
       _timerFactory = timerFactory ?? Timer.new {
    _boundaryTimer = DayBoundaryTimer(
      onBoundary: (DateTime boundary) =>
          runPipeline(trigger: 'boundary', liveBoundary: boundary),
      now: _clock,
      timerFactory: _timerFactory,
      onError: (Object error, StackTrace _) {
        AppLogger.instance.w(
          '统一日结定时器回调异常 type=${error.runtimeType}',
          tag: LogTag.router,
        );
      },
    );
  }

  final List<String> personaKeys;
  final Future<DayCloseExtractStepResult> Function(
    String personaKey, {
    required DateTime beforeExclusive,
  })
  extractPendingBatch;
  final Future<void> Function(String personaKey) promoteCandidates;
  final Future<void> Function(
    String personaKey, {
    required DateTime triggeredAt,
  })
  runDailyRollup;
  final Future<bool> Function(String personaKey) runPersonaConsolidation;
  final Future<void> Function(String personaKey) rebuildSelfState;
  final Future<void> Function(String personaKey) rebuildMemoryIndex;
  final Future<void> Function({
    required List<String> personaKeys,
    required DateTime targetDay,
  })
  runSharedPortrait;
  final DayCloseCatchupRunner runCatchupForPersona;
  final Future<void> Function(String personaKey, DateTime boundary)?
  markDayCompleted;
  final Future<void> Function(DateTime now)? runInspector;
  final Future<void> Function(DateTime now)? runBackupIfMissing;
  final Future<void> Function(String currentLogicalDayKey)?
  onMorningCatchupLanded;

  final bool Function()? isChatBusy;
  final bool Function()? isStreamInFlight;
  final DateTime? Function()? lastUserActivityAt;
  final WatermarkKv? checkpointKv;

  final DateTime Function() _clock;
  final Timer Function(Duration delay, void Function() callback) _timerFactory;
  final Duration yieldDelay;
  final Duration recentActivityWindow;
  final Duration maxDeferral;
  final Duration extractBatchTimeout;
  final Duration stepTimeout;
  final int maxExtractBatchesPerDay;

  late final DayBoundaryTimer _boundaryTimer;
  late final _DayCloseStageStore _stageStore = _DayCloseStageStore(
    checkpointKv ?? InMemoryWatermarkKv(),
  );
  Timer? _deferTimer;
  DateTime? _deferStartedAt;
  bool _started = false;
  bool _disposed = false;
  Future<DayCloseRunReport>? _inFlight;

  bool get isStarted => _started;
  bool get isDisposed => _disposed;
  bool get isRunning => _inFlight != null;

  /// 启动协调器：臂起全应用唯一生活日界定时器，并触发一次冷启补跑。
  void start({bool triggerStartupCatchup = true}) {
    if (_disposed || _started) return;
    _started = true;
    _boundaryTimer.start();
    if (triggerStartupCatchup) {
      unawaited(runPipeline(trigger: 'startup'));
    }
  }

  /// 用户修改「我的一天从几点开始」后立刻重算下一次生活日界闹钟。
  void reschedule() {
    if (_disposed || !_started) return;
    _boundaryTimer.reschedule();
  }

  /// App 切回前台时触发补跑检查（弥补 Android Doze 错过的日界）。
  Future<DayCloseRunReport> onAppResumed() => runPipeline(trigger: 'resumed');

  /// 执行一次串行日结（单飞互斥 + 前台让路闸 + `finally` 巡检与备份兜底）。
  Future<DayCloseRunReport> runPipeline({
    required String trigger,
    DateTime? liveBoundary,
  }) {
    final Future<DayCloseRunReport>? active = _inFlight;
    if (active != null) return active;
    final Future<DayCloseRunReport> task = _execute(
      trigger: trigger,
      liveBoundary: liveBoundary,
    );
    _inFlight = task;
    return task.whenComplete(() {
      if (identical(_inFlight, task)) {
        _inFlight = null;
      }
    });
  }

  Future<DayCloseRunReport> _execute({
    required String trigger,
    DateTime? liveBoundary,
  }) async {
    if (_disposed) {
      return DayCloseRunReport(trigger: trigger);
    }
    final DateTime now = _clock();
    if (_shouldYieldToForegroundChat(now)) {
      _scheduleDeferredRetry(trigger: trigger, liveBoundary: liveBoundary);
      AppLogger.instance.i(
        '日结让路前台对话 trigger=$trigger deferMinutes=${yieldDelay.inMinutes}',
        tag: LogTag.router,
      );
      return DayCloseRunReport(trigger: trigger, deferred: true);
    }

    _deferTimer?.cancel();
    _deferTimer = null;
    _deferStartedAt = null;

    final List<DateTime> completedDays = <DateTime>[];
    bool llmStepsFailed = false;
    bool morningHotRefreshed = false;

    try {
      if (liveBoundary != null) {
        final DateTime targetDay = LogicalDay.logicalTodayAt(
          liveBoundary.subtract(const Duration(seconds: 1)),
        );
        final bool ok = await _runSingleLogicalDay(
          targetDay: targetDay,
          targetBoundary: liveBoundary,
          markCompletedOnSuccess: true,
        );
        if (ok) {
          completedDays.add(targetDay);
          if (onMorningCatchupLanded != null) {
            try {
              final String todayKey = LogicalDay.formatIsoDate(
                LogicalDay.logicalTodayAt(_clock()),
              );
              await onMorningCatchupLanded!(todayKey);
              morningHotRefreshed = true;
            } on Object catch (error) {
              AppLogger.instance.w(
                '实点日结热刷新失败 type=${error.runtimeType}',
                tag: LogTag.router,
              );
            }
          }
        } else {
          llmStepsFailed = true;
        }
      } else {
        bool personaProgress = false;
        for (final String pk in personaKeys) {
          try {
            final List<DateTime> done = await runCatchupForPersona(
              personaKey: pk,
              now: now,
              runDay: (DateTime boundary, {required int catchUpIndex}) async {
                final DateTime day = LogicalDay.logicalTodayAt(
                  boundary.subtract(const Duration(seconds: 1)),
                );
                final bool ok = await _runPersonaStageForDay(
                  personaKey: pk,
                  targetBoundary: boundary,
                  targetDay: day,
                );
                if (ok) personaProgress = true;
                return ok;
              },
            );
            for (final DateTime day in done) {
              if (await _ensurePendingPortraitIfReady(day)) {
                personaProgress = true;
              }
            }
          } on Object catch (error) {
            llmStepsFailed = true;
            AppLogger.instance.w(
              '日结补跑人格异常 persona=$pk type=${error.runtimeType}',
              tag: LogTag.router,
            );
          }
        }
        final List<DateTime> pendingPortraitDays = await _pendingPortraitDays();
        for (final DateTime closedDay in pendingPortraitDays) {
          try {
            final bool ok = await _runSharedPortraitForDay(closedDay);
            if (ok) {
              completedDays.add(closedDay);
            } else {
              llmStepsFailed = true;
            }
          } on Object catch (error) {
            llmStepsFailed = true;
            AppLogger.instance.w(
              '日结共享画像失败 day=${LogicalDay.formatIsoDate(closedDay)} '
              'type=${error.runtimeType}',
              tag: LogTag.router,
            );
          }
        }
        if ((personaProgress || completedDays.isNotEmpty) &&
            onMorningCatchupLanded != null) {
          try {
            final String todayKey = LogicalDay.formatIsoDate(
              LogicalDay.logicalTodayAt(_clock()),
            );
            await onMorningCatchupLanded!(todayKey);
            morningHotRefreshed = true;
          } on Object catch (error) {
            AppLogger.instance.w(
              '清晨补跑热刷新失败 type=${error.runtimeType}',
              tag: LogTag.router,
            );
          }
        }
      }
    } on Object catch (error) {
      llmStepsFailed = true;
      AppLogger.instance.w(
        '日结主链异常 trigger=$trigger type=${error.runtimeType}',
        tag: LogTag.router,
      );
    } finally {
      // 步骤 4–5：0 模型调用，任何模型/网络/超时失败后均必须执行。
      await _runGuaranteedMaintenance(now);
    }

    return DayCloseRunReport(
      trigger: trigger,
      completedDays: List<DateTime>.unmodifiable(completedDays),
      llmStepsFailed: llmStepsFailed,
      inspectorRan: _lastInspectorRan,
      backupRan: _lastBackupRan,
      morningHotRefreshed: morningHotRefreshed,
    );
  }

  bool _lastInspectorRan = false;
  bool _lastBackupRan = false;

  Future<void> _runGuaranteedMaintenance(DateTime now) async {
    _lastInspectorRan = false;
    _lastBackupRan = false;
    if (runInspector != null) {
      try {
        await runInspector!(now).timeout(stepTimeout);
        _lastInspectorRan = true;
      } on Object catch (error) {
        AppLogger.instance.w(
          '日结兜底巡检失败 type=${error.runtimeType}',
          tag: LogTag.db,
        );
      }
    }
    if (runBackupIfMissing != null) {
      try {
        await runBackupIfMissing!(now).timeout(stepTimeout);
        _lastBackupRan = true;
      } on Object catch (error) {
        AppLogger.instance.w(
          '日结兜底备份失败 type=${error.runtimeType}',
          tag: LogTag.db,
        );
      }
    }
  }

  Future<bool> _runSingleLogicalDay({
    required DateTime targetDay,
    required DateTime targetBoundary,
    required bool markCompletedOnSuccess,
  }) async {
    bool personasOk = true;
    for (final String pk in personaKeys) {
      final bool ok = await _runPersonaStageForDay(
        personaKey: pk,
        targetBoundary: targetBoundary,
        targetDay: targetDay,
      );
      if (ok && markCompletedOnSuccess && markDayCompleted != null) {
        await markDayCompleted!(pk, targetBoundary);
      }
      if (!ok) personasOk = false;
    }
    if (!personasOk) return false;
    final List<DateTime> pending = await _pendingPortraitDays();
    if (!pending.any((DateTime day) => _sameCalendarDay(day, targetDay))) {
      final bool ready = await _ensurePendingPortraitIfReady(targetDay);
      if (!ready) return false;
    }
    try {
      return await _runSharedPortraitForDay(targetDay);
    } on Object catch (error) {
      AppLogger.instance.w(
        '日结共享画像异常 day=${LogicalDay.formatIsoDate(targetDay)} '
        'type=${error.runtimeType}',
        tag: LogTag.router,
      );
      return false;
    }
  }

  Future<bool> _runPersonaStageForDay({
    required String personaKey,
    required DateTime targetBoundary,
    required DateTime targetDay,
  }) async {
    final String dayKey = _dayKeyOf(targetDay);
    final _DayCloseStageState state = await _stageStore.load();
    if (state.personaDays[personaKey]?.contains(dayKey) ?? false) {
      return true;
    }
    final bool ok = await _runPersonaStepsForDay(
      personaKey: personaKey,
      targetBoundary: targetBoundary,
    );
    if (!ok) return false;
    state.personaDays.putIfAbsent(personaKey, () => <String>{}).add(dayKey);
    _markPendingPortraitIfReady(state, dayKey);
    await _stageStore.save(state);
    return true;
  }

  Future<bool> _runPersonaStepsForDay({
    required String personaKey,
    required DateTime targetBoundary,
  }) async {
    bool ok = true;
    // 步骤 1：循环抽提直到 scannedTurns == 0 → 候选转正 → 日汇总
    bool extractionSettled = false;
    try {
      for (int i = 0; i < maxExtractBatchesPerDay; i++) {
        final DayCloseExtractStepResult report = await extractPendingBatch(
          personaKey,
          beforeExclusive: targetBoundary,
        ).timeout(extractBatchTimeout);
        if (report.scannedTurns <= 0) {
          extractionSettled =
              report.reason == 'no_pending_turns' || report.reason == 'ok';
          break;
        }
        if (report.reason != 'ok') {
          break;
        }
      }
    } on Object catch (error) {
      ok = false;
      AppLogger.instance.w(
        '日结步骤1·对话抽提超时或异常 persona=$personaKey type=${error.runtimeType}',
        tag: LogTag.router,
      );
    }
    if (!extractionSettled) ok = false;
    try {
      await promoteCandidates(personaKey).timeout(stepTimeout);
    } on Object catch (error) {
      ok = false;
      AppLogger.instance.w(
        '日结步骤1·候选转正异常 persona=$personaKey type=${error.runtimeType}',
        tag: LogTag.db,
      );
    }
    try {
      await runDailyRollup(
        personaKey,
        triggeredAt: targetBoundary,
      ).timeout(stepTimeout);
    } on Object catch (error) {
      ok = false;
      AppLogger.instance.w(
        '日结步骤1·日汇总异常 persona=$personaKey type=${error.runtimeType}',
        tag: LogTag.db,
      );
    }

    // 步骤 2：L1/L2 巩固 → 重建 self_state → 重建 MEMORY 索引
    bool produced = false;
    try {
      produced = await runPersonaConsolidation(personaKey).timeout(stepTimeout);
    } on Object catch (error) {
      ok = false;
      AppLogger.instance.w(
        '日结步骤2·巩固异常 persona=$personaKey type=${error.runtimeType}',
        tag: LogTag.router,
      );
    }
    try {
      await rebuildSelfState(personaKey).timeout(stepTimeout);
    } on Object catch (error) {
      ok = false;
      AppLogger.instance.w(
        '日结步骤2·self_state 重建异常 persona=$personaKey type=${error.runtimeType}',
        tag: LogTag.db,
      );
    }
    try {
      await rebuildMemoryIndex(personaKey).timeout(stepTimeout);
    } on Object catch (error) {
      ok = false;
      AppLogger.instance.w(
        '日结步骤2·索引重建异常 persona=$personaKey type=${error.runtimeType}',
        tag: LogTag.db,
      );
    }
    return ok && produced;
  }

  String _dayKeyOf(DateTime day) => portraitDateKey(day);

  bool _sameCalendarDay(DateTime a, DateTime b) => _dayKeyOf(a) == _dayKeyOf(b);

  void _markPendingPortraitIfReady(_DayCloseStageState state, String dayKey) {
    if (state.portraitDoneDays.contains(dayKey)) return;
    for (final String personaKey in personaKeys) {
      if (!(state.personaDays[personaKey]?.contains(dayKey) ?? false)) {
        return;
      }
    }
    state.portraitPendingDays.add(dayKey);
  }

  Future<bool> _ensurePendingPortraitIfReady(DateTime day) async {
    final String dayKey = _dayKeyOf(day);
    final _DayCloseStageState state = await _stageStore.load();
    if (state.portraitDoneDays.contains(dayKey)) return true;
    if (state.portraitPendingDays.contains(dayKey)) return true;
    for (final String personaKey in personaKeys) {
      if (!(state.personaDays[personaKey]?.contains(dayKey) ?? false)) {
        return false;
      }
    }
    state.portraitPendingDays.add(dayKey);
    await _stageStore.save(state);
    return true;
  }

  Future<List<DateTime>> _pendingPortraitDays() async {
    final _DayCloseStageState state = await _stageStore.load();
    final List<String> keys =
        state.portraitPendingDays
            .where((String key) => !state.portraitDoneDays.contains(key))
            .toList()
          ..sort();
    final List<DateTime> days = <DateTime>[];
    for (final String key in keys) {
      final DateTime? day = _parseDayKey(key);
      if (day != null) days.add(day);
    }
    return days;
  }

  static DateTime? _parseDayKey(String key) => tryParsePortraitDateKey(key);

  Future<bool> _runSharedPortraitForDay(DateTime day) async {
    final String dayKey = _dayKeyOf(day);
    final _DayCloseStageState before = await _stageStore.load();
    if (before.portraitDoneDays.contains(dayKey)) return true;
    await runSharedPortrait(
      personaKeys: personaKeys,
      targetDay: day,
    ).timeout(stepTimeout);
    final _DayCloseStageState after = await _stageStore.load();
    after.portraitPendingDays.remove(dayKey);
    after.portraitDoneDays.add(dayKey);
    await _stageStore.save(after);
    return true;
  }

  bool _shouldYieldToForegroundChat(DateTime now) {
    final bool streaming =
        isStreamInFlight?.call() ??
        PartnerRunnerPool.shared.anyUserTurnStreaming;
    if (streaming) {
      // 任何时刻只要 HTTP 流正在传输，绝不抢跑。
      _deferStartedAt ??= now;
      return true;
    }
    final DateTime? deferStart = _deferStartedAt;
    if (deferStart != null && now.difference(deferStart) >= maxDeferral) {
      // 已达 45 分钟最大延后上限且当前无在途流：立即放行。
      return false;
    }
    final bool busy =
        isChatBusy?.call() ?? PartnerRunnerPool.shared.anyUserTurnBusy;
    if (busy) {
      _deferStartedAt ??= now;
      return true;
    }
    final DateTime? lastActivity = lastUserActivityAt != null
        ? lastUserActivityAt!()
        : PartnerActivityClock.shared.lastActivityAt;
    if (lastActivity != null &&
        !now.isBefore(lastActivity) &&
        now.difference(lastActivity) < recentActivityWindow) {
      _deferStartedAt ??= now;
      return true;
    }
    return false;
  }

  void _scheduleDeferredRetry({
    required String trigger,
    DateTime? liveBoundary,
  }) {
    _deferTimer?.cancel();
    _deferTimer = _timerFactory(yieldDelay, () {
      if (_disposed) return;
      unawaited(
        runPipeline(trigger: '$trigger:deferred', liveBoundary: liveBoundary),
      );
    });
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _deferTimer?.cancel();
    _deferTimer = null;
    _boundaryTimer.dispose();
  }
}

class _DayCloseStageStore {
  _DayCloseStageStore(this.kv);

  static const String _key = 'partner.day_close.stages.v1';

  final WatermarkKv kv;

  Future<_DayCloseStageState> load() async {
    final String? raw = await kv.read(_key);
    if (raw == null) return _DayCloseStageState();
    if (raw.trim().isEmpty) {
      throw StateError('day_close_stage_checkpoint_corrupt');
    }
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      throw StateError('day_close_stage_checkpoint_corrupt');
    }
    if (decoded is! Map || decoded['version'] != 1) {
      throw StateError('day_close_stage_checkpoint_version');
    }
    return _DayCloseStageState.fromJson(decoded);
  }

  Future<void> save(_DayCloseStageState state) =>
      kv.write(_key, jsonEncode(state.toJson()));
}

class _DayCloseStageState {
  _DayCloseStageState({
    Map<String, Set<String>>? personaDays,
    Set<String>? portraitPendingDays,
    Set<String>? portraitDoneDays,
  }) {
    if (personaDays != null) {
      for (final MapEntry<String, Set<String>> entry in personaDays.entries) {
        this.personaDays[entry.key] = <String>{...entry.value};
      }
    }
    if (portraitPendingDays != null) {
      this.portraitPendingDays.addAll(portraitPendingDays);
    }
    if (portraitDoneDays != null) {
      this.portraitDoneDays.addAll(portraitDoneDays);
    }
  }

  final Map<String, Set<String>> personaDays = <String, Set<String>>{};
  final Set<String> portraitPendingDays = <String>{};
  final Set<String> portraitDoneDays = <String>{};

  Map<String, Object?> toJson() => <String, Object?>{
    'version': 1,
    'personaDays': <String, Object?>{
      for (final MapEntry<String, Set<String>> entry in personaDays.entries)
        entry.key: entry.value.toList()..sort(),
    },
    'portraitPendingDays': portraitPendingDays.toList()..sort(),
    'portraitDoneDays': portraitDoneDays.toList()..sort(),
  };

  static _DayCloseStageState fromJson(Object? raw) {
    if (raw is! Map) return _DayCloseStageState();
    final Map<String, Set<String>> personaDays = <String, Set<String>>{};
    final Object? rawPersonaDays = raw['personaDays'];
    if (rawPersonaDays is Map) {
      for (final MapEntry<Object?, Object?> entry in rawPersonaDays.entries) {
        final Object? key = entry.key;
        if (key is! String || key.isEmpty) continue;
        personaDays[key] = _readDaySet(entry.value);
      }
    }
    return _DayCloseStageState(
      personaDays: personaDays,
      portraitPendingDays: _readDaySet(raw['portraitPendingDays']),
      portraitDoneDays: _readDaySet(raw['portraitDoneDays']),
    );
  }

  static Set<String> _readDaySet(Object? raw) {
    final Set<String> days = <String>{};
    if (raw is List) {
      for (final Object? item in raw) {
        if (item is String && item.isNotEmpty) days.add(item);
      }
    }
    return days;
  }
}
