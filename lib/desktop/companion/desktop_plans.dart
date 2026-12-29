import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../business/record_repository.dart';
import '../../core/partner/todo_batch.dart';
import '../../core/work/work_types.dart';
import '../../data/db/databases.dart';
import '../../data/db/tables.dart' show SessionHistoryOrigin;
import '../../data/db/work_index.dart';
import '../../data/session_history_store.dart';
import '../../router/session_entry_json.dart';
import '../../router/session_registry.dart' show PartnerSessionIds;
import '../../services/export/portable_note_exporter.dart'
    show PortableNoteAttachment;
import '../../worker/work_service.dart';
import '../../writechain/claim.dart';
import '../../writechain/payload_hash.dart';
import '../../writechain/plan_state.dart';
import '../../writechain/proposal_store.dart';
import '../background_entry.dart' show DesktopLeads;
import '../desktop_material_store.dart';
import '../desktop_note_file.dart';
import '../desktop_note_material.dart';
import '../desktop_notes.dart';
import '../desktop_work_rpc.dart';
import '../local_rpc.dart';
import '../personal/desktop_task_rpc.dart';
import '../personal/personal_store.dart' show DesktopTaskStore;
import '../personal/task_rpc_codec.dart' show taskDigest;
import 'desktop_chat_materials.dart';
import 'desktop_delivery_draft.dart';
import 'desktop_work_brief.dart';
import 'desktop_assignment.dart';
import 'desktop_todo_authority.dart';
import 'desktop_todo_countdown.dart';

part 'desktop_plan_results.dart';
part 'desktop_task_plans.dart';
part 'desktop_material_plans.dart';
part 'desktop_delivery_plans.dart';
part 'desktop_collection_plans.dart';
part 'desktop_collection_execution.dart';
part 'desktop_todo_revision.dart';

const _uuid = Uuid();
const _contract = 'desktop-companion-v1';
final _identifier = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

typedef _Claim = ({FrozenStep step, String owner});

