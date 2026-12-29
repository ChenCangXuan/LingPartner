/// 负责人工作的计划版本、依赖重核、重复保存合并与迟到结果隔离。
library;

import '../../../core/work/work_types.dart';
import '../../../data/db/databases.dart';
import '../../../data/db/work_index.dart';
import '../../../data/db/work_store.dart';
import '../../../worker/work_service.dart';
import '../data/lead_domain_schema.dart';
import '../data/lead_plan_store.dart';
import '../domain/lead_duty_models.dart';
import '../domain/lead_models.dart';
import '../domain/lead_plan_models.dart';
import 'lead_practice_service.dart';

typedef LeadPlanWorkCommitter = Future<bool> Function({
  required WorkKey key,
  required String actionId,
  required String sourceRef,
  required Iterable<Part> parts,
});

/// 生产装配：把每次计划修订经既有 [WorkService.apply] 与 WorkRuntime
/// 的 WorkState 修订通道落库，不绕过工作服务直改工作表。
LeadPlanWorkCommitter localLeadPlanCommitter(
  PartnerDatabase database,
  WorkScope workScope, {
  String localDevice = 'desktop',
  DateTime Function()? clock,
}) {
  return ({
    required WorkKey key,
    required String actionId,
    required String sourceRef,
    required Iterable<Part> parts,
  }) async {
    final PartnerWorkStore store = PartnerWorkStore(
      database,
      key.scope,
      localDevice,
    );
    final WorkState? state = await store.read(key);
    if (state == null) return false;
    final LocalWorkService service = LocalWorkService(
      store,
      clock ?? DateTime.now,
    );
    final Mutation result = await service.apply(
      Actor(key.scope, state.ownerId, WorkRole.owner),
      WorkCommand(
        key,
        actionId,
        state.version,
        state.current.rev,
        sourceRef,
        SetRequirements(parts),
      ),
    );
    return result.status == MutationStatus.applied ||
        result.status == MutationStatus.duplicate;
  };
}

final class LeadPlanService {
  LeadPlanService(
    PartnerDatabase database,
    LeadScope scope, {
    DateTime Function()? clock,
    WorkScope? workScope,
    this.committer,
    this.practice,
    this.ownerLeadOf,
  }) : _database = database,
       _clock = clock ?? DateTime.now,
       _store = LeadPlanStore(database, scope),
       _workScope =
           workScope ?? (account: scope.account, persona: scope.persona);

  final PartnerDatabase _database;
  final DateTime Function() _clock;
  final LeadPlanStore _store;
  final WorkScope _workScope;
  final LeadPlanWorkCommitter? committer;
  final LeadPracticeService? practice;
  final Future<String?> Function(String workId)? ownerLeadOf;
  Future<void>? _schemaReady;

  Future<void> _ensureSchema() async {
    final Future<void>? existing = _schemaReady;
    if (existing != null) {
      await existing;
      return;
    }
    final Future<void> pending = LeadDomainSchema.ensure(_database);
    _schemaReady = pending;
    try {
      await pending;
    } on Object {
      _schemaReady = null;
      rethrow;
    }
  }

  static const List<String> _budgetDeps = <String>[
    'rosterVersion',
    'people',
    'rate',
  ];
  static const List<String> _noticeDeps = <String>['rate'];

  static String _budgetValueRef(int total, bool needsReview) =>
      needsReview ? 'needs-review:calc:$total' : 'calc:$total';

  static String _verifiedValueRef(String valueRef) =>
      valueRef.startsWith('needs-review:')
      ? valueRef.substring('needs-review:'.length)
      : valueRef;

  Future<
    ({
      int total,
      int unitValue,
      bool needsReview,
      String? reason,
      String source,
    })
  >
  _resolveBudget({
    required String workId,
    required int people,
    required int fallbackUnit,
    required String occurrenceRef,
    required DateTime at,
  }) async {
    final LeadPracticeService? practiceService = practice;
    final Future<String?> Function(String workId)? ownerOf = ownerLeadOf;
    if (practiceService != null && ownerOf != null) {
      final String? leadId = await ownerOf(workId);
      if (leadId != null && leadId.trim().isNotEmpty) {
        final PracticeTotal result = await practiceService.calculateTotal(
          leadId: leadId,
          subject: 'per-person-rate',
          people: people,
          occurrenceRef: occurrenceRef,
          at: at,
          fallbackUnitValue: fallbackUnit,
        );
        return (
          total: result.total,
          unitValue: result.unitValue,
          needsReview: result.needsReview,
          reason: result.reason,
          source: result.source,
        );
      }
    }
    return (
      total: people * fallbackUnit,
      unitValue: fallbackUnit,
      needsReview: false,
      reason: null,
      source: 'base',
    );
  }

