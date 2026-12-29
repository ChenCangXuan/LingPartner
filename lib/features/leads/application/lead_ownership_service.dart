/// 主办归属、分项移交、旧写者代次栅栏、停发闸门与退休前交接核对。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show QueryRow, Variable;

import '../../../core/work/work_types.dart';
import '../../../data/db/databases.dart';
import '../../../data/db/work_index.dart';
import '../data/lead_consultation_store.dart';
import '../data/lead_domain_schema.dart';
import '../data/lead_handover.dart';
import '../data/lead_ownership_store.dart';
import '../domain/lead_dialogue_models.dart';
import '../domain/lead_models.dart';

typedef LeadOwnershipWorkReader = Future<WorkState?> Function(WorkKey key);

typedef LeadOwnershipBinder = Future<Mutation> Function({
  required WorkKey key,
  required String actionId,
  required String leadId,
  required int expectedOwnerGeneration,
  required int acceptedRev,
  required int expectedRecordVersion,
  required Iterable<String> itemRefs,
});

final class LeadTransferDecision {
  const LeadTransferDecision({
    required this.ok,
    required this.duplicate,
    required this.reason,
    this.transfer,
    this.owner,
    this.appliedInWork = false,
  });

  final bool ok;
  final bool duplicate;
  final String? reason;
  final LeadOwnerTransferRecord? transfer;
  final LeadOwnerState? owner;
  final bool appliedInWork;
}

final class LeadSendDecision {
  const LeadSendDecision({
    required this.sent,
    required this.stopped,
    required this.held,
    required this.reason,
  });

  final bool sent;
  final bool stopped;
  final bool held;
  final String reason;
}

final class LeadOwnershipService {
  LeadOwnershipService(
    PartnerDatabase database,
    LeadScope scope, {
    DateTime Function()? clock,
    this.workReader,
    this.binder,
    WorkScope? workScope,
  }) : _database = database,
       _scope = scope,
       _clock = clock ?? DateTime.now,
       _store = LeadOwnershipStore(database, scope),
       _consultations = LeadConsultationStore(database, scope),
       _workScope =
           workScope ?? (account: scope.account, persona: scope.persona);

  final PartnerDatabase _database;
  final LeadScope _scope;
  final DateTime Function() _clock;
  final LeadOwnershipStore _store;
  final LeadConsultationStore _consultations;
  final LeadOwnershipWorkReader? workReader;
  final LeadOwnershipBinder? binder;
  final WorkScope _workScope;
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

  static String _digest(String seed) =>
      sha256.convert(utf8.encode(seed)).toString().substring(0, 32);

  bool _sameScope(LeadScope other) =>
      other.account == _scope.account && other.persona == _scope.persona;

  /// 初始任命或绑定工作主办：消耗预期代次，经真实 WorkRuntime 落库。
  Future<LeadTransferDecision> bindInitialOwner({
    required String workId,
    required String leadId,
    required String actionId,
    DateTime? now,
  }) async {
    await _ensureSchema();
    final DateTime stamp = (now ?? _clock()).toUtc();
    if (!await _store.leadIsActive(leadId)) {
      return const LeadTransferDecision(
        ok: false,
        duplicate: false,
        reason: 'lead-invalid',
      );
    }
    final LeadOwnerState? existing = await _store.readOwnerState(workId);
    if (existing != null) {
      return LeadTransferDecision(
        ok: existing.ownerLeadId == leadId,
        duplicate: existing.ownerLeadId == leadId,
        reason: existing.ownerLeadId == leadId ? null : 'owner-exists',
        owner: existing,
      );
    }
    final WorkKey key = (scope: _workScope, workId: workId);
    final WorkState? state = await workReader?.call(key);
    bool appliedInWork = false;
    if (binder != null && state != null) {
      final Mutation result = await binder!(
        key: key,
        actionId: actionId,
        leadId: leadId,
        expectedOwnerGeneration: 0,
        acceptedRev: state.current.rev,
        expectedRecordVersion: state.version,
        itemRefs: <String>[workId],
      );
      if (result.status != MutationStatus.applied &&
          result.status != MutationStatus.duplicate) {
        return LeadTransferDecision(
          ok: false,
          duplicate: false,
          reason: result.reason ?? result.status.name,
        );
      }
      appliedInWork = true;
    } else if (binder != null && state == null) {
      return const LeadTransferDecision(
        ok: false,
        duplicate: false,
        reason: 'work-missing',
      );
    }
    final LeadOwnerState owner = LeadOwnerState(
      workId: workId,
      ownerLeadId: leadId,
      ownerGeneration: 1,
      acceptedRev: state?.current.rev ?? 0,
      updatedAt: stamp,
    );
    await _store.writeOwnerState(owner, stamp);
    await _store.writeFence(
      workId: workId,
      generation: 1,
      writerRef: leadId,
      fenced: false,
      now: stamp,
    );
    return LeadTransferDecision(
      ok: true,
      duplicate: false,
      reason: null,
      owner: owner,
      appliedInWork: appliedInWork,
    );
  }

