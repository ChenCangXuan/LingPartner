/// 掌控驾驶舱状态与多源事件订阅协调器。
///
/// 统一承接领域事件总线、远程审批流与本地数据库四表监听、全量去重刷新，
/// 以及审批、返工、完结、急停、看板隐藏/恢复等业务动作。
library;

import 'dart:async';

import 'package:drift/drift.dart' show TableUpdate, TableUpdateQuery;
import 'package:flutter/foundation.dart';

import '../../../../app/runtime/app_runtime_container.dart';
import '../../../../app/runtime/prefs_watchers.dart' as prefs_watchers;
import '../../../../app/runtime/remote_session_bootstrap.dart'
    show globalHostAskBridge;
import '../../../../core/events/partner_domain_event_bus.dart';
import '../../../../core/partner/companion_profile.dart';
import '../../../../core/partner/persona_keys.dart';
import '../../../../core/work/work_types.dart'
    show Mutation, MutationStatus, WorkKey;
import '../../../../data/db/databases.dart' show PartnerDatabase, RoutineRow;
import '../../../../data/db/routine_store.dart';
import '../../../../data/partner_data_layer.dart';
import '../../../../observe/automation/automation_rule_store.dart';
import '../../../../remote/host_ask_bridge.dart'
    show HostAskAnswer, HostAskBridge, HostAskEntry, HostAskSubmitResult;
import '../../../../remote/host_ask_lifecycle.dart' show HostAskCoordination;
import '../../../../widgets/common/app_toast.dart' show ToastType;
import '../../../../worker/mission_board_aggregator.dart';
import '../../../../worker/work_query.dart';

import 'package:dsh_client/dsh_client.dart' show ApprovalDecision;

export 'control_cockpit_coordination.dart';

import './cockpit_local_snapshot_ops.dart';

part 'cockpit_review_swipes.dart';
part 'cockpit_mission_end_actions.dart';
part 'cockpit_auxiliary_loaders.dart';

/// 掌控驾驶舱对外提示回调（由视图层负责检查挂载态并弹出轻提示）。
typedef CockpitToastCallback = void Function(String message, ToastType type);

/// 判断领域事件是否需要触发掌控驾驶舱及急事提示条刷新。
bool isCockpitRefreshEvent(PartnerDomainEvent event) {
  return event is WorklineUpdatedEvent ||
      event is HostAskChangedEvent ||
      event is HostSessionStateEvent ||
      event is LinkedTaskApprovedEvent ||
      event is MissionAckUpdatedEvent ||
      event is BackupRestoredEvent;
}

/// 掌控驾驶舱状态与订阅协调器。
class ControlCockpitController extends ChangeNotifier {
  ControlCockpitController({
    required this.onShowToast,
    MissionBoardAggregator? aggregator,
    MissionBoardSnapshot? initialSnapshot,
    this._workQuery,
    WorkPageSnapshot? initialWorkSnapshot,
    AutomationRuleStore? automationRuleStore,
    List<RoutineRow>? overrideRoutines,
    DateTime Function()? clock,
  }) : _initialSnapshot = initialSnapshot,
       _initialWorkSnapshot = initialWorkSnapshot,
       _automationRuleStore = automationRuleStore,
       _overrideRoutines = overrideRoutines {
    _aggregator = aggregator;
    _clock = clock;
    if (initialSnapshot != null) {
      _snapshot = initialSnapshot;
      _loading = false;
    }
    if (initialWorkSnapshot != null) {
      _snapshot = _snapshot.withWork(initialWorkSnapshot);
      _loading = false;
    }
    if (overrideRoutines != null) {
      _routines = overrideRoutines;
    }
    if (automationRuleStore != null) {
      _automationRules = _enabledRulesFrom(automationRuleStore);
    }
  }

  final CockpitToastCallback onShowToast;
  MissionBoardAggregator? _aggregator;
  MissionBoardSnapshot? _initialSnapshot;
  WorkQuery? _workQuery;
  WorkPageSnapshot? _initialWorkSnapshot;
  AutomationRuleStore? _automationRuleStore;
  List<RoutineRow>? _overrideRoutines;
  DateTime Function()? _clock;

