/// 受授权目录的异步观察、稳定版本归并与缺口记录。
///
/// 进程默认没有任何授权根。业务层先从 [authorize] 获取显式授权，再向
/// [WorkspaceDirectoryBackend] 订阅；订阅建立后才做基准扫描并复查扫描间隙。
/// 业务层只在授权根内处理相对路径，不跟随越界链接或目录联接。
library;

import 'dart:async';

import 'file_system_workspace_backend.dart';
import 'workspace_observation_models.dart';

part 'directory_observer_rescan.dart';
part 'directory_observer_settle.dart';

const Duration kWorkspaceStabilityWindow = Duration(seconds: 2);
const Duration kWorkspaceReconnectDelay = Duration(seconds: 5);
const Duration kWorkspaceFactRetention = Duration(days: 7);
const int kWorkspaceMaxRetainedFacts = 2000;

abstract interface class WorkspaceObservationTimer {
  void cancel();
}

typedef WorkspaceObservationTimerFactory = WorkspaceObservationTimer Function(
  Duration delay,
  void Function() callback,
);

final class _DartObservationTimer implements WorkspaceObservationTimer {
  _DartObservationTimer(Duration delay, void Function() callback)
    : _timer = Timer(delay, callback);

  final Timer _timer;

  @override
  void cancel() => _timer.cancel();
}

WorkspaceDirectoryObserver createDefaultWorkspaceDirectoryObserver({
  DateTime Function()? clock,
}) {
  return WorkspaceDirectoryObserver(
    backend: FileSystemWorkspaceBackend(),
    clock: clock,
  );
}

final class WorkspaceDirectoryObserver {
  WorkspaceDirectoryObserver({
    required this._backend,
    DateTime Function()? clock,
    WorkspaceObservationTimerFactory? timerFactory,
    this.stabilityWindow = kWorkspaceStabilityWindow,
    this.reconnectDelay = kWorkspaceReconnectDelay,
    this.factRetention = kWorkspaceFactRetention,
    this.maxRetainedFacts = kWorkspaceMaxRetainedFacts,
  }) : _clock = clock ?? DateTime.now,
       _timerFactory =
           timerFactory ??
           ((Duration delay, void Function() callback) =>
               _DartObservationTimer(delay, callback));

  final WorkspaceDirectoryBackend _backend;
  final DateTime Function() _clock;
  final WorkspaceObservationTimerFactory _timerFactory;
  final Duration stabilityWindow;
  final Duration reconnectDelay;
  final Duration factRetention;
  final int maxRetainedFacts;

  final Map<String, _RootRuntime> _runtimes = <String, _RootRuntime>{};
  final Set<String> _retainedFactIds = <String>{};
  final StreamController<WorkspaceObservationSnapshot> _snapshots =
      StreamController<WorkspaceObservationSnapshot>.broadcast();
  int _generation = 0;
  int _sequence = 0;
  bool _closed = false;

  WorkspaceObservationSnapshot get snapshot => _buildSnapshot();
  Stream<WorkspaceObservationSnapshot> get snapshots => _snapshots.stream;

  /// 显式授权一个根。默认返回时已完成首次订阅、基准清单和间隙复查；
  /// [awaitBaseline] 为 false 时只完成订阅就返回，基准清单在后台按同一代次
  /// 补齐。撤销或关闭先使代次失效，后台扫描返回后不会复活授权。
  Future<void> authorize(
    WorkspaceRootGrant grant, {
    bool awaitBaseline = true,
  }) async {
    if (_closed) throw StateError('workspace_observer_closed');
    final String rootId = grant.rootId.trim();
    final String rootPath = grant.path.trim();
    if (rootId.isEmpty || rootPath.isEmpty) {
      throw const WorkspaceBoundaryException('missing_root_identity');
    }
    await _backend.validateRoot(grant);
    if (_runtimes.containsKey(rootId)) await revoke(rootId);
    if (_closed) return;

    final int generation = ++_generation;
    final _RootRuntime runtime = _RootRuntime(
      grant: WorkspaceRootGrant(
        rootId: rootId,
        path: rootPath,
        workspaceId: grant.workspaceId,
        allowContentDigest: grant.allowContentDigest,
      ),
      normalizedPath: normalizeWorkspaceRootPathForBinding(rootPath),
      generation: generation,
    );
    _runtimes[rootId] = runtime;
    runtime.busy = true;
    runtime.subscribedAt = _nowUtc();
    _startSubscription(runtime, generation);
    _emit();

    if (!awaitBaseline) {
      unawaited(
        _runAuthorizeScans(runtime, generation).catchError((Object _) {}),
      );
      return;
    }
    await _runAuthorizeScans(runtime, generation);
  }

