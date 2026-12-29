/// 主办代次投影、待移交记录、写者栅栏与外发闸门的读写。
library;

import 'dart:convert';

import 'package:drift/drift.dart' show QueryRow, Variable;

import '../../../data/db/databases.dart';
import '../domain/lead_models.dart';
import 'lead_domain_schema.dart';

final class LeadOwnerState {
  const LeadOwnerState({
    required this.workId,
    required this.ownerLeadId,
    required this.ownerGeneration,
    required this.acceptedRev,
    required this.updatedAt,
  });

  final String workId;
  final String ownerLeadId;
  final int ownerGeneration;
  final int acceptedRev;
  final DateTime updatedAt;
}

final class LeadOwnerTransferRecord {
  LeadOwnerTransferRecord({
    required this.transferId,
    required this.actionId,
    required this.workId,
    required Iterable<String> itemRefs,
    required this.fromLeadId,
    required this.toLeadId,
    required this.expectedOwnerGeneration,
    required this.state,
    required this.oldWriterStopped,
    required this.requiresVerification,
    required this.createdAt,
    required this.updatedAt,
  }) : itemRefs = List.unmodifiable(itemRefs);

  final String transferId;
  final String actionId;
  final String workId;
  final List<String> itemRefs;
  final String fromLeadId;
  final String toLeadId;
  final int expectedOwnerGeneration;
  final String state;
  final bool oldWriterStopped;
  final bool requiresVerification;
  final DateTime createdAt;
  final DateTime updatedAt;
}

final class LeadWriterResultRecord {
  const LeadWriterResultRecord({
    required this.workId,
    required this.resultId,
    required this.writerRef,
    required this.generation,
    required this.accepted,
    required this.reason,
    required this.recordedAt,
  });

  final String workId;
  final String resultId;
  final String writerRef;
  final int generation;
  final bool accepted;
  final String reason;
  final DateTime recordedAt;
}

final class LeadOwnershipStore {
  LeadOwnershipStore(this._database, this._scope);

  final PartnerDatabase _database;
  final LeadScope _scope;

  List<Variable<Object>> _scopeArgs() => <Variable<Object>>[
    Variable<String>(_scope.account),
    Variable<String>(_scope.persona),
  ];

