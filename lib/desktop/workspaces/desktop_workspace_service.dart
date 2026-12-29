import 'dart:async';

import '../../business/logical_day.dart';
import '../../worker/execution_access_policy.dart';
import '../../worker/workspace_day_summary.dart';
import '../local_rpc.dart';
import '../storage_root.dart';
import 'directory_observer.dart';
import 'file_system_workspace_backend.dart';
import 'workspace_observation_models.dart';
import 'workspace_root_registry.dart';

typedef WorkspaceRootInspector = Future<WorkspaceRootInspection> Function(
  String path,
);
typedef WorkspaceFolderProbe = Future<WorkspaceFolderProbeResult> Function(
  String path,
);

final class WorkspaceFolderProbeResult {
  const WorkspaceFolderProbeResult({
    required this.canonicalPath,
    required this.identityDigest,
    required this.fileCount,
    required this.rejectedCount,
    required this.unreadableCount,
    required this.truncated,
  });

  final String canonicalPath;
  final String identityDigest;
  final int fileCount;
  final int rejectedCount;
  final int unreadableCount;
  final bool truncated;
}

final class DesktopWorkspaceFolderPreview {
  const DesktopWorkspaceFolderPreview({
    required this.rootId,
    required this.path,
    required this.name,
    required this.identityDigest,
    required this.fileCount,
    required this.rejectedCount,
    required this.unreadableCount,
    required this.truncated,
    required this.alreadyAuthorized,
    this.scanPending = false,
  });

  final String rootId;
  final String path;
  final String name;
  final String identityDigest;
  final int fileCount;
  final int rejectedCount;
  final int unreadableCount;
  final bool truncated;
  final bool alreadyAuthorized;

  /// 只核对身份、尚未递归统计文件数时为 true。计数保持 0 但不代表空目录，
  /// 基准清单由观察器在后台补齐。
  final bool scanPending;
}

Future<WorkspaceFolderProbeResult> _probeFileSystemFolder(String path) async {
  final FileSystemWorkspaceBackend backend = FileSystemWorkspaceBackend();
  final WorkspaceRootInspection inspection = await backend.inspectRoot(path);
  final WorkspaceRootGrant grant = WorkspaceRootGrant(
    rootId: 'preview',
    path: inspection.canonicalPath,
  );
  await backend.validateRoot(grant);
  final WorkspaceScanResult scan = await backend.scan(grant);
  return WorkspaceFolderProbeResult(
    canonicalPath: inspection.canonicalPath,
    identityDigest: inspection.identityDigest,
    fileCount: scan.entries.length,
    rejectedCount: scan.rejectedPaths.length,
    unreadableCount: scan.unreadablePaths.length,
    truncated: scan.truncated,
  );
}

final class DesktopWorkspaces {
  DesktopWorkspaces({
    required this._registry,
    required this._observer,
    required this._inspectRoot,
    required this._probeFolder,
    required this._user,
    required this._channel,
    DateTime Function()? clock,
    this.watchWait = const Duration(seconds: 7),
  }) : _clock = clock ?? DateTime.now {
    _records = _registry.load();
    _snapshotSub = _observer.snapshots.listen(
      (WorkspaceObservationSnapshot _) => _notify(),
      onError: (Object _, StackTrace _) => _notify(),
    );
  }

  final Duration watchWait;
  final DesktopWorkspaceRegistry _registry;
  final WorkspaceDirectoryObserver _observer;
  final WorkspaceRootInspector _inspectRoot;
  final WorkspaceFolderProbe _probeFolder;
  final String _user;
  final DesktopChannel _channel;
  final DateTime Function() _clock;
  final Set<String> _activeRootIds = <String>{};
  final Map<String, int> _operationTokens = <String, int>{};
  final Map<String, int> _baselineCounts = <String, int>{};
  final List<Completer<void>> _waiters = <Completer<void>>[];
  late final StreamSubscription<WorkspaceObservationSnapshot> _snapshotSub;
  late Map<String, DesktopWorkspaceGrantRecord> _records;
  int _revision = 0;
  int _nextToken = 0;
  bool _closed = false;