/// One decision authorizes one frozen change. A batch is a single atomic
/// inbox creation. The model only receives the propose function.
final class DesktopPlans {
  DesktopPlans({
    required PartnerDatabase database,
    required String persona,
    required this._tasks,
    required this._notes,
    required this._work,
    required this._onWork,
    this.assignment,
    this.originals,
    this.onRevision,
    this.onTodoRevision,
    this.countdown,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now,
       _store = ProposalStore(
         db: database,
         idFactory: () => _uuid.v4(),
         clock: clock,
       ),
       _persona = persona,
       _session = PartnerSessionIds.mainConversationFor(persona);

  final DateTime Function() _clock;
  final DesktopTodoCountdown? countdown;
  final ProposalStore _store;
  final String _persona;
  final String _session;
  final DesktopTaskRpc _tasks;
  final DesktopNotes _notes;
  final DesktopWork _work;
  final void Function(String) _onWork;
  final DesktopAssignment? assignment;
  final Future<String> Function(String, List<String>)? originals;
  final void Function(String, int, String)? onRevision;
  final void Function(String, int, String)? onTodoRevision;
  final _boot = _uuid.v4();
  // 只有领域写入已返回、登记回执失败并且原调用已经结束，才允许原进程恢复。
  final _unrecordedClaims = <String>{};
  int _generation = 0;

  PartnerDatabase get _db => _store.db;

  Future<RpcValues?> currentWork(
    LocalRpcIdentity caller,
    String? selected,
    List<String> plans,
  ) async {
    String? id = selected;
    if (id == null) {
      for (final planId in plans.take(5)) {
        final proposal = await _view(planId);
        if (proposal['status'] == 'committed' &&
            const {'work', 'revise'}.contains(proposal['kind'])) {
          id = proposal['recordId'] as String;
          break;
        }
      }
    }
    if (id == null) return null;
    final item = await _work.handle(caller, 'work.read', {'workId': id});
    if (item['found'] != true || item['stage'] == 'cancelled') return null;
    return item;
  }

  Future<String> propose(RpcValues proposal, {RpcValues? current}) async {
    return _proposeWithMaterials(proposal, current: current);
  }

  Future<RpcValues> handle(
    LocalRpcIdentity caller,
    String method,
    RpcValues params, {
    DesktopTodoAccess? todoAccess,
  }) async {
    if (const {
      'companion.todoSettings',
      'companion.setTodoSettings',
      'companion.todoStatus',
      'companion.todoTimer',
      'companion.reviseTodo',
    }.contains(method)) {
      try {
        return await _todoCommand(
          caller,
          method,
          params,
          todoAccess: todoAccess,
        );
      } on LocalRpcError {
        rethrow;
      } catch (_) {
        throw LocalRpcError.failed;
      }
    }
    if (method != 'companion.plan' && method != 'companion.decide') {
      throw LocalRpcError.forbidden;
    }
    final id = params['planId'];
    if (id is! String || !_identifier.hasMatch(id)) {
      throw LocalRpcError.invalidParams;
    }
    try {
      if (method == 'companion.plan') {
        // Internal peer dispatch only. The window RPC accepts planId alone.
        if (params['readResult'] == true &&
            const {
              'planId',
              'readResult',
              'itemIndex',
            }.containsAll(params.keys)) {
          if (params.containsKey('itemIndex') && params['itemIndex'] is! int) {
            throw LocalRpcError.invalidParams;
          }
          return await _readResult(id, params['itemIndex'] as int?);
        }
        if (params.length != 1) throw LocalRpcError.invalidParams;
        return await _view(id);
      }
      final action = params['action'];
      final op = params['operationId'];
      final expected = params['expectedVersion'];
      if (params.length != 4 ||
          action is! String ||
          !const {'confirm', 'cancel', 'undo'}.contains(action) ||
          op is! String ||
          !_identifier.hasMatch(op) ||
          expected is! int ||
          expected < 0) {
        throw LocalRpcError.invalidParams;
      }
      if (action == 'undo') {
        await _undoBatch(caller, id, op, expected);
        return {'operationId': op, 'receiptId': op, ...await _view(id)};
      }
      final claim = await _begin(id, action, op, expected, caller: caller);
      countdown?.pause(id);
      if (claim != null) await _execute(caller, id, claim);
      if (action == 'cancel' && claim == null) {
        await _discardMaterialStages(id);
      }
      return {'operationId': op, 'receiptId': op, ...await _view(id)};
    } on LocalRpcError {
      rethrow;
    } catch (_) {
      throw LocalRpcError.failed;
    }
  }

  /// Read and decide use the same validation inside a consistent snapshot.
  /// Never interpret another producer's step, even in this main conversation.
  Future<({PlanRow plan, FrozenStep step, PlanStepV2Row row})> _load(
    String id,
  ) async {
    final plan = await _store.findPlan(id);
    if (plan == null ||
        plan.personaKey != _persona ||
        plan.sessionId != _session ||
        plan.contractVersion != _contract) {
      throw LocalRpcError.denied;
    }
    final rows = await _store.stepsOf(id);
    if (rows.length != 1) throw LocalRpcError.failed;
    final row = rows.single;
    final data = CanonicalJson.decode(row.payloadJson);
    if (data == null) throw LocalRpcError.failed;
    final step = _draft(data, internalWork: true);
    if (row.stepIndex != step.stepIndex ||
        row.operationId != step.operationId(id) ||
        row.domain != step.domain ||
        row.module != step.module ||
        row.operation != step.operation ||
        row.baseVersion != step.baseVersion ||
        row.payloadJson != CanonicalJson.encode(step.payload) ||
        plan.payloadHash != PayloadHash.of([step]) ||
        (plan.status == 'proposed' && row.status != 'pending') ||
        (plan.status == 'completed' && row.status != 'committed')) {
      throw LocalRpcError.failed;
    }
    return (plan: plan, step: step, row: row);
  }

  Future<WriteLedgerPartnerRow?> _receipt(String operation) => (_db.select(
    _db.writeLedgerPartner,
  )..where((row) => row.operationId.equals(operation))).getSingleOrNull();

  Future<RpcValues> _view(String id) => _db.transaction(() async {
    final (:plan, :step, :row) = await _load(id);
    final (status, version) = switch (PlanStatus.tryParse(plan.status)) {
      PlanStatus.proposed => ('pending', 1),
      PlanStatus.confirmed ||
      PlanStatus.executing ||
      PlanStatus.partial => await _executionStatus(id, step, row),
      PlanStatus.completed => ('committed', 3),
      PlanStatus.cancelled ||
      PlanStatus.superseded ||
      PlanStatus.abandoned => ('cancelled', 2),
      PlanStatus.failed || PlanStatus.orphaned => ('failed', 3),
      null => throw LocalRpcError.failed,
    };
    if (_isBatch(step)) return _batchView(id, step, status, version);
    if (step.module == 'collection') {
      return _collectionView(id, step, status, version);
    }
    String? record;
    if (status == 'committed') {
      final receipt = await _receipt(step.operationId(id));
      if (receipt == null || receipt.status != 'committed') {
        throw LocalRpcError.failed;
      }
      final ids = jsonDecode(receipt.recordIdsJson);
      if (ids is! List || ids.length != 1 || ids.single is! String) {
        throw LocalRpcError.failed;
      }
      record = ids.single as String;
      if (!_identifier.hasMatch(record)) throw LocalRpcError.failed;
    }
    final public = _viewPayload(step, status);
    return <String, Object?>{
      'planId': id,
      ...public,
      'status': status,
      'version': version,
      'recordId': ?record,
    };
  });

  // Only a desktop decision and its claim are accepted together in _begin.
  // Never adopt a lower-level claim or race this instance's live writer.
  Future<(String, int)> _executionStatus(
    String id,
    FrozenStep step,
    PlanStepV2Row row,
  ) async {
    const confirming = ('confirming', 2);
    const unknown = ('unknown', 2);
    final owner = row.claimedBy;
    final executor = ExecutorGeneration.tryParse(owner ?? '');
    if (executor?.engineBootId == _boot && !_unrecordedClaims.contains(owner)) {
      return confirming;
    }
    try {
      final decision =
          await (_db.select(_db.writeLedgerPartner)
                ..where(
                  (r) =>
                      r.recordIdsJson.equals(jsonEncode([id])) &
                      r.operationId.like('plan:desktop-decision-%:0'),
                )
                ..limit(2))
              .getSingleOrNull();
      if (decision == null) return confirming;
      if (decision.status != 'committed' ||
          row.status != 'claimed' ||
          owner == null ||
          executor == null ||
          await _receipt(row.operationId) != null) {
        return unknown;
      }
      final List<String> records;
      if (_isBatch(step)) {
        final receipt = await _batch(id, step).read();
        if (receipt == null || receipt.removed != null) return unknown;
        records = receipt.ids;
      } else if (step.module == 'collection') {
        final state = await _savedCollection(id, step);
        if (state == null) return unknown;
        records = state.ids;
      } else {
        final record = await _originalRecord(id, step);
        if (record == null) return unknown;
        records = [record];
      }
      // Settle the original claim only. Recovery must not dispatch onWork.
      final lost = await _store.commitStep(
        planId: id,
        stepIndex: step.stepIndex,
        claimedBy: owner,
        recordIds: records,
      );
      if (lost == null && (await _store.findPlan(id))?.status == 'completed') {
        _unrecordedClaims.remove(owner);
        return ('committed', 3);
      }
    } catch (_) {
      // Missing or unreadable proof leaves the original claim locked.
    }
    return unknown;
  }

  Future<String?> _originalRecord(String id, FrozenStep step) async {
    final op = _operationId(id, step);
    final data = step.payload;
    final title = data['title'] as String;
    final body = data['body'] as String;
    switch (step.module) {
      case 'task':
        final store = _tasks.personal;
        if (store is! DesktopTaskStore) return null;
        final db = store.repository.database;
        final entry = await (db.select(
          db.idempotencyEntriesTask,
        )..where((r) => r.key.equals('desktop-task:$op'))).getSingleOrNull();
        if (entry == null) return null;
        final parts = entry.resultId.split(':');
        if (parts.length != 3) return null;
        final item = int.tryParse(parts[1]) ?? 0;
        final version = int.tryParse(parts[2]) ?? 0;
        final text = _taskText(title, body, data['start'] as String?);
        final digest = taskDigest(['create', null, null, 0, text]);
        if (item <= 0 ||
            version <= 0 ||
            entry.resultId != '$digest:$item:$version') {
          return null;
        }
        return item.toString();
      case 'note':
        final target = _uuid.v5(id, 'noteId');
        final db = _notes.database;
        final receipt =
            await (db.select(db.writeLedgerRecords)..where(
                  (r) => r.operationId.equals('plan:desktop-note-$op:0'),
                ))
                .getSingleOrNull();
        final json = _noteLedgerJson(step, target, title, body);
        if (receipt == null ||
            receipt.status != 'committed' ||
            receipt.recordIdsJson != jsonEncode([target]) ||
            receipt.readBackHash !=
                sha256.convert(utf8.encode(json)).toString()) {
          return null;
        }
        return target;
      case 'work':
      case 'revise':
        final target = data['workId'] as String? ?? _uuid.v5(id, 'workId');
        return _workReceipt(target, op, step, '$title\n$body');
      default:
        return null;
    }
  }

  Future<String?> _workReceipt(
    String target,
    String op,
    FrozenStep step,
    String text,
  ) async {
    // Windows binds work to the lead registry scope, not the chat persona.
    final owner = DesktopLeads.scopeFor(
      channel: _work.channel,
      user: _work.user,
    );
    final scope = (account: owner.account, persona: owner.persona);
    final receipt =
        await (_db.select(_db.workReceipts)..where(
              (r) =>
                  r.accountKey.equals(scope.account) &
                  r.personaKey.equals(scope.persona) &
                  r.workId.equals(target) &
                  r.commandId.equals(op),
            ))
            .getSingleOrNull();
    final base = step.baseVersion ?? 0;
    if (receipt == null ||
        receipt.outcome != MutationStatus.applied.name ||
        receipt.recordVersion != base + 1) {
      return null;
    }
    final key = (scope: scope, workId: target);
    final state = await WorkIndex(_db, scope).read(key);
    if (state == null || state.version < receipt.recordVersion) return null;
    final actor = Actor(scope, state.ownerId, WorkRole.owner);
    // Later edits can change both revision and stage. Reconstruct the
    // original command using the retained revision and its prior notice.
    final source = 'desktop/${step.operation}';
    for (final rev in [state.current, ...state.history]) {
      final prior = rev.rev - 1;
      if (rev.sourceRef != source ||
          rev.parts['work']?.textRef != text ||
          (prior == 0) != (base == 0)) {
        continue;
      }
      final command = WorkCommand(
        key,
        op,
        base,
        prior,
        source,
        SetRequirements([
          Part('work', text),
        ], reopen: state.progress.pastNotices.containsKey(prior)),
      );
      if (receipt.fingerprint == LocalWorkService.fingerprint(actor, command)) {
        return target;
      }
    }
    return null;
  }

  /// This receipt binds a window operation to the plan it decided. It records
  /// acceptance only. The actual record ID comes from commitStep's own receipt.
  /// A retry never takes over an outstanding or indeterminate claim.
  Future<_Claim?> _begin(
    String id,
    String action,
    String op,
    int expected, {
    LocalRpcIdentity? caller,
    Future<void> Function(PlanRow, FrozenStep)? authorize,
  }) => _db.transaction(() async {
    final (:plan, :step, row: _) = await _load(id);
    if (expected != 1) throw LocalRpcError.conflict;
    final key = 'plan:desktop-decision-$op:0';
    final target = jsonEncode([id]);
    final prior = await _receipt(key);
    if (prior != null) {
      if (prior.status != 'committed' ||
          prior.recordIdsJson != target ||
          plan.status == 'proposed' ||
          (plan.status == 'cancelled') != (action == 'cancel')) {
        throw LocalRpcError.conflict;
      }
      return null;
    }
    if (plan.status != 'proposed') throw LocalRpcError.conflict;

    _Claim? acquired;
    if (action == 'cancel') {
      if (!await _store.cancel(id)) throw LocalRpcError.conflict;
    } else {
      if (authorize != null) await authorize(plan, step);
      await _checkPrerequisites(caller, step);
      if (step.payload.containsKey('materials')) {
        await _notes.materialStore.checkPending(_stepMaterials(step));
      }
      if (!await _store.confirm(id)) throw LocalRpcError.conflict;
      final owner = ExecutorGeneration(
        engineBootId: _boot,
        generation: ++_generation,
      ).wire;
      final claim = await _store.claimNext(
        planId: id,
        executorGeneration: owner,
        expectedPayloadHash: plan.payloadHash,
      );
      if (!claim.granted ||
          claim.claimedBy != owner ||
          claim.stepIndex != step.stepIndex ||
          claim.operationId != step.operationId(id) ||
          claim.specJson != CanonicalJson.encode(step.payload)) {
        throw LocalRpcError.conflict;
      }
      acquired = (step: step, owner: owner);
    }
    await _db
        .into(_db.writeLedgerPartner)
        .insert(
          WriteLedgerPartnerCompanion.insert(
            operationId: key,
            status: 'committed',
            recordIdsJson: target,
            at: _clock().toUtc().toIso8601String(),
          ),
        );
    return acquired;
  });

  Future<void> _execute(
    LocalRpcIdentity caller,
    String id,
    _Claim claim,
  ) async {
    final (:step, :owner) = claim;
    final List<String> records;
    String? previous;
    try {
      final ids = step.payload['fileIds'];
      if (step.module == 'revise' && ids is List) {
        if (onRevision == null || originals == null) {
          throw LocalRpcError.unavailable;
        }
        previous = await originals!(
          step.payload['workId'] as String,
          ids.cast<String>(),
        );
      }
      records = step.module == 'collection'
          ? await _saveCollection(caller, id, step)
          : _isBatch(step)
          ? (await _batch(id, step).create(caller, _clock)).ids
          : step.payload.containsKey('recipientName')
          ? [await _createAssigned(caller, id, step)]
          : [await _create(caller, id, step)];
    } catch (_) {
      await _discardMaterialStagesFor(step);
      final lost = await _store.failStep(
        planId: id,
        stepIndex: step.stepIndex,
        claimedBy: owner,
        code: 'desktop_create_failed',
      );
      if (lost != null) throw LocalRpcError.conflict;
      return;
    }
    // The domain has already committed. A lost claim, storage error or
    // scheduler error cannot undo that fact or authorize a second creation.
    try {
      final lost = await _store.commitStep(
        planId: id,
        stepIndex: step.stepIndex,
        claimedBy: owner,
        recordIds: records,
      );
      if (lost != null) throw LocalRpcError.conflict;
    } catch (_) {
      _unrecordedClaims.add(owner);
      rethrow;
    }
    if (previous != null) {
      onRevision!(records.single, step.baseVersion! + 1, previous);
    } else if (step.module == 'work' || step.module == 'revise') {
      _onWork(records.single);
    }
  }

  Future<String> _create(
    LocalRpcIdentity caller,
    String id,
    FrozenStep step,
  ) async {
    // The local RPC only accepts simple identifiers. Derive stable UUIDs from
    // the shell's step identity, never from model text or window retry IDs.
    final op = _operationId(id, step);
    final create = {'operationId': op, 'expectedVersion': 0};
    final data = step.payload;
    final title = data['title'] as String;
    final body = data['body'] as String;
    final RpcValues result;
    final String field;
    String? target;
    switch (step.module) {
      case 'task':
        field = 'itemId';
        result = await _tasks.handle(caller, 'checklist.change', {
          ...create,
          'action': 'create',
          'listId': 'inbox',
          'text': _taskText(title, body, data['start'] as String?),
        });
      case 'note':
        field = 'noteId';
        target = _uuid.v5(id, field);
        result = await _savePlanNote(caller, step, op, target, title, body);
      case 'work':
      case 'revise':
        field = 'workId';
        target = data['workId'] as String? ?? _uuid.v5(id, field);
        result = await _work.handle(caller, 'work.intent', {
          ...create,
          field: target,
          'action': step.module == 'revise' ? 'update' : 'create',
          if (step.baseVersion != null) 'expectedVersion': step.baseVersion,
          'text': '$title\n$body',
        });
        if (result['outcome'] != 'applied' &&
            result['outcome'] != 'duplicate') {
          throw LocalRpcError.failed;
        }
      default:
        throw LocalRpcError.forbidden;
    }
    final record = result[field];
    final version = result['version'];
    if (result['operationId'] != op ||
        result['receiptId'] != op ||
        version is! int ||
        version <= 0 ||
        record is! String ||
        !_identifier.hasMatch(record) ||
        (target != null && target != record)) {
      throw LocalRpcError.invalidResult;
    }
    return record;
  }
}

String _operationId(String id, FrozenStep step) =>
    _uuid.v5(id, step.operationId(id));

FrozenStep _draft(RpcValues source, {bool internalWork = false}) {
  final kind = source['kind'];
  if (source.containsKey('items')) {
    if (kind != 'task' || source.length != 2) throw const FormatException();
    final batch = TodoBatch.parse(source['items']);
    return FrozenStep(
      stepIndex: 0,
      domain: 'task',
      module: 'task',
      operation: 'createBatch',
      payload: {'kind': 'task', 'items': batch.items},
    );
  }
  final brief = source['briefTicket'];
  final after = source['afterPlans'];
  final recipient = source['recipientId'];
  final recipientName = source['recipientName'];
  final mandate = source['mandate'];
  final grouped =
      source.containsKey('briefTicket') || source.containsKey('afterPlans');
  if (grouped &&
      (!internalWork ||
          kind != 'work' ||
          brief is! String ||
          recipientName != null &&
              (recipientName is! String || recipientName.trim().isEmpty) ||
          (recipient != null || mandate != null) &&
              (recipientName == null ||
                  recipient is! String ||
                  !_identifier.hasMatch(recipient) ||
                  mandate is! int ||
                  mandate < 0) ||
          !RegExp(r'^wbrief_[a-f0-9]{32}$').hasMatch(brief) ||
          after is! List ||
          after.length >= DesktopWorkBrief.maxItems ||
          after.toSet().length != after.length ||
          after.any((x) => x is! String || !_identifier.hasMatch(x)))) {
    throw const FormatException();
  }
  final revise = kind == 'revise';
  final collection = kind == 'collection';
  final allowed = {
    'kind',
    'title',
    'body',
    if (!collection) 'start',
    if (revise) ...{'workId', 'workVersion', 'fileIds'},
    if (grouped) ...{
      'briefTicket',
      'afterPlans',
      'recipientName',
      'recipientId',
      'mandate',
    },
    if (kind == 'note' || collection) 'materials',
    if (collection) _collectionProofKey,
  };
  final id = source['workId'];
  final version = source['workVersion'];
  if (revise &&
      (id is! String ||
          !_identifier.hasMatch(id) ||
          version is! int ||
          version < 1)) {
    throw const FormatException();
  }
  final ids = source['fileIds'];
  if (ids != null &&
      (ids is! List ||
          ids.isEmpty ||
          ids.length > 8 ||
          ids.any((id) => id is! String || !_identifier.hasMatch(id)))) {
    throw const FormatException();
  }
  final rawTitle = source['title'];
  final body = source['body'];
  final start = source['start'];
  if (!allowed.containsAll(source.keys) ||
      kind is! String ||
      rawTitle is! String ||
      rawTitle.length > 256 ||
      rawTitle.trim().isEmpty ||
      rawTitle.contains(RegExp(r'[\r\n\x00]')) ||
      body is! String ||
      body.length > 32768 ||
      body.trim().isEmpty ||
      body.contains('\x00') ||
      (source.containsKey('start') &&
          (kind != 'task' || start is! String || !validTodoStart(start)))) {
    throw const FormatException();
  }
  final materials = _draftMaterials(source, kind, body);
  final collectionProof = collection
      ? _collectionDraftProof(source, materials)
      : null;
  final domain = switch (kind) {
    'task' => 'task',
    'note' => 'records',
    'collection' => 'records',
    'work' || 'revise' => 'partner',
    _ => throw const FormatException(),
  };
  final title = rawTitle.trim();
  final payload = <String, Object?>{
    'kind': kind,
    'title': title,
    'body': body,
    'start': ?start,
    'workId': ?id,
    'workVersion': ?version,
    if (grouped) ...{
      'briefTicket': brief,
      'afterPlans': after,
      'recipientName': ?recipientName,
      'recipientId': ?recipient,
      'mandate': ?mandate,
    },
    'fileIds': ?ids,
    'materials': ?_wireMaterials(materials),
    _collectionProofKey: ?collectionProof,
  };
  // Bound the escaped UTF-8 card and note receipt, plus the actual task JSON
  // and work text. Reject overflows before asking the user to approve them.
  if (utf8.encode(jsonEncode(payload)).length > 48 * 1024 - 128 ||
      (kind == 'task' &&
          _taskText(title, body, start as String?).length > 32768) ||
      (domain == 'partner' && title.length + 1 + body.length > 32768)) {
    throw const FormatException();
  }
  return FrozenStep(
    stepIndex: 0,
    domain: domain,
    module: kind,
    operation: revise ? 'update' : 'create',
    baseVersion: version as int?,
    payload: payload,
  );
}

String _taskText(String title, String body, String? start) => jsonEncode({
  'title': title,
  'content': body,
  'priority': 'medium',
  'start': start == null ? null : DateTime.parse(start).millisecondsSinceEpoch,
  'end': null,
  'recurrence': null,
  'group': null,
  'parent': null,
});