  Future<LeadPlan?> currentPlan(String workId) async {
    await _ensureSchema();
    return _store.readPlan(workId);
  }

  /// 初次草稿：预算按人数计，通知只引用单价；先别发由 [holdSends] 持久化。
  Future<LeadPlanResult> openDraft({
    required String workId,
    required String title,
    required int people,
    required int amountPerPerson,
    required int rosterVersion,
    bool holdSends = true,
    required String sourceRef,
    DateTime? now,
  }) async {
    final String work = workId.trim();
    if (work.isEmpty ||
        people <= 0 ||
        amountPerPerson < 0 ||
        rosterVersion < 0) {
      return LeadPlanResult.denied;
    }
    await _ensureSchema();
    final LeadPlan? prior = await _store.readPlan(work);
    if (prior != null) {
      return LeadPlanResult(
        status: LeadPlanResultStatus.duplicate,
        reason: 'exists',
        plan: prior,
      );
    }
    final DateTime stamp = (now ?? _clock()).toUtc();
    final ({
      int total,
      int unitValue,
      bool needsReview,
      String? reason,
      String source,
    })
    budget = await _resolveBudget(
      workId: work,
      people: people,
      fallbackUnit: amountPerPerson,
      occurrenceRef: '$work:rev1',
      at: stamp,
    );
    final int total = budget.total;
    final int effectiveRate = budget.unitValue;
    final List<LeadPlanItem> items = <LeadPlanItem>[
      LeadPlanItem(
        workId: work,
        itemRef: 'budget',
        kind: 'budget',
        valueRef: _budgetValueRef(total, budget.needsReview),
        value: total,
        dependencyKeys: _budgetDeps,
        verified: false,
        updatedRevision: 1,
      ),
      LeadPlanItem(
        workId: work,
        itemRef: 'notice',
        kind: 'notice',
        valueRef: 'copy:rate=$effectiveRate',
        value: 0,
        dependencyKeys: _noticeDeps,
        verified: false,
        updatedRevision: 1,
      ),
    ];
    final bool committed = await _commit(
      workId: work,
      actionId: 'plan-draft-$work',
      sourceRef: sourceRef,
      parts: _partsFor(
        rosterVersion: rosterVersion,
        people: people,
        amountPerPerson: effectiveRate,
        items: items,
      ),
    );
    if (!committed) {
      return const LeadPlanResult(
        status: LeadPlanResultStatus.stale,
        reason: 'work-commit',
      );
    }
    final LeadPlan plan = LeadPlan(
      workId: work,
      title: title.trim(),
      rosterVersion: rosterVersion,
      people: people,
      amountPerPerson: amountPerPerson,
      revision: 1,
      acceptedRevision: 1,
      holdSends: holdSends,
      status: LeadPlanStatus.drafting,
      relevantRechecks: 0,
      items: items,
      createdAt: stamp,
      updatedAt: stamp,
    );
    await _store.insertPlan(plan);
    await _store.insertRevision(
      LeadPlanRevisionRecord(
        workId: work,
        revision: 1,
        sourceVersion: rosterVersion,
        sourceRef: sourceRef,
        accepted: true,
        changedKeys: const <String>['initial'],
        recheckedItems: const <String>[],
        createdAt: stamp,
      ),
    );
    return LeadPlanResult(
      status: LeadPlanResultStatus.applied,
      reason: budget.needsReview
          ? 'practice-needs-review:${budget.reason ?? budget.source}'
          : null,
      plan: plan,
    );
  }