  static DesktopWorkspaces open(
    DesktopStorage storage, {
    DateTime Function()? clock,
    Duration stabilityWindow = kWorkspaceStabilityWindow,
    Duration reconnectDelay = kWorkspaceReconnectDelay,
    Duration watchWait = const Duration(seconds: 7),
    FileSystemWorkspaceBackend? backend,
  }) {
    final DateTime Function() now = clock ?? DateTime.now;
    final FileSystemWorkspaceBackend files =
        backend ?? FileSystemWorkspaceBackend();
    final WorkspaceDirectoryObserver observer = WorkspaceDirectoryObserver(
      backend: files,
      clock: now,
      stabilityWindow: stabilityWindow,
      reconnectDelay: reconnectDelay,
    );
    return DesktopWorkspaces(
      registry: DesktopWorkspaceRegistry.open(storage),
      observer: observer,
      inspectRoot: files.inspectRoot,
      probeFolder: _probeFileSystemFolder,
      user: storage.userId,
      channel: storage.channel,
      clock: now,
      watchWait: watchWait,
    );
  }

  static StorageFailure _failure(Object error) {
    if (error is StorageFailure) return error;
    if (error is WorkspaceBoundaryException) {
      return StorageFailure('workspace-${error.reason.replaceAll('_', '-')}');
    }
    if (error is WorkspaceRootUnavailableException) {
      return StorageFailure('workspace-${error.reason.replaceAll('_', '-')}');
    }
    return const StorageFailure('workspace-failed');
  }

  static String _displayName(String canonicalPath) {
    final String raw = workspacePathBasename(canonicalPath).trim();
    final String limited = String.fromCharCodes(raw.runes.take(80));
    return limited.isEmpty ? '本机文件夹' : limited;
  }

  /// 用户授予的执行权限判定入口。长期职责、启动目录与已登记观察根都不构成
  /// 读写权限；一次跨目录操作也不会自动扩充常驻观察根。
  static ExecutionAccessDecision decideAccess({
    required ExecutionAccessGrant grant,
    required String path,
    required bool write,
  }) => write ? grant.resolveWrite(path) : grant.resolveRead(path);

  Future<DesktopWorkspaceFolderPreview> prepareFolder(
    String rawPath, {
    bool deepScan = true,
  }) async {
    final String path = rawPath.trim();
    if (path.isEmpty || path.length > 4096 || path.contains('\u0000')) {
      throw const StorageFailure('workspace-root-not-absolute');
    }
    late final String canonical;
    late final String digest;
    int fileCount = 0;
    int rejectedCount = 0;
    int unreadableCount = 0;
    bool truncated = false;
    if (deepScan) {
      late final WorkspaceFolderProbeResult probe;
      try {
        probe = await _probeFolder(path);
      } on Object catch (error) {
        throw _failure(error);
      }
      canonical = probe.canonicalPath;
      digest = probe.identityDigest.trim().toLowerCase();
      fileCount = probe.fileCount;
      rejectedCount = probe.rejectedCount;
      unreadableCount = probe.unreadableCount;
      truncated = probe.truncated;
    } else {
      // 手机建立工作区只核对真实目录身份，不递归预扫描全树。
      // 计数留待观察器后台基线补齐，结果里明确标记统计未完成。
      late final WorkspaceRootInspection inspection;
      try {
        inspection = await _inspectRoot(path);
      } on Object catch (error) {
        throw _failure(error);
      }
      canonical = inspection.canonicalPath;
      digest = inspection.identityDigest.trim().toLowerCase();
    }
    if (canonical.length > 4096) {
      throw const StorageFailure('workspace-root-too-long');
    }
    final String rootId = workspaceRootIdForIdentity(digest);
    final String pathKey = normalizeWorkspaceRootPathForBinding(canonical);
    for (final DesktopWorkspaceGrantRecord record in _records.values) {
      final bool samePath =
          normalizeWorkspaceRootPathForBinding(record.path) == pathKey;
      if (record.rootId == rootId && !samePath) {
        throw const StorageFailure('workspace-root-already-authorized');
      }
      if (record.rootId != rootId && samePath) {
        throw const StorageFailure('workspace-root-replaced');
      }
    }
    final bool exists = _records.containsKey(rootId);
    if (!exists && _records.length >= 32) {
      throw const StorageFailure('workspace-limit');
    }
    return DesktopWorkspaceFolderPreview(
      rootId: rootId,
      path: canonical,
      name: _displayName(canonical),
      identityDigest: digest,
      fileCount: fileCount,
      rejectedCount: rejectedCount,
      unreadableCount: unreadableCount,
      truncated: truncated,
      alreadyAuthorized: exists,
      scanPending: !deepScan,
    );
  }