  MissionBoardSnapshot _snapshot = MissionBoardSnapshot.empty;
  List<RoutineRow> _routines = const <RoutineRow>[];
  List<AutomationRule> _automationRules = const <AutomationRule>[];
  bool _loading = true;
  bool _lastRefreshFailed = false;
  bool _reloading = false;
  bool _pendingReload = false;
  bool _mutedExpanded = false;
  bool _disposed = false;
  final Set<String> _busyMissionIds = <String>{};
  final _swipes = <String, RootMissionItem>{};
  Timer? _swipeTimer;
  String? _swipePersona;
  bool _committing = false;

  MissionBoardAggregator? _ownedAggregator;
  FileAutomationRuleStore? _ownedRuleStore;
  StreamSubscription<PartnerDomainEvent>? _eventSub;
  StreamSubscription<List<HostAskEntry>>? _askSub;
  StreamSubscription<Set<TableUpdate>>? _assignmentsSub;
  StreamSubscription<Set<TableUpdate>>? _mirrorsSub;
  StreamSubscription<Set<TableUpdate>>? _reportsSub;
  StreamSubscription<Set<TableUpdate>>? _routinesSub;
  StreamSubscription<Set<TableUpdate>>? _workRootsSub;
  StreamSubscription<Set<TableUpdate>>? _workBindingsSub;

  MissionBoardSnapshot get snapshot => _snapshot;
  List<RoutineRow> get routines => _routines;
  List<AutomationRule> get automationRules => _automationRules;
  bool get loading => _loading;
  bool get lastRefreshFailed => _lastRefreshFailed;
  bool get mutedExpanded => _mutedExpanded;
  DateTime get now => (_clock ?? DateTime.now)();

  bool isMissionBusy(String missionId) => _busyMissionIds.contains(missionId);

