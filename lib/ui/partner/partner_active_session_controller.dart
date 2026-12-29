/// 在运会话面板的数据源：状态、已读与角标。
///
/// 视图只渲染，这里的状态与流程不反向依赖任何视图文件。
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../app/runtime/app_runtime_container.dart';
import '../../app/runtime/prefs_watchers.dart' as prefs_watchers;
import '../../core/events/partner_domain_event_bus.dart';
import '../../data/partner_data_layer.dart';
import '../../data/partner_session_read_store.dart';
import '../../worker/mission_board_aggregator.dart';

/// 在运会话的四类状态（契约 `08` §8.4.5）。
enum ActiveSessionStatus {
  /// 正在跑，不用你管。
  running('running', '进行中'),

  /// 等你拍板。
  awaitingUser('awaitingUser', '等你拍板'),

  /// 出错。
  failed('failed', '出错'),

  /// 有新交付。
  conclusionReady('conclusionReady', '有新交付');

  const ActiveSessionStatus(this.wireValue, this.label);

  final String wireValue;
  final String label;

  /// 角标取最严重的一类：红 > 琥珀 > 青蓝 > 绿。
  int get severity => switch (this) {
        ActiveSessionStatus.failed => 3,
        ActiveSessionStatus.awaitingUser => 2,
        ActiveSessionStatus.conclusionReady => 1,
        ActiveSessionStatus.running => 0,
      };
}

/// 面板里的单条后台任务（电脑端或手机端 Worker）。
@immutable
class ActiveSessionItem {
  const ActiveSessionItem({
    required this.id,
    required this.title,
    required this.status,
    required this.unread,
    this.isRemote = true,
    this.isHistory = false,
    this.rootSessionId,
    this.progressLabel,
    this.latestReportSeq = 0,
    this.mission,
  });

  final String id;
  final String title;
  final ActiveSessionStatus status;
  final bool unread;

  /// `true` 表示电脑端 Worker / 远控会话；`false` 表示手机端本地 Worker。
  final bool isRemote;

  /// 最近已归档/结项历史记录：默认只做回看展示，不占未读角标。
  final bool isHistory;

  final String? rootSessionId;
  final String? progressLabel;

  /// 该条对应根会话的最新报告序号（已读水位线按它推进，不再一律写 0）。
  final int latestReportSeq;

  /// 对应的双端统一根事项快照（供一键停止与打开手机 Worker 详情页复用）。
  final RootMissionItem? mission;

  /// 终态条目（出错 / 有结论）读过即离开分组；进行中或历史回看条目不参与「清除已结束」。
  bool get isTerminal =>
      !isHistory &&
      (status == ActiveSessionStatus.failed ||
          status == ActiveSessionStatus.conclusionReady);

  /// 只换已读轴：状态、来源、进度与水位线原样带过去。
  ActiveSessionItem copyWith({bool? unread}) => ActiveSessionItem(
    id: id,
    title: title,
    status: status,
    unread: unread ?? this.unread,
    isRemote: isRemote,
    isHistory: isHistory,
    rootSessionId: rootSessionId,
    progressLabel: progressLabel,
    latestReportSeq: latestReportSeq,
    mission: mission,
  );
}

/// 在运会话数据源：订阅事件、读看板快照、算已读与角标。
class ActiveSessionController extends ChangeNotifier {
  ActiveSessionController({
    this.aggregator,
    this.readStore,
    this.overrideItems,
    this.onStopOverride,
  });

  /// 刷新最小间隔：事件密集时不必每次都重查库。
  static const Duration refreshInterval = Duration(seconds: 20);
  static const int _maxHistoryPerSide = 6;

  final MissionBoardAggregator? aggregator;
  final PartnerSessionReadStore? readStore;

  /// 外部直供数据（测试与预览用；非空时跳过数据库订阅）。
  final List<ActiveSessionItem>? overrideItems;

  /// 测试/定制注入的单条停止动作（为空时走 `_effectiveAggregator.stopMission`）。
  final Future<MissionActionResult> Function(ActiveSessionItem item)?
  onStopOverride;