  Future<void> confirmFolder(
    DesktopWorkspaceFolderPreview preview, {
    bool awaitBaseline = true,
  }) async {
    if (_closed) throw const StorageFailure('workspace-closed');
    late final WorkspaceRootInspection inspection;
    try {
      inspection = await _inspectRoot(preview.path);
    } on Object catch (error) {
      throw _failure(error);
    }
    if (inspection.identityDigest.trim().toLowerCase() !=
            preview.identityDigest ||
        normalizeWorkspaceRootPathForBinding(inspection.canonicalPath) !=
            normalizeWorkspaceRootPathForBinding(preview.path)) {
      throw const StorageFailure('workspace-root-changed');
    }
    final DesktopWorkspaceGrantRecord? existing = _records[preview.rootId];
    if (existing != null &&
        (existing.identityDigest != preview.identityDigest ||
            normalizeWorkspaceRootPathForBinding(existing.path) !=
                normalizeWorkspaceRootPathForBinding(preview.path))) {
      throw const StorageFailure('workspace-root-replaced');
    }
    if (existing == null && _records.length >= 32) {
      throw const StorageFailure('workspace-limit');
    }
    final WorkspaceRootSnapshot? live = _snapshotRoot(preview.rootId);
    if (_activeRootIds.contains(preview.rootId) &&
        live != null &&
        live.coverage.status != WorkspaceObservationStatus.disconnected) {
      return;
    }
    final int token = ++_nextToken;
    _operationTokens[preview.rootId] = token;
    final WorkspaceRootGrant grant = WorkspaceRootGrant(
      rootId: preview.rootId,
      path: inspection.canonicalPath,
      workspaceId: preview.rootId,
    );
    _activeRootIds.add(preview.rootId);
    try {
      await _observer.authorize(grant, awaitBaseline: awaitBaseline);
    } on Object catch (error) {
      if (_operationTokens[preview.rootId] == token) {
        _activeRootIds.remove(preview.rootId);
        _operationTokens.remove(preview.rootId);
      }
      _notify();
      throw _failure(error);
    }
    if (!_isOperationCurrent(preview.rootId, token)) {
      await _observer.revoke(preview.rootId);
      throw const StorageFailure('workspace-confirm-cancelled');
    }
    if (awaitBaseline) {
      final WorkspaceRootSnapshot? authorized = _snapshotRoot(preview.rootId);
      if (authorized == null ||
          !authorized.coverage.baselineComplete ||
          authorized.coverage.status != WorkspaceObservationStatus.active) {
        if (_operationTokens[preview.rootId] == token) {
          _operationTokens.remove(preview.rootId);
        }
        _activeRootIds.remove(preview.rootId);
        await _observer.revoke(preview.rootId);
        _notify();
        throw const StorageFailure('workspace-root-unavailable');
      }
      _baselineCounts[preview.rootId] = authorized.files.length;
    }
    if (existing == null) {
      final DesktopWorkspaceGrantRecord record = DesktopWorkspaceGrantRecord(
        rootId: preview.rootId,
        name: preview.name,
        path: inspection.canonicalPath,
        identityDigest: preview.identityDigest,
        createdAt: _clock().millisecondsSinceEpoch,
      );
      final Map<String, DesktopWorkspaceGrantRecord> next =
          Map<String, DesktopWorkspaceGrantRecord>.of(_records)
            ..[preview.rootId] = record;
      try {
        _registry.save(next.values);
      } on Object catch (error) {
        _activeRootIds.remove(preview.rootId);
        _operationTokens.remove(preview.rootId);
        _baselineCounts.remove(preview.rootId);
        await _observer.revoke(preview.rootId);
        _notify();
        throw _failure(error);
      }
      _records = next;
    }
    _notify();
  }

