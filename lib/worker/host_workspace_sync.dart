/// 连上宿主后自动同步工作区（契约 05 §5.1.6；W3 裁定 3 的手机端承接）。
///
/// 做三件事，全部在宿主连接回调里跑、**绝不向上抛**：
///   1. 读宿主 host-kit 段的 `workspaceDigest`（只读的机器盘点），解析后放进
///      [WorkspaceDigestCache]，供 Router 侧拼进 `## 常驻` 段前缀；
///   2. 拉一次 `workspace/follow` 首帧拿在线工作区列表，与盘点合并；
///   3. 把合并结果交给 [PartnerWorkspaceStore.syncHostWorkspaces]——**只补新增**，
///      人填过的 duty / triggers 与默认区一律不动。
///
/// 首帧之后继续跟流：新增的区补登记（同一条只补新增的路径），移除的区**不删**
/// （人不删，我们不删；只记一行日志）。
library;

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';

import '../business/logical_day.dart';
import '../core/logging/app_logger.dart';
import '../core/partner/persona_keys.dart';
import '../desktop/workspaces/directory_observer.dart';
import '../desktop/workspaces/workspace_observation_models.dart';
import 'host_kit_sync.dart' show kHostKitNamespace;
import 'partner_workspace_store.dart';
import 'workspace_day_summary.dart';
import 'workspace_digest.dart';

/// 等首帧的上限。超时按「拿不到在线列表」处理：盘点里有的区照样补登记。
const Duration kHostWorkspaceFirstFrameTimeout = Duration(seconds: 6);

/// 取消订阅时的兜底超时，避免宿主链路僵死把重连流程挂住。
const Duration kHostWorkspaceStopTimeout = Duration(seconds: 2);

/// 宿主工作区自动同步器（进程内单例使用，见 `remote_session_bootstrap.dart`）。
class HostWorkspaceSync {
  HostWorkspaceSync({
    required this.store,
    this.personaKey = PartnerPersonaKeys.dafeiyu,
    DateTime Function()? clock,
    WorkspaceDirectoryObserver? directoryObserver,
  }) : clock = clock ?? DateTime.now,
       _givenDirectoryObserver = directoryObserver {
    this.directoryObserver =
        _givenDirectoryObserver ??
        createDefaultWorkspaceDirectoryObserver(clock: this.clock);
  }

  final PartnerWorkspaceStore store;
  final String personaKey;
  final DateTime Function() clock;
  final WorkspaceDirectoryObserver? _givenDirectoryObserver;
  late final WorkspaceDirectoryObserver directoryObserver;

  DshClient? _client;
  StreamSubscription<WorkspaceUpdate>? _sub;
  StreamSubscription<WorkspaceObservationSnapshot>? _observationSub;
  HostWorkspaceDigest _publishedDigest = HostWorkspaceDigest.empty;
  WorkspaceObservationSnapshot? _lastObservation;
  bool _running = false;
  DateTime? _lastSyncAt;

  bool get isRunning => _running;

  /// 上一次把结论交给登记表的时间；没同步过就是 null。
  DateTime? get lastSyncAt => _lastSyncAt;

  /// 连上宿主后开始同步。同 [client] 且已在跑时直接返回（不重复订阅）。
  ///
  /// 任何异常只记日志、不抛：本方法在宿主连接回调里被 `unawaited` 调起，
  /// 抛一次就会变成未捕获异步错误，把启动链路带崩。
  Future<void> start(DshClient client, {String hostId = ''}) async {
    if (_running && identical(_client, client)) return;
    await stop();
    _attachObservation();
    _running = true;
    _client = client;
    final String host = hostId.trim();

    HostWorkspaceDigest digest = HostWorkspaceDigest.empty;
    try {
      digest = await _readDigest(client);
    } on Object catch (error) {
      AppLogger.instance.w(
        'host_workspace_sync: 读工作区盘点失败 ${AppLogger.summarizeError(error)}',
        tag: LogTag.ipc,
      );
    }
    if (!_isCurrent(client)) return;
    _publishedDigest = digest;
    _publishDigest();

    List<Workspace> online = const <Workspace>[];
    bool hasFirstFrame = false;
    try {
      final WorkspaceUpdate first = await client
          .watchWorkspaces()
          .first
          .timeout(kHostWorkspaceFirstFrameTimeout);
      online = _baselineWorkspaces(first) ?? const <Workspace>[];
      hasFirstFrame = true;
    } on Object catch (error) {
      AppLogger.instance.w(
        'host_workspace_sync: 取在线工作区首帧失败 ${AppLogger.summarizeError(error)}',
        tag: LogTag.ipc,
      );
    }
    if (!_isCurrent(client)) return;

    try {
      await _syncOnce(
        hostId: host,
        workspaces: mergeWorkspaceSources(online: online, digest: digest),
        defaultWorkspaceId: digest.defaultWorkspaceId,
      );
    } on Object catch (error) {
      AppLogger.instance.w(
        'host_workspace_sync: 工作区补登记失败 ${AppLogger.summarizeError(error)}',
        tag: LogTag.ipc,
      );
    }
    if (!hasFirstFrame) return;
    if (!_isCurrent(client)) return;

    _sub = client.watchWorkspaces().listen(
      (WorkspaceUpdate update) => _onUpdate(client, host, digest, update),
      onError: (Object error) => AppLogger.instance.w(
        'host_workspace_sync: 工作区流中断 ${AppLogger.summarizeError(error)}',
        tag: LogTag.ipc,
      ),
      cancelOnError: false,
    );
  }

