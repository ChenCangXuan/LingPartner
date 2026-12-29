/// 四分区统一待处理中心（契约 `02` §2.5.9、`08` §8.19、`09` 审批三层独立红线）。
///
/// 同屏分区展示用户当前需要处理的四类事项：
/// 1. 执行审批（高风险工具调用放行，走独立提交器 `sendHostAskAnswer`）；
/// 2. 澄清提问（电脑端发来的问题作答，走独立提交器 `sendHostAskAnswer`）；
/// 3. 业务变更确认（写链待确认提案，走独立提交器 `PartnerWriteFlow`）；
/// 4. 待验收成果（双端已完成重任务验收，走独立提交器 `MissionBoardAggregator`）。
///
/// 纪律：
/// - 严守契约 `09` 审批三层物理隔离红线，执行审批、澄清提问与写链业务提案三套底层
///   提交器完全独立，互不复用权限或提交路径；
/// - 每张卡片均配备紧凑清爽且具 48dp 热区的「问伙伴」入口，传入纯引用锚点；
/// - 用户在本页直接完成放行/回复/确认/取消/验收/打回时，同步写入零 Token 知情回执。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../app/runtime/app_runtime_container.dart';
import '../app/worker_detail_page.dart';
import '../business/record_domain_executor.dart';
import '../business/task_domain_executor.dart';
import '../core/events/partner_domain_event_bus.dart';
import '../core/extensions/context_extension.dart';
import '../core/partner/companion_profile.dart';
import '../core/partner/persona_keys.dart';
import '../core/theme/app_spacing.dart';
import '../data/db/databases.dart';
import '../data/partner_data_layer.dart';
import '../features/remote_workbench/remote_workbench_page.dart';
import '../features/task/presentation/cockpit/cockpit_status_and_fast_track.dart'
    show CockpitOpenFilePreviewCallback;
import '../worker/mission_board/remote_workbench_ack_bridge.dart';
import '../remote/host_ask_bridge.dart' show HostAskEntry, HostAskKind;
import '../remote/host_ask_lifecycle.dart' show HostAskCoordination;
import '../router/conversation_runner.dart' show PartnerConversationRunner;
import '../router/session_registry.dart' show PartnerSessionIds;
import '../widgets/common/app_empty_state.dart';
import '../widgets/common/app_toast.dart';
import '../widgets/common/app_top_bar.dart';
import '../widgets/common/primary_page_scaffold.dart';
import '../worker/mission_board_aggregator.dart';
import '../writechain/engine_ledger.dart';
import '../writechain/proposal_store.dart';
import '../writechain/write_chain.dart';
import 'partner/host_ask_card.dart'
    show
        HostAskDecision,
        HostAskUiSubmitOutcome,
        HostAskUiSubmitResult,
        submitHostAskAnswer;
import 'partner/host_ask_inbox_models.dart';
import 'partner/host_ask_inbox_items.dart';
import 'partner/host_ask_inbox_proposal_item.dart';
import 'partner/host_ask_inbox_review_item.dart';
import 'partner/host_ask_inbox_widgets.dart';
import 'partner/partner_context_anchor.dart';
import 'partner_write_flow.dart';

export 'partner/host_ask_inbox_models.dart'
    show
        hostAskCardModelOf,
        hostAskContextAnchorOf,
        pendingHostAsks,
        proposalContextAnchorOf,
        visibleHostAsks;

/// 四分区统一待处理中心页面。
class HostAskInboxPage extends StatefulWidget {
  const HostAskInboxPage({
    super.key,
    this.previewEntries = const <HostAskEntry>[],
    this.previewProposals = const <ConfirmCardState>[],
    this.previewPendingReviews = const <RootMissionItem>[],
    this.aggregator,
    this.onOpenPartnerWithContext,
    this.onOpenFilePreview,
    this.onSubmitExecutionApproval,
    this.onSubmitClarificationAnswer,
    this.onConfirmProposal,
    this.onCancelProposal,
  });

  /// 预览/测试注入的电脑端审批与提问条目。
  final List<HostAskEntry> previewEntries;

  /// 预览/测试注入的待确认写链业务提案。
  final List<ConfirmCardState> previewProposals;

  /// 预览/测试注入的新交付根事项。
  final List<RootMissionItem> previewPendingReviews;

