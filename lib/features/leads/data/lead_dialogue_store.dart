/// 对话、消息、执行代次与内容授权表的读写。
library;

import 'dart:convert';

import 'package:drift/drift.dart' show QueryRow, Variable;

import '../../../data/db/databases.dart';
import '../domain/lead_dialogue_models.dart';
import '../domain/lead_models.dart';
import 'lead_domain_schema.dart';

final class LeadDialogueStore {
  LeadDialogueStore(this._database, this._scope);

  final PartnerDatabase _database;
  final LeadScope _scope;

  List<Variable<Object>> _scopeArgs() => <Variable<Object>>[
    Variable<String>(_scope.account),
    Variable<String>(_scope.persona),
  ];

  Future<Dialogue?> ensureDialogue({
    required String dialogueId,
    required DialogueKind kind,
    String? leadId,
    required String addressKey,
    required List<String> participants,
    required DateTime now,
  }) async {
    await _database.customStatement(
      'INSERT OR IGNORE INTO ${LeadDomainSchema.dialogues} '
      '(account_key, persona_key, dialogue_id, kind, lead_id, address_key, '
      'participant_refs_json, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        _scope.account,
        _scope.persona,
        dialogueId,
        kind.wireValue,
        leadId,
        addressKey,
        jsonEncode(participants),
        now.toUtc().microsecondsSinceEpoch,
      ],
    );
    return readDialogue(dialogueId);
  }

  Future<Dialogue?> readDialogue(String dialogueId) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.dialogues} '
          'WHERE account_key = ? AND persona_key = ? AND dialogue_id = ?',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(dialogueId),
          ],
        )
        .getSingleOrNull();
    return row == null ? null : _dialogueFromRow(row);
  }

  Future<Dialogue?> dialogueForLead(String leadId) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.dialogues} '
          'WHERE account_key = ? AND persona_key = ? '
          "AND kind = 'lead' AND lead_id = ?",
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(leadId),
          ],
        )
        .getSingleOrNull();
    return row == null ? null : _dialogueFromRow(row);
  }

  Future<int> countDirectDialoguesForLead(String leadId) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT COUNT(*) AS total FROM ${LeadDomainSchema.dialogues} '
          'WHERE account_key = ? AND persona_key = ? '
          "AND kind = 'lead' AND lead_id = ?",
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(leadId),
          ],
        )
        .getSingleOrNull();
    return row?.data['total'] is int ? row!.data['total'] as int : 0;
  }

  Future<DialogueMessage?> readMessage(
    String dialogueId,
    String clientMessageId,
  ) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.dialogueMessages} '
          'WHERE account_key = ? AND persona_key = ? AND dialogue_id = ? '
          'AND client_message_id = ?',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(dialogueId),
            Variable<String>(clientMessageId),
          ],
        )
        .getSingleOrNull();
    return row == null ? null : _messageFromRow(row);
  }

  Future<List<DialogueMessage>> readMessages(String dialogueId) async {
    final List<QueryRow> rows = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.dialogueMessages} '
          'WHERE account_key = ? AND persona_key = ? AND dialogue_id = ? '
          'ORDER BY seq ASC, client_message_id ASC',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(dialogueId),
          ],
        )
        .get();
    return rows.map(_messageFromRow).toList(growable: false);
  }

  Future<int> nextSequence(String dialogueId) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT COALESCE(MAX(seq), 0) AS top FROM '
          '${LeadDomainSchema.dialogueMessages} '
          'WHERE account_key = ? AND persona_key = ? AND dialogue_id = ?',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(dialogueId),
          ],
        )
        .getSingleOrNull();
    final Object? top = row?.data['top'];
    return (top is int ? top : 0) + 1;
  }

  Future<void> insertMessage(DialogueMessage message) async {
    await _database.customStatement(
      'INSERT INTO ${LeadDomainSchema.dialogueMessages} '
      '(account_key, persona_key, dialogue_id, client_message_id, '
      'message_ref, seq, origin, body_ref, quote_ref, work_ref, created_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        _scope.account,
        _scope.persona,
        message.dialogueId,
        message.clientMessageId,
        message.messageRef,
        message.seq,
        message.origin,
        message.bodyRef,
        message.quoteRef,
        message.workRef,
        message.createdAt.toUtc().microsecondsSinceEpoch,
      ],
    );
  }

  Future<List<DialogueMessage>> messagesReferencingWork(String workId) async {
    final List<QueryRow> rows = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.dialogueMessages} '
          'WHERE account_key = ? AND persona_key = ? AND work_ref = ? '
          'ORDER BY created_at ASC',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(workId),
          ],
        )
        .get();
    return rows.map(_messageFromRow).toList(growable: false);
  }

  Future<ExecutionBinding?> latestBinding(String workId, String partId) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.executionBindings} '
          'WHERE account_key = ? AND persona_key = ? AND work_id = ? '
          'AND part_id = ? ORDER BY execution_generation DESC LIMIT 1',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(workId),
            Variable<String>(partId),
          ],
        )
        .getSingleOrNull();
    return row == null ? null : _bindingFromRow(row);
  }

  Future<List<ExecutionBinding>> bindingsFor(String workId) async {
    final List<QueryRow> rows = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.executionBindings} '
          'WHERE account_key = ? AND persona_key = ? AND work_id = ? '
          'ORDER BY execution_generation ASC',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(workId),
          ],
        )
        .get();
    return rows.map(_bindingFromRow).toList(growable: false);
  }

  Future<void> insertBinding(ExecutionBinding binding) async {
    await _database.customStatement(
      'INSERT INTO ${LeadDomainSchema.executionBindings} '
      '(account_key, persona_key, work_id, part_id, execution_generation, '
      'tool, session_ref, cursor, checkpoint_ref, state, created_at, '
      'updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        _scope.account,
        _scope.persona,
        binding.workId,
        binding.partId,
        binding.executionGeneration,
        binding.tool,
        binding.sessionRef,
        binding.cursor,
        binding.checkpointRef,
        binding.state,
        binding.createdAt.toUtc().microsecondsSinceEpoch,
        binding.updatedAt.toUtc().microsecondsSinceEpoch,
      ],
    );
  }

  Future<void> supersedeBinding(
    String workId,
    String partId,
    int generation,
    DateTime now,
  ) async {
    await _database.customStatement(
      'UPDATE ${LeadDomainSchema.executionBindings} '
      "SET state = 'superseded', updated_at = ? "
      'WHERE account_key = ? AND persona_key = ? AND work_id = ? '
      'AND part_id = ? AND execution_generation = ?',
      <Object?>[
        now.toUtc().microsecondsSinceEpoch,
        _scope.account,
        _scope.persona,
        workId,
        partId,
        generation,
      ],
    );
  }

  Future<void> writeGrant(
    String leadId,
    ConsultationAccess access,
    DateTime now,
  ) async {
    await _database.customStatement(
      'INSERT INTO ${LeadDomainSchema.contentGrants} '
      '(account_key, persona_key, lead_id, can_read_private, can_read_roster, '
      'can_read_restricted_attachments, updated_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(account_key, persona_key, lead_id) DO UPDATE SET '
      'can_read_private = excluded.can_read_private, '
      'can_read_roster = excluded.can_read_roster, '
      'can_read_restricted_attachments = '
      'excluded.can_read_restricted_attachments, '
      'updated_at = excluded.updated_at',
      <Object?>[
        _scope.account,
        _scope.persona,
        leadId,
        access.canReadPrivateBody ? 1 : 0,
        access.canReadRestrictedRoster ? 1 : 0,
        access.canReadRestrictedAttachments ? 1 : 0,
        now.toUtc().microsecondsSinceEpoch,
      ],
    );
  }

  Future<ConsultationAccess?> readGrant(String leadId) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.contentGrants} '
          'WHERE account_key = ? AND persona_key = ? AND lead_id = ?',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(leadId),
          ],
        )
        .getSingleOrNull();
    if (row == null) return null;
    final Object? privateBody = row.data['can_read_private'];
    return ConsultationAccess(
      canReadPrivateBody: privateBody == 1,
      canReadRestrictedRoster: row.data['can_read_roster'] == 1,
      canReadRestrictedAttachments:
          row.data['can_read_restricted_attachments'] == 1,
    );
  }

  Dialogue _dialogueFromRow(QueryRow row) {
    final Object? participants = row.data['participant_refs_json'];
    List<String> refs = const <String>[];
    if (participants is String) {
      try {
        final Object? decoded = jsonDecode(participants);
        if (decoded is List) {
          refs = decoded.whereType<String>().toList(growable: false);
        }
      } on FormatException {
        refs = const <String>[];
      }
    }
    final Object? leadId = row.data['lead_id'];
    return Dialogue(
      dialogueId: row.data['dialogue_id'] as String,
      kind: DialogueKind.fromWire(row.data['kind'] as String?),
      leadId: leadId is String && leadId.isNotEmpty ? leadId : null,
      addressKey: row.data['address_key'] as String,
      participantRefs: refs,
      createdAt: DateTime.fromMicrosecondsSinceEpoch(
        row.data['created_at'] as int,
        isUtc: true,
      ),
    );
  }

  DialogueMessage _messageFromRow(QueryRow row) {
    final Object? quote = row.data['quote_ref'];
    final Object? work = row.data['work_ref'];
    return DialogueMessage(
      dialogueId: row.data['dialogue_id'] as String,
      clientMessageId: row.data['client_message_id'] as String,
      messageRef: row.data['message_ref'] as String,
      seq: row.data['seq'] as int,
      origin: row.data['origin'] as String,
      bodyRef: row.data['body_ref'] as String,
      quoteRef: quote is String && quote.isNotEmpty ? quote : null,
      workRef: work is String && work.isNotEmpty ? work : null,
      createdAt: DateTime.fromMicrosecondsSinceEpoch(
        row.data['created_at'] as int,
        isUtc: true,
      ),
    );
  }

  ExecutionBinding _bindingFromRow(QueryRow row) => ExecutionBinding(
    workId: row.data['work_id'] as String,
    partId: row.data['part_id'] as String,
    executionGeneration: row.data['execution_generation'] as int,
    tool: row.data['tool'] as String,
    sessionRef: row.data['session_ref'] as String,
    cursor: row.data['cursor'] as String,
    checkpointRef: row.data['checkpoint_ref'] as String,
    state: row.data['state'] as String,
    createdAt: DateTime.fromMicrosecondsSinceEpoch(
      row.data['created_at'] as int,
      isUtc: true,
    ),
    updatedAt: DateTime.fromMicrosecondsSinceEpoch(
      row.data['updated_at'] as int,
      isUtc: true,
    ),
  );
}
