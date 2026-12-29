import 'dart:convert';

import 'package:drift/drift.dart';

import '../../core/work/work_types.dart';
import 'databases.dart';
import 'work_coordination_rows.dart';
import 'work_links.dart' show SourceKey;

export 'work_coordination_rows.dart';

part 'work_coordination_store_records.dart';
part 'work_coordination_store_snapshot.dart';

typedef CoordinationRecordStore = PartnerWorkCoordinationRecords;
typedef CoordinationSnapshotStore = PartnerWorkCoordinationSnapshot;

/// Partner-private coordination facts.
///
/// Tables are created lazily beside the existing work graph so this slice does
/// not change the generated Drift schema or any shared schema version. Every
/// method is scoped by the canonical account and active persona.
abstract final class PartnerWorkCoordinationStore {
  static const String receiptsTable = 'partner_work_coordination_receipts';
  static const String eventsTable = 'partner_work_coordination_events';
  static const String membersTable = 'partner_work_coordination_members';
  static const String assignmentsTable =
      'partner_work_coordination_assignments';
  static const String transfersTable = 'partner_work_coordination_transfers';
  static const String approvalsTable = 'partner_work_coordination_approvals';
  static const String messagesTable = 'partner_work_coordination_messages';

  static Future<void> ensure(PartnerDatabase database) async {
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $receiptsTable ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'action_id TEXT NOT NULL, '
      'fingerprint TEXT NOT NULL, '
      'status TEXT NOT NULL, '
      'current_version INTEGER NOT NULL, '
      'reason TEXT, '
      'changed_ids_json TEXT NOT NULL, '
      'created_at INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, action_id)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $eventsTable ('
      'sequence INTEGER PRIMARY KEY AUTOINCREMENT, '
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'work_id TEXT NOT NULL, '
      'revision INTEGER NOT NULL, '
      'action_id TEXT NOT NULL, '
      'verb TEXT NOT NULL, '
      'sender TEXT NOT NULL, '
      'recipient TEXT NOT NULL, '
      'access_scope_json TEXT NOT NULL, '
      'payload_ref TEXT NOT NULL, '
      'payload_digest TEXT NOT NULL, '
      'role TEXT, '
      'parent_assignment_id TEXT, '
      'channels_json TEXT NOT NULL, '
      'result_source_json TEXT, '
      'native_request TEXT, '
      'evidence_ref TEXT, '
      'outcome TEXT NOT NULL, '
      'reason TEXT, '
      'created_at INTEGER NOT NULL, '
      'UNIQUE (account_key, persona_key, action_id)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $membersTable ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'work_id TEXT NOT NULL, '
      'member_id TEXT NOT NULL, '
      'role TEXT NOT NULL, '
      'status TEXT NOT NULL, '
      'discussion_access INTEGER NOT NULL, '
      'private_chat_access INTEGER NOT NULL, '
      'approval_access INTEGER NOT NULL, '
      'write_access INTEGER NOT NULL, '
      'material_refs_json TEXT NOT NULL, '
      'updated_at INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, work_id, member_id)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $assignmentsTable ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'work_id TEXT NOT NULL, '
      'assignment_id TEXT NOT NULL, '
      'revision INTEGER NOT NULL, '
      'lead_id TEXT NOT NULL, '
      'executor TEXT NOT NULL, '
      'role TEXT NOT NULL, '
      'parent_assignment_id TEXT, '
      'channels_json TEXT NOT NULL, '
      'payload_ref TEXT NOT NULL, '
      'payload_digest TEXT NOT NULL, '
      'status TEXT NOT NULL, '
      'result_source_json TEXT, '
      'result_ref TEXT, '
      'native_request TEXT, '
      'result_digest TEXT, '
      'reviewer TEXT, '
      'review_basis_json TEXT NOT NULL, '
      'review_outcome TEXT, '
      'transfer_status TEXT, '
      'created_at INTEGER NOT NULL, '
      'updated_at INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, work_id, assignment_id)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $transfersTable ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'work_id TEXT NOT NULL, '
      'action_id TEXT NOT NULL, '
      'assignment_id TEXT NOT NULL, '
      'revision INTEGER NOT NULL, '
      'from_executor TEXT NOT NULL, '
      'to_executor TEXT NOT NULL, '
      'old_writer_can_write INTEGER NOT NULL, '
      'outcome_known INTEGER NOT NULL, '
      'prior_action_effective INTEGER NOT NULL, '
      'approval_refs_json TEXT NOT NULL, '
      'status TEXT NOT NULL, '
      'write_allowed INTEGER NOT NULL, '
      'approval_transferred INTEGER NOT NULL, '
      'requires_fresh_approval INTEGER NOT NULL, '
      'created_at INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, action_id)'
      ')',
    );
    await database.customStatement(
      'CREATE INDEX IF NOT EXISTS idx_work_coordination_events_work '
      'ON $eventsTable (account_key, persona_key, work_id, sequence)',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $approvalsTable ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'approval_id TEXT NOT NULL, '
      'action_id TEXT NOT NULL, '
      'approver_id TEXT NOT NULL, '
      'verb TEXT NOT NULL, '
      'assignment_id TEXT NOT NULL, '
      'revision INTEGER NOT NULL, '
      'layer TEXT NOT NULL, '
      'recipient TEXT NOT NULL, '
      'payload_ref TEXT NOT NULL, '
      'payload_digest TEXT NOT NULL, '
      'material_refs_json TEXT NOT NULL, '
      'created_at INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, approval_id)'
      ')',
    );
    await database.customStatement(
      'CREATE INDEX IF NOT EXISTS idx_work_coordination_assignments_executor '
      'ON $assignmentsTable '
      '(account_key, persona_key, work_id, executor, revision)',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $messagesTable ('
      'sequence INTEGER PRIMARY KEY AUTOINCREMENT, '
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'work_id TEXT NOT NULL, '
      'message_id TEXT NOT NULL, '
      'action_id TEXT NOT NULL, '
      'revision INTEGER NOT NULL, '
      'audience TEXT NOT NULL, '
      'sender TEXT NOT NULL, '
      'sender_role TEXT NOT NULL, '
      'recipient TEXT, '
      'kind TEXT NOT NULL, '
      'body TEXT NOT NULL, '
      'material_refs_json TEXT NOT NULL, '
      'created_at INTEGER NOT NULL, '
      'UNIQUE (account_key, persona_key, action_id)'
      ')',
    );
    await database.customStatement(
      'CREATE INDEX IF NOT EXISTS idx_work_coordination_messages_work '
      'ON $messagesTable (account_key, persona_key, work_id, sequence)',
    );
  }