  /// 停止同步并取消订阅。可重复调用。
  Future<void> stop() async {
    _running = false;
    _client = null;
    final StreamSubscription<WorkspaceObservationSnapshot>? observationSub =
        _observationSub;
    _observationSub = null;
    if (observationSub != null) {
      try {
        await observationSub.cancel().timeout(kHostWorkspaceStopTimeout);
      } on Object catch (error) {
        AppLogger.instance.w(
          'host_workspace_sync: 取消目录观察订阅失败 ${AppLogger.summarizeError(error)}',
          tag: LogTag.ipc,
        );
      }
    }
    final StreamSubscription<WorkspaceUpdate>? sub = _sub;
    _sub = null;
    if (sub != null) {
      try {
        await sub.cancel().timeout(kHostWorkspaceStopTimeout);
      } on Object catch (error) {
        AppLogger.instance.w(
          'host_workspace_sync: 取消订阅失败 ${AppLogger.summarizeError(error)}',
          tag: LogTag.ipc,
        );
      }
    }
    try {
      await directoryObserver.revokeAll().timeout(kHostWorkspaceStopTimeout);
      if (_observationSub != null) {
        await _observationSub!.cancel().timeout(kHostWorkspaceStopTimeout);
        _observationSub = null;
      }
    } on Object catch (error) {
      AppLogger.instance.w(
        'host_workspace_sync: 停止目录观察失败 ${AppLogger.summarizeError(error)}',
        tag: LogTag.ipc,
      );
    }
    _lastObservation = directoryObserver.snapshot;
    WorkspaceDigestCache.instance.clearDaySummary(personaKey);
    WorkspaceDigestCache.instance.put(personaKey, _publishedDigest);
  }

  void _onUpdate(
    DshClient client,
    String hostId,
    HostWorkspaceDigest digest,
    WorkspaceUpdate update,
  ) {
    if (!_isCurrent(client)) return;
    if (update is WorkspaceRemoved) {
      // 不删登记：登记表里的 duty / triggers 是人写的，宿主侧消失不代表人想删。
      AppLogger.instance.i(
        'host_workspace_sync: 宿主区已移除，登记保留 id=${update.workspaceId}',
        tag: LogTag.ipc,
      );
      return;
    }
    if (update is! WorkspaceUpsert) return;
    unawaited(_addOne(client, hostId, digest, update.workspace));
  }

  Future<void> _addOne(
    DshClient client,
    String hostId,
    HostWorkspaceDigest digest,
    Workspace workspace,
  ) async {
    if (!_isCurrent(client)) return;
    try {
      final WorkspaceSyncReport report = await _syncOnce(
        hostId: hostId,
        workspaces: mergeWorkspaceSources(
          online: <Workspace>[workspace],
          digest: digest,
        ),
        defaultWorkspaceId: digest.defaultWorkspaceId,
      );
      if (report.inserted > 0) {
        AppLogger.instance.i(
          'host_workspace_sync: 补登记宿主新增区 inserted=${report.inserted}',
          tag: LogTag.ipc,
        );
      }
    } on Object catch (error) {
      AppLogger.instance.w(
        'host_workspace_sync: 新增区补登记失败 ${AppLogger.summarizeError(error)}',
        tag: LogTag.ipc,
      );
    }
  }

  Future<WorkspaceSyncReport> _syncOnce({
    required String hostId,
    required List<HostWorkspaceDigestItem> workspaces,
    required String? defaultWorkspaceId,
  }) async {
    final WorkspaceSyncReport report = await store.syncHostWorkspaces(
      personaKey: personaKey,
      hostId: hostId,
      workspaces: workspaces,
      defaultWorkspaceId: defaultWorkspaceId,
    );
    directoryObserver.bindWorkspaces(<String, String>{
      for (final HostWorkspaceDigestItem item in workspaces)
        if (item.path.trim().isNotEmpty)
          item.path.trim(): item.engineWorkspaceId,
    });
    _publishDigest();
    _lastSyncAt = clock();
    AppLogger.instance.i(
      'host_workspace_sync: 工作区同步完成 inserted=${report.inserted} '
      'kept=${report.kept} defaultAssigned=${report.defaultAssigned}',
      tag: LogTag.ipc,
    );
    return report;
  }