  List<ActiveSessionItem> _items = const <ActiveSessionItem>[];

  /// 本轮已读标记：外部直供数据不刷新数据库，已读要在面板上立刻可见。
  final Set<String> _readIds = <String>{};

  /// 已清除标记：「清除已结束」移出面板的条目，重启后由已读存储回放。
  final Set<String> _clearedIds = <String>{};

  int _onlineHostCount = 0;
  bool _loading = false;
  Timer? _poll;
  StreamSubscription<WorklineUpdatedEvent>? _worklineSub;
  StreamSubscription<HostSessionStateEvent>? _hostSessionSub;
  StreamSubscription<HostAskChangedEvent>? _hostAskSub;
  StreamSubscription<MissionAckUpdatedEvent>? _missionAckSub;

  /// 当前面板条目。
  ///
  /// 含已读终态条目：它们不占分组位置，但仍是「清除已结束」的对象；
  /// 已点过清除的条目从这里起就不再出现。
  List<ActiveSessionItem> get items {
    final List<ActiveSessionItem> base = overrideItems ?? _items;
    final List<ActiveSessionItem> out = <ActiveSessionItem>[];
    for (final ActiveSessionItem raw in base) {
      if (_clearedIds.contains(raw.id)) continue;
      out.add(
        _readIds.contains(raw.id) && raw.unread
            ? raw.copyWith(unread: false)
            : raw,
      );
    }
    return out;
  }

  /// 电脑端任务列表（含运行中、待确认、新交付/出错与最近历史）。
  List<ActiveSessionItem> get remoteItems =>
      items.where((ActiveSessionItem i) => i.isRemote).toList();

  /// 手机端任务列表（含运行中、待确认、新交付/出错与最近历史）。
  List<ActiveSessionItem> get localItems =>
      items.where((ActiveSessionItem i) => !i.isRemote).toList();

  /// 电脑端当前运行中条数。
  int get remoteRunningCount => items
      .where(
        (ActiveSessionItem i) =>
            i.isRemote &&
            !i.isHistory &&
            i.status == ActiveSessionStatus.running,
      )
      .length;

  /// 手机端当前运行中条数。
  int get localRunningCount => items
      .where(
        (ActiveSessionItem i) =>
            !i.isRemote &&
            !i.isHistory &&
            i.status == ActiveSessionStatus.running,
      )
      .length;

  /// 在线电脑台数。
  int get onlineHostCount => _onlineHostCount;

  /// 供外部打开手机任务详情页时复用同一份双端聚合器。
  MissionBoardAggregator? get effectiveAggregator => _effectiveAggregator;

  /// 顶栏角标状态：未读条目里最严重的一类；全已读时不画角标。
  ActiveSessionStatus? get badgeStatus {
    ActiveSessionStatus? worst;
    for (final ActiveSessionItem item in items) {
      if (!item.unread) continue;
      if (worst == null || item.status.severity > worst.severity) {
        worst = item.status;
      }
    }
    return worst;
  }

  /// 是否有任何未读条目（决定「全部已读」出不出现）。
  bool get hasUnread => items.any((ActiveSessionItem i) => i.unread);

  /// 是否有已读且已结束的条目（决定「清除已结束」出不出现）。
  bool get hasFinished =>
      items.any((ActiveSessionItem i) => i.isTerminal && !i.unread);

  MissionBoardAggregator? _ownedAggregator;

  MissionBoardAggregator? get _effectiveAggregator {
    if (aggregator != null) return aggregator;
    if (_ownedAggregator != null) return _ownedAggregator;
    final PartnerDataLayer? layer =
        AppRuntimeContainer.instance.partnerDataLayer;
    if (layer == null) return null;
    _ownedAggregator = MissionBoardAggregator.forLayer(
      layer,
      workIdentity: AppRuntimeContainer.instance.assignmentWorkIdentity,
      clientOf: () => AppRuntimeContainer.instance.remoteSessionPort?.client,
      activeHostIdProvider: () =>
          AppRuntimeContainer.instance.remoteSessionPort?.activeHostId,
      // 宿主实时活跃态：面板落定活动态时用它做权威对账，宿主明确说没在跑
      // 的条目不再标「正在运行」；没观测到就按本地判定走，不猜。
      sessionRunningProbe: (String sessionId) =>
          prefs_watchers.hostSessionObserverInstance?.view.runningOf(sessionId),
    );
    return _ownedAggregator;
  }

