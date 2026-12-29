/// 长期义务、回执、专业经验与临时覆盖表的读写。
library;

import 'package:drift/drift.dart' show QueryRow, Variable;

import '../../../data/db/databases.dart';
import '../domain/lead_duty_models.dart';
import '../domain/lead_models.dart';
import 'lead_domain_schema.dart';

final class LeadDutyPracticeStore {
  LeadDutyPracticeStore(this._database, this._scope);

  final PartnerDatabase _database;
  final LeadScope _scope;

  List<Variable<Object>> _scopeArgs() => <Variable<Object>>[
    Variable<String>(_scope.account),
    Variable<String>(_scope.persona),
  ];

  Future<void> insertDuty(Duty duty) async {
    await _database.customStatement(
      'INSERT INTO ${LeadDomainSchema.duties} '
      '(account_key, persona_key, duty_id, lead_id, rule_ref, time_zone, '
      'series, occurrence, next_check, last_observed, condition, work_ref, '
      'state, created_at, updated_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        _scope.account,
        _scope.persona,
        duty.dutyId,
        duty.leadId,
        duty.ruleRef,
        duty.timeZone,
        duty.series,
        duty.occurrence,
        duty.nextCheck?.toUtc().microsecondsSinceEpoch,
        duty.lastObserved,
        duty.condition,
        duty.workRef,
        duty.state.wireValue,
        duty.createdAt.toUtc().microsecondsSinceEpoch,
        duty.updatedAt.toUtc().microsecondsSinceEpoch,
      ],
    );
  }

  Future<Duty?> readDuty(String dutyId) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.duties} '
          'WHERE account_key = ? AND persona_key = ? AND duty_id = ?',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(dutyId),
          ],
        )
        .getSingleOrNull();
    return row == null ? null : _dutyFromRow(row);
  }

  Future<void> updateDuty(
    String dutyId, {
    required DateTime? nextCheck,
    required DutyState state,
    required String lastObserved,
    required DateTime now,
  }) async {
    await _database.customStatement(
      'UPDATE ${LeadDomainSchema.duties} '
      'SET next_check = ?, state = ?, last_observed = ?, updated_at = ? '
      'WHERE account_key = ? AND persona_key = ? AND duty_id = ?',
      <Object?>[
        nextCheck?.toUtc().microsecondsSinceEpoch,
        state.wireValue,
        lastObserved,
        now.toUtc().microsecondsSinceEpoch,
        _scope.account,
        _scope.persona,
        dutyId,
      ],
    );
  }

  Future<List<Duty>> activeDutiesForLead(String leadId) async {
    final List<QueryRow> rows = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.duties} '
          'WHERE account_key = ? AND persona_key = ? AND lead_id = ? '
          "AND state = 'active' ORDER BY created_at ASC",
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(leadId),
          ],
        )
        .get();
    return rows.map(_dutyFromRow).toList(growable: false);
  }

  Future<DutyOccurrence?> readOccurrence(
    String dutyId,
    String occurrence,
  ) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.dutyOccurrences} '
          'WHERE account_key = ? AND persona_key = ? AND duty_id = ? '
          'AND occurrence = ?',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(dutyId),
            Variable<String>(occurrence),
          ],
        )
        .getSingleOrNull();
    return row == null ? null : _occurrenceFromRow(row);
  }

  Future<void> writeOccurrence(DutyOccurrence value) async {
    await _database.customStatement(
      'INSERT INTO ${LeadDomainSchema.dutyOccurrences} '
      '(account_key, persona_key, duty_id, occurrence, state, inspected, '
      'source_version, follow_up_count, next_check, updated_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(account_key, persona_key, duty_id, occurrence) '
      'DO UPDATE SET state = excluded.state, '
      'inspected = excluded.inspected, '
      'source_version = excluded.source_version, '
      'follow_up_count = excluded.follow_up_count, '
      'next_check = excluded.next_check, updated_at = excluded.updated_at',
      <Object?>[
        _scope.account,
        _scope.persona,
        value.dutyId,
        value.occurrence,
        value.state.wireValue,
        value.inspected ? 1 : 0,
        value.sourceVersion,
        value.followUpCount,
        value.nextCheck?.toUtc().microsecondsSinceEpoch,
        value.updatedAt.toUtc().microsecondsSinceEpoch,
      ],
    );
  }

  Future<List<DutyOccurrence>> occurrencesForDuty(String dutyId) async {
    final List<QueryRow> rows = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.dutyOccurrences} '
          'WHERE account_key = ? AND persona_key = ? AND duty_id = ? '
          'ORDER BY occurrence ASC',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(dutyId),
          ],
        )
        .get();
    return rows.map(_occurrenceFromRow).toList(growable: false);
  }

  Future<void> insertReceipt({
    required String receiptId,
    required String dutyId,
    required String occurrence,
    required String sourceSessionRef,
    required bool verified,
    required DateTime now,
  }) async {
    await _database.customStatement(
      'INSERT INTO ${LeadDomainSchema.dutyReceipts} '
      '(account_key, persona_key, receipt_id, duty_id, occurrence, '
      'source_session_ref, verified, created_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        _scope.account,
        _scope.persona,
        receiptId,
        dutyId,
        occurrence,
        sourceSessionRef,
        verified ? 1 : 0,
        now.toUtc().microsecondsSinceEpoch,
      ],
    );
  }

  Future<bool> hasVerifiedReceipt(String dutyId, String occurrence) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT 1 AS found FROM ${LeadDomainSchema.dutyReceipts} '
          'WHERE account_key = ? AND persona_key = ? AND duty_id = ? '
          'AND occurrence = ? AND verified = 1 LIMIT 1',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(dutyId),
            Variable<String>(occurrence),
          ],
        )
        .getSingleOrNull();
    return row != null;
  }

  Future<List<DutyReceipt>> receiptsForDuty(String dutyId) async {
    final List<QueryRow> rows = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.dutyReceipts} '
          'WHERE account_key = ? AND persona_key = ? AND duty_id = ? '
          'ORDER BY created_at ASC',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(dutyId),
          ],
        )
        .get();
    return rows.map(_receiptFromRow).toList(growable: false);
  }

  Future<void> insertPractice(Practice practice) async {
    await _database.customStatement(
      'INSERT INTO ${LeadDomainSchema.practices} '
      '(account_key, persona_key, practice_id, lead_id, subject, value_ref, '
      'value_num, scope_ref, valid_from, review_at, status, supersedes, '
      'origin, visibility_scope, allowed_audience, needs_review, reason, '
      'created_at, updated_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        _scope.account,
        _scope.persona,
        practice.practiceId,
        practice.leadId,
        practice.subject,
        practice.valueRef,
        practice.value,
        practice.scope,
        practice.validFrom.toUtc().microsecondsSinceEpoch,
        practice.reviewAt?.toUtc().microsecondsSinceEpoch,
        practice.status.wireValue,
        practice.supersedes,
        practice.origin.wireValue,
        practice.visibilityScope,
        practice.allowedAudience,
        practice.needsReview ? 1 : 0,
        practice.reason,
        practice.createdAt.toUtc().microsecondsSinceEpoch,
        practice.updatedAt.toUtc().microsecondsSinceEpoch,
      ],
    );
  }

  Future<void> updatePracticeStatus(
    String practiceId,
    PracticeStatus status,
    DateTime now, {
    bool? needsReview,
    String? reason,
    bool clearReason = false,
  }) async {
    final List<String> assignments = <String>['status = ?', 'updated_at = ?'];
    final List<Object?> values = <Object?>[
      status.wireValue,
      now.toUtc().microsecondsSinceEpoch,
    ];
    if (needsReview != null) {
      assignments.add('needs_review = ?');
      values.add(needsReview ? 1 : 0);
    }
    if (clearReason) {
      assignments.add('reason = NULL');
    } else if (reason != null) {
      assignments.add('reason = ?');
      values.add(reason);
    }
    values.addAll(<Object?>[_scope.account, _scope.persona, practiceId]);
    await _database.customStatement(
      'UPDATE ${LeadDomainSchema.practices} '
      'SET ${assignments.join(', ')} '
      'WHERE account_key = ? AND persona_key = ? AND practice_id = ?',
      values,
    );
  }

  Future<Practice?> readPractice(String practiceId) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.practices} '
          'WHERE account_key = ? AND persona_key = ? AND practice_id = ?',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(practiceId),
          ],
        )
        .getSingleOrNull();
    if (row == null) return null;
    final List<PracticeEvidence> evidence = await evidenceFor(practiceId);
    return _practiceFromRow(row, evidence);
  }

  Future<List<Practice>> practicesFor({
    required String leadId,
    required String subject,
  }) async {
    final List<QueryRow> rows = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.practices} '
          'WHERE account_key = ? AND persona_key = ? AND lead_id = ? '
          'AND subject = ? ORDER BY valid_from DESC, created_at DESC',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(leadId),
            Variable<String>(subject),
          ],
        )
        .get();
    final List<Practice> result = <Practice>[];
    for (final QueryRow row in rows) {
      final String id = row.data['practice_id'] as String;
      result.add(_practiceFromRow(row, await evidenceFor(id)));
    }
    return result;
  }

  Future<List<Practice>> readablePracticesFor({
    required String leadId,
    required String subject,
  }) async {
    final List<QueryRow> rows = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.practices} '
          'WHERE account_key = ? AND lead_id = ? AND subject = ? '
          'AND (persona_key = ? OR visibility_scope IN (\'shared\', \'public\')) '
          'ORDER BY valid_from DESC, created_at DESC',
          variables: <Variable<Object>>[
            Variable<String>(_scope.account),
            Variable<String>(leadId),
            Variable<String>(subject),
            Variable<String>(_scope.persona),
          ],
        )
        .get();
    final List<Practice> result = <Practice>[];
    for (final QueryRow row in rows) {
      final String id = row.data['practice_id'] as String;
      result.add(_practiceFromRow(row, await evidenceFor(id)));
    }
    return result;
  }

  Future<PracticeEvidence?> readEvidence(
    String practiceId,
    String evidenceRef,
  ) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.practiceEvidence} '
          'WHERE account_key = ? AND persona_key = ? AND practice_id = ? '
          'AND evidence_ref = ?',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(practiceId),
            Variable<String>(evidenceRef),
          ],
        )
        .getSingleOrNull();
    return row == null ? null : _evidenceFromRow(row);
  }

  Future<List<PracticeEvidence>> evidenceFor(String practiceId) async {
    final List<QueryRow> rows = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.practiceEvidence} '
          'WHERE account_key = ? AND persona_key = ? AND practice_id = ? '
          'ORDER BY created_at ASC, evidence_ref ASC',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(practiceId),
          ],
        )
        .get();
    return rows.map(_evidenceFromRow).toList(growable: false);
  }

  Future<void> insertEvidence(
    String practiceId,
    PracticeEvidence evidence,
  ) async {
    await _database.customStatement(
      'INSERT INTO ${LeadDomainSchema.practiceEvidence} '
      '(account_key, persona_key, practice_id, evidence_ref, occurrence_ref, '
      'source_ref, forwarded, matter_ref, invalidated_at, '
      'invalidated_reason, created_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        _scope.account,
        _scope.persona,
        practiceId,
        evidence.evidenceRef,
        evidence.occurrenceRef,
        evidence.sourceRef,
        evidence.forwarded,
        evidence.matterRef,
        evidence.invalidatedAt?.toUtc().microsecondsSinceEpoch,
        evidence.invalidatedReason,
        evidence.createdAt.toUtc().microsecondsSinceEpoch,
      ],
    );
  }

  Future<void> markEvidenceForwarded(
    String practiceId,
    String evidenceRef,
    int forwarded,
  ) async {
    await _database.customStatement(
      'UPDATE ${LeadDomainSchema.practiceEvidence} '
      'SET forwarded = ? WHERE account_key = ? AND persona_key = ? '
      'AND practice_id = ? AND evidence_ref = ?',
      <Object?>[
        forwarded,
        _scope.account,
        _scope.persona,
        practiceId,
        evidenceRef,
      ],
    );
  }

  Future<void> invalidateEvidence(
    String practiceId,
    String evidenceRef, {
    required String reason,
    required DateTime now,
  }) async {
    await _database.customStatement(
      'UPDATE ${LeadDomainSchema.practiceEvidence} '
      'SET invalidated_at = ?, invalidated_reason = ? '
      'WHERE account_key = ? AND persona_key = ? '
      'AND practice_id = ? AND evidence_ref = ?',
      <Object?>[
        now.toUtc().microsecondsSinceEpoch,
        reason,
        _scope.account,
        _scope.persona,
        practiceId,
        evidenceRef,
      ],
    );
  }

  Future<PracticeOverride?> readOverride({
    required String leadId,
    required String subject,
    required String occurrenceRef,
  }) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.practiceOverrides} '
          'WHERE account_key = ? AND persona_key = ? AND lead_id = ? '
          'AND subject = ? AND occurrence_ref = ?',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(leadId),
            Variable<String>(subject),
            Variable<String>(occurrenceRef),
          ],
        )
        .getSingleOrNull();
    if (row == null) return null;
    return PracticeOverride(
      leadId: row.data['lead_id'] as String,
      subject: row.data['subject'] as String,
      occurrenceRef: row.data['occurrence_ref'] as String,
      value: row.data['value_num'] as int,
      valueRef: row.data['value_ref'] as String,
    );
  }

  Future<void> writeOverride(PracticeOverride value, DateTime now) async {
    await _database.customStatement(
      'INSERT INTO ${LeadDomainSchema.practiceOverrides} '
      '(account_key, persona_key, lead_id, subject, occurrence_ref, '
      'value_num, value_ref, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(account_key, persona_key, lead_id, subject, '
      'occurrence_ref) DO UPDATE SET value_num = excluded.value_num, '
      'value_ref = excluded.value_ref, created_at = excluded.created_at',
      <Object?>[
        _scope.account,
        _scope.persona,
        value.leadId,
        value.subject,
        value.occurrenceRef,
        value.value,
        value.valueRef,
        now.toUtc().microsecondsSinceEpoch,
      ],
    );
  }

  Duty _dutyFromRow(QueryRow row) {
    final Object? nextCheck = row.data['next_check'];
    final Object? workRef = row.data['work_ref'];
    return Duty(
      dutyId: row.data['duty_id'] as String,
      leadId: row.data['lead_id'] as String,
      ruleRef: row.data['rule_ref'] as String,
      timeZone: row.data['time_zone'] as String,
      series: row.data['series'] as String,
      occurrence: row.data['occurrence'] as String,
      nextCheck: nextCheck is int
          ? DateTime.fromMicrosecondsSinceEpoch(nextCheck, isUtc: true)
          : null,
      lastObserved: row.data['last_observed'] as String,
      condition: row.data['condition'] as String,
      workRef: workRef is String && workRef.isNotEmpty ? workRef : null,
      state: DutyState.fromWire(row.data['state'] as String?),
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

  DutyOccurrence _occurrenceFromRow(QueryRow row) {
    final Object? nextCheck = row.data['next_check'];
    return DutyOccurrence(
      dutyId: row.data['duty_id'] as String,
      occurrence: row.data['occurrence'] as String,
      state: DutyOccurrenceState.fromWire(row.data['state'] as String?),
      inspected: row.data['inspected'] == 1,
      sourceVersion: row.data['source_version'] as String,
      followUpCount: row.data['follow_up_count'] as int,
      nextCheck: nextCheck is int
          ? DateTime.fromMicrosecondsSinceEpoch(nextCheck, isUtc: true)
          : null,
      updatedAt: DateTime.fromMicrosecondsSinceEpoch(
        row.data['updated_at'] as int,
        isUtc: true,
      ),
    );
  }

  DutyReceipt _receiptFromRow(QueryRow row) => DutyReceipt(
    receiptId: row.data['receipt_id'] as String,
    dutyId: row.data['duty_id'] as String,
    occurrence: row.data['occurrence'] as String,
    sourceSessionRef: row.data['source_session_ref'] as String,
    verified: row.data['verified'] == 1,
    createdAt: DateTime.fromMicrosecondsSinceEpoch(
      row.data['created_at'] as int,
      isUtc: true,
    ),
  );

  Practice _practiceFromRow(QueryRow row, List<PracticeEvidence> evidence) {
    final Object? reviewAt = row.data['review_at'];
    final Object? supersedes = row.data['supersedes'];
    final Object? allowedAudience = row.data['allowed_audience'];
    final Object? reason = row.data['reason'];
    return Practice(
      practiceId: row.data['practice_id'] as String,
      leadId: row.data['lead_id'] as String,
      subject: row.data['subject'] as String,
      valueRef: row.data['value_ref'] as String,
      value: row.data['value_num'] as int,
      scope: row.data['scope_ref'] as String,
      evidence: evidence,
      validFrom: DateTime.fromMicrosecondsSinceEpoch(
        row.data['valid_from'] as int,
        isUtc: true,
      ),
      reviewAt: reviewAt is int
          ? DateTime.fromMicrosecondsSinceEpoch(reviewAt, isUtc: true)
          : null,
      status: PracticeStatus.fromWire(row.data['status'] as String?),
      supersedes: supersedes is String && supersedes.isNotEmpty
          ? supersedes
          : null,
      origin: PracticeOrigin.fromWire(row.data['origin'] as String?),
      visibilityScope:
          (row.data['visibility_scope'] as String?)?.trim().isNotEmpty == true
          ? (row.data['visibility_scope'] as String).trim()
          : 'scope',
      allowedAudience: allowedAudience is String && allowedAudience.isNotEmpty
          ? allowedAudience
          : null,
      needsReview: row.data['needs_review'] == 1,
      reason: reason is String && reason.isNotEmpty ? reason : null,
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

  PracticeEvidence _evidenceFromRow(QueryRow row) => PracticeEvidence(
    evidenceRef: row.data['evidence_ref'] as String,
    occurrenceRef: row.data['occurrence_ref'] as String,
    sourceRef: row.data['source_ref'] as String,
    forwarded: row.data['forwarded'] as int,
    matterRef: (row.data['matter_ref'] as String?)?.trim().isNotEmpty == true
        ? (row.data['matter_ref'] as String).trim()
        : row.data['occurrence_ref'] as String,
    invalidatedAt: row.data['invalidated_at'] is int
        ? DateTime.fromMicrosecondsSinceEpoch(
            row.data['invalidated_at'] as int,
            isUtc: true,
          )
        : null,
    invalidatedReason:
        (row.data['invalidated_reason'] as String?)?.isNotEmpty == true
        ? row.data['invalidated_reason'] as String
        : null,
    createdAt: DateTime.fromMicrosecondsSinceEpoch(
      row.data['created_at'] as int,
      isUtc: true,
    ),
  );
}
