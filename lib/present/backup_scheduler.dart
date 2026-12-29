/// 每日备份的节奏（契约 `09` §9.6.1；任务书 §二 / G4-2）。
///
/// 三条不变式（与巡检调度器同形，理由也相同）：
/// 1. 启动时**先补跑今天这一轮**：进程昨天被杀，今天冷启就要有一份当日备份，
///    不能等到今晚零点；
/// 2. 日界只由 [DayBoundaryTimer] 触发，**不用**周期定时器（理由见该类的文件头）；
/// 3. 同一时刻至多一轮，失败只记日志，不许阻断启动或下一跳。
///
/// 为什么进程级单例：备份与回收站清理挂在同一条每日 tick 上，而装配点只有一个
/// （`lib/app/app_shell.dart` 的 `initState`）。热重启或重复挂载会造出第二个
/// 定时器，同日备份互相覆盖、清理重复跑——所以 [ensureStarted] 必须幂等，
/// 由 [shared] 记住那一个实例。
library;

import 'dart:async';

import 'package:dshpartner/business/logical_day.dart';
import 'package:dshpartner/core/logging/app_logger.dart';
import 'package:dshpartner/data/backup/backup_service.dart';
import 'package:dshpartner/data/memory/day_boundary_timer.dart';
import 'package:dshpartner/data/memory/memory_path_jail.dart';
import 'package:dshpartner/data/memory/memory_trash.dart';
import 'package:dshpartner/data/partner_data_layer.dart';
import 'package:path/path.dart' as p;

/// 每日备份调度器。[ensureStarted] 是产品路径上唯一的启动入口。
class BackupScheduler {
  BackupScheduler({
    required this.filesDir,
    this.jail,
    DateTime Function()? clock,
    Timer Function(Duration delay, void Function() callback)? timerFactory,
    this.onError,
    this.startBoundaryTimer = true,
  }) : _clock = clock ?? DateTime.now {
    _backup = BackupService(filesDir: filesDir, clock: _clock);
    _boundary = DayBoundaryTimer(
      onBoundary: _handleBoundary,
      now: _clock,
      timerFactory: timerFactory,
      onError: _report,
    );
  }

  /// 是否自持独立日界定时器（统一由 `DayClosePipelineCoordinator` 驱动时传 `false`）。
  final bool startBoundaryTimer;

  /// 进程内唯一实例。null = 还没启动过（或已被 [resetShared] 清掉）。
  static BackupScheduler? _shared;

  /// 当前实例（测试与探针读它判断是否已装配）。
  static BackupScheduler? get shared => _shared;

  /// 幂等启动：第一个调用者建实例并开跑，后续调用者直接返回。
  ///
  /// [layer] 为 null（数据层启动失败）时什么都不做：备份的前置条件本来就不成立，
  /// 建一个只会每日报「filesDir 不存在」的调度器毫无价值。
  static Future<void> ensureStarted({
    required PartnerDataLayer? layer,
    bool startBoundaryTimer = true,
    bool runImmediately = true,
  }) async {
    if (_shared != null) return;
    final PartnerDataLayer? effective = layer;
    if (effective == null) return;
    final BackupScheduler scheduler = BackupScheduler(
      filesDir: effective.filesDir,
      jail: effective.jail,
      startBoundaryTimer: startBoundaryTimer,
    );
    _shared = scheduler;
    if (runImmediately) {
      await scheduler.start();
    }
  }

  /// 清掉单例并停表（测试用；生产不调——进程死了定时器自然消失）。
  static void resetShared() {
    _shared?.dispose();
    _shared = null;
  }

  /// App 私有目录绝对路径（备份落点 `exports/backups/` 在它下面）。
  final String filesDir;

  /// persona 白名单 jail：回收站到期清理按它枚举 persona（本波只备份时为 null）。
  final MemoryPathJail? jail;

  /// 备份失败只交给它：没有接收方也绝不冒泡（不许阻断启动与日界）。
  final void Function(Object error, StackTrace stackTrace)? onError;

  final DateTime Function() _clock;
  late final BackupService _backup;
  late final DayBoundaryTimer _boundary;

  /// 回收站清理挂在同一条每日 tick 上（任务书 §三-5：不另建定时器）。
  /// jail 为空（本波只备份）时为 null，清理直接跳过。
  late final MemoryTrashService? _trash =
      jail == null ? null : MemoryTrashService(jail: jail!);

  bool _busy = false;
  bool _disposed = false;
  bool _started = false;
  BackupResult? _lastResult;

  bool get isRunning => _busy;
  bool get isStarted => _started;
  bool get isDisposed => _disposed;