  /// 可选注入的根事项聚合器（生产缺省时按运行态数据层构建）。
  final MissionBoardAggregator? aggregator;

  /// 可选覆盖「问伙伴」跳转（生产缺省走 `AppRuntimeContainer.instance.openPartnerWithContext`）。
  final void Function(PartnerContextAnchor anchor)? onOpenPartnerWithContext;

  /// 可选覆盖交付物应用内文件直览入口（默认直连 12 格式预览引擎）。
  final CockpitOpenFilePreviewCallback? onOpenFilePreview;

  /// 独立测试钩子：执行审批提交器。
  final Future<void> Function(HostAskEntry entry, HostAskDecision decision)?
  onSubmitExecutionApproval;

  /// 独立测试钩子：澄清提问提交器。
  final Future<void> Function(HostAskEntry entry, HostAskDecision decision)?
  onSubmitClarificationAnswer;

  /// 独立测试钩子：写链业务提案确认提交器。
  final Future<ConfirmCardState?> Function(ConfirmCardState card)?
  onConfirmProposal;

  /// 独立测试钩子：写链业务提案取消提交器。
  final Future<ConfirmCardState?> Function(ConfirmCardState card)?
  onCancelProposal;

  @override
  State<HostAskInboxPage> createState() => _HostAskInboxPageState();
}

class _HostAskInboxPageState extends State<HostAskInboxPage> {
  final Set<String> _expandedAsks = <String>{};
  final Set<String> _submittingAsks = <String>{};
  final Set<String> _settledAskIds = <String>{};
  final Map<String, HostAskEntry> _askOverrides = <String, HostAskEntry>{};
  final Set<String> _submittingProposals = <String>{};
  final Set<String> _submittingReviews = <String>{};
  final Set<String> _reworkOpenIds = <String>{};
  final Map<String, TextEditingController> _reworkControllers =
      <String, TextEditingController>{};

  StreamSubscription<List<HostAskEntry>>? _askSub;
  StreamSubscription<PartnerDomainEvent>? _eventSub;

  List<HostAskEntry> _entries = const <HostAskEntry>[];
  List<ConfirmCardState> _proposals = const <ConfirmCardState>[];
  List<RootMissionItem> _pendingReviews = const <RootMissionItem>[];

  MissionBoardAggregator? _ownedAggregator;
  PartnerWriteFlow? _writeFlow;
  String? _workspaceRoot;