  /// 首次订阅后的基准清单与间隙复查，只对当前代次生效。
  Future<void> _runAuthorizeScans(_RootRuntime runtime, int generation) async {
    final DateTime scanStarted = _nowUtc();
    final WorkspaceScanResult baseline;
    try {
      baseline = await _backend.scan(runtime.grant);
    } on WorkspaceRootUnavailableException catch (error) {
      _markDisconnected(runtime, generation, error.reason, alreadyBusy: true);
      return;
    } on WorkspaceBoundaryException catch (error) {
      _markDisconnected(runtime, generation, error.reason, alreadyBusy: true);
      return;
    }
    if (!_isCurrent(runtime, generation)) return;

    final DateTime baselineAt = _nowUtc();
    _reconcileScan(
      runtime,
      baseline,
      observedAt: baselineAt,
      scanStartedAt: scanStarted,
      initializing: true,
      acrossGap: false,
      gapIds: const <String>[],
    );
    runtime.baselineReady = true;
    runtime.status = WorkspaceObservationStatus.active;
    runtime.observedThrough = baselineAt;

    final DateTime confirmStarted = _nowUtc();
    WorkspaceScanResult confirmation;
    try {
      confirmation = await _backend.scan(runtime.grant);
    } on WorkspaceRootUnavailableException catch (error) {
      _markDisconnected(runtime, generation, error.reason, alreadyBusy: true);
      return;
    } on WorkspaceBoundaryException catch (error) {
      _markDisconnected(runtime, generation, error.reason, alreadyBusy: true);
      return;
    }
    if (!_isCurrent(runtime, generation)) return;

    final DateTime confirmedAt = _nowUtc();
    _reconcileScan(
      runtime,
      confirmation,
      observedAt: confirmedAt,
      scanStartedAt: confirmStarted,
      initializing: false,
      baselineCutoff: runtime.subscribedAt,
      acrossGap: false,
      gapIds: const <String>[],
    );
    if (_scanComplete(confirmation)) {
      _closeGaps(
        runtime,
        runtime.gaps.values
            .where(
              (WorkspaceObservationGap gap) =>
                  gap.kind == WorkspaceGapKind.scanIncomplete && gap.isOpen,
            )
            .map((WorkspaceObservationGap gap) => gap.id)
            .toList(growable: false),
        confirmedAt,
      );
      runtime.baselineCompletedAt = confirmedAt;
      runtime.lastScanCompletedAt = confirmedAt;
      runtime.observedThrough = confirmedAt;
    }
    runtime.busy = false;
    _emit();
    _drainQueued(runtime, generation);
    _emit();
  }

  Future<void> revoke(String rootId) async {
    final _RootRuntime? runtime = _runtimes.remove(rootId.trim());
    if (runtime == null) return;
    runtime.closed = true;
    runtime.generation = ++_generation;
    runtime.settleTimer?.cancel();
    runtime.reconnectTimer?.cancel();
    runtime.settleTimer = null;
    runtime.reconnectTimer = null;
    final StreamSubscription<WorkspaceWatchSignal>? sub = runtime.watchSub;
    runtime.watchSub = null;
    if (sub != null) {
      try {
        await sub.cancel();
      } on Object {
        // 撤销授权必须先失效，旧订阅取消失败也不能恢复观察。
      }
    }
    _emit();
  }

  Future<void> revokeAll() async {
    for (final String rootId in _runtimes.keys.toList(growable: false)) {
      await revoke(rootId);
    }
  }

  Future<void> rescan(String rootId) async {
    final _RootRuntime? runtime = _runtimes[rootId.trim()];
    if (runtime == null || !_isCurrent(runtime, runtime.generation)) return;
    if (runtime.status == WorkspaceObservationStatus.disconnected) {
      await reconnect(runtime.grant.rootId);
      return;
    }
    if (runtime.busy) {
      runtime.queuedSignals.add(
        const WorkspaceWatchReconnected(detail: 'manual'),
      );
      return;
    }
    runtime.busy = true;
    runtime.status = WorkspaceObservationStatus.scanning;
    _emit();
    await _runManualRescan(runtime, runtime.generation);
  }

  Future<void> rescanAll() async {
    for (final String rootId in _runtimes.keys.toList(growable: false)) {
      await rescan(rootId);
    }
  }