  Future<void> resumeFolder(String rootId) async {
    final DesktopWorkspaceGrantRecord? record = _records[rootId];
    if (record == null) {
      throw const StorageFailure('workspace-root-not-authorized');
    }
    final WorkspaceRootSnapshot? live = _snapshotRoot(rootId);
    if (_activeRootIds.contains(rootId) &&
        live != null &&
        live.coverage.status != WorkspaceObservationStatus.disconnected) {
      return;
    }
    late final WorkspaceRootInspection inspection;
    try {
      inspection = await _inspectRoot(record.path);
    } on Object catch (error) {
      _notify();
      throw _failure(error);
    }
    if (inspection.identityDigest.trim().toLowerCase() !=
            record.identityDigest ||
        normalizeWorkspaceRootPathForBinding(inspection.canonicalPath) !=
            normalizeWorkspaceRootPathForBinding(record.path)) {
      _notify();
      throw const StorageFailure('workspace-root-identity-changed');
    }
    final WorkspaceRootGrant grant = WorkspaceRootGrant(
      rootId: record.rootId,
      path: record.path,
      workspaceId: record.rootId,
    );
    _activeRootIds.add(rootId);
    final int token = ++_nextToken;
    _operationTokens[rootId] = token;
    try {
      await _observer.authorize(grant);
    } on Object catch (error) {
      if (_operationTokens[rootId] == token) {
        _activeRootIds.remove(rootId);
        _operationTokens.remove(rootId);
      }
      _notify();
      throw _failure(error);
    }
    if (!_isOperationCurrent(rootId, token)) {
      await _observer.revoke(rootId);
      throw const StorageFailure('workspace-confirm-cancelled');
    }
    final WorkspaceRootSnapshot? authorized = _snapshotRoot(rootId);
    if (authorized == null ||
        !authorized.coverage.baselineComplete ||
        authorized.coverage.status != WorkspaceObservationStatus.active) {
      if (_operationTokens[rootId] == token) {
        _operationTokens.remove(rootId);
      }
      _activeRootIds.remove(rootId);
      await _observer.revoke(rootId);
      _notify();
      throw const StorageFailure('workspace-root-unavailable');
    }
    _baselineCounts[rootId] = authorized.files.length;
    _notify();
  }

  Future<void> disableFolder(String rootId) async {
    if (_closed) return;
    final DesktopWorkspaceGrantRecord? existed = _records[rootId];
    final bool active =
        _activeRootIds.contains(rootId) || _operationTokens.containsKey(rootId);
    if (existed == null && !active) return;
    // 先把撤权写进登记；写不进去就整体不动，避免界面显示已撤权而重启后又出现。
    if (existed != null) {
      final Map<String, DesktopWorkspaceGrantRecord> remaining =
          Map<String, DesktopWorkspaceGrantRecord>.of(_records)..remove(rootId);
      try {
        _registry.save(remaining.values);
      } on Object catch (error) {
        _notify();
        throw _failure(error);
      }
    }
    _operationTokens[rootId] = ++_nextToken;
    _records.remove(rootId);
    _activeRootIds.remove(rootId);
    _baselineCounts.remove(rootId);
    _notify();
    try {
      await _observer.revoke(rootId);
    } finally {
      _notify();
    }
  }

  bool _isOperationCurrent(String rootId, int token) =>
      !_closed &&
      _activeRootIds.contains(rootId) &&
      _operationTokens[rootId] == token;

  Future<RpcValues> handleRpc(
    LocalRpcIdentity caller,
    String method,
    RpcValues params,
  ) async {
    if (caller.user != _user || caller.channel != _channel) {
      throw LocalRpcError.denied;
    }
    if (method != 'workspace.read') throw LocalRpcError.forbidden;
    return _view();
  }

  Future<RpcValues> watchRpc(
    LocalRpcIdentity caller,
    String method,
    RpcValues params,
    Future<void> cancelled,
  ) async {
    if (caller.user != _user || caller.channel != _channel) {
      throw LocalRpcError.denied;
    }
    if (method != 'workspace.watch') throw LocalRpcError.forbidden;
    final int cursor = params['cursor'] as int;
    if (_closed || _revision > cursor || cursor > _revision) return _view();
    final Completer<void> waiter = Completer<void>();
    _waiters.add(waiter);
    Timer? timer;
    void wake() {
      if (!waiter.isCompleted) waiter.complete();
    }

    timer = Timer(watchWait, wake);
    unawaited(cancelled.then((void _) => wake()));
    try {
      await waiter.future;
    } finally {
      timer.cancel();
      _waiters.remove(waiter);
    }
    return _view();
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _operationTokens.clear();
    _wakeWaiters();
    await _snapshotSub.cancel();
    await _observer.close();
    _activeRootIds.clear();
  }

  void _notify() {
    if (_closed) return;
    _revision++;
    _wakeWaiters();
  }