  Future<LeadOwnerState?> readOwnerState(String workId) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.ownerStates} '
          'WHERE account_key = ? AND persona_key = ? AND work_id = ?',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(workId),
          ],
        )
        .getSingleOrNull();
    if (row == null) return null;
    return LeadOwnerState(
      workId: row.data['work_id'] as String,
      ownerLeadId: row.data['owner_lead_id'] as String,
      ownerGeneration: row.data['owner_generation'] as int,
      acceptedRev: row.data['accepted_rev'] as int,
      updatedAt: DateTime.fromMicrosecondsSinceEpoch(
        row.data['updated_at'] as int,
        isUtc: true,
      ),
    );
  }

  Future<void> writeOwnerState(LeadOwnerState state, DateTime now) async {
    await _database.customStatement(
      'INSERT INTO ${LeadDomainSchema.ownerStates} '
      '(account_key, persona_key, work_id, owner_lead_id, owner_generation, '
      'accepted_rev, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(account_key, persona_key, work_id) DO UPDATE SET '
      'owner_lead_id = excluded.owner_lead_id, '
      'owner_generation = excluded.owner_generation, '
      'accepted_rev = excluded.accepted_rev, '
      'updated_at = excluded.updated_at',
      <Object?>[
        _scope.account,
        _scope.persona,
        state.workId,
        state.ownerLeadId,
        state.ownerGeneration,
        state.acceptedRev,
        now.toUtc().microsecondsSinceEpoch,
      ],
    );
  }

  Future<LeadOwnerTransferRecord?> readTransfer(String transferId) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.ownerTransfers} '
          'WHERE account_key = ? AND persona_key = ? AND transfer_id = ?',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(transferId),
          ],
        )
        .getSingleOrNull();
    return row == null ? null : _transferFromRow(row);
  }

  Future<LeadOwnerTransferRecord?> transferByAction(String actionId) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.ownerTransfers} '
          'WHERE account_key = ? AND persona_key = ? AND action_id = ?',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(actionId),
          ],
        )
        .getSingleOrNull();
    return row == null ? null : _transferFromRow(row);
  }

  Future<LeadOwnerTransferRecord?> latestTransferForWork(String workId) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.ownerTransfers} '
          'WHERE account_key = ? AND persona_key = ? AND work_id = ? '
          'ORDER BY created_at DESC, transfer_id DESC LIMIT 1',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(workId),
          ],
        )
        .getSingleOrNull();
    return row == null ? null : _transferFromRow(row);
  }

  Future<void> insertTransfer(LeadOwnerTransferRecord value) async {
    await _database.customStatement(
      'INSERT INTO ${LeadDomainSchema.ownerTransfers} '
      '(account_key, persona_key, transfer_id, action_id, work_id, '
      'item_refs_json, from_lead_id, to_lead_id, expected_owner_generation, '
      'state, old_writer_stopped, requires_verification, created_at, '
      'updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        _scope.account,
        _scope.persona,
        value.transferId,
        value.actionId,
        value.workId,
        jsonEncode(value.itemRefs),
        value.fromLeadId,
        value.toLeadId,
        value.expectedOwnerGeneration,
        value.state,
        value.oldWriterStopped ? 1 : 0,
        value.requiresVerification ? 1 : 0,
        value.createdAt.toUtc().microsecondsSinceEpoch,
        value.updatedAt.toUtc().microsecondsSinceEpoch,
      ],
    );
  }

  Future<void> updateTransfer(
    LeadOwnerTransferRecord value,
    DateTime now,
  ) async {
    await _database.customStatement(
      'UPDATE ${LeadDomainSchema.ownerTransfers} SET state = ?, '
      'old_writer_stopped = ?, requires_verification = ?, updated_at = ? '
      'WHERE account_key = ? AND persona_key = ? AND transfer_id = ?',
      <Object?>[
        value.state,
        value.oldWriterStopped ? 1 : 0,
        value.requiresVerification ? 1 : 0,
        now.toUtc().microsecondsSinceEpoch,
        _scope.account,
        _scope.persona,
        value.transferId,
      ],
    );
  }

  Future<void> writeFence({
    required String workId,
    required int generation,
    required String writerRef,
    required bool fenced,
    required DateTime now,
  }) async {
    await _database.customStatement(
      'INSERT INTO ${LeadDomainSchema.writerFences} '
      '(account_key, persona_key, work_id, generation, writer_ref, fenced, '
      'updated_at) VALUES (?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(account_key, persona_key, work_id, generation) '
      'DO UPDATE SET writer_ref = excluded.writer_ref, '
      'fenced = excluded.fenced, updated_at = excluded.updated_at',
      <Object?>[
        _scope.account,
        _scope.persona,
        workId,
        generation,
        writerRef,
        fenced ? 1 : 0,
        now.toUtc().microsecondsSinceEpoch,
      ],
    );
  }

  Future<bool?> fenceFor(String workId, int generation) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT fenced FROM ${LeadDomainSchema.writerFences} '
          'WHERE account_key = ? AND persona_key = ? AND work_id = ? '
          'AND generation = ?',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(workId),
            Variable<int>(generation),
          ],
        )
        .getSingleOrNull();
    if (row == null) return null;
    return row.data['fenced'] == 1;
  }

  Future<LeadWriterResultRecord?> readWriterResult(
    String workId,
    String resultId,
  ) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.writerResults} '
          'WHERE account_key = ? AND persona_key = ? AND work_id = ? '
          'AND result_id = ?',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(workId),
            Variable<String>(resultId),
          ],
        )
        .getSingleOrNull();
    return row == null ? null : _writerResultFromRow(row);
  }

  Future<void> insertWriterResult(LeadWriterResultRecord value) async {
    await _database.customStatement(
      'INSERT INTO ${LeadDomainSchema.writerResults} '
      '(account_key, persona_key, work_id, result_id, writer_ref, generation, '
      'accepted, reason, recorded_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        _scope.account,
        _scope.persona,
        value.workId,
        value.resultId,
        value.writerRef,
        value.generation,
        value.accepted ? 1 : 0,
        value.reason,
        value.recordedAt.toUtc().microsecondsSinceEpoch,
      ],
    );
  }

  Future<void> writeSendGate({
    required String senderRef,
    required String channelRef,
    required String workId,
    required bool stopped,
    required DateTime now,
  }) async {
    await _database.customStatement(
      'INSERT INTO ${LeadDomainSchema.sendGates} '
      '(account_key, persona_key, sender_ref, channel_ref, work_id, stopped, '
      'updated_at) VALUES (?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(account_key, persona_key, sender_ref, channel_ref, work_id) '
      'DO UPDATE SET stopped = excluded.stopped, '
      'updated_at = excluded.updated_at',
      <Object?>[
        _scope.account,
        _scope.persona,
        senderRef,
        channelRef,
        workId,
        stopped ? 1 : 0,
        now.toUtc().microsecondsSinceEpoch,
      ],
    );
  }

  Future<bool> sendingStopped({
    required String senderRef,
    required String channelRef,
    required String workId,
  }) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT stopped FROM ${LeadDomainSchema.sendGates} '
          'WHERE account_key = ? AND persona_key = ? AND sender_ref = ? '
          'AND channel_ref = ? AND work_id = ?',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(senderRef),
            Variable<String>(channelRef),
            Variable<String>(workId),
          ],
        )
        .getSingleOrNull();
    return row?.data['stopped'] == 1;
  }

  Future<void> recordSendAttempt({
    required String senderRef,
    required String channelRef,
    required String workId,
    required bool authorized,
    required bool stopped,
    required bool sent,
    required String reason,
    required DateTime now,
  }) async {
    await _database.customStatement(
      'INSERT INTO ${LeadDomainSchema.sendAttempts} '
      '(account_key, persona_key, sender_ref, channel_ref, work_id, '
      'authorized, stopped, sent, reason, created_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        _scope.account,
        _scope.persona,
        senderRef,
        channelRef,
        workId,
        authorized ? 1 : 0,
        stopped ? 1 : 0,
        sent ? 1 : 0,
        reason,
        now.toUtc().microsecondsSinceEpoch,
      ],
    );
  }

  Future<int> actualSendCount() async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT COUNT(*) AS total FROM ${LeadDomainSchema.sendAttempts} '
          'WHERE account_key = ? AND persona_key = ? AND sent = 1',
          variables: _scopeArgs(),
        )
        .getSingleOrNull();
    return row?.data['total'] is int ? row!.data['total'] as int : 0;
  }

  Future<bool> leadIsActive(String leadId) async {
    try {
      final QueryRow? row = await _database
          .customSelect(
            'SELECT status FROM partner_leads '
            'WHERE account_key = ? AND persona_key = ? AND lead_id = ?',
            variables: <Variable<Object>>[
              ..._scopeArgs(),
              Variable<String>(leadId),
            ],
          )
          .getSingleOrNull();
      return row?.data['status'] == 'active';
    } on Object {
      return false;
    }
  }

  Future<String?> leadName(String leadId) async {
    try {
      final QueryRow? row = await _database
          .customSelect(
            'SELECT name FROM partner_leads '
            'WHERE account_key = ? AND persona_key = ? AND lead_id = ?',
            variables: <Variable<Object>>[
              ..._scopeArgs(),
              Variable<String>(leadId),
            ],
          )
          .getSingleOrNull();
      final Object? name = row?.data['name'];
      return name is String ? name : null;
    } on Object {
      return null;
    }
  }

  LeadOwnerTransferRecord _transferFromRow(QueryRow row) {
    final Object? raw = row.data['item_refs_json'];
    List<String> refs = const <String>[];
    if (raw is String) {
      try {
        final Object? decoded = jsonDecode(raw);
        if (decoded is List) {
          refs = decoded.whereType<String>().toList(growable: false);
        }
      } on FormatException {
        refs = const <String>[];
      }
    }
    return LeadOwnerTransferRecord(
      transferId: row.data['transfer_id'] as String,
      actionId: row.data['action_id'] as String,
      workId: row.data['work_id'] as String,
      itemRefs: refs,
      fromLeadId: row.data['from_lead_id'] as String,
      toLeadId: row.data['to_lead_id'] as String,
      expectedOwnerGeneration: row.data['expected_owner_generation'] as int,
      state: row.data['state'] as String,
      oldWriterStopped: row.data['old_writer_stopped'] == 1,
      requiresVerification: row.data['requires_verification'] == 1,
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

  LeadWriterResultRecord _writerResultFromRow(QueryRow row) =>
      LeadWriterResultRecord(
        workId: row.data['work_id'] as String,
        resultId: row.data['result_id'] as String,
        writerRef: row.data['writer_ref'] as String,
        generation: row.data['generation'] as int,
        accepted: row.data['accepted'] == 1,
        reason: row.data['reason'] as String,
        recordedAt: DateTime.fromMicrosecondsSinceEpoch(
          row.data['recorded_at'] as int,
          isUtc: true,
        ),
      );
}