  /// 申请移交；旧代次立即冻结，等旧端核实停止并获新主办确认后才切换。
  Future<LeadTransferDecision> requestTransfer({
    required String workId,
    required String fromLeadId,
    required String toLeadId,
    required int expectedOwnerGeneration,
    required String actionId,
    Iterable<String> itemRefs = const <String>[],
    bool? requiresVerificationOverride,
    DateTime? now,
  }) async {
    await _ensureSchema();
    final DateTime stamp = (now ?? _clock()).toUtc();
    final String cleanAction = actionId.trim();
    if (cleanAction.isEmpty ||
        !await _store.leadIsActive(toLeadId) ||
        !await _store.leadIsActive(fromLeadId)) {
      return const LeadTransferDecision(
        ok: false,
        duplicate: false,
        reason: 'lead-invalid',
      );
    }
    final LeadOwnerTransferRecord? prior = await _store.transferByAction(
      cleanAction,
    );
    if (prior != null) {
      return LeadTransferDecision(
        ok: true,
        duplicate: true,
        reason: null,
        transfer: prior,
        owner: await _store.readOwnerState(workId),
      );
    }
    final LeadOwnerState? owner = await _store.readOwnerState(workId);
    if (owner == null || owner.ownerLeadId != fromLeadId) {
      return const LeadTransferDecision(
        ok: false,
        duplicate: false,
        reason: 'not-owner',
      );
    }
    if (owner.ownerGeneration != expectedOwnerGeneration) {
      return LeadTransferDecision(
        ok: false,
        duplicate: false,
        reason: 'owner-generation',
        owner: owner,
      );
    }
    final bool requiresVerification =
        requiresVerificationOverride ?? await _hasOpenDraft(workId);
    final String transferId =
        'xfer-${_digest('${_scope.account}|${_scope.persona}|$workId|$cleanAction')}';
    final LeadOwnerTransferRecord record = LeadOwnerTransferRecord(
      transferId: transferId,
      actionId: cleanAction,
      workId: workId,
      itemRefs: itemRefs
          .map((String value) => value.trim())
          .where((String value) => value.isNotEmpty)
          .toList(growable: false),
      fromLeadId: fromLeadId,
      toLeadId: toLeadId,
      expectedOwnerGeneration: expectedOwnerGeneration,
      state: 'requested',
      oldWriterStopped: false,
      requiresVerification: requiresVerification,
      createdAt: stamp,
      updatedAt: stamp,
    );
    await _store.insertTransfer(record);
    await _store.writeFence(
      workId: workId,
      generation: expectedOwnerGeneration,
      writerRef: fromLeadId,
      fenced: true,
      now: stamp,
    );
    return LeadTransferDecision(
      ok: true,
      duplicate: false,
      reason: null,
      transfer: record,
      owner: owner,
    );
  }

  /// 核实旧写者已停止：冻结原执行端新写入并完成交接前置条件。
  Future<LeadTransferDecision> verifyOldWriterStopped({
    required String workId,
    DateTime? now,
  }) async {
    await _ensureSchema();
    final LeadOwnerTransferRecord? latest = await _store.latestTransferForWork(
      workId,
    );
    if (latest == null || latest.state == 'accepted') {
      return const LeadTransferDecision(
        ok: false,
        duplicate: false,
        reason: 'no-transfer',
      );
    }
    final DateTime stamp = (now ?? _clock()).toUtc();
    if (latest.oldWriterStopped && latest.state == 'verified') {
      return LeadTransferDecision(
        ok: true,
        duplicate: true,
        reason: null,
        transfer: latest,
        owner: await _store.readOwnerState(workId),
      );
    }
    final LeadOwnerTransferRecord next = LeadOwnerTransferRecord(
      transferId: latest.transferId,
      actionId: latest.actionId,
      workId: latest.workId,
      itemRefs: latest.itemRefs,
      fromLeadId: latest.fromLeadId,
      toLeadId: latest.toLeadId,
      expectedOwnerGeneration: latest.expectedOwnerGeneration,
      state: 'verified',
      oldWriterStopped: true,
      requiresVerification: latest.requiresVerification,
      createdAt: latest.createdAt,
      updatedAt: stamp,
    );
    await _store.updateTransfer(next, stamp);
    await _store.writeFence(
      workId: workId,
      generation: latest.expectedOwnerGeneration,
      writerRef: latest.fromLeadId,
      fenced: true,
      now: stamp,
    );
    return LeadTransferDecision(
      ok: true,
      duplicate: false,
      reason: null,
      transfer: next,
      owner: await _store.readOwnerState(workId),
    );
  }