  void _wakeWaiters() {
    final List<Completer<void>> waiters = List<Completer<void>>.of(_waiters);
    _waiters.clear();
    for (final Completer<void> waiter in waiters) {
      if (!waiter.isCompleted) waiter.complete();
    }
  }

  WorkspaceObservationSnapshot _filtered(WorkspaceObservationSnapshot source) {
    if (_activeRootIds.isEmpty) return WorkspaceObservationSnapshot.empty;
    final List<WorkspaceRootSnapshot> roots = source.roots
        .where(
          (WorkspaceRootSnapshot root) =>
              _activeRootIds.contains(root.coverage.rootId),
        )
        .toList(growable: false);
    if (roots.isEmpty) return WorkspaceObservationSnapshot.empty;
    return WorkspaceObservationSnapshot(
      at: source.at,
      roots: roots,
      facts: source.facts
          .where(
            (WorkspaceObservationFact fact) =>
                _activeRootIds.contains(fact.rootId),
          )
          .toList(growable: false),
      gaps: source.gaps
          .where(
            (WorkspaceObservationGap gap) =>
                _activeRootIds.contains(gap.rootId),
          )
          .toList(growable: false),
      permissions: source.permissions
          .where(
            (WorkspaceRootPermission permission) =>
                _activeRootIds.contains(permission.rootId),
          )
          .toList(growable: false),
    );
  }

  WorkspaceRootSnapshot? _snapshotRoot(String rootId) {
    final WorkspaceObservationSnapshot snapshot = _filtered(_observer.snapshot);
    for (final WorkspaceRootSnapshot root in snapshot.roots) {
      if (root.coverage.rootId == rootId) return root;
    }
    return null;
  }

  RpcValues _view() {
    final DateTime now = _clock();
    final LogicalDaySettings settings = LogicalDaySettings(
      dayStartHour: LogicalDay.currentStartHour,
    );
    final DateTime logicalDay = LogicalDay.logicalTodayAt(now, settings);
    final WorkspaceObservationSnapshot snapshot = _filtered(_observer.snapshot);
    final WorkspaceDaySummary? summary = snapshot.isEmpty
        ? null
        : const WorkspaceDaySummaryBuilder().build(
            logicalDay: logicalDay,
            snapshot: snapshot,
            dayStartHour: settings.effectiveStartHour,
          );
    final List<DesktopWorkspaceGrantRecord> records =
        _records.values.toList(growable: false)..sort((
          DesktopWorkspaceGrantRecord a,
          DesktopWorkspaceGrantRecord b,
        ) {
          final int byTime = a.createdAt.compareTo(b.createdAt);
          return byTime != 0 ? byTime : a.rootId.compareTo(b.rootId);
        });
    final Map<String, WorkspaceRootSnapshot> rootsById =
        <String, WorkspaceRootSnapshot>{
          for (final WorkspaceRootSnapshot root in snapshot.roots)
            root.coverage.rootId: root,
        };
    final List<WorkspaceDayEntry> entries =
        summary?.facts ?? const <WorkspaceDayEntry>[];
    // 已授权但没有在观察的文件夹不能算“已核对到现在”：它的变化没人看着。
    final bool everyRecordObserved = _records.values.every((
      DesktopWorkspaceGrantRecord record,
    ) {
      final WorkspaceRootSnapshot? root = rootsById[record.rootId];
      return root != null &&
          root.coverage.status == WorkspaceObservationStatus.active &&
          root.coverage.baselineComplete;
    });
    final bool coverageComplete =
        (summary?.coverageComplete ?? false) && everyRecordObserved;
    final String baseText =
        summary?.renderText() ??
        (_records.isEmpty ? '还没有启用的文件夹。' : '文件夹尚未连接，今天的观察范围不完整。');
    final Map<String, Object?> today = <String, Object?>{
      'day': _date(logicalDay),
      'text': summary != null && !everyRecordObserved
          ? '$baseText有已授权的文件夹尚未连接，今天的观察范围不完整。'
          : baseText,
      'newVersions': summary?.totalNewVersionCount ?? 0,
      'pendingCount': summary?.pendingVerificationCount ?? 0,
      'coverageComplete': coverageComplete,
      'hasUnresolvedGaps':
          (summary?.hasUnresolvedGaps ?? false) || !everyRecordObserved,
      'entries': <Map<String, Object?>>[
        for (final WorkspaceDayEntry entry in entries)
          <String, Object?>{
            'factId': entry.factId,
            'rootId': entry.rootId,
            'name': entry.displayName,
            'at': entry.occurredAt.millisecondsSinceEpoch,
            'pendingReview': entry.pendingVerification,
            'acrossGap': entry.acrossGap,
          },
      ],
    };
    final List<WorkspaceObservationGap> gaps = _visibleGaps(snapshot, summary);
    final List<Map<String, Object?>> serializedGaps = <Map<String, Object?>>[
      for (final WorkspaceObservationGap gap in gaps)
        <String, Object?>{
          'id': gap.id,
          'rootId': gap.rootId,
          'kind': gap.kind.name,
          'startedAt': gap.startedAt.millisecondsSinceEpoch,
          if (gap.endedAt != null)
            'endedAt': gap.endedAt!.millisecondsSinceEpoch,
          'open': gap.isOpen,
        },
    ];
    final int totalGaps = _allVisibleGapCount(snapshot, summary);
    return <String, Object?>{
      'cursor': _revision,
      'asOf': now.millisecondsSinceEpoch,
      'roots': <Map<String, Object?>>[
        for (final DesktopWorkspaceGrantRecord record in records)
          _rootView(record, snapshot, rootsById[record.rootId]),
      ],
      'today': today,
      'gaps': serializedGaps,
      'gapsTruncated': totalGaps > serializedGaps.length,
    };
  }

