/// 问询、业务动作合并与答复表的读写。
library;

import 'dart:convert';

import 'package:drift/drift.dart' show QueryRow, Variable;

import '../../../data/db/databases.dart';
import '../domain/lead_dialogue_models.dart';
import '../domain/lead_models.dart';
import 'lead_domain_schema.dart';

final class LeadConsultationStore {
  LeadConsultationStore(this._database, this._scope);

  final PartnerDatabase _database;
  final LeadScope _scope;

  List<Variable<Object>> _scopeArgs() => <Variable<Object>>[
    Variable<String>(_scope.account),
    Variable<String>(_scope.persona),
  ];

  Future<String?> actionRequestId(String actionId) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT request_id FROM ${LeadDomainSchema.consultationActions} '
          'WHERE account_key = ? AND persona_key = ? AND action_id = ?',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(actionId),
          ],
        )
        .getSingleOrNull();
    final Object? value = row?.data['request_id'];
    return value is String ? value : null;
  }

  Future<void> recordAction(
    String actionId,
    String requestId,
    DateTime now,
  ) async {
    await _database.customStatement(
      'INSERT OR IGNORE INTO ${LeadDomainSchema.consultationActions} '
      '(account_key, persona_key, action_id, request_id, created_at) '
      'VALUES (?, ?, ?, ?, ?)',
      <Object?>[
        _scope.account,
        _scope.persona,
        actionId,
        requestId,
        now.toUtc().microsecondsSinceEpoch,
      ],
    );
  }

  Future<int> countActions() async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT COUNT(*) AS total FROM '
          '${LeadDomainSchema.consultationActions} '
          'WHERE account_key = ? AND persona_key = ?',
          variables: _scopeArgs(),
        )
        .getSingleOrNull();
    return row?.data['total'] is int ? row!.data['total'] as int : 0;
  }

  Future<Consultation?> readConsultation(String requestId) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.consultations} '
          'WHERE account_key = ? AND persona_key = ? AND request_id = ?',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(requestId),
          ],
        )
        .getSingleOrNull();
    return row == null ? null : _consultationFromRow(row);
  }

  Future<Consultation?> findOpenMatching({
    required String workId,
    required int rev,
    required String recipient,
    required String questionKey,
  }) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.consultations} '
          'WHERE account_key = ? AND persona_key = ? AND work_id = ? '
          'AND rev = ? AND recipient = ? AND question_key = ? '
          "AND state NOT IN ('verified', 'cancelled') "
          'ORDER BY created_at ASC LIMIT 1',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(workId),
            Variable<int>(rev),
            Variable<String>(recipient),
            Variable<String>(questionKey),
          ],
        )
        .getSingleOrNull();
    return row == null ? null : _consultationFromRow(row);
  }

  Future<void> insertConsultation(Consultation value) async {
    await _database.customStatement(
      'INSERT INTO ${LeadDomainSchema.consultations} '
      '(account_key, persona_key, request_id, work_id, rev, part_id, '
      'execution_generation, initiator, recipient, parent_id, root_id, kind, '
      'originals_json, materials_json, visibility, state, due_at, action_id, '
      'question_key, created_at, updated_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        _scope.account,
        _scope.persona,
        value.requestId,
        value.workId,
        value.rev,
        value.partId,
        value.executionGeneration,
        value.initiator,
        value.recipient,
        value.parentId,
        value.rootId,
        value.kind.wireValue,
        jsonEncode(
          value.originals
              .map((ConsultationOriginal entry) => entry.toJson())
              .toList(growable: false),
        ),
        jsonEncode(
          value.materials
              .map((ConsultationMaterial entry) => entry.toJson())
              .toList(growable: false),
        ),
        value.visibility.wireValue,
        value.state.wireValue,
        value.dueAt?.toUtc().microsecondsSinceEpoch,
        value.actionId,
        value.questionKey,
        value.createdAt.toUtc().microsecondsSinceEpoch,
        value.updatedAt.toUtc().microsecondsSinceEpoch,
      ],
    );
  }

  Future<void> updateConsultationState(
    String requestId,
    ConsultationState state,
    DateTime now,
  ) async {
    await _database.customStatement(
      'UPDATE ${LeadDomainSchema.consultations} '
      'SET state = ?, updated_at = ? '
      'WHERE account_key = ? AND persona_key = ? AND request_id = ?',
      <Object?>[
        state.wireValue,
        now.toUtc().microsecondsSinceEpoch,
        _scope.account,
        _scope.persona,
        requestId,
      ],
    );
  }

  Future<int> carryOpenToGeneration(
    String workId,
    String? partId,
    int generation,
    DateTime now,
  ) async {
    final int before = await _database.customUpdate(
      'UPDATE ${LeadDomainSchema.consultations} '
      'SET execution_generation = ?, updated_at = ? '
      'WHERE account_key = ? AND persona_key = ? AND work_id = ? '
      "AND state NOT IN ('verified', 'cancelled') "
      'AND (part_id IS NULL OR part_id = ?)',
      variables: <Variable<Object>>[
        Variable<int>(generation),
        Variable<int>(now.toUtc().microsecondsSinceEpoch),
        ..._scopeArgs(),
        Variable<String>(workId),
        Variable<String>(partId ?? ''),
      ],
    );
    return before;
  }

  Future<List<Consultation>> consultationsForWork(String workId) async {
    final List<QueryRow> rows = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.consultations} '
          'WHERE account_key = ? AND persona_key = ? AND work_id = ? '
          'ORDER BY created_at ASC, request_id ASC',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(workId),
          ],
        )
        .get();
    return rows.map(_consultationFromRow).toList(growable: false);
  }

  Future<List<Consultation>> openConsultationsForLead(String leadId) async {
    final List<QueryRow> rows = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.consultations} '
          'WHERE account_key = ? AND persona_key = ? '
          'AND (recipient = ? OR initiator = ?) '
          "AND state NOT IN ('verified', 'cancelled') "
          'ORDER BY created_at ASC',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(leadId),
            Variable<String>(leadId),
          ],
        )
        .get();
    return rows.map(_consultationFromRow).toList(growable: false);
  }

  Future<ConsultationReply?> readReply(
    String requestId,
    String messageId,
  ) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.consultationReplies} '
          'WHERE account_key = ? AND persona_key = ? AND request_id = ? '
          'AND message_id = ?',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(requestId),
            Variable<String>(messageId),
          ],
        )
        .getSingleOrNull();
    return row == null ? null : _replyFromRow(row);
  }

  Future<void> insertReply(ConsultationReply reply) async {
    await _database.customStatement(
      'INSERT INTO ${LeadDomainSchema.consultationReplies} '
      '(account_key, persona_key, request_id, message_id, message_ref, '
      'by_ref, to_ref, body_ref, restricted, attachments_json, terminal, '
      'created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        _scope.account,
        _scope.persona,
        reply.requestId,
        reply.messageId,
        reply.messageRef,
        reply.byRef,
        reply.toRef,
        reply.bodyRef,
        reply.restricted ? 1 : 0,
        jsonEncode(
          reply.attachments
              .map((ConsultationMaterial entry) => entry.toJson())
              .toList(growable: false),
        ),
        reply.terminal ? 1 : 0,
        reply.createdAt.toUtc().microsecondsSinceEpoch,
      ],
    );
  }

  Future<List<ConsultationReply>> repliesFor(String requestId) async {
    final List<QueryRow> rows = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.consultationReplies} '
          'WHERE account_key = ? AND persona_key = ? AND request_id = ? '
          'ORDER BY created_at ASC, message_id ASC',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(requestId),
          ],
        )
        .get();
    return rows.map(_replyFromRow).toList(growable: false);
  }

  Future<int> countTerminalReplies(String requestId) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT COUNT(*) AS total FROM '
          '${LeadDomainSchema.consultationReplies} '
          'WHERE account_key = ? AND persona_key = ? AND request_id = ? '
          'AND terminal = 1',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(requestId),
          ],
        )
        .getSingleOrNull();
    return row?.data['total'] is int ? row!.data['total'] as int : 0;
  }

  Consultation _consultationFromRow(QueryRow row) {
    final Object? partId = row.data['part_id'];
    final Object? parentId = row.data['parent_id'];
    final Object? dueAt = row.data['due_at'];
    return Consultation(
      requestId: row.data['request_id'] as String,
      workId: row.data['work_id'] as String,
      rev: row.data['rev'] as int,
      partId: partId is String && partId.isNotEmpty ? partId : null,
      executionGeneration: row.data['execution_generation'] as int,
      initiator: row.data['initiator'] as String,
      recipient: row.data['recipient'] as String,
      parentId: parentId is String && parentId.isNotEmpty ? parentId : null,
      rootId: row.data['root_id'] as String,
      kind: ConsultationKind.fromWire(row.data['kind'] as String?),
      originals: _decodedList(
        row.data['originals_json'],
        ConsultationOriginal.fromJson,
      ),
      materials: _decodedList(
        row.data['materials_json'],
        ConsultationMaterial.fromJson,
      ),
      visibility: ConsultationVisibility.fromWire(
        row.data['visibility'] as String?,
      ),
      state: ConsultationState.fromWire(row.data['state'] as String?),
      dueAt: dueAt is int
          ? DateTime.fromMicrosecondsSinceEpoch(dueAt, isUtc: true)
          : null,
      actionId: row.data['action_id'] as String,
      questionKey: row.data['question_key'] as String,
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

  ConsultationReply _replyFromRow(QueryRow row) => ConsultationReply(
    requestId: row.data['request_id'] as String,
    messageId: row.data['message_id'] as String,
    messageRef: row.data['message_ref'] as String,
    byRef: row.data['by_ref'] as String,
    toRef: row.data['to_ref'] as String,
    bodyRef: row.data['body_ref'] as String,
    restricted: row.data['restricted'] == 1,
    attachments: _decodedList(
      row.data['attachments_json'],
      ConsultationMaterial.fromJson,
    ),
    terminal: row.data['terminal'] == 1,
    createdAt: DateTime.fromMicrosecondsSinceEpoch(
      row.data['created_at'] as int,
      isUtc: true,
    ),
  );

  List<T> _decodedList<T>(Object? raw, T? Function(Object?) decode) {
    if (raw is! String) return const <Never>[];
    try {
      final Object? value = jsonDecode(raw);
      if (value is! List) return const <Never>[];
      return value.map(decode).whereType<T>().toList(growable: false);
    } on FormatException {
      return const <Never>[];
    }
  }
}