  /// 新主办确认接手：只有旧端已停止且经既有 WorkRuntime 写入才切换归属。
  Future<LeadTransferDecision> acceptTransfer({
    required String workId,
    required String acceptingLeadId,
    DateTime? now,
  }) async {
    await _ensureSchema();
    final DateTime stamp = (now ?? _clock()).toUtc();
    final LeadOwnerTransferRecord? latest = await _store.latestTransferForWork(
      workId,
    );
    if (latest == null) {
      return const LeadTransferDecision(
        ok: false,
        duplicate: false,
        reason: 'no-transfer',
      );
    }
    if (latest.state == 'accepted') {
      return LeadTransferDecision(
        ok: latest.toLeadId == acceptingLeadId,
        duplicate: latest.toLeadId == acceptingLeadId,
        reason: latest.toLeadId == acceptingLeadId
            ? null
            : 'already-transferred',
        transfer: latest,
        owner: await _store.readOwnerState(workId),
      );
    }
    if (latest.toLeadId != acceptingLeadId) {
      return LeadTransferDecision(
        ok: false,
        duplicate: false,
        reason: 'wrong-recipient',
        transfer: latest,
        owner: await _store.readOwnerState(workId),
      );
    }
    if (latest.requiresVerification && !latest.oldWriterStopped) {
      return LeadTransferDecision(
        ok: false,
        duplicate: false,
        reason: 'awaiting-verification',
        transfer: latest,
        owner: await _store.readOwnerState(workId),
      );
    }
    final LeadOwnerState? owner = await _store.readOwnerState(workId);
    if (owner == null ||
        owner.ownerLeadId != latest.fromLeadId ||
        owner.ownerGeneration != latest.expectedOwnerGeneration) {
      return LeadTransferDecision(
        ok: false,
        duplicate: false,
        reason: 'owner-generation',
        transfer: latest,
        owner: owner,
      );
    }
    final WorkKey key = (scope: _workScope, workId: workId);
    final WorkState? state = await workReader?.call(key);
    bool appliedInWork = false;
    final int generator = latest.expectedOwnerGeneration + 1;
    if (binder != null) {
      if (state == null) {
        return LeadTransferDecision(
          ok: false,
          duplicate: false,
          reason: 'work-missing',
          transfer: latest,
          owner: owner,
        );
      }
      final Mutation result = await binder!(
        key: key,
        actionId: 'accept-${latest.transferId}',
        leadId: latest.toLeadId,
        expectedOwnerGeneration: latest.expectedOwnerGeneration,
        acceptedRev: state.current.rev,
        expectedRecordVersion: state.version,
        itemRefs: latest.itemRefs.isEmpty ? <String>[workId] : latest.itemRefs,
      );
      if (result.status != MutationStatus.applied &&
          result.status != MutationStatus.duplicate) {
        return LeadTransferDecision(
          ok: false,
          duplicate: false,
          reason: result.reason ?? result.status.name,
          transfer: latest,
          owner: owner,
        );
      }
      appliedInWork = true;
    }
    final LeadOwnerState nextOwner = LeadOwnerState(
      workId: workId,
      ownerLeadId: latest.toLeadId,
      ownerGeneration: generator,
      acceptedRev: state?.current.rev ?? owner.acceptedRev,
      updatedAt: stamp,
    );
    await _store.writeOwnerState(nextOwner, stamp);
    await _store.writeFence(
      workId: workId,
      generation: latest.expectedOwnerGeneration,
      writerRef: latest.fromLeadId,
      fenced: true,
      now: stamp,
    );
    await _store.writeFence(
      workId: workId,
      generation: generator,
      writerRef: latest.toLeadId,
      fenced: false,
      now: stamp,
    );
    final LeadOwnerTransferRecord accepted = LeadOwnerTransferRecord(
      transferId: latest.transferId,
      actionId: latest.actionId,
      workId: latest.workId,
      itemRefs: latest.itemRefs,
      fromLeadId: latest.fromLeadId,
      toLeadId: latest.toLeadId,
      expectedOwnerGeneration: latest.expectedOwnerGeneration,
      state: 'accepted',
      oldWriterStopped: latest.oldWriterStopped,
      requiresVerification: latest.requiresVerification,
      createdAt: latest.createdAt,
      updatedAt: stamp,
    );
    await _store.updateTransfer(accepted, stamp);
    return LeadTransferDecision(
      ok: true,
      duplicate: false,
      reason: null,
      transfer: accepted,
      owner: nextOwner,
      appliedInWork: appliedInWork,
    );
  }