  MissionBoardAggregator? get _effectiveAggregator {
    if (widget.aggregator != null) return widget.aggregator;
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
    );
    return _ownedAggregator;
  }

  List<HostAskEntry> _mergeAsks(List<HostAskEntry> live) {
    if (widget.previewEntries.isEmpty) return live;
    return <HostAskEntry>[...live, ...widget.previewEntries];
  }

  List<HostAskEntry> _displayEntries() {
    final Map<String, HostAskEntry> byId = <String, HostAskEntry>{};
    for (final HostAskEntry entry in _entries) {
      final String eventId = entry.request.eventId;
      if (eventId.isEmpty) continue;
      byId[eventId] = _askOverrides[eventId] ?? entry;
    }
    for (final MapEntry<String, HostAskEntry> override
        in _askOverrides.entries) {
      byId.putIfAbsent(override.key, () => override.value);
    }
    return byId.values.toList(growable: false);
  }

  @override
  void initState() {
    super.initState();
    _entries = _mergeAsks(HostAskCoordination.instance.currentEntries);
    _proposals = List<ConfirmCardState>.of(widget.previewProposals);
    _pendingReviews = List<RootMissionItem>.of(widget.previewPendingReviews);

    _askSub = HostAskCoordination.instance.entries.listen((
      List<HostAskEntry> next,
    ) {
      if (!mounted) return;
      final List<HostAskEntry> merged = _mergeAsks(next);
      final Map<String, HostAskEntry> liveById = <String, HostAskEntry>{
        for (final HostAskEntry entry in merged) entry.request.eventId: entry,
      };
      setState(() {
        _entries = merged;
        _askOverrides.removeWhere((String eventId, HostAskEntry override) {
          final HostAskEntry? live = liveById[eventId];
          return live != null && live.status == override.status;
        });
      });
    });

    _eventSub = PartnerDomainEventBus.shared.stream.listen((
      PartnerDomainEvent event,
    ) {
      if (!mounted) return;
      if (event is WorklineUpdatedEvent ||
          event is LinkedTaskApprovedEvent ||
          event is PartnerConversationUpdatedEvent) {
        unawaited(_reloadDynamicSections());
      }
    });

    unawaited(_reloadDynamicSections());
  }

  @override
  void dispose() {
    unawaited(_askSub?.cancel());
    unawaited(_eventSub?.cancel());
    for (final TextEditingController c in _reworkControllers.values) {
      c.dispose();
    }
    _reworkControllers.clear();
    super.dispose();
  }

  TextEditingController _reworkControllerFor(String missionId) =>
      _reworkControllers.putIfAbsent(missionId, TextEditingController.new);

  Future<void> _reloadDynamicSections() async {
    await Future.wait<void>(<Future<void>>[
      _loadPendingProposals(),
      _loadPendingReviews(),
    ]);
  }

  Future<PartnerWriteFlow?> _ensureWriteFlow() async {
    if (_writeFlow != null) return _writeFlow;
    final PartnerDataLayer? layer =
        AppRuntimeContainer.instance.partnerDataLayer;
    if (layer == null) return null;
    final ProposalStore store = ProposalStore(db: layer.partnerDatabase);
    final WriteChain chain = WriteChain(
      store: store,
      stepSpecReader: PlanStepSpecReader(store),
      engineLedger: EngineActionLedger(db: layer.partnerDatabase),
    );
    try {
      _workspaceRoot = p.join(
        (await getApplicationDocumentsDirectory()).path,
        'workspace',
      );
    } catch (_) {
      _workspaceRoot = null;
    }
    final String personaKey =
        CompanionProfileStore.resolveActiveKey(layer.personaKeys) ??
        layer.personaKeys.first;
    _writeFlow = PartnerWriteFlow(
      store: store,
      chain: chain,
      domains: <String, DomainExecutor>{
        TaskDomainExecutor.domainKey: TaskDomainExecutor(
          database: layer.taskDatabase,
        ),
        RecordDomainExecutor.domainKey: RecordDomainExecutor(
          database: layer.recordsDatabase,
        ),
      },
      personaKey: personaKey,
      sessionId: PartnerSessionIds.mainConversationFor(personaKey),
    );
    return _writeFlow;
  }

  Future<void> _loadPendingProposals() async {
    final PartnerDataLayer? layer =
        AppRuntimeContainer.instance.partnerDataLayer;
    if (layer == null) {
      if (!mounted) return;
      setState(
        () => _proposals = List<ConfirmCardState>.of(widget.previewProposals),
      );
      return;
    }
    try {
      final PartnerDatabase db = layer.partnerDatabase;
      final List<PlanRow> rows =
          await (db.select(db.plans)..where(
                (t) => t.status.isIn(<String>['proposed', 'partial', 'failed']),
              ))
              .get();
      rows.sort((PlanRow a, PlanRow b) => b.createdAt.compareTo(a.createdAt));

      final PartnerWriteFlow? flow = await _ensureWriteFlow();
      final List<ConfirmCardState> loaded = <ConfirmCardState>[];
      if (flow != null) {
        for (final PlanRow row in rows) {
          final ConfirmCardState? card = await flow.loadCard(row.id);
          if (card != null &&
              (card.phase == ConfirmCardPhase.pending ||
                  card.phase == ConfirmCardPhase.failed)) {
            loaded.add(card);
          }
        }
      }
      if (!mounted) return;
      final Set<String> seenIds = loaded
          .map((ConfirmCardState c) => c.planId)
          .toSet();
      for (final ConfirmCardState preview in widget.previewProposals) {
        if (!seenIds.contains(preview.planId)) {
          loaded.add(preview);
        }
      }
      setState(() => _proposals = loaded);
    } catch (_) {
      if (!mounted) return;
      setState(
        () => _proposals = List<ConfirmCardState>.of(widget.previewProposals),
      );
    }
  }

  Future<void> _loadPendingReviews() async {
    final MissionBoardAggregator? agg = _effectiveAggregator;
    if (agg == null) {
      if (!mounted) return;
      setState(
        () => _pendingReviews = List<RootMissionItem>.of(
          widget.previewPendingReviews,
        ),
      );
      return;
    }
    try {
      final MissionBoardSnapshot snap = await agg.loadSnapshot();
      if (!mounted) return;
      final List<RootMissionItem> merged = List<RootMissionItem>.of(
        snap.pendingReviewMissions,
      );
      final Set<String> seenIds = merged
          .map((RootMissionItem item) => item.id)
          .toSet();
      for (final RootMissionItem preview in widget.previewPendingReviews) {
        if (!seenIds.contains(preview.id)) {
          merged.add(preview);
        }
      }
      setState(() => _pendingReviews = merged);
    } catch (_) {
      if (!mounted) return;
      setState(
        () => _pendingReviews = List<RootMissionItem>.of(
          widget.previewPendingReviews,
        ),
      );
    }
  }

  void _openPartnerWithAnchor(PartnerContextAnchor anchor) {
    final void Function(PartnerContextAnchor)? override =
        widget.onOpenPartnerWithContext;
    if (override != null) {
      override(anchor);
      return;
    }
    AppRuntimeContainer.instance.openPartnerWithContext(anchor);
  }

  Future<void> _recordReceipt({
    required String summary,
    required PartnerContextAnchor anchor,
    required Map<String, Object?> extraMeta,
  }) async {
    final PartnerDataLayer? layer =
        AppRuntimeContainer.instance.partnerDataLayer;
    if (layer == null) return;
    final String personaKey =
        CompanionProfileStore.resolveActiveKey(layer.personaKeys) ??
        (layer.personaKeys.isNotEmpty
            ? layer.personaKeys.first
            : PartnerPersonaKeys.dafeiyu);
    await PartnerConversationRunner.recordUiActionReceiptToHistory(
      db: layer.partnerDatabase,
      personaKey: personaKey,
      summary: summary,
      contextAnchor: anchor,
      extraMeta: extraMeta,
    );
  }

  Future<void> _openRemoteContext(String sessionId) async {
    if (sessionId.isEmpty) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext context) => RemoteWorkbenchPage(
          initialSessionId: sessionId,
          onMissionUserAction: buildRemoteWorkbenchMissionAckHandler(),
        ),
      ),
    );
  }

  Future<void> _openMissionDetail(RootMissionItem item) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext context) => WorkerDetailPage(
          assignmentId: item.assignmentId ?? item.rootSessionId ?? item.id,
          initialMission: item,
        ),
      ),
    );
    if (mounted) {
      unawaited(_loadPendingReviews());
    }
  }

  // ---------------------------------------------------------------------------
  // 独立提交器 1：执行审批（ApprovalLayer.executionApproval）
  // ---------------------------------------------------------------------------

  Future<HostAskUiSubmitResult?> _submitAskEntry(
    HostAskEntry entry,
    HostAskDecision decision, {
    required bool isApproval,
  }) async {
    final String eventId = entry.request.eventId;
    if (_submittingAsks.contains(eventId) || _settledAskIds.contains(eventId)) {
      return null;
    }
    setState(() => _submittingAsks.add(eventId));
    HostAskUiSubmitResult result;
    try {
      final Future<void> Function(HostAskEntry, HostAskDecision)? hook =
          isApproval
          ? widget.onSubmitExecutionApproval
          : widget.onSubmitClarificationAnswer;
      if (hook != null) {
        await hook(entry, decision);
        result = const HostAskUiSubmitResult(
          HostAskUiSubmitOutcome.answered,
          requestResolved: true,
        );
      } else {
        result = await submitHostAskAnswer(
          context: context,
          eventId: eventId,
          expectedEntry: entry,
          decision: decision,
        );
      }
    } on Object {
      if (mounted) {
        AppToast.show(
          context,
          message: '没有收到电脑确认，请先核对原请求。',
          type: ToastType.warning,
        );
      }
      result = const HostAskUiSubmitResult(HostAskUiSubmitOutcome.failed);
    } finally {
      if (mounted) {
        setState(() => _submittingAsks.remove(eventId));
      }
    }
    if (!mounted) return null;
    if (result.outcome == HostAskUiSubmitOutcome.answered ||
        (result.outcome == HostAskUiSubmitOutcome.ignored &&
            result.requestResolved)) {
      setState(() {
        _settledAskIds.add(eventId);
        _askOverrides.remove(eventId);
        _expandedAsks.remove(eventId);
      });
    } else if (result.outcome == HostAskUiSubmitOutcome.submitted) {
      setState(() {
        _expandedAsks.remove(eventId);
        final HostAskEntry? current = result.currentEntry;
        if (current != null) _askOverrides[eventId] = current;
      });
    }
    return result;
  }

  Future<void> _submitExecutionApproval(
    HostAskEntry entry,
    HostAskDecision decision,
  ) async {
    final HostAskUiSubmitResult? result = await _submitAskEntry(
      entry,
      decision,
      isApproval: true,
    );
    if (result == null || !result.accepted || !mounted) return;
    final String actionText = switch (decision.decisionWire) {
      'allow-once' => '允许本次执行',
      'allow-session' => '本会话允许执行',
      'reject' => '拒绝执行',
      _ => '已处置执行审批',
    };
    await _recordReceipt(
      summary: '我在待处理中心对「${entry.request.summary}」选择了：$actionText',
      anchor: hostAskContextAnchorOf(entry),
      extraMeta: <String, Object?>{
        'inboxLayer': 'execution_approval',
        'eventId': entry.request.eventId,
        'decision': decision.decisionWire,
      },
    );
  }

  // ---------------------------------------------------------------------------
  // 独立提交器 2：澄清提问（ApprovalLayer.clarification）
  // ---------------------------------------------------------------------------

  Future<void> _submitClarificationAnswer(
    HostAskEntry entry,
    HostAskDecision decision,
  ) async {
    final HostAskUiSubmitResult? result = await _submitAskEntry(
      entry,
      decision,
      isApproval: false,
    );
    if (result == null || !result.accepted || !mounted) return;
    final String replyBrief = decision.answers.values
        .expand((List<String> v) => v)
        .where((String s) => s.trim().isNotEmpty)
        .join('、');
    await _recordReceipt(
      summary: replyBrief.isEmpty
          ? '我在待处理中心回复了「${entry.request.summary}」'
          : '我在待处理中心回复了「${entry.request.summary}」：$replyBrief',
      anchor: hostAskContextAnchorOf(entry),
      extraMeta: <String, Object?>{
        'inboxLayer': 'clarification',
        'eventId': entry.request.eventId,
      },
    );
  }

  // ---------------------------------------------------------------------------
  // 独立提交器 3：写链业务变更提案（ApprovalLayer.businessProposal）
  // ---------------------------------------------------------------------------

  void _replaceProposal(String planId, ConfirmCardState next) {
    if (!mounted) return;
    setState(() {
      final List<ConfirmCardState> updated = List<ConfirmCardState>.of(
        _proposals,
      );
      final int index = updated.indexWhere(
        (ConfirmCardState c) => c.planId == planId,
      );
      if (index >= 0) {
        updated[index] = next;
      } else if (next.phase != ConfirmCardPhase.committed &&
          next.phase != ConfirmCardPhase.cancelled) {
        updated.add(next);
      }
      _proposals = updated;
    });
  }

  String _proposalFailureMessage(ConfirmCardState next) {
    final int committed = next.receipt?.committedSteps ?? 0;
    return committed > 0 ? '这次变更没有全部完成，结果已留在卡片里。' : '这次变更没有完成，结果已留在卡片里。';
  }

  Future<void> _submitProposalConfirm(ConfirmCardState card) async {
    final String planId = card.planId;
    if (_submittingProposals.contains(planId)) return;
    setState(() {
      _submittingProposals.add(planId);
      _proposals = _proposals
          .map(
            (ConfirmCardState c) => c.planId == planId
                ? c.copyWith(phase: ConfirmCardPhase.confirming)
                : c,
          )
          .toList();
    });
    ConfirmCardState? next;
    try {
      if (widget.onConfirmProposal != null) {
        next = await widget.onConfirmProposal!(card);
      } else {
        final PartnerWriteFlow? flow = await _ensureWriteFlow();
        if (flow != null) {
          next = await flow.confirm(planId, jailRoot: _workspaceRoot);
        }
      }
    } on Object {
      next = null;
    } finally {
      if (mounted) {
        setState(() => _submittingProposals.remove(planId));
      }
    }
    if (!mounted) return;
    if (next == null) {
      _replaceProposal(planId, card);
      AppToast.show(
        context,
        message: '没有收到执行回执，已重新核对这条提案。',
        type: ToastType.warning,
      );
      await _loadPendingProposals();
      return;
    }
    if (next.phase == ConfirmCardPhase.committed) {
      setState(() {
        _proposals = _proposals
            .where((ConfirmCardState c) => c.planId != planId)
            .toList();
      });
      await _recordReceipt(
        summary: '我在待处理中心确认执行了业务变更「${card.summary.title}」',
        anchor: proposalContextAnchorOf(card),
        extraMeta: <String, Object?>{
          'inboxLayer': 'business_proposal',
          'planId': planId,
          'action': 'confirm',
        },
      );
      if (mounted) {
        AppToast.show(context, message: '已确认并应用变更', type: ToastType.success);
      }
      return;
    }
    _replaceProposal(planId, next);
    if (next.phase == ConfirmCardPhase.failed) {
      AppToast.show(
        context,
        message: _proposalFailureMessage(next),
        type: ToastType.warning,
      );
    } else if (next.phase == ConfirmCardPhase.cancelled) {
      AppToast.show(context, message: '这项变更已取消，没有执行。', type: ToastType.info);
    } else if (next.phase == ConfirmCardPhase.pending) {
      AppToast.show(
        context,
        message: '这次变更还没有完成，可以再试一次。',
        type: ToastType.warning,
      );
    }
  }

  Future<void> _submitProposalCancel(ConfirmCardState card) async {
    final String planId = card.planId;
    if (_submittingProposals.contains(planId)) return;
    setState(() => _submittingProposals.add(planId));
    ConfirmCardState? next;
    try {
      if (widget.onCancelProposal != null) {
        next = await widget.onCancelProposal!(card);
      } else {
        final PartnerWriteFlow? flow = await _ensureWriteFlow();
        if (flow != null) {
          next = await flow.cancel(planId);
        }
      }
    } on Object {
      next = null;
    } finally {
      if (mounted) {
        setState(() => _submittingProposals.remove(planId));
      }
    }
    if (!mounted) return;
    if (next == null) {
      _replaceProposal(planId, card);
      AppToast.show(
        context,
        message: '没有收到取消结果，已重新核对这条提案。',
        type: ToastType.warning,
      );
      await _loadPendingProposals();
      return;
    }
    if (next.phase == ConfirmCardPhase.cancelled) {
      setState(() {
        _proposals = _proposals
            .where((ConfirmCardState c) => c.planId != planId)
            .toList();
      });
      await _recordReceipt(
        summary: '我在待处理中心取消了业务变更「${card.summary.title}」',
        anchor: proposalContextAnchorOf(card),
        extraMeta: <String, Object?>{
          'inboxLayer': 'business_proposal',
          'planId': planId,
          'action': 'cancel',
        },
      );
      if (mounted) {
        AppToast.show(context, message: '已取消该变更', type: ToastType.info);
      }
      return;
    }
    _replaceProposal(planId, next);
    if (next.phase == ConfirmCardPhase.committed) {
      AppToast.show(
        context,
        message: '这项变更已经执行完成，不能再取消。',
        type: ToastType.warning,
      );
    } else if (next.phase == ConfirmCardPhase.failed) {
      AppToast.show(
        context,
        message: _proposalFailureMessage(next),
        type: ToastType.warning,
      );
    } else if (next.phase == ConfirmCardPhase.pending) {
      AppToast.show(
        context,
        message: '这项变更还没有取消，可以再试一次。',
        type: ToastType.info,
      );
    }
  }

  // ---------------------------------------------------------------------------
  // 独立提交器 4：待验收成果（MissionBoardAggregator）
  // ---------------------------------------------------------------------------

  Future<void> _submitReviewApprove(RootMissionItem item) async {
    if (_submittingReviews.contains(item.id)) return;
    setState(() => _submittingReviews.add(item.id));
    try {
      final MissionBoardAggregator? agg = _effectiveAggregator;
      if (agg == null) {
        AppToast.show(
          context,
          message: '暂时读不到交付记录，请稍后再试',
          type: ToastType.warning,
        );
        return;
      }
      try {
        final MissionActionResult res = await agg.approveMission(item);
        if (!mounted) return;
        if (res.ok) {
          setState(() {
            _pendingReviews = _pendingReviews
                .where((RootMissionItem m) => m.id != item.id)
                .toList();
          });
          AppToast.show(
            context,
            message: res.linkedTaskUpdated ? '已确认完成并勾销对应待办' : '已确认完成',
            type: ToastType.success,
          );
        } else {
          AppToast.show(
            context,
            message: res.message ?? '暂时无法完成确认',
            type: ToastType.warning,
          );
        }
      } on Object {
        if (mounted) {
          AppToast.show(
            context,
            message: '暂时无法完成确认，请稍后再试',
            type: ToastType.warning,
          );
        }
      }
    } finally {
      if (mounted) {
        setState(() => _submittingReviews.remove(item.id));
      }
    }
  }

  Future<void> _submitReviewRework(RootMissionItem item) async {
    if (_submittingReviews.contains(item.id)) return;
    final String feedback = _reworkControllerFor(item.id).text.trim();
    if (feedback.isEmpty) {
      AppToast.show(context, message: '请先写下希望怎么修改', type: ToastType.warning);
      return;
    }
    setState(() => _submittingReviews.add(item.id));
    try {
      final MissionBoardAggregator? agg = _effectiveAggregator;
      if (agg == null) {
        AppToast.show(
          context,
          message: '暂时读不到交付记录，请稍后再试',
          type: ToastType.warning,
        );
        return;
      }
      try {
        final MissionActionResult res = await agg.reworkMission(item, feedback);
        if (!mounted) return;
        if (res.ok) {
          _reworkControllerFor(item.id).clear();
          setState(() {
            _reworkOpenIds.remove(item.id);
            _pendingReviews = _pendingReviews
                .where((RootMissionItem m) => m.id != item.id)
                .toList();
          });
          AppToast.show(context, message: '已退回继续修改', type: ToastType.success);
        } else {
          AppToast.show(
            context,
            message: res.message ?? '修改意见发送失败，请稍后再试',
            type: ToastType.warning,
          );
        }
      } on Object {
        if (mounted) {
          AppToast.show(
            context,
            message: '修改意见发送失败，请稍后再试',
            type: ToastType.warning,
          );
        }
      }
    } finally {
      if (mounted) {
        setState(() => _submittingReviews.remove(item.id));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final List<HostAskEntry> visibleAsks = visibleHostAsks(_displayEntries())
        .where((HostAskEntry e) => !_settledAskIds.contains(e.request.eventId))
        .toList();
    final List<HostAskEntry> approvals = visibleAsks
        .where((HostAskEntry e) => e.request.kind == HostAskKind.approval)
        .toList();
    final List<HostAskEntry> questions = visibleAsks
        .where((HostAskEntry e) => e.request.kind == HostAskKind.question)
        .toList();
    final List<ConfirmCardState> proposals = _proposals
        .where(
          (ConfirmCardState c) =>
              c.phase == ConfirmCardPhase.pending ||
              c.phase == ConfirmCardPhase.confirming ||
              c.phase == ConfirmCardPhase.failed,
        )
        .toList();
    final List<RootMissionItem> reviews = _pendingReviews;

    final int totalCount =
        approvals.length + questions.length + proposals.length + reviews.length;

    return PrimaryPageScaffold(
      title: '待处理',
      topBar: AppTopBar(
        title: '待处理',
        leading: AppTopBarButton.back(context),
        centerTitleWhenPossible: true,
      ),
      contentPadding: PageInset.pageMargin,
      body: totalCount == 0
          ? const AppEmptyState(
              showIcon: false,
              title: '现在没有等你确认的事',
              description: '需要拍板的审批、提问、业务变更和新交付成果都会集中在这里。',
            )
          : ListView(
              padding: const EdgeInsets.only(bottom: AppSpacing.xl),
              children: <Widget>[
                buildHostAskOverview(
                  context,
                  approvals: approvals.length,
                  questions: questions.length,
                  proposals: proposals.length,
                  reviews: reviews.length,
                ),
                if (approvals.isNotEmpty) ...<Widget>[
                  buildHostAskSectionHeader(
                    context,
                    title: '执行审批',
                    count: approvals.length,
                    accentTone: true,
                  ),
                  for (int i = 0; i < approvals.length; i++) ...<Widget>[
                    if (i > 0) _itemDivider(context),
                    HostAskApprovalItem(
                      entry: approvals[i],
                      busy: _submittingAsks.contains(
                        approvals[i].request.eventId,
                      ),
                      expanded: _expandedAsks.contains(
                        approvals[i].request.eventId,
                      ),
                      onToggleDetails: () => setState(() {
                        final String id = approvals[i].request.eventId;
                        if (_expandedAsks.contains(id)) {
                          _expandedAsks.remove(id);
                        } else {
                          _expandedAsks.add(id);
                        }
                      }),
                      onAskPartner: () => _openPartnerWithAnchor(
                        hostAskContextAnchorOf(approvals[i]),
                      ),
                      onOpenContext: () => unawaited(
                        _openRemoteContext(approvals[i].request.sessionId),
                      ),
                      onDecide: (HostAskDecision decision) => unawaited(
                        _submitExecutionApproval(approvals[i], decision),
                      ),
                    ),
                  ],
                ],
                if (questions.isNotEmpty) ...<Widget>[
                  if (approvals.isNotEmpty)
                    const SizedBox(height: AppSpacing.xl),
                  buildHostAskSectionHeader(
                    context,
                    title: '澄清提问',
                    count: questions.length,
                  ),
                  for (int i = 0; i < questions.length; i++) ...<Widget>[
                    if (i > 0) _itemDivider(context),
                    HostAskQuestionItem(
                      entry: questions[i],
                      busy: _submittingAsks.contains(
                        questions[i].request.eventId,
                      ),
                      onAskPartner: () => _openPartnerWithAnchor(
                        hostAskContextAnchorOf(questions[i]),
                      ),
                      onOpenContext: () => unawaited(
                        _openRemoteContext(questions[i].request.sessionId),
                      ),
                      onAnswer: (HostAskDecision decision) => unawaited(
                        _submitClarificationAnswer(questions[i], decision),
                      ),
                    ),
                  ],
                ],
                if (proposals.isNotEmpty) ...<Widget>[
                  if (approvals.isNotEmpty || questions.isNotEmpty)
                    const SizedBox(height: AppSpacing.xl),
                  buildHostAskSectionHeader(
                    context,
                    title: '业务变更确认',
                    count: proposals.length,
                  ),
                  for (int i = 0; i < proposals.length; i++) ...<Widget>[
                    if (i > 0) _itemDivider(context),
                    HostAskProposalItem(
                      key: ValueKey<String>(
                        'hostAskProposal.${proposals[i].planId}',
                      ),
                      card: proposals[i],
                      busy:
                          _submittingProposals.contains(proposals[i].planId) ||
                          proposals[i].phase == ConfirmCardPhase.confirming,
                      onAskPartner: () => _openPartnerWithAnchor(
                        proposalContextAnchorOf(proposals[i]),
                      ),
                      onConfirm: () =>
                          unawaited(_submitProposalConfirm(proposals[i])),
                      onCancel: () =>
                          unawaited(_submitProposalCancel(proposals[i])),
                    ),
                  ],
                ],
                if (reviews.isNotEmpty) ...<Widget>[
                  if (approvals.isNotEmpty ||
                      questions.isNotEmpty ||
                      proposals.isNotEmpty)
                    const SizedBox(height: AppSpacing.xl),
                  buildHostAskSectionHeader(
                    context,
                    title: '新交付成果',
                    count: reviews.length,
                    accentTone: true,
                  ),
                  for (int i = 0; i < reviews.length; i++) ...<Widget>[
                    if (i > 0) _itemDivider(context),
                    HostAskReviewItem(
                      item: reviews[i],
                      busy: _submittingReviews.contains(reviews[i].id),
                      reworkOpen: _reworkOpenIds.contains(reviews[i].id),
                      reworkController: _reworkControllerFor(reviews[i].id),
                      onToggleRework: () => setState(() {
                        if (_reworkOpenIds.contains(reviews[i].id)) {
                          _reworkOpenIds.remove(reviews[i].id);
                        } else {
                          _reworkOpenIds.add(reviews[i].id);
                        }
                      }),
                      onApprove: () =>
                          unawaited(_submitReviewApprove(reviews[i])),
                      onRework: () =>
                          unawaited(_submitReviewRework(reviews[i])),
                      onOpenDetail: () =>
                          unawaited(_openMissionDetail(reviews[i])),
                      onAskPartner: () =>
                          _openPartnerWithAnchor(reviews[i].toContextAnchor()),
                      onOpenFilePreview: widget.onOpenFilePreview,
                    ),
                  ],
                ],
              ],
            ),
    );
  }

  Widget _itemDivider(BuildContext context) => Divider(
    height: AppSpacing.hairline,
    thickness: AppSpacing.dividerWidth,
    color: context.tokenColors.dividerSubtle,
  );
}