  /// 保存一版事实；同一版本重复保存合并为同一事实，不重复触发重算。
  Future<LeadPlanResult> savePlanRevision({
    required String workId,
    int? rosterVersion,
    int? people,
    int? amountPerPerson,
    bool? holdSends,
    bool acceptImmediately = false,
    required String sourceRef,
    DateTime? now,
  }) async {
    final String work = workId.trim();
    await _ensureSchema();
    final LeadPlan? plan = await _store.readPlan(work);
    if (plan == null) {
      return const LeadPlanResult(
        status: LeadPlanResultStatus.denied,
        reason: 'plan-missing',
      );
    }
    final int nextRoster = rosterVersion ?? plan.rosterVersion;
    final int nextPeople = people ?? plan.people;
    final int nextAmount = amountPerPerson ?? plan.amountPerPerson;
    final bool nextHold = holdSends ?? plan.holdSends;
    final Set<String> changed = <String>{
      if (nextRoster != plan.rosterVersion) 'rosterVersion',
      if (nextPeople != plan.people) 'people',
      if (nextAmount != plan.amountPerPerson) 'rate',
    };
    final DateTime stamp = (now ?? _clock()).toUtc();
    if (changed.isEmpty) {
      if (nextHold != plan.holdSends) {
        final LeadPlan updated = LeadPlan(
          workId: plan.workId,
          title: plan.title,
          rosterVersion: plan.rosterVersion,
          people: plan.people,
          amountPerPerson: plan.amountPerPerson,
          revision: plan.revision,
          acceptedRevision: plan.acceptedRevision,
          holdSends: nextHold,
          status: plan.status,
          relevantRechecks: plan.relevantRechecks,
          items: plan.items,
          createdAt: plan.createdAt,
          updatedAt: (now ?? _clock()).toUtc(),
        );
        await _store.updatePlan(updated);
        return LeadPlanResult(
          status: LeadPlanResultStatus.duplicate,
          reason: 'coalesced',
          plan: updated,
        );
      }
      return LeadPlanResult(
        status: LeadPlanResultStatus.duplicate,
        reason: 'coalesced',
        plan: plan,
      );
    }
    final List<LeadPlanItem> affected = <LeadPlanItem>[];
    final Map<String, LeadPlanItem> nextItems = <String, LeadPlanItem>{
      for (final LeadPlanItem item in plan.items) item.itemRef: item,
    };
    final int revision = plan.revision + 1;
    final bool hitsBudget = plan.items.any(
      (LeadPlanItem item) =>
          item.kind == 'budget' && item.dependencyKeys.any(changed.contains),
    );
    final ({
      int total,
      int unitValue,
      bool needsReview,
      String? reason,
      String source,
    })?
    budget = hitsBudget
        ? await _resolveBudget(
            workId: work,
            people: nextPeople,
            fallbackUnit: nextAmount,
            occurrenceRef: '$work:rev$revision',
            at: stamp,
          )
        : null;
    final int effectiveRate = budget?.unitValue ?? nextAmount;
    for (final LeadPlanItem item in plan.items) {
      final bool hit = item.dependencyKeys.any(changed.contains);
      if (!hit) continue;
      final LeadPlanItem updated;
      if (item.kind == 'budget') {
        final ({
          int total,
          int unitValue,
          bool needsReview,
          String? reason,
          String source,
        })
        resolved = budget!;
        final int total = resolved.total;
        updated = LeadPlanItem(
          workId: work,
          itemRef: item.itemRef,
          kind: item.kind,
          valueRef: _budgetValueRef(total, resolved.needsReview),
          value: total,
          dependencyKeys: item.dependencyKeys,
          verified: false,
          updatedRevision: revision,
        );
      } else if (item.kind == 'notice') {
        updated = LeadPlanItem(
          workId: work,
          itemRef: item.itemRef,
          kind: item.kind,
          valueRef: 'copy:rate=$effectiveRate',
          value: 0,
          dependencyKeys: item.dependencyKeys,
          verified: false,
          updatedRevision: revision,
        );
      } else {
        continue;
      }
      nextItems[item.itemRef] = updated;
      affected.add(updated);
    }
    final List<String> affectedRefs =
        affected
            .map((LeadPlanItem entry) => entry.itemRef)
            .toList(growable: false)
          ..sort();
    final bool committed = await _commit(
      workId: work,
      actionId: 'plan-save-$work-$revision',
      sourceRef: sourceRef,
      parts: _partsFor(
        rosterVersion: nextRoster,
        people: nextPeople,
        amountPerPerson: effectiveRate,
        items: nextItems.values.toList(growable: false),
      ),
    );
    if (!committed) {
      return const LeadPlanResult(
        status: LeadPlanResultStatus.stale,
        reason: 'work-commit',
      );
    }
    for (final LeadPlanItem item in affected) {
      await _store.writeItem(item);
    }
    final LeadPlan next = LeadPlan(
      workId: work,
      title: plan.title,
      rosterVersion: nextRoster,
      people: nextPeople,
      amountPerPerson: nextAmount,
      revision: revision,
      acceptedRevision: acceptImmediately ? revision : plan.acceptedRevision,
      holdSends: nextHold,
      status: plan.status,
      relevantRechecks: plan.relevantRechecks + affected.length,
      items: nextItems.values.toList(growable: false),
      createdAt: plan.createdAt,
      updatedAt: stamp,
    );
    await _store.updatePlan(next);
    await _store.insertRevision(
      LeadPlanRevisionRecord(
        workId: work,
        revision: revision,
        sourceVersion: nextRoster,
        sourceRef: sourceRef,
        accepted: acceptImmediately,
        changedKeys: changed.toList(growable: false)..sort(),
        recheckedItems: affectedRefs,
        createdAt: stamp,
      ),
    );
    return LeadPlanResult(
      status: LeadPlanResultStatus.applied,
      reason: budget == null || !budget.needsReview
          ? null
          : 'practice-needs-review:${budget.reason ?? budget.source}',
      plan: next,
      recheckedItems: affectedRefs,
    );
  }