  /// 最近一次真的跑完的结果（探针与测试断言用）。
  BackupResult? get lastResult => _lastResult;

  /// 启动：先补跑今日（同日已备则跳过），再按需挂日界。
  Future<void> start() async {
    if (_disposed || _started) return;
    _started = true;
    await runIfMissingForDay(now: _clock());
    if (_disposed) return;
    if (startBoundaryTimer) {
      _boundary.start();
    }
  }

  /// 检查目标生活日是否已存在当日备份（避免同日冷重启重复做全量四库备份）。
  bool hasBackupForDay(DateTime at) {
    final String dayKey = LogicalDay.formatIsoDate(
      LogicalDay.logicalTodayAt(at),
    );
    final String physicalKey = LogicalDay.formatIsoDate(
      LogicalDay.calendarDateOf(at),
    );
    return listExisting().any(
      (BackupSummary s) => s.date == dayKey || s.date == physicalKey,
    );
  }

  /// 同日幂等备份：当日已有备份直接跳过，否则执行一次完整备份与回收站清理。
  Future<BackupResult?> runIfMissingForDay({DateTime? now}) async {
    final DateTime at = now ?? _clock();
    if (_disposed || _busy) return null;
    if (hasBackupForDay(at)) {
      AppLogger.instance.i(
        '每日备份跳过 reason=already-backed-up-today',
        tag: LogTag.db,
      );
      return null;
    }
    return _runDay(at);
  }

  /// 立刻跑一轮（取证用）。返回本轮结果；被让路（上一轮未完、已 dispose）返回 null。
  Future<BackupResult?> runNow({DateTime? now}) => _runDay(now ?? _clock());

  /// 盘上已有的备份清单（转发给 [BackupService.listExisting]，按日期倒序）。
  ///
  /// 加这一层转发而不是让页面自己 new 一个 [BackupService]：备份根目录的拼法
  /// 与 clock 都归这里，页面另起一个实例就得自己复刻 filesDir，迟早与真实
  /// 落点分叉，于是「页面说有三份、实际盘上在别处」。
  ///
  /// 只读、同步、不碰 _busy：查看历史备份不该被正在跑的那一轮挡掉。
  List<BackupSummary> listExisting() => _backup.listExisting();

  /// 从指定日期的本地备份恢复记忆文件（恢复前自动留存回滚副本）。
  Future<BackupRestoreResult> restoreFromDate(String date) async {
    if (_disposed || _busy) {
      return const BackupRestoreResult(
        ok: false,
        restoredFiles: 0,
        message: '当前有备份任务正在运行，请稍后再试',
      );
    }
    _busy = true;
    try {
      return await _backup.restoreFromDate(date);
    } finally {
      _busy = false;
    }
  }

  Future<void> _handleBoundary(DateTime boundary) async {
    if (_disposed) return;
    await _runDay(boundary);
  }

  Future<BackupResult?> _runDay(DateTime at) async {
    if (_disposed || _busy) return null;
    _busy = true;
    try {
      // 先清回收站再备份：清理失败不许带掉备份（各自 try 各自兜底）。
      await _purgeTrash(at);
      final BackupResult result = await _backup.runOnce(now: at);
      if (result.skipped) {
        // 前置条件不满足不是故障（首装还没建 personas/ 时就是这样）：记一条即可。
        AppLogger.instance.w(
          '每日备份跳过 reason=${result.skipReason}',
          tag: LogTag.db,
        );
        return null;
      }
      _lastResult = result;
      AppLogger.instance.i(
        '每日备份完成 date=${p.basename(result.dirPath ?? '')} '
        'files=${result.fileCount} dbs=${result.dbCount} '
        'mode=${result.sqliteMode}',
        tag: LogTag.db,
      );
      return result;
    } on Object catch (error, stack) {
      _report(error, stack);
      return null;
    } finally {
      _busy = false;
    }
  }

  /// 回收站到期清理：失败只记日志，不阻断备份与下一跳。
  Future<void> _purgeTrash(DateTime at) async {
    final MemoryTrashService? service = _trash;
    if (service == null) return;
    try {
      await service.purgeExpired(now: at);
    } on Object catch (error, stack) {
      _report(error, stack);
    }
  }

  void _report(Object error, StackTrace stack) {
    // 备份失败不许冒泡：启动路径要照常起，日界要照常排下一跳。
    onError?.call(error, stack);
    AppLogger.instance.w(
      '每日备份失败 error=${error.runtimeType}',
      tag: LogTag.db,
    );
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _boundary.dispose();
  }
}
