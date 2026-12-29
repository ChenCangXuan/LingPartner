/// 工作计划的当前版本、分项依赖、修订历史与迟到结果表的读写。
library;

import 'dart:convert';

import 'package:drift/drift.dart' show QueryRow, Variable;

import '../../../data/db/databases.dart';
import '../domain/lead_models.dart';
import '../domain/lead_plan_models.dart';
import 'lead_domain_schema.dart';

final class LeadPlanStore {
  LeadPlanStore(this._database, this._scope);

  final PartnerDatabase _database;
  final LeadScope _scope;

  List<Variable<Object>> _scopeArgs() => <Variable<Object>>[
    Variable<String>(_scope.account),
    Variable<String>(_scope.persona),
  ];

  Future<void> insertPlan(LeadPlan plan) async {
    await _database.customStatement(
      'INSERT INTO ${LeadDomainSchema.plans} '
      '(account_key, persona_key, work_id, title, roster_version, people, '
      'amount_per_person, revision, accepted_revision, hold_sends, status, '
      'relevant_rechecks, created_at, updated_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        _scope.account,
        _scope.persona,
        plan.workId,
        plan.title,
        plan.rosterVersion,
        plan.people,
        plan.amountPerPerson,
        plan.revision,
        plan.acceptedRevision,
        plan.holdSends ? 1 : 0,
        plan.status.wireValue,
        plan.relevantRechecks,
        plan.createdAt.toUtc().microsecondsSinceEpoch,
        plan.updatedAt.toUtc().microsecondsSinceEpoch,
      ],
    );
    for (final LeadPlanItem item in plan.items) {
      await writeItem(item);
    }
  }

  Future<void> updatePlan(LeadPlan plan) async {
    await _database.customStatement(
      'UPDATE ${LeadDomainSchema.plans} SET title = ?, roster_version = ?, '
      'people = ?, amount_per_person = ?, revision = ?, '
      'accepted_revision = ?, hold_sends = ?, status = ?, '
      'relevant_rechecks = ?, updated_at = ? '
      'WHERE account_key = ? AND persona_key = ? AND work_id = ?',
      <Object?>[
        plan.title,
        plan.rosterVersion,
        plan.people,
        plan.amountPerPerson,
        plan.revision,
        plan.acceptedRevision,
        plan.holdSends ? 1 : 0,
        plan.status.wireValue,
        plan.relevantRechecks,
        plan.updatedAt.toUtc().microsecondsSinceEpoch,
        _scope.account,
        _scope.persona,
        plan.workId,
      ],
    );
  }

  Future<void> writeItem(LeadPlanItem item) async {
    await _database.customStatement(
      'INSERT INTO ${LeadDomainSchema.planItems} '
      '(account_key, persona_key, work_id, item_ref, kind, value_ref, '
      'numeric_value, dependency_keys_json, verified, updated_revision) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(account_key, persona_key, work_id, item_ref) DO UPDATE SET '
      'kind = excluded.kind, value_ref = excluded.value_ref, '
      'numeric_value = excluded.numeric_value, '
      'dependency_keys_json = excluded.dependency_keys_json, '
      'verified = excluded.verified, '
      'updated_revision = excluded.updated_revision',
      <Object?>[
        _scope.account,
        _scope.persona,
        item.workId,
        item.itemRef,
        item.kind,
        item.valueRef,
        item.value,
        jsonEncode(item.dependencyKeys),
        item.verified ? 1 : 0,
        item.updatedRevision,
      ],
    );
  }

  Future<LeadPlan?> readPlan(String workId) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.plans} '
          'WHERE account_key = ? AND persona_key = ? AND work_id = ?',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(workId),
          ],
        )
        .getSingleOrNull();
    if (row == null) return null;
    final List<LeadPlanItem> items = await itemsFor(workId);
    return _planFromRow(row, items);
  }

  Future<List<LeadPlan>> allPlans() async {
    final List<QueryRow> rows = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.plans} '
          'WHERE account_key = ? AND persona_key = ? '
          'ORDER BY created_at ASC, work_id ASC',
          variables: _scopeArgs(),
        )
        .get();
    final List<LeadPlan> result = <LeadPlan>[];
    for (final QueryRow row in rows) {
      final String workId = row.data['work_id'] as String;
      result.add(_planFromRow(row, await itemsFor(workId)));
    }
    return result;
  }

  Future<List<LeadPlanItem>> itemsFor(String workId) async {
    final List<QueryRow> rows = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.planItems} '
          'WHERE account_key = ? AND persona_key = ? AND work_id = ? '
          'ORDER BY item_ref ASC',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(workId),
          ],
        )
        .get();
    return rows.map(_itemFromRow).toList(growable: false);
  }

  Future<void> insertRevision(LeadPlanRevisionRecord revision) async {
    await _database.customStatement(
      'INSERT INTO ${LeadDomainSchema.planRevisions} '
      '(account_key, persona_key, work_id, revision, source_version, '
      'source_ref, accepted, changed_keys_json, rechecked_items_json, '
      'created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        _scope.account,
        _scope.persona,
        revision.workId,
        revision.revision,
        revision.sourceVersion,
        revision.sourceRef,
        revision.accepted ? 1 : 0,
        jsonEncode(revision.changedKeys),
        jsonEncode(revision.recheckedItems),
        revision.createdAt.toUtc().microsecondsSinceEpoch,
      ],
    );
  }

  Future<void> markRevisionAccepted(String workId, int revision) async {
    await _database.customStatement(
      'UPDATE ${LeadDomainSchema.planRevisions} SET accepted = 1 '
      'WHERE account_key = ? AND persona_key = ? AND work_id = ? '
      'AND revision = ?',
      <Object?>[_scope.account, _scope.persona, workId, revision],
    );
  }

  Future<List<LeadPlanRevisionRecord>> revisionsFor(String workId) async {
    final List<QueryRow> rows = await _database
        .customSelect(
          'SELECT * FROM ${LeadDomainSchema.planRevisions} '
          'WHERE account_key = ? AND persona_key = ? AND work_id = ? '
          'ORDER BY revision ASC',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(workId),
          ],
        )
        .get();
    return rows.map(_revisionFromRow).toList(growable: false);
  }

  Future<bool> recordLateResult({
    required String workId,
    required int sourceRevision,
    required String payloadRef,
    required bool accepted,
    required DateTime now,
  }) async {
    final QueryRow? existing = await _database
        .customSelect(
          'SELECT accepted FROM ${LeadDomainSchema.planLateResults} '
          'WHERE account_key = ? AND persona_key = ? AND work_id = ? '
          'AND source_revision = ? AND payload_ref = ?',
          variables: <Variable<Object>>[
            ..._scopeArgs(),
            Variable<String>(workId),
            Variable<int>(sourceRevision),
            Variable<String>(payloadRef),
          ],
        )
        .getSingleOrNull();
    if (existing != null) return existing.data['accepted'] == 1;
    await _database.customStatement(
      'INSERT INTO ${LeadDomainSchema.planLateResults} '
      '(account_key, persona_key, work_id, source_revision, payload_ref, '
      'accepted, recorded_at) VALUES (?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        _scope.account,
        _scope.persona,
        workId,
        sourceRevision,
        payloadRef,
        accepted ? 1 : 0,
        now.toUtc().microsecondsSinceEpoch,
      ],
    );
    return accepted;
  }

  LeadPlan _planFromRow(QueryRow row, List<LeadPlanItem> items) {
    return LeadPlan(
      workId: row.data['work_id'] as String,
      title: row.data['title'] as String,
      rosterVersion: row.data['roster_version'] as int,
      people: row.data['people'] as int,
      amountPerPerson: row.data['amount_per_person'] as int,
      revision: row.data['revision'] as int,
      acceptedRevision: row.data['accepted_revision'] as int,
      holdSends: row.data['hold_sends'] == 1,
      status: LeadPlanStatus.fromWire(row.data['status'] as String?),
      relevantRechecks: row.data['relevant_rechecks'] as int,
      items: items,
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

  LeadPlanItem _itemFromRow(QueryRow row) {
    final Object? deps = row.data['dependency_keys_json'];
    List<String> keys = const <String>[];
    if (deps is String) {
      try {
        final Object? decoded = jsonDecode(deps);
        if (decoded is List) {
          keys = decoded.whereType<String>().toList(growable: false);
        }
      } on FormatException {
        keys = const <String>[];
      }
    }
    return LeadPlanItem(
      workId: row.data['work_id'] as String,
      itemRef: row.data['item_ref'] as String,
      kind: row.data['kind'] as String,
      valueRef: row.data['value_ref'] as String,
      value: row.data['numeric_value'] as int,
      dependencyKeys: keys,
      verified: row.data['verified'] == 1,
      updatedRevision: row.data['updated_revision'] as int,
    );
  }

  LeadPlanRevisionRecord _revisionFromRow(QueryRow row) {
    List<String> keys(Object? raw) {
      if (raw is! String) return const <String>[];
      try {
        final Object? decoded = jsonDecode(raw);
        if (decoded is List) {
          return decoded.whereType<String>().toList(growable: false);
        }
      } on FormatException {
        return const <String>[];
      }
      return const <String>[];
    }

    return LeadPlanRevisionRecord(
      workId: row.data['work_id'] as String,
      revision: row.data['revision'] as int,
      sourceVersion: row.data['source_version'] as int,
      sourceRef: row.data['source_ref'] as String,
      accepted: row.data['accepted'] == 1,
      changedKeys: keys(row.data['changed_keys_json']),
      recheckedItems: keys(row.data['rechecked_items_json']),
      createdAt: DateTime.fromMicrosecondsSinceEpoch(
        row.data['created_at'] as int,
        isUtc: true,
      ),
    );
  }
}