  /// 网络盘或监听断开后，先重新订阅，再按实际目录重扫并补齐缺口。
  Future<void> reconnect(String rootId) async {
    final _RootRuntime? runtime = _runtimes[rootId.trim()];
    if (runtime == null || runtime.closed || _closed) return;
    final int generation = ++_generation;
    runtime.generation = generation;
    runtime.busy = true;
    runtime.status = WorkspaceObservationStatus.scanning;
    runtime.reconnectTimer?.cancel();
    runtime.reconnectTimer = null;
    runtime.settleTimer?.cancel();
    runtime.settleTimer = null;
    runtime.pendingPaths.clear();
    runtime.pendingMoves.clear();
    runtime.flushingPaths.clear();
    runtime.queuedSignals.clear();
    final StreamSubscription<WorkspaceWatchSignal>? previous = runtime.watchSub;
    runtime.watchSub = null;
    if (previous != null) {
      try {
        await previous.cancel();
      } on Object {
        // 旧代次已由 generation 失效。
      }
    }
    if (!_isCurrent(runtime, generation)) return;

    runtime.subscribedAt = _nowUtc();
    _startSubscription(runtime, generation);
    _emit();
    await _runReconnectScan(runtime, generation);
  }

  void bindWorkspaces(Map<String, String> pathToWorkspaceId) {
    if (pathToWorkspaceId.isEmpty) return;
    final Map<String, String> normalized = <String, String>{
      for (final MapEntry<String, String> entry in pathToWorkspaceId.entries)
        normalizeWorkspaceRootPathForBinding(entry.key): entry.value.trim(),
    };
    bool changed = false;
    for (final _RootRuntime runtime in _runtimes.values) {
      final String? workspaceId = normalized[runtime.normalizedPath];
      if (workspaceId == null ||
          workspaceId.isEmpty ||
          runtime.boundWorkspaceId == workspaceId) {
        continue;
      }
      runtime.boundWorkspaceId = workspaceId;
      runtime.facts = <WorkspaceObservationFact>[
        for (final WorkspaceObservationFact fact in runtime.facts)
          fact.withWorkspaceId(workspaceId),
      ];
      changed = true;
    }
    if (changed) _emit();
  }

  void retainFact(String factId) {
    if (factId.trim().isNotEmpty) _retainedFactIds.add(factId.trim());
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await revokeAll();
    await _snapshots.close();
  }

  void _startSubscription(_RootRuntime runtime, int generation) {
    final Stream<WorkspaceWatchSignal> stream = _backend.watch(runtime.grant);
    runtime.watchSub = stream.listen(
      (WorkspaceWatchSignal signal) => _onSignal(runtime, generation, signal),
      onError: (Object error, StackTrace stack) => _onSignal(
        runtime,
        generation,
        const WorkspaceWatchDisconnected(detail: 'watch_error'),
      ),
      onDone: () => _onSignal(
        runtime,
        generation,
        const WorkspaceWatchDisconnected(detail: 'watch_done'),
      ),
      cancelOnError: false,
    );
  }

  void _onSignal(
    _RootRuntime runtime,
    int generation,
    WorkspaceWatchSignal signal,
  ) {
    if (!_isCurrent(runtime, generation)) return;
    if (runtime.busy) {
      runtime.queuedSignals.add(signal);
      return;
    }
    _handleSignal(runtime, generation, signal);
  }

  bool _isCurrent(_RootRuntime runtime, int generation) {
    return !_closed &&
        !runtime.closed &&
        identical(_runtimes[runtime.grant.rootId], runtime) &&
        runtime.generation == generation;
  }

  void _emit() {
    if (!_snapshots.isClosed) _snapshots.add(_buildSnapshot());
  }

  String _nextId(String prefix) => '${prefix}_${++_sequence}';

  DateTime _nowUtc() => _clock().toUtc();
}

final class _RootRuntime {
  _RootRuntime({
    required this.grant,
    required this.normalizedPath,
    required this.generation,
  }) : boundWorkspaceId = grant.workspaceId;

  final WorkspaceRootGrant grant;
  final String normalizedPath;
  int generation;
  String? boundWorkspaceId;
  WorkspaceObservationStatus status = WorkspaceObservationStatus.scanning;
  StreamSubscription<WorkspaceWatchSignal>? watchSub;
  WorkspaceObservationTimer? settleTimer;
  WorkspaceObservationTimer? reconnectTimer;
  DateTime? subscribedAt;
  DateTime? baselineCompletedAt;
  DateTime? lastScanCompletedAt;
  DateTime? observedThrough;
  DateTime? lastEventAt;
  bool baselineReady = false;
  bool busy = false;
  bool closed = false;
  final Set<String> pendingPaths = <String>{};
  final List<WorkspaceWatchMoved> pendingMoves = <WorkspaceWatchMoved>[];
  final List<WorkspaceWatchSignal> queuedSignals = <WorkspaceWatchSignal>[];
  final Map<String, String> pathToMaterial = <String, String>{};
  final Map<String, WorkspaceObservedFile> filesByMaterial =
      <String, WorkspaceObservedFile>{};
  final Map<String, WorkspaceObservationGap> gaps =
      <String, WorkspaceObservationGap>{};
  final Set<String> blockedPaths = <String>{};
  final Set<String> flushingPaths = <String>{};
  List<WorkspaceObservationFact> facts = <WorkspaceObservationFact>[];
}