  static Future<void> insertEvent({
    required PartnerDatabase database,
    required WorkScope scope,
    required String workId,
    required int revision,
    required String actionId,
    required String verb,
    required String sender,
    required String recipient,
    required Map<String, String> accessScope,
    required String payloadRef,
    required String payloadDigest,
    required String? role,
    required String? parentAssignmentId,
    required Iterable<String> channels,
    required SourceKey? resultSource,
    required String? nativeRequest,
    required String? evidenceRef,
    required String outcome,
    required String? reason,
    required DateTime now,
  }) async {
    await database.customStatement(
      'INSERT OR IGNORE INTO $eventsTable ('
      'account_key, persona_key, work_id, revision, action_id, verb, sender, '
      'recipient, access_scope_json, payload_ref, payload_digest, role, '
      'parent_assignment_id, channels_json, result_source_json, '
      'native_request, evidence_ref, outcome, reason, created_at'
      ') VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        scope.account,
        scope.persona,
        workId,
        revision,
        actionId,
        verb,
        sender,
        recipient,
        jsonEncode(accessScope),
        payloadRef,
        payloadDigest,
        role,
        parentAssignmentId,
        jsonEncode(channels.toSet().toList()..sort()),
        resultSource == null ? null : jsonEncode(_sourceJson(resultSource)),
        nativeRequest,
        evidenceRef,
        outcome,
        reason,
        now.microsecondsSinceEpoch,
      ],
    );
  }

  static Future<bool> leadIsActive({
    required PartnerDatabase database,
    required WorkScope scope,
    required String leadId,
    String? rosterAccount,
  }) async {
    try {
      final row = await database
          .customSelect(
            'SELECT status FROM partner_leads '
            'WHERE account_key = ? AND persona_key = ? AND lead_id = ?',
            variables: <Variable<Object>>[
              Variable<String>(rosterAccount ?? scope.account),
              Variable<String>(scope.persona),
              Variable<String>(leadId),
            ],
          )
          .getSingleOrNull();
      return row?.data['status'] == 'active';
    } on Object {
      return false;
    }
  }
}

CoordinationStoredMember _member(QueryRow row) {
  return CoordinationStoredMember(
    memberId: _text(row.data['member_id']),
    role: _text(row.data['role']),
    status: _text(row.data['status']),
    discussion: _bool(row.data['discussion_access']),
    privateChat: _bool(row.data['private_chat_access']),
    approval: _bool(row.data['approval_access']),
    writeAccess: _bool(row.data['write_access']),
    materialRefs: _strings(row.data['material_refs_json']),
    updatedAt: _date(row.data['updated_at']),
  );
}

CoordinationStoredAssignment _assignment(QueryRow row) {
  return CoordinationStoredAssignment(
    assignmentId: _text(row.data['assignment_id']),
    revision: _int(row.data['revision']),
    leadId: _text(row.data['lead_id']),
    executor: _text(row.data['executor']),
    role: _text(row.data['role']),
    parentAssignmentId: _optional(row.data['parent_assignment_id']),
    channels: _strings(row.data['channels_json']),
    payloadRef: _text(row.data['payload_ref']),
    payloadDigest: _text(row.data['payload_digest']),
    status: _text(row.data['status']),
    resultSource: _source(row.data['result_source_json']),
    resultRef: _optional(row.data['result_ref']),
    nativeRequest: _optional(row.data['native_request']),
    resultDigest: _optional(row.data['result_digest']),
    reviewer: _optional(row.data['reviewer']),
    reviewBasisRefs: _strings(row.data['review_basis_json']),
    reviewOutcome: _optional(row.data['review_outcome']),
    transferStatus: _optional(row.data['transfer_status']),
    createdAt: _date(row.data['created_at']),
    updatedAt: _date(row.data['updated_at']),
  );
}