  Map<String, WorkspaceObservationGap> _gapMap(
    WorkspaceObservationSnapshot snapshot,
    WorkspaceDaySummary? summary,
  ) {
    final Map<String, WorkspaceObservationGap> merged =
        <String, WorkspaceObservationGap>{};
    if (summary != null) {
      for (final WorkspaceObservationGap gap in summary.gaps) {
        merged[gap.id] = gap;
      }
    }
    for (final WorkspaceObservationGap gap in snapshot.openGaps) {
      merged[gap.id] = gap;
    }
    return merged;
  }

  List<WorkspaceObservationGap> _visibleGaps(
    WorkspaceObservationSnapshot snapshot,
    WorkspaceDaySummary? summary,
  ) {
    final List<WorkspaceObservationGap> ordered =
        _gapMap(snapshot, summary).values.toList()
          ..sort((WorkspaceObservationGap a, WorkspaceObservationGap b) {
            if (a.isOpen != b.isOpen) return a.isOpen ? -1 : 1;
            return b.startedAt.compareTo(a.startedAt);
          });
    return ordered.take(20).toList(growable: false);
  }

  int _allVisibleGapCount(
    WorkspaceObservationSnapshot snapshot,
    WorkspaceDaySummary? summary,
  ) {
    return _gapMap(snapshot, summary).length;
  }

  Map<String, Object?> _rootView(
    DesktopWorkspaceGrantRecord record,
    WorkspaceObservationSnapshot snapshot,
    WorkspaceRootSnapshot? root,
  ) {
    final WorkspaceRootCoverage? coverage = root?.coverage;
    final bool complete = coverage?.baselineComplete == true;
    return <String, Object?>{
      'rootId': record.rootId,
      'name': workspaceRootLabel(record, _records.values),
      'state': _stateFor(root),
      'baselineCount': complete
          ? (_baselineCounts[record.rootId] ?? root!.files.length)
          : 0,
      'baselineComplete': complete,
      'savingCount': coverage?.savingPaths.length ?? 0,
      'blockedCount': coverage?.blockedPaths.length ?? 0,
      'openGapCount': snapshot
          .gapsForRoot(record.rootId)
          .where((WorkspaceObservationGap gap) => gap.isOpen)
          .length,
    };
  }

  String _stateFor(WorkspaceRootSnapshot? root) {
    if (root == null) return 'unconnected';
    final WorkspaceRootCoverage coverage = root.coverage;
    return switch (coverage.status) {
      WorkspaceObservationStatus.scanning => 'connecting',
      WorkspaceObservationStatus.active =>
        coverage.hasPendingChanges ? 'saving' : 'observing',
      WorkspaceObservationStatus.disconnected => 'unconnected',
      WorkspaceObservationStatus.revoked => 'unconnected',
    };
  }

  String _date(DateTime value) {
    final String month = value.month.toString().padLeft(2, '0');
    final String day = value.day.toString().padLeft(2, '0');
    return '${value.year}-$month-$day';
  }
}