  /// 接受执行端写回的结果；被替换或被冻结的旧代次一律拒绝。
  Future<LeadWriterResultRecord> recordWriterResult({
    required String workId,
    required String resultId,
    required String writerLeadId,
    required int generation,
    required String payloadRef,
    DateTime? now,
  }) async {
    await _ensureSchema();
    final DateTime stamp = (now ?? _clock()).toUtc();
    final LeadWriterResultRecord? prior = await _store.readWriterResult(
      workId,
      resultId,
    );
    if (prior != null) return prior;
    final LeadOwnerState? owner = await _store.readOwnerState(workId);
    final bool? fenced = await _store.fenceFor(workId, generation);
    bool accepted = false;
    String reason = 'owner-unknown';
    if (owner != null) {
      if (generation < owner.ownerGeneration) {
        reason = 'stale-generation';
      } else if (generation > owner.ownerGeneration) {
        reason = 'future-generation';
      } else if (fenced == true) {
        reason = 'writer-fenced';
      } else if (writerLeadId != owner.ownerLeadId) {
        reason = 'not-owner';
      } else {
        accepted = true;
        reason = 'accepted';
      }
    }
    final LeadWriterResultRecord record = LeadWriterResultRecord(
      workId: workId,
      resultId: resultId.trim(),
      writerRef: writerLeadId,
      generation: generation,
      accepted: accepted,
      reason: reason,
      recordedAt: stamp,
    );
    await _store.insertWriterResult(record);
    return record;
  }

  Future<LeadOwnerState?> ownerState(String workId) async {
    await _ensureSchema();
    return _store.readOwnerState(workId);
  }

  Future<String?> leadName(String leadId) async {
    await _ensureSchema();
    return _store.leadName(leadId);
  }

  /// 手机停发开关按发送方、通道与工作持久化；开启后本端外发一律拦截。
  Future<bool> stopSendingOnPhone({
    required String senderRef,
    String channelRef = 'phone',
    String workId = '',
    DateTime? now,
  }) async {
    await _ensureSchema();
    await _store.writeSendGate(
      senderRef: senderRef.trim(),
      channelRef: channelRef.trim(),
      workId: workId.trim(),
      stopped: true,
      now: (now ?? _clock()).toUtc(),
    );
    return true;
  }

  Future<bool> resumeSending({
    required String senderRef,
    String channelRef = 'phone',
    String workId = '',
    DateTime? now,
  }) async {
    await _ensureSchema();
    await _store.writeSendGate(
      senderRef: senderRef.trim(),
      channelRef: channelRef.trim(),
      workId: workId.trim(),
      stopped: false,
      now: (now ?? _clock()).toUtc(),
    );
    return true;
  }

  Future<LeadSendDecision> attemptBroadcast({
    required String senderRef,
    required String channelRef,
    required String workId,
    required bool authorized,
    DateTime? now,
  }) async {
    await _ensureSchema();
    final DateTime stamp = (now ?? _clock()).toUtc();
    final bool stopped = await _store.sendingStopped(
      senderRef: senderRef.trim(),
      channelRef: channelRef.trim(),
      workId: workId.trim(),
    );
    final bool held = await _planHoldsSends(workId.trim());
    final bool sent = authorized && !stopped && !held;
    final String reason = sent
        ? 'sent'
        : stopped
        ? 'stopped'
        : held
        ? 'hold'
        : 'unauthorized';
    await _store.recordSendAttempt(
      senderRef: senderRef.trim(),
      channelRef: channelRef.trim(),
      workId: workId.trim(),
      authorized: authorized,
      stopped: stopped || held,
      sent: sent,
      reason: reason,
      now: stamp,
    );
    return LeadSendDecision(
      sent: sent,
      stopped: stopped,
      held: held,
      reason: reason,
    );
  }