CoordinationStoredTransfer _transfer(QueryRow row) {
  return CoordinationStoredTransfer(
    actionId: _text(row.data['action_id']),
    assignmentId: _text(row.data['assignment_id']),
    revision: _int(row.data['revision']),
    fromExecutor: _text(row.data['from_executor']),
    toExecutor: _text(row.data['to_executor']),
    oldWriterCanWrite: _bool(row.data['old_writer_can_write']),
    outcomeKnown: _bool(row.data['outcome_known']),
    priorActionEffective: _bool(row.data['prior_action_effective']),
    approvalRefs: _strings(row.data['approval_refs_json']),
    status: _text(row.data['status']),
    writeAllowed: _bool(row.data['write_allowed']),
    approvalTransferred: _bool(row.data['approval_transferred']),
    requiresFreshApproval: _bool(row.data['requires_fresh_approval']),
    createdAt: _date(row.data['created_at']),
  );
}

CoordinationStoredEvent _event(QueryRow row) {
  return CoordinationStoredEvent(
    sequence: _int(row.data['sequence']),
    actionId: _text(row.data['action_id']),
    verb: _text(row.data['verb']),
    revision: _int(row.data['revision']),
    sender: _text(row.data['sender']),
    recipient: _text(row.data['recipient']),
    payloadRef: _text(row.data['payload_ref']),
    payloadDigest: _text(row.data['payload_digest']),
    channels: _strings(row.data['channels_json']),
    resultSource: _source(row.data['result_source_json']),
    nativeRequest: _optional(row.data['native_request']),
    evidenceRef: _optional(row.data['evidence_ref']),
    outcome: _text(row.data['outcome']),
    reason: _optional(row.data['reason']),
    createdAt: _date(row.data['created_at']),
  );
}

CoordinationStoredApproval _approval(QueryRow row) {
  return CoordinationStoredApproval(
    approvalId: _text(row.data['approval_id']),
    approverId: _text(row.data['approver_id']),
    verb: _text(row.data['verb']),
    assignmentId: _text(row.data['assignment_id']),
    revision: _int(row.data['revision']),
    layer: _text(row.data['layer']),
    recipient: _text(row.data['recipient']),
    payloadRef: _text(row.data['payload_ref']),
    payloadDigest: _text(row.data['payload_digest']),
    materialRefs: _strings(row.data['material_refs_json']),
    actionId: _text(row.data['action_id']),
    createdAt: _date(row.data['created_at']),
  );
}

CoordinationStoredMessage _message(QueryRow row) {
  return CoordinationStoredMessage(
    sequence: _int(row.data['sequence']),
    messageId: _text(row.data['message_id']),
    actionId: _text(row.data['action_id']),
    revision: _int(row.data['revision']),
    audience: _text(row.data['audience']),
    sender: _text(row.data['sender']),
    senderRole: _text(row.data['sender_role']),
    recipient: _optional(row.data['recipient']),
    kind: _text(row.data['kind']),
    body: _text(row.data['body']),
    materialRefs: _strings(row.data['material_refs_json']),
    createdAt: _date(row.data['created_at']),
  );
}

List<String> _sourceJson(SourceKey source) => <String>[
  source.provider,
  source.account,
  source.device,
  source.service,
];

SourceKey? _source(Object? raw) {
  if (raw is! String || raw.isEmpty) return null;
  try {
    final values = (jsonDecode(raw) as List<dynamic>).cast<String>();
    if (values.length != 4) return null;
    return (
      provider: values[0],
      account: values[1],
      device: values[2],
      service: values[3],
    );
  } on Object {
    return null;
  }
}

MutationStatus _status(Object? raw) {
  final value = _optional(raw);
  return MutationStatus.values.firstWhere(
    (status) => status.name == value,
    orElse: () => MutationStatus.conflict,
  );
}

String _text(Object? raw) => raw is String ? raw : '';

String? _optional(Object? raw) {
  if (raw is! String) return null;
  final value = raw.trim();
  return value.isEmpty ? null : value;
}

int _int(Object? raw) => raw is int ? raw : 0;

bool _bool(Object? raw) => raw == 1 || raw == true;

List<String> _strings(Object? raw) {
  if (raw is! String || raw.isEmpty) return const <String>[];
  try {
    return List<String>.unmodifiable(
      (jsonDecode(raw) as List<dynamic>).whereType<String>(),
    );
  } on Object {
    return const <String>[];
  }
}

DateTime _date(Object? raw) =>
    DateTime.fromMicrosecondsSinceEpoch(_int(raw), isUtc: true);