  /// 显式授权一个目录根。不调用时没有任何目录订阅或扫描。
  Future<void> authorizeObservedRoot(WorkspaceRootGrant grant) async {
    _attachObservation();
    await directoryObserver.authorize(grant);
    _lastObservation = directoryObserver.snapshot;
    _publishDigest();
  }

  Future<void> revokeObservedRoot(String rootId) async {
    await directoryObserver.revoke(rootId);
    _lastObservation = directoryObserver.snapshot;
    _publishDigest();
  }

  Future<void> rescanObservedRoots() async {
    await directoryObserver.rescanAll();
    _lastObservation = directoryObserver.snapshot;
    _publishDigest();
  }

  Future<void> reconnectObservedRoot(String rootId) async {
    await directoryObserver.reconnect(rootId);
    _lastObservation = directoryObserver.snapshot;
    _publishDigest();
  }

  void _attachObservation() {
    if (_observationSub != null) return;
    _lastObservation = directoryObserver.snapshot;
    _observationSub = directoryObserver.snapshots.listen(
      (WorkspaceObservationSnapshot observation) {
        _lastObservation = observation;
        _publishDigest();
      },
      onError: (Object error) {
        AppLogger.instance.w(
          'host_workspace_sync: 目录观察流中断 ${AppLogger.summarizeError(error)}',
          tag: LogTag.ipc,
        );
      },
    );
  }

  void _publishDigest() {
    final observation = _lastObservation ?? directoryObserver.snapshot;
    if (!observation.isEmpty) {
      final LogicalDaySettings logicalSettings = LogicalDaySettings(
        dayStartHour: LogicalDay.currentStartHour,
      );
      final Map<String, DateTime> days = <String, DateTime>{
        _dayCacheKey(LogicalDay.logicalTodayAt(clock(), logicalSettings)):
            LogicalDay.logicalTodayAt(clock(), logicalSettings),
      };
      for (final WorkspaceObservationFact fact in observation.facts) {
        if (fact.baseline || !fact.countsAsNewWork) continue;
        final DateTime day = LogicalDay.logicalTodayAt(
          fact.occurredAt,
          logicalSettings,
        );
        days[_dayCacheKey(day)] = day;
      }
      const WorkspaceDaySummaryBuilder builder = WorkspaceDaySummaryBuilder();
      final List<DateTime> orderedDays = days.values.toList()
        ..sort((DateTime a, DateTime b) => a.compareTo(b));
      for (final DateTime day in orderedDays) {
        WorkspaceDigestCache.instance.putDaySummary(
          personaKey,
          builder.build(
            logicalDay: day,
            snapshot: observation,
            dayStartHour: logicalSettings.effectiveStartHour,
          ),
        );
      }
      WorkspaceDigestCache.instance.retainOnlyDays(
        personaKey,
        days.values.toSet(),
      );
    } else {
      WorkspaceDigestCache.instance.clearDaySummary(personaKey);
    }
    WorkspaceDigestCache.instance.put(
      personaKey,
      _publishedDigest.withObservation(
        observation.isEmpty ? null : observation,
      ),
    );
  }

  String _dayCacheKey(DateTime day) => '${day.year}-${day.month}-${day.day}';

  bool _isCurrent(DshClient client) => _running && identical(_client, client);

  /// 读宿主 host-kit 段里的 `workspaceDigest`；段缺失或值不是字符串一律当空。
  Future<HostWorkspaceDigest> _readDigest(DshClient client) async {
    final SettingsDescription description = await client.describeSettings();
    final SettingsNamespaceView? view = _hostKitView(description);
    if (view == null) return HostWorkspaceDigest.empty;
    final Object? raw = view.value['workspaceDigest'];
    if (raw is! String) return HostWorkspaceDigest.empty;
    return HostWorkspaceDigest.parse(raw);
  }

  SettingsNamespaceView? _hostKitView(SettingsDescription description) {
    final SettingsNamespaceView? exact =
        description.namespaces[kHostKitNamespace];
    if (exact != null) return exact;
    for (final SettingsNamespaceView view in description.namespaces.values) {
      if (view.ns.startsWith(kHostKitNamespace)) return view;
    }
    return null;
  }

  /// 首帧只认 baseline（`workspaceReplaceFrame` 把 replace 型未知帧归一成 baseline）。
  List<Workspace>? _baselineWorkspaces(WorkspaceUpdate update) {
    if (update is WorkspaceBaseline) return update.workspaces;
    final WorkspaceBaseline? replaced = workspaceReplaceFrame(update);
    return replaced?.workspaces;
  }
}