  /// 明确原话直达业务动作：按原话更新计划并继续遵守禁发。
  Future<LeadPlanResult> applyDirectInstruction({
    required String workId,
    int? rosterVersion,
    int? people,
    int? amountPerPerson,
    bool holdSends = true,
    required String sourceRef,
    DateTime? now,
  }) {
    return savePlanRevision(
      workId: workId,
      rosterVersion: rosterVersion,
      people: people,
      amountPerPerson: amountPerPerson,
      holdSends: holdSends,
      acceptImmediately: true,
      sourceRef: sourceRef,
      now: now,
    );
  }

  /// 核实当前版本：所有分项标为已核，接受版本对齐当前修订。
  Future<LeadPlanResult> verifyPlan({
    required String workId,
    DateTime? now,
  }) async {
    await _ensureSchema();
    final String work = workId.trim();
    final LeadPlan? plan = await _store.readPlan(work);
    if (plan == null) {
      return const LeadPlanResult(
        status: LeadPlanResultStatus.denied,
        reason: 'plan-missing',
      );
    }
    final List<LeadPlanItem> verified = <LeadPlanItem>[];
    for (final LeadPlanItem item in plan.items) {
      final LeadPlanItem next = LeadPlanItem(
        workId: item.workId,
        itemRef: item.itemRef,
        kind: item.kind,
        valueRef: _verifiedValueRef(item.valueRef),
        value: item.value,
        dependencyKeys: item.dependencyKeys,
        verified: true,
        updatedRevision: item.updatedRevision,
      );
      await _store.writeItem(next);
      verified.add(next);
    }
    final LeadPlan next = LeadPlan(
      workId: plan.workId,
      title: plan.title,
      rosterVersion: plan.rosterVersion,
      people: plan.people,
      amountPerPerson: plan.amountPerPerson,
      revision: plan.revision,
      acceptedRevision: plan.revision,
      holdSends: plan.holdSends,
      status: LeadPlanStatus.verified,
      relevantRechecks: plan.relevantRechecks,
      items: verified,
      createdAt: plan.createdAt,
      updatedAt: (now ?? _clock()).toUtc(),
    );
    await _store.updatePlan(next);
    await _store.markRevisionAccepted(work, plan.revision);
    return LeadPlanResult(
      status: LeadPlanResultStatus.applied,
      reason: null,
      plan: next,
    );
  }

  /// 迟到结果只记历史，不覆盖当前版本；版本过旧不给写回资格。
  Future<LeadLateResultDecision> recordLateResult({
    required String workId,
    required int sourceRevision,
    required String payloadRef,
    DateTime? now,
  }) async {
    await _ensureSchema();
    final String work = workId.trim();
    final LeadPlan? plan = await _store.readPlan(work);
    if (plan == null) {
      return const LeadLateResultDecision(
        accepted: false,
        recorded: false,
        reason: 'plan-missing',
        currentRevision: 0,
      );
    }
    final bool accepted = sourceRevision >= plan.revision;
    final bool recorded = await _store.recordLateResult(
      workId: work,
      sourceRevision: sourceRevision,
      payloadRef: payloadRef.trim(),
      accepted: accepted,
      now: (now ?? _clock()).toUtc(),
    );
    return LeadLateResultDecision(
      accepted: accepted && recorded,
      recorded: true,
      reason: accepted ? 'accepted' : 'stale-revision',
      currentRevision: plan.revision,
    );
  }