  MissionBoardAggregator? get effectiveAggregator {
    if (_aggregator != null) return _aggregator;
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
      sessionRunningProbe: (String sessionId) =>
          prefs_watchers.hostSessionObserverInstance?.view.runningOf(sessionId),
      clock: _clock,
    );
    return _ownedAggregator;
  }

  /// 建立多源订阅并触发首次刷新。
  void start() {
    _bindSubscriptions();
    unawaited(refreshAll());
  }

  /// 同步外部组件更新的参数配置。
  void updateConfig({
    required MissionBoardAggregator? aggregator,
    required MissionBoardSnapshot? initialSnapshot,
    required WorkQuery? workQuery,
    required WorkPageSnapshot? initialWorkSnapshot,
    required AutomationRuleStore? automationRuleStore,
    required List<RoutineRow>? overrideRoutines,
    required DateTime Function()? clock,
  }) {
    final bool aggregatorChanged = aggregator != _aggregator;
    final bool snapshotChanged = initialSnapshot != _initialSnapshot;
    final bool workQueryChanged = workQuery != _workQuery;
    final bool workSnapshotChanged =
        initialWorkSnapshot != _initialWorkSnapshot;
    final bool routinesChanged = overrideRoutines != _overrideRoutines;
    final bool ruleStoreChanged = automationRuleStore != _automationRuleStore;

    _aggregator = aggregator;
    _initialSnapshot = initialSnapshot;
    _workQuery = workQuery;
    _initialWorkSnapshot = initialWorkSnapshot;
    _automationRuleStore = automationRuleStore;
    _overrideRoutines = overrideRoutines;
    _clock = clock;

    if (snapshotChanged && initialSnapshot != null) {
      _snapshot = initialSnapshot;
      _loading = false;
    }
    if (workSnapshotChanged && initialWorkSnapshot != null) {
      _snapshot = _snapshot.withWork(initialWorkSnapshot);
      _loading = false;
    }
    if (routinesChanged && overrideRoutines != null) {
      _routines = overrideRoutines;
    }
    if (ruleStoreChanged && automationRuleStore != null) {
      _automationRules = _enabledRulesFrom(automationRuleStore);
    }
    if (aggregatorChanged || workQueryChanged || workSnapshotChanged) {
      _swipeTimer?.cancel();
      _swipes.clear();
      unawaited(refreshAll());
    }
  }

  void toggleMutedExpanded() {
    if (_disposed) return;
    _mutedExpanded = !_mutedExpanded;
    notifyListeners();
  }

  void _bindSubscriptions() {
    _eventSub = PartnerDomainEventBus.shared.stream.listen((
      PartnerDomainEvent event,
    ) {
      if (isCockpitRefreshEvent(event)) {
        unawaited(refreshAll());
      }
    });
    _askSub = HostAskCoordination.instance.entries.listen(
      (_) => unawaited(refreshAll()),
    );

    final PartnerDataLayer? layer =
        AppRuntimeContainer.instance.partnerDataLayer;
    if (layer != null && _initialSnapshot == null) {
      final PartnerDatabase db = layer.partnerDatabase;
      _assignmentsSub = db
          .tableUpdates(TableUpdateQuery.onTable(db.workerAssignments))
          .listen((_) => unawaited(refreshAll()));
      _mirrorsSub = db
          .tableUpdates(TableUpdateQuery.onTable(db.hostSessionMirror))
          .listen((_) => unawaited(refreshAll()));
      _reportsSub = db
          .tableUpdates(TableUpdateQuery.onTable(db.hostSessionReports))
          .listen((_) => unawaited(refreshAll()));
      _routinesSub = db
          .tableUpdates(TableUpdateQuery.onTable(db.routines))
          .listen((_) => unawaited(refreshAll()));
      _workRootsSub = db
          .tableUpdates(TableUpdateQuery.onTable(db.workRoots))
          .listen((_) => unawaited(refreshAll()));
      _workBindingsSub = db
          .tableUpdates(TableUpdateQuery.onTable(db.assignmentWorkBindings))
          .listen((_) => unawaited(refreshAll()));
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _swipeTimer?.cancel();
    _swipes.clear();
    unawaited(_eventSub?.cancel());
    unawaited(_askSub?.cancel());
    unawaited(_assignmentsSub?.cancel());
    unawaited(_mirrorsSub?.cancel());
    unawaited(_reportsSub?.cancel());
    unawaited(_routinesSub?.cancel());
    unawaited(_workRootsSub?.cancel());
    unawaited(_workBindingsSub?.cancel());
    super.dispose();
  }

  void _safeNotify() {
    if (!_disposed) {
      notifyListeners();
    }
  }

  Future<void> refreshAll() async {
    if (_disposed) return;
    if (_reloading) {
      _pendingReload = true;
      return;
    }
    _reloading = true;
    try {
      MissionBoardSnapshot nextSnapshot = _snapshot;
      final bool ownsAggregator = _aggregator == null;
      final MissionBoardAggregator? agg = effectiveAggregator;
      if (agg != null) {
        nextSnapshot = ownsAggregator
            ? await agg.loadSnapshotWithoutWork()
            : await agg.loadSnapshot();
      } else if (_initialSnapshot == null) {
        final List<HostAskEntry> asks = HostAskCoordination
            .instance
            .currentEntries
            .where((HostAskEntry e) => e.isPending)
            .toList(growable: false);
        nextSnapshot = MissionBoardSnapshot(needsYouAsks: asks);
      }

      WorkQuery? query = _workQuery;
      if (query == null && agg != null) {
        query = ownsAggregator ? agg.lastWorkQuery : _lastWorkQueryOf(agg);
      }
      if (query != null) {
        final WorkPageSnapshot nextWork = await query.snapshot(now: now);
        nextSnapshot = nextSnapshot.withWork(nextWork);
      }

      final List<RoutineRow> nextRoutines = await _loadRoutines();
      final List<AutomationRule> nextRules = await _loadAutomationRules();

      if (_disposed) return;
      _snapshot = nextSnapshot;
      _routines = nextRoutines;
      _automationRules = nextRules;
      _loading = false;
      _lastRefreshFailed = false;
      _safeNotify();
    } catch (_) {
      if (!_disposed) {
        _lastRefreshFailed = true;
        _loading = false;
        _safeNotify();
      }
    } finally {
      _reloading = false;
      if (_pendingReload && !_disposed) {
        _pendingReload = false;
        unawaited(refreshAll());
      }
    }
  }

  WorkQuery? _lastWorkQueryOf(MissionBoardAggregator aggregator) {
    try {
      return aggregator.lastWorkQuery;
    } catch (_) {
      return null;
    }
  }

  static List<AutomationRule> _enabledRulesFrom(AutomationRuleStore store) {
    return store
        .list()
        .where((AutomationRule rule) => rule.enabled)
        .toList(growable: false);
  }

  /// Changes ownership only through the authenticated work binding. The page
  /// supplies an explicit recipient and scope and never writes storage itself.
  Future<Mutation> bindWorkOwner(
    WorkKey key, {
    required String actionId,
    required String leadId,
    required int expectedOwnerGeneration,
    required int acceptedRev,
    required int expectedRecordVersion,
    Iterable<String> itemRefs = const <String>[],
  }) async {
    final aggregator = effectiveAggregator;
    if (aggregator == null) {
      return const Mutation(MutationStatus.denied, 0, reason: 'revoked');
    }
    try {
      return await aggregator.bindWorkOwner(
        key,
        actionId: actionId,
        leadId: leadId,
        expectedOwnerGeneration: expectedOwnerGeneration,
        acceptedRev: acceptedRev,
        expectedRecordVersion: expectedRecordVersion,
        itemRefs: itemRefs,
      );
    } on Object {
      return const Mutation(MutationStatus.denied, 0, reason: 'binding-failed');
    }
  }

  // ---------------------------------------------------------------------------
  // 业务动作（统一走聚合器，操作后零延迟刷新）
  // ---------------------------------------------------------------------------

  Future<void> approveMission(RootMissionItem item) async {
    if (_disposed || _busyMissionIds.contains(item.id)) return;
    _busyMissionIds.add(item.id);
    _safeNotify();
    try {
      final MissionBoardAggregator? agg = effectiveAggregator;
      if (agg != null) {
        final MissionActionResult res = await agg.approveMission(item);
        if (_disposed) return;
        if (res.ok) {
          onShowToast(
            res.linkedTaskUpdated ? '已确认完成，关联待办已自动勾销' : '已确认完成',
            ToastType.success,
          );
          await refreshAll();
        } else {
          onShowToast(res.message ?? '确认完成未成功，请稍后再试', ToastType.warning);
        }
      } else {
        _snapshot = removeCockpitPendingReviewLocal(_snapshot, item.id);
        _safeNotify();
        if (_disposed) return;
        final bool hasLinked =
            item.linkedTaskId != null && item.linkedTaskId!.trim().isNotEmpty;
        onShowToast(hasLinked ? '已确认完成，关联待办已自动勾销' : '已确认完成', ToastType.success);
      }
    } catch (_) {
      if (!_disposed) onShowToast('确认完成未成功，请稍后再试', ToastType.warning);
    } finally {
      if (!_disposed) {
        _busyMissionIds.remove(item.id);
        _safeNotify();
      }
    }
  }

  Future<bool> sendFastTrackInstruction(
    RootMissionItem item,
    String instruction,
  ) async {
    if (_disposed || _busyMissionIds.contains(item.id)) return false;
    _busyMissionIds.add(item.id);
    _safeNotify();
    try {
      final MissionBoardAggregator? agg = effectiveAggregator;
      if (agg != null) {
        final MissionActionResult res = await agg.sendFastTrackInstruction(
          item,
          instruction,
        );
        if (_disposed) return false;
        if (res.ok) {
          onShowToast('指令已提交，等待对方处理', ToastType.success);
          await refreshAll();
          return true;
        }
        onShowToast(res.message ?? '指令发送未成功，请稍后再试', ToastType.warning);
        return false;
      }
      onShowToast('没有可用的发送方式，原指令未发送', ToastType.warning);
      return false;
    } catch (_) {
      if (!_disposed) onShowToast('未确认指令送达，请核对原消息', ToastType.warning);
      return false;
    } finally {
      if (!_disposed) {
        _busyMissionIds.remove(item.id);
        _safeNotify();
      }
    }
  }

  Future<bool> reworkMission(RootMissionItem item, String feedback) =>
      sendFastTrackInstruction(item, feedback);

  Future<void> retryFailedMission(RootMissionItem item) async {
    if (_disposed || _busyMissionIds.contains(item.id)) return;
    _busyMissionIds.add(item.id);
    _safeNotify();
    try {
      final MissionBoardAggregator? agg = effectiveAggregator;
      if (agg != null) {
        final MissionActionResult res = await agg.retryFailedMission(item);
        if (_disposed) return;
        if (res.ok) {
          onShowToast('重试请求已提交，等待对方处理', ToastType.success);
          await refreshAll();
        } else {
          onShowToast(res.message ?? '重试未成功，请确认连接状态', ToastType.warning);
        }
      } else {
        onShowToast('没有可用的发送方式，未提交重试', ToastType.warning);
      }
    } catch (_) {
      if (!_disposed) onShowToast('未确认重试请求送达，请核对原消息', ToastType.warning);
    } finally {
      if (!_disposed) {
        _busyMissionIds.remove(item.id);
        _safeNotify();
      }
    }
  }

  Future<void> acknowledgeFailedMission(RootMissionItem item) async {
    if (_disposed || _busyMissionIds.contains(item.id)) return;
    _busyMissionIds.add(item.id);
    _safeNotify();
    try {
      final MissionBoardAggregator? agg = effectiveAggregator;
      if (agg != null) {
        final result = await agg.acknowledgeFailedMission(item);
        if (_disposed) return;
        if (!result.ok) {
          onShowToast(result.message ?? '未能忽略该报错，请重试', ToastType.warning);
          await refreshAll();
          return;
        }
        onShowToast('已收起该报错提醒', ToastType.info);
        await refreshAll();
      } else {
        _snapshot = removeCockpitPendingReviewLocal(_snapshot, item.id);
        _safeNotify();
        onShowToast('已收起该报错提醒', ToastType.info);
      }
    } catch (_) {
      if (!_disposed) onShowToast('未能忽略该报错，请重试', ToastType.warning);
    } finally {
      if (!_disposed) {
        _busyMissionIds.remove(item.id);
        _safeNotify();
      }
    }
  }

  Future<void> markMissionRead(RootMissionItem item) async {
    if (_disposed) return;
    final MissionBoardAggregator? agg = effectiveAggregator;
    if (agg != null) {
      await agg.markMissionRead(item);
      await refreshAll();
    } else {
      await MissionControlSyncCoordinator.shared.applyAck(
        MissionAck(
          rootSessionId: item.rootSessionId ?? item.id,
          uptoReportSeq: item.latestReportSeq,
          action: MissionAckAction.read,
          origin: MissionAckOrigin.cockpit,
          at: now,
          assignmentId: item.assignmentId,
          missionTitle: item.title,
        ),
      );
      _snapshot = markCockpitMissionsReadLocal(_snapshot, <String>{item.id});
      _safeNotify();
    }
  }

  Future<void> markAllRead(List<RootMissionItem> items) async {
    if (_disposed || items.isEmpty) return;
    final MissionBoardAggregator? agg = effectiveAggregator;
    if (agg != null) {
      await agg.markAllRead(items);
      await refreshAll();
    } else {
      for (final RootMissionItem item in items) {
        await MissionControlSyncCoordinator.shared.applyAck(
          MissionAck(
            rootSessionId: item.rootSessionId ?? item.id,
            uptoReportSeq: item.latestReportSeq,
            action: MissionAckAction.read,
            origin: MissionAckOrigin.cockpit,
            at: now,
            assignmentId: item.assignmentId,
            missionTitle: item.title,
          ),
        );
      }
      _snapshot = markCockpitMissionsReadLocal(_snapshot, <String>{
        for (final RootMissionItem i in items) i.id,
      });
      _safeNotify();
    }
    if (!_disposed) onShowToast('已全部标为已读', ToastType.info);
  }

  Future<void> respondApprovalDefault(
    HostAskEntry entry,
    String decisionWire,
  ) async {
    final HostAskBridge? bridge = globalHostAskBridge;
    if (bridge == null) {
      throw StateError('电脑端未连接');
    }
    final ApprovalDecision decision = switch (decisionWire) {
      'allowed-once' => ApprovalDecision.allowOnce,
      'allowed-session' => ApprovalDecision.allowSession,
      'rejected' => ApprovalDecision.reject,
      _ => ApprovalDecision.reject,
    };
    final String label = switch (decisionWire) {
      'allowed-once' => '允许一次',
      'allowed-session' => '本会话允许',
      _ => '拒绝',
    };
    final HostAskSubmitResult result = await bridge.submit(
      entry.request.eventId,
      expectedEntry: entry,
      decision: decision,
      answeredLabel: label,
    );
    if (await _handleHostAskSubmit(result)) return;
    await _emitInlineAskMissionAck(
      entry: entry,
      summary: '我在看板上对「${entry.request.summary}」选择了「$label」',
    );
    await refreshAll();
  }

  Future<void> respondQuestionDefault(
    HostAskEntry entry,
    Map<String, List<String>> answers,
  ) async {
    final HostAskBridge? bridge = globalHostAskBridge;
    if (bridge == null) {
      throw StateError('电脑端未连接');
    }
    final String label = answers.values.expand((List<String> v) => v).join('、');
    final HostAskSubmitResult result = await bridge.submit(
      entry.request.eventId,
      expectedEntry: entry,
      answers: <HostAskAnswer>[
        for (final MapEntry<String, List<String>> e in answers.entries)
          HostAskAnswer(questionId: e.key, selected: e.value),
      ],
      answeredLabel: label.isEmpty ? null : label,
    );
    if (await _handleHostAskSubmit(result)) return;
    await _emitInlineAskMissionAck(
      entry: entry,
      summary: label.isEmpty
          ? '我在看板上回复了「${entry.request.summary}」'
          : '我在看板上回复了「${entry.request.summary}」：$label',
    );
    await refreshAll();
  }

  Future<bool> _handleHostAskSubmit(HostAskSubmitResult result) async {
    if (result == HostAskSubmitResult.ignored) {
      throw StateError('already_handled');
    }
    if (result != HostAskSubmitResult.submitted) return false;
    if (!_disposed) onShowToast('已提交，等待电脑确认', ToastType.info);
    await refreshAll();
    return true;
  }

  Future<void> _emitInlineAskMissionAck({
    required HostAskEntry entry,
    required String summary,
  }) async {
    final String rootSessionId = entry.request.sessionId.trim();
    if (rootSessionId.isEmpty) return;
    final int currentWm = MissionControlSyncCoordinator.shared.watermarkOf(
      rootSessionId,
    );
    final int targetSeq = currentWm >= 0 ? currentWm : 0;
    await MissionControlSyncCoordinator.shared.applyAck(
      MissionAck(
        rootSessionId: rootSessionId,
        uptoReportSeq: targetSeq,
        action: MissionAckAction.approve,
        origin: MissionAckOrigin.cockpit,
        at: now,
        receiptSummary: summary,
        extraMeta: <String, Object?>{
          'askEventId': entry.request.eventId,
          'askKind': entry.request.kind.name,
        },
      ),
    );
  }

  /// [silentToast] 为真时不弹顶部信息条：左滑移出已由带「撤销」的底部提示承担，
  /// 不再叠一条同义说明。
  Future<bool> setMutedOnBoard(
    RootMissionItem item,
    bool muted, {
    bool silentToast = false,
  }) async {
    if (_disposed || _busyMissionIds.contains(item.id)) return false;
    _busyMissionIds.add(item.id);
    _safeNotify();
    try {
      final MissionBoardAggregator? agg = effectiveAggregator;
      if (agg != null) {
        if (!await agg.setMutedOnBoard(item, muted)) {
          if (!_disposed) onShowToast('更新看板未成功，请重试', ToastType.warning);
          return false;
        }
        await refreshAll();
      } else {
        _snapshot = toggleCockpitMutedLocal(_snapshot, item, muted);
        _safeNotify();
      }
      if (_disposed || silentToast) return !_disposed;
      onShowToast(muted ? '已不在看板显示，需要你处理时仍会提醒' : '已恢复在看板显示', ToastType.info);
      return true;
    } catch (_) {
      if (!_disposed) onShowToast('更新看板未成功，请重试', ToastType.warning);
      return false;
    } finally {
      if (!_disposed) {
        _busyMissionIds.remove(item.id);
        _safeNotify();
      }
    }
  }
}