  Future<int> actualSendCount() async {
    await _ensureSchema();
    return _store.actualSendCount();
  }

  /// 退休前逐项核对未结工作、未结问询与持续值守的新去向。
  Future<List<LeadHandoverItem>> inspectHandover({
    required Iterable<WorkScope> workScopes,
    required String leadId,
  }) async {
    await _ensureSchema();
    final List<LeadHandoverItem> items = <LeadHandoverItem>[];
    try {
      for (final WorkScope workScope in workScopes) {
        if (!_sameScope(
          LeadScope(account: workScope.account, persona: workScope.persona),
        )) {
          continue;
        }
        final List<WorkState> works = await WorkIndex(
          _database,
          workScope,
        ).current();
        for (final WorkState work in works) {
          if (work.stage != WorkStage.open) continue;
          final String? primary = work.leadId;
          final String? workOwner =
              work.itemLeadIds[work.key.workId] ?? primary;
          if (workOwner == leadId) {
            items.add(
              LeadHandoverItem(
                kind: LeadHandoverKind.work,
                ref: work.key.workId,
              ),
            );
          }
          for (final String question in work.progress.questions) {
            final String ref = '${work.key.workId}:$question';
            final String? questionOwner = work.itemLeadIds[ref] ?? primary;
            if (questionOwner == leadId) {
              items.add(
                LeadHandoverItem(kind: LeadHandoverKind.inquiry, ref: ref),
              );
            }
          }
        }
      }
      final List<Consultation> openConsultations = await _consultations
          .openConsultationsForLead(leadId);
      for (final Consultation entry in openConsultations) {
        items.add(
          LeadHandoverItem(
            kind: LeadHandoverKind.inquiry,
            ref: entry.requestId,
          ),
        );
      }
      final List<QueryRow> transfers = await _database
          .customSelect(
            'SELECT work_id FROM ${LeadDomainSchema.ownerTransfers} '
            'WHERE account_key = ? AND persona_key = ? AND from_lead_id = ? '
            "AND state IN ('requested', 'verified')",
            variables: <Variable<Object>>[
              Variable<String>(_scope.account),
              Variable<String>(_scope.persona),
              Variable<String>(leadId),
            ],
          )
          .get();
      for (final QueryRow row in transfers) {
        items.add(
          LeadHandoverItem(
            kind: LeadHandoverKind.work,
            ref: row.data['work_id'] as String,
          ),
        );
      }
      final List<QueryRow> duties = await _database
          .customSelect(
            'SELECT duty_id FROM ${LeadDomainSchema.duties} '
            "WHERE account_key = ? AND persona_key = ? AND lead_id = ? "
            "AND state = 'active'",
            variables: <Variable<Object>>[
              Variable<String>(_scope.account),
              Variable<String>(_scope.persona),
              Variable<String>(leadId),
            ],
          )
          .get();
      for (final QueryRow row in duties) {
        items.add(
          LeadHandoverItem(
            kind: LeadHandoverKind.inquiry,
            ref: 'duty:${row.data['duty_id']}',
          ),
        );
      }
    } on Object {
      throw const LeadHandoverUnverified('duty-read-unverified');
    }
    return cleanLeadHandoverItems(items);
  }

  Future<bool> _hasOpenDraft(String workId) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT 1 AS found FROM ${LeadDomainSchema.plans} '
          'WHERE account_key = ? AND persona_key = ? AND work_id = ? LIMIT 1',
          variables: <Variable<Object>>[
            Variable<String>(_scope.account),
            Variable<String>(_scope.persona),
            Variable<String>(workId),
          ],
        )
        .getSingleOrNull();
    return row != null;
  }

  Future<bool> _planHoldsSends(String workId) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT hold_sends FROM ${LeadDomainSchema.plans} '
          'WHERE account_key = ? AND persona_key = ? AND work_id = ?',
          variables: <Variable<Object>>[
            Variable<String>(_scope.account),
            Variable<String>(_scope.persona),
            Variable<String>(workId),
          ],
        )
        .getSingleOrNull();
    return row?.data['hold_sends'] == 1;
  }
}