  Future<LeadPlanSnapshot?> snapshot(String workId) async {
    await _ensureSchema();
    final LeadPlan? plan = await _store.readPlan(workId.trim());
    if (plan == null) return null;
    final List<LeadPlanRevisionRecord> revisions = await _store.revisionsFor(
      plan.workId,
    );
    final List<WorkState> works = await WorkIndex(
      _database,
      _workScope,
    ).current();
    final WorkState? state = await WorkIndex(
      _database,
      _workScope,
    ).read((scope: _workScope, workId: plan.workId));
    final List<String> partRefs =
        state == null
              ? const <String>[]
              : <String>[
                  for (final Part part in state.current.parts.values)
                    part.textRef,
                ]
          ..sort();
    return LeadPlanSnapshot(
      workId: plan.workId,
      total: plan.valueOf('budget'),
      revision: plan.revision,
      acceptedRevision: plan.acceptedRevision,
      relevantRechecks: plan.relevantRechecks,
      revisionCount: revisions.length,
      workCount: works.length,
      summaryRef:
          'summary:${plan.workId}:${plan.revision}:${plan.valueOf('budget')}',
      workPartRefs: partRefs,
    );
  }

  /// 撤回错误经验后，把已生成草稿/待交计划中的预算与通知标回待核。
  Future<List<String>> markPracticeRetracted({
    required String subject,
    String? valueRef,
    DateTime? now,
  }) async {
    await _ensureSchema();
    final List<LeadPlan> plans = await _store.allPlans();
    final DateTime stamp = (now ?? _clock()).toUtc();
    final List<String> affected = <String>[];
    for (final LeadPlan plan in plans) {
      final List<LeadPlanItem> items = <LeadPlanItem>[];
      bool changed = false;
      for (final LeadPlanItem item in plan.items) {
        if (item.kind != 'budget' && item.kind != 'notice') {
          items.add(item);
          continue;
        }
        final String marked = item.valueRef.startsWith('needs-review:')
            ? item.valueRef
            : 'needs-review:${item.valueRef}';
        final LeadPlanItem updated = LeadPlanItem(
          workId: item.workId,
          itemRef: item.itemRef,
          kind: item.kind,
          valueRef: marked,
          value: item.value,
          dependencyKeys: item.dependencyKeys,
          verified: false,
          updatedRevision: item.updatedRevision,
        );
        await _store.writeItem(updated);
        items.add(updated);
        affected.add('${plan.workId}:${item.itemRef}');
        changed = true;
      }
      if (!changed) continue;
      await _store.updatePlan(
        LeadPlan(
          workId: plan.workId,
          title: plan.title,
          rosterVersion: plan.rosterVersion,
          people: plan.people,
          amountPerPerson: plan.amountPerPerson,
          revision: plan.revision,
          acceptedRevision: plan.acceptedRevision,
          holdSends: plan.holdSends,
          status: plan.status,
          relevantRechecks: plan.relevantRechecks,
          items: items,
          createdAt: plan.createdAt,
          updatedAt: stamp,
        ),
      );
    }
    return affected;
  }

  Future<bool> _commit({
    required String workId,
    required String actionId,
    required String sourceRef,
    required List<Part> parts,
  }) async {
    final LeadPlanWorkCommitter? committer = this.committer;
    if (committer == null) return true;
    return committer(
      key: (scope: _workScope, workId: workId),
      actionId: actionId,
      sourceRef: sourceRef,
      parts: parts,
    );
  }

  List<Part> _partsFor({
    required int rosterVersion,
    required int people,
    required int amountPerPerson,
    required List<LeadPlanItem> items,
  }) {
    final List<Part> parts = <Part>[
      Part('rosterVersion', 'kv:$rosterVersion'),
      Part('people', 'kv:$people'),
      Part('rate', 'kv:$amountPerPerson'),
    ];
    for (final LeadPlanItem item in items) {
      parts.add(
        Part(item.itemRef, item.valueRef, dependsOn: item.dependencyKeys),
      );
    }
    return parts;
  }
}