  /// 开始订阅（外部直供数据时不订阅数据库，只回放已清除标记）。
  void start() {
    if (overrideItems != null) {
      unawaited(_hydrateCleared());
      return;
    }
    // 没有数据层（测试环境或数据层未装配）时无事可读：不订阅、不起定时器，
    // 面板照常能开，只是空态。
    if (_effectiveAggregator == null) return;
    _worklineSub = PartnerDomainEventBus.shared
        .on<WorklineUpdatedEvent>()
        .listen((_) => unawaited(refresh()));
    _hostSessionSub = PartnerDomainEventBus.shared
        .on<HostSessionStateEvent>()
        .listen((_) => unawaited(refresh()));
    _hostAskSub = PartnerDomainEventBus.shared
        .on<HostAskChangedEvent>()
        .listen((_) => unawaited(refresh()));
    _missionAckSub = PartnerDomainEventBus.shared
        .on<MissionAckUpdatedEvent>()
        .listen((_) => unawaited(refresh()));
    _poll = Timer.periodic(refreshInterval, (_) => unawaited(refresh()));
    unawaited(refresh());
  }

  /// 页面退场后异步回放可能还在路上，销毁后不再回调。
  bool _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    _poll?.cancel();
    unawaited(_worklineSub?.cancel() ?? Future<void>.value());
    unawaited(_hostSessionSub?.cancel() ?? Future<void>.value());
    unawaited(_hostAskSub?.cancel() ?? Future<void>.value());
    unawaited(_missionAckSub?.cancel() ?? Future<void>.value());
    super.dispose();
  }

  /// 重读看板快照并重算已读。
  Future<void> refresh() async {
    if (overrideItems != null || _loading) return;
    final MissionBoardAggregator? agg = _effectiveAggregator;
    if (agg == null) return;
    _loading = true;
    try {
      final MissionBoardSnapshot snap = await agg.loadSnapshot();
      final List<RootMissionItem> activeRows = <RootMissionItem>[
        ...snap.runningMissions,
        ...snap.pendingReviewMissions,
        for (final RootMissionItem m in snap.archivedOrDoneMissions)
          if (m.activity == 'error' || m.latestReportState == 'failed') m,
      ];
      final Set<String> seenIds = <String>{
        for (final RootMissionItem m in activeRows) m.id,
      };
      final List<RootMissionItem> recentRemoteHistory = <RootMissionItem>[];
      final List<RootMissionItem> recentLocalHistory = <RootMissionItem>[];
      for (final RootMissionItem m in snap.archivedOrDoneMissions) {
        if (seenIds.contains(m.id)) continue;
        if (m.isRemote) {
          if (recentRemoteHistory.length < _maxHistoryPerSide) {
            recentRemoteHistory.add(m);
          }
        } else {
          if (recentLocalHistory.length < _maxHistoryPerSide) {
            recentLocalHistory.add(m);
          }
        }
      }
      final PartnerSessionReadStore? store = readStore;
      final Map<String, PartnerSessionReadEntry> entries =
          store == null ? <String, PartnerSessionReadEntry>{} : await store.load();
      // 已清除标记以存储为准：状态一变存储就会重置它，面板随即重新列出。
      _clearedIds
        ..clear()
        ..addAll(<String>[
          for (final MapEntry<String, PartnerSessionReadEntry> e
              in entries.entries)
            if (e.value.cleared) e.key,
        ]);
      bool dirty = false;
      final List<ActiveSessionItem> built = <ActiveSessionItem>[];
      for (final RootMissionItem row in activeRows) {
        final ActiveSessionStatus status = _statusOf(row);
        final PartnerSessionReadEntry? prev = entries[row.id];
        final bool ackedByWatermark = MissionControlSyncCoordinator.shared
            .isRead(row.rootSessionId ?? row.id, row.latestReportSeq);
        // 状态没变沿用已读（并叠加三方 MissionAck 水位线）；新增或状态变化重新未读。
        final bool unread =
            !ackedByWatermark &&
            (prev == null || prev.status != status.wireValue || !prev.read);
        if (prev == null || prev.status != status.wireValue) {
          entries[row.id] = PartnerSessionReadEntry(
            status: status.wireValue,
            read: ackedByWatermark,
          );
          dirty = true;
        }
        // 已读终态条目仍进清单（否则「清除已结束」无事可清），只是不占分组位置；
        // 点过清除的那批不再回来。
        final bool cleared =
            prev != null && prev.cleared && prev.status == status.wireValue;
        if (!cleared) {
          built.add(
            ActiveSessionItem(
              id: row.id,
              title: row.title.trim().isEmpty
                  ? (row.isRemote ? '电脑执行事项' : '手机后台任务')
                  : row.title.trim(),
              status: status,
              unread: unread,
              isRemote: row.isRemote,
              rootSessionId: row.rootSessionId,
              progressLabel: row.progressLabel,
              latestReportSeq: row.latestReportSeq,
              mission: row,
            ),
          );
        }
      }
      for (final RootMissionItem row in <RootMissionItem>[
        ...recentRemoteHistory,
        ...recentLocalHistory,
      ]) {
        final String rawProgress = row.progressLabel.trim();
        final String historyHint = rawProgress.isNotEmpty
            ? rawProgress
            : (row.stopState == 'stopped' ? '已停止' : '已完成');
        built.add(
          ActiveSessionItem(
            id: row.id,
            title: row.title.trim().isEmpty
                ? (row.isRemote ? '电脑执行事项' : '手机后台任务')
                : row.title.trim(),
            status: ActiveSessionStatus.conclusionReady,
            unread: false,
            isRemote: row.isRemote,
            isHistory: true,
            rootSessionId: row.rootSessionId,
            progressLabel: historyHint,
            latestReportSeq: row.latestReportSeq,
            mission: row,
          ),
        );
      }
      if (dirty && store != null) {
        await store.save(entries);
      }
      _items = built;
      // 数据库模式下 _items 已是权威，会话内的即时已读标记不再叠加。
      _readIds.clear();
      _onlineHostCount = await _countOnlineHosts();
      _notify();
    } on Object {
      // 面板只是提示位：读失败时保持上一版，不弹错。
    } finally {
      _loading = false;
    }
  }

  ActiveSessionStatus _statusOf(RootMissionItem row) {
    if (row.activity == 'error' || row.latestReportState == 'failed') {
      return ActiveSessionStatus.failed;
    }
    if (row.hasPendingAsk || row.activity == 'waiting') {
      return ActiveSessionStatus.awaitingUser;
    }
    if (row.isPendingReview || row.isStoppedUnreported) {
      return ActiveSessionStatus.conclusionReady;
    }
    return ActiveSessionStatus.running;
  }


  Future<int> _countOnlineHosts() async {
    try {
      final List<dynamic>? hosts =
          await AppRuntimeContainer.instance.remoteSessionPort?.listHosts();
      if (hosts == null) return 0;
      int count = 0;
      for (final dynamic host in hosts) {
        if (host.online == true) count++;
      }
      return count;
    } on Object {
      return 0;
    }
  }

  /// 把单条标为已读（同步推进 `MissionAck` 三方水位线）。
  Future<void> markRead(String id) async {
    final ActiveSessionItem? target =
        items.where((ActiveSessionItem e) => e.id == id).firstOrNull;
    if (target == null) return;
    await _applyReadAck(target);
    _readIds.add(id);
    _notify();
    final PartnerSessionReadStore? store = readStore;
    if (store == null) return;
    final Map<String, PartnerSessionReadEntry> entries = await store.load();
    final PartnerSessionReadEntry prev = entries[id] ??
        PartnerSessionReadEntry(
          status: target.status.wireValue,
          read: false,
        );
    if (prev.read) return;
    entries[id] = prev.copyWith(read: true);
    await store.save(entries);
    await refresh();
  }

  /// 全部已读（批量推进 `MissionAck` 三方水位线）。
  Future<void> markAllRead() async {
    final List<ActiveSessionItem> all = items;
    if (all.isEmpty) return;
    for (final ActiveSessionItem item in all) {
      await _applyReadAck(item);
      _readIds.add(item.id);
    }
    _notify();
    final PartnerSessionReadStore? store = readStore;
    if (store == null) return;
    final Map<String, PartnerSessionReadEntry> entries = await store.load();
    bool changed = false;
    for (final ActiveSessionItem item in all) {
      final PartnerSessionReadEntry prev = entries[item.id] ??
          PartnerSessionReadEntry(
            status: item.status.wireValue,
            read: false,
          );
      if (prev.read) continue;
      entries[item.id] = prev.copyWith(read: true);
      changed = true;
    }
    if (!changed) return;
    await store.save(entries);
    await refresh();
  }

  /// 清除已结束：把已读且终态的条目移出面板。
  ///
  /// 只动面板与已读存储里的「已清除」标记：不删宿主侧任何数据、不删任务。
  /// 条目状态一变（新报告 / 新交付）就由刷新重置标记，重新回到清单。
  Future<void> clearFinished() async {
    final List<ActiveSessionItem> finished = items
        .where((ActiveSessionItem i) => i.isTerminal && !i.unread)
        .toList();
    if (finished.isEmpty) return;
    for (final ActiveSessionItem item in finished) {
      _clearedIds.add(item.id);
    }
    _notify();
    final PartnerSessionReadStore? store = readStore;
    if (store == null) return;
    final Map<String, PartnerSessionReadEntry> entries = await store.load();
    bool changed = false;
    for (final ActiveSessionItem item in finished) {
      final PartnerSessionReadEntry prev = entries[item.id] ??
          PartnerSessionReadEntry(
            status: item.status.wireValue,
            read: true,
          );
      if (prev.cleared) continue;
      entries[item.id] = prev.copyWith(cleared: true);
      changed = true;
    }
    if (!changed) return;
    await store.save(entries);
    await refresh();
  }

  /// 回放持久化的已清除标记：外部直供数据也要做到「重启后仍不在」。
  Future<void> _hydrateCleared() async {
    final PartnerSessionReadStore? store = readStore;
    if (store == null) return;
    final Map<String, PartnerSessionReadEntry> entries = await store.load();
    final Set<String> cleared = <String>{
      for (final MapEntry<String, PartnerSessionReadEntry> e in entries.entries)
        if (e.value.cleared) e.key,
    };
    if (cleared.isEmpty) return;
    _clearedIds.addAll(cleared);
    _notify();
  }

  /// 立即停止单条运行中的后台任务（同时支持电脑端级联停止与手机端本地停止）。
  Future<MissionActionResult> stopItem(ActiveSessionItem item) async {
    if (onStopOverride != null) {
      final MissionActionResult res = await onStopOverride!(item);
      if (res.ok) {
        _clearedIds.add(item.id);
        _notify();
      }
      return res;
    }
    final MissionBoardAggregator? agg = _effectiveAggregator;
    final RootMissionItem? mission = item.mission;
    if (agg == null || mission == null) {
      return const MissionActionResult(
        ok: false,
        outcome: 'unsupported',
        message: '当前任务暂不支持直接停止',
      );
    }
    final MissionActionResult result = await agg.stopMission(mission);
    if (result.ok) {
      await refresh();
    }
    return result;
  }

  /// 推进三方已读水位线：序号取该条真实最新报告序号，不再一律写 0。
  Future<void> _applyReadAck(ActiveSessionItem item) =>
      MissionControlSyncCoordinator.shared.applyAck(
        MissionAck(
          rootSessionId: item.rootSessionId ?? item.id,
          uptoReportSeq: item.latestReportSeq,
          action: MissionAckAction.read,
          origin: MissionAckOrigin.cockpit,
          at: DateTime.now(),
          missionTitle: item.title,
        ),
      );

  /// 销毁后不再回调：异步回放可能晚于页面退场。
  void _notify() {
    if (_disposed) return;
    notifyListeners();
  }
}
