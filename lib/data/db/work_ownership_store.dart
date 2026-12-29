import 'dart:convert';

import 'package:drift/drift.dart';

import '../../core/work/work_types.dart';
import 'databases.dart';

final class WorkOwnershipReceipt {
  const WorkOwnershipReceipt(this.fingerprint, this.mutation);

  final String fingerprint;
  final Mutation mutation;
}

/// Partner-private persistence for the single current lead and its open items.
///
/// These tables live beside the existing lead roster in [PartnerDatabase].
/// Every query is scoped by the canonical account and active persona.
abstract final class PartnerWorkOwnershipStore {
  static const String mainTable = 'partner_work_ownership';
  static const String itemsTable = 'partner_work_ownership_items';
  static const String eventsTable = 'partner_work_ownership_events';
  static const String receiptsTable = 'partner_work_ownership_receipts';
  static const int _batchWorkIds = 900;

  static Future<void> ensure(PartnerDatabase database) async {
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $mainTable ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'work_id TEXT NOT NULL, '
      'lead_id TEXT, '
      'actor_ref TEXT NOT NULL, '
      'owner_generation INTEGER NOT NULL, '
      'accepted_rev INTEGER NOT NULL, '
      'record_version INTEGER NOT NULL, '
      'pending_transfer_json TEXT, '
      'updated_at INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, work_id)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $itemsTable ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'work_id TEXT NOT NULL, '
      'item_kind TEXT NOT NULL, '
      'item_ref TEXT NOT NULL, '
      'lead_id TEXT NOT NULL, '
      'updated_at INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, work_id, item_kind, item_ref)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $eventsTable ('
      'sequence INTEGER PRIMARY KEY AUTOINCREMENT, '
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'work_id TEXT NOT NULL, '
      'owner_generation INTEGER NOT NULL, '
      'owner_lead_id TEXT, '
      'kind TEXT NOT NULL, '
      'items_json TEXT NOT NULL, '
      'actor_ref TEXT NOT NULL, '
      'action_id TEXT NOT NULL, '
      'created_at INTEGER NOT NULL, '
      'UNIQUE (account_key, persona_key, action_id)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $receiptsTable ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'action_id TEXT NOT NULL, '
      'fingerprint TEXT NOT NULL, '
      'outcome TEXT NOT NULL, '
      'record_version INTEGER NOT NULL, '
      'reason TEXT, '
      'changed_ids_json TEXT NOT NULL, '
      'created_at INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, action_id)'
      ')',
    );
    await database.customStatement(
      'CREATE INDEX IF NOT EXISTS idx_work_ownership_lead '
      'ON $itemsTable (account_key, persona_key, lead_id, work_id)',
    );
    await database.customStatement(
      'CREATE INDEX IF NOT EXISTS idx_work_ownership_events_work '
      'ON $eventsTable (account_key, persona_key, work_id, sequence)',
    );
  }

  static Future<WorkState> hydrate(
    PartnerDatabase database,
    WorkState state,
  ) async {
    if (!await _hasTable(database, mainTable)) return state;
    final scope = state.key.scope;
    final main = await database
        .customSelect(
          'SELECT lead_id, owner_generation, accepted_rev, '
          'pending_transfer_json FROM $mainTable '
          'WHERE account_key = ? AND persona_key = ? AND work_id = ?',
          variables: <Variable<Object>>[
            Variable<String>(scope.account),
            Variable<String>(scope.persona),
            Variable<String>(state.key.workId),
          ],
        )
        .getSingleOrNull();
    if (main == null) return state;
    final itemRows = await _hasTable(database, itemsTable)
        ? await database
              .customSelect(
                'SELECT item_kind, item_ref, lead_id FROM $itemsTable '
                'WHERE account_key = ? AND persona_key = ? AND work_id = ?',
                variables: <Variable<Object>>[
                  Variable<String>(scope.account),
                  Variable<String>(scope.persona),
                  Variable<String>(state.key.workId),
                ],
              )
              .get()
        : const <QueryRow>[];
    return _hydrateRows(state, main.data, itemRows);
  }

  static Future<List<WorkState>> hydrateAll(
    PartnerDatabase database,
    WorkScope scope,
    List<WorkState> states,
  ) async {
    if (states.isEmpty) return states;
    if (states.any((WorkState state) => state.key.scope != scope)) {
      throw ArgumentError('Work ownership scope mismatch');
    }
    final tables = await _existingTables(database);
    if (!tables.main) return states;
    final ids = <String>[];
    final seen = <String>{};
    for (final WorkState state in states) {
      if (seen.add(state.key.workId)) ids.add(state.key.workId);
    }
    final mainByWork = <String, Map<String, Object?>>{};
    for (var start = 0; start < ids.length; start += _batchWorkIds) {
      final stop = start + _batchWorkIds < ids.length
          ? start + _batchWorkIds
          : ids.length;
      final batch = ids.sublist(start, stop);
      final rows = await database
          .customSelect(
            'SELECT work_id, lead_id, owner_generation, accepted_rev, '
            'pending_transfer_json FROM $mainTable '
            'WHERE account_key = ? AND persona_key = ? '
            'AND work_id IN (${List.filled(batch.length, '?').join(', ')})',
            variables: <Variable<Object>>[
              Variable<String>(scope.account),
              Variable<String>(scope.persona),
              for (final String id in batch) Variable<String>(id),
            ],
          )
          .get();
      for (final QueryRow row in rows) {
        final Object? id = row.data['work_id'];
        if (id is String) mainByWork[id] = row.data;
      }
    }
    if (mainByWork.isEmpty) return states;
    final itemsByWork = <String, List<QueryRow>>{};
    if (tables.items) {
      final ownedIds = <String>[
        for (final String id in ids)
          if (mainByWork.containsKey(id)) id,
      ];
      for (var start = 0; start < ownedIds.length; start += _batchWorkIds) {
        final stop = start + _batchWorkIds < ownedIds.length
            ? start + _batchWorkIds
            : ownedIds.length;
        final batch = ownedIds.sublist(start, stop);
        final rows = await database
            .customSelect(
              'SELECT work_id, item_ref, lead_id FROM $itemsTable '
              'WHERE account_key = ? AND persona_key = ? '
              'AND work_id IN (${List.filled(batch.length, '?').join(', ')})',
              variables: <Variable<Object>>[
                Variable<String>(scope.account),
                Variable<String>(scope.persona),
                for (final String id in batch) Variable<String>(id),
              ],
            )
            .get();
        for (final QueryRow row in rows) {
          final Object? id = row.data['work_id'];
          if (id is String) (itemsByWork[id] ??= <QueryRow>[]).add(row);
        }
      }
    }
    return <WorkState>[
      for (final WorkState state in states)
        if (mainByWork[state.key.workId] case final main?)
          _hydrateRows(
            state,
            main,
            itemsByWork[state.key.workId] ?? const <QueryRow>[],
          )
        else
          state,
    ];
  }

  static WorkState _hydrateRows(
    WorkState state,
    Map<String, Object?> main,
    Iterable<QueryRow> itemRows,
  ) {
    final String? leadId = _optionalText(main['lead_id']);
    final int ownerGeneration = _int(main['owner_generation']);
    final int acceptedRev = _int(main['accepted_rev']);
    final ownershipState = state.withOwnership(
      leadId: leadId,
      ownerGeneration: ownerGeneration,
      acceptedRev: acceptedRev,
    );
    final pending = _validPending(
      ownershipState,
      _decodePending(main['pending_transfer_json']),
    );
    final itemLeads = <String, String>{};
    final validRefs = _validItemRefs(state);
    for (final QueryRow row in itemRows) {
      final String? ref = _optionalText(row.data['item_ref']);
      final String? owner = _optionalText(row.data['lead_id']);
      if (ref != null && owner != null && validRefs.contains(ref)) {
        itemLeads[ref] = owner;
      }
    }
    if (leadId != null) {
      itemLeads.putIfAbsent(state.key.workId, () => leadId);
      if (state.stage == WorkStage.open) {
        for (final String question in state.progress.questions) {
          itemLeads.putIfAbsent('${state.key.workId}:$question', () => leadId);
        }
      }
    }
    return state.withOwnership(
      leadId: leadId,
      ownerGeneration: ownerGeneration,
      acceptedRev: acceptedRev,
      pendingTransfer: pending,
      itemLeadIds: itemLeads,
    );
  }

  static Future<WorkOwnershipReceipt?> readReceipt(
    PartnerDatabase database,
    WorkScope scope,
    String actionId,
  ) async {
    if (!await _hasTable(database, receiptsTable)) return null;
    final row = await database
        .customSelect(
          'SELECT fingerprint, outcome, record_version, reason, '
          'changed_ids_json FROM $receiptsTable '
          'WHERE account_key = ? AND persona_key = ? AND action_id = ?',
          variables: <Variable<Object>>[
            Variable<String>(scope.account),
            Variable<String>(scope.persona),
            Variable<String>(actionId),
          ],
        )
        .getSingleOrNull();
    if (row == null) return null;
    final fingerprint = _optionalText(row.data['fingerprint']);
    final outcome = _optionalText(row.data['outcome']);
    if (fingerprint == null || outcome == null) return null;
    final MutationStatus status = MutationStatus.values.firstWhere(
      (MutationStatus value) => value.name == outcome,
      orElse: () => MutationStatus.conflict,
    );
    return WorkOwnershipReceipt(
      fingerprint,
      Mutation(
        status,
        _int(row.data['record_version']),
        reason: _optionalText(row.data['reason']),
        changedIds: _strings(row.data['changed_ids_json']),
      ),
    );
  }

  static Future<bool> writePending({
    required PartnerDatabase database,
    required WorkState state,
    required PendingWorkTransfer pending,
    required String actorRef,
    required String actionId,
    required DateTime now,
  }) async {
    await ensure(database);
    final nextVersion = state.version + 1;
    final updated = await database.customUpdate(
      'UPDATE work_roots SET record_version = ?, changed_micros = ? '
      'WHERE account_key = ? AND persona_key = ? AND work_id = ? '
      'AND record_version = ?',
      variables: <Variable<Object>>[
        Variable<int>(nextVersion),
        Variable<int>(now.microsecondsSinceEpoch),
        Variable<String>(state.key.scope.account),
        Variable<String>(state.key.scope.persona),
        Variable<String>(state.key.workId),
        Variable<int>(state.version),
      ],
      updates: {database.workRoots},
    );
    if (updated != 1) return false;
    await database.customStatement(
      'INSERT INTO $mainTable ('
      'account_key, persona_key, work_id, lead_id, actor_ref, '
      'owner_generation, accepted_rev, record_version, '
      'pending_transfer_json, updated_at'
      ') VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(account_key, persona_key, work_id) DO UPDATE SET '
      'lead_id = excluded.lead_id, actor_ref = excluded.actor_ref, '
      'owner_generation = excluded.owner_generation, '
      'accepted_rev = excluded.accepted_rev, '
      'record_version = excluded.record_version, '
      'pending_transfer_json = excluded.pending_transfer_json, '
      'updated_at = excluded.updated_at',
      <Object?>[
        state.key.scope.account,
        state.key.scope.persona,
        state.key.workId,
        state.leadId,
        actorRef,
        state.ownerGeneration,
        state.acceptedRev,
        nextVersion,
        jsonEncode(_pendingJson(pending)),
        now.microsecondsSinceEpoch,
      ],
    );
    await _insertEvent(
      database,
      scope: state.key.scope,
      workId: state.key.workId,
      ownerGeneration: state.ownerGeneration,
      ownerId: state.leadId,
      kind: 'pending',
      itemRefs: pending.itemRefs,
      actorRef: actorRef,
      actionId: actionId,
      now: now,
    );
    return true;
  }

  static Future<bool> writeApplied({
    required PartnerDatabase database,
    required WorkState state,
    required String? leadId,
    required int ownerGeneration,
    required int acceptedRev,
    required Map<String, String> itemLeads,
    required bool clearPendingTransfer,
    required String actorRef,
    required String actionId,
    required String eventKind,
    required DateTime now,
  }) async {
    await ensure(database);
    final nextVersion = state.version + 1;
    final pending = clearPendingTransfer
        ? null
        : _validPending(state, state.pendingTransfer);
    final String? pendingJson = pending == null
        ? null
        : jsonEncode(_pendingJson(pending));
    final updated = await database.customUpdate(
      'UPDATE work_roots SET record_version = ?, changed_micros = ? '
      'WHERE account_key = ? AND persona_key = ? AND work_id = ? '
      'AND record_version = ?',
      variables: <Variable<Object>>[
        Variable<int>(nextVersion),
        Variable<int>(now.microsecondsSinceEpoch),
        Variable<String>(state.key.scope.account),
        Variable<String>(state.key.scope.persona),
        Variable<String>(state.key.workId),
        Variable<int>(state.version),
      ],
      updates: {database.workRoots},
    );
    if (updated != 1) return false;
    await database.customStatement(
      'INSERT INTO $mainTable ('
      'account_key, persona_key, work_id, lead_id, actor_ref, '
      'owner_generation, accepted_rev, record_version, '
      'pending_transfer_json, updated_at'
      ') VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(account_key, persona_key, work_id) DO UPDATE SET '
      'lead_id = excluded.lead_id, actor_ref = excluded.actor_ref, '
      'owner_generation = excluded.owner_generation, '
      'accepted_rev = excluded.accepted_rev, '
      'record_version = excluded.record_version, '
      'pending_transfer_json = excluded.pending_transfer_json, '
      'updated_at = excluded.updated_at',
      <Object?>[
        state.key.scope.account,
        state.key.scope.persona,
        state.key.workId,
        leadId,
        actorRef,
        ownerGeneration,
        acceptedRev,
        nextVersion,
        pendingJson,
        now.microsecondsSinceEpoch,
      ],
    );
    await database.customStatement(
      'DELETE FROM $itemsTable '
      'WHERE account_key = ? AND persona_key = ? AND work_id = ?',
      <Object?>[
        state.key.scope.account,
        state.key.scope.persona,
        state.key.workId,
      ],
    );
    for (final entry in itemLeads.entries) {
      final kind = entry.key == state.key.workId ? 'work' : 'inquiry';
      await database.customStatement(
        'INSERT INTO $itemsTable ('
        'account_key, persona_key, work_id, item_kind, item_ref, '
        'lead_id, updated_at'
        ') VALUES (?, ?, ?, ?, ?, ?, ?)',
        <Object?>[
          state.key.scope.account,
          state.key.scope.persona,
          state.key.workId,
          kind,
          entry.key,
          entry.value,
          now.microsecondsSinceEpoch,
        ],
      );
    }
    await _insertEvent(
      database,
      scope: state.key.scope,
      workId: state.key.workId,
      ownerGeneration: ownerGeneration,
      ownerId: leadId,
      kind: eventKind,
      itemRefs: itemLeads.keys,
      actorRef: actorRef,
      actionId: actionId,
      now: now,
    );
    return true;
  }

  /// Keep the private ownership rows aligned with the work transaction.
  ///
  /// Requirement changes and answered questions can remove explicit inquiry
  /// owners. New or re-used inquiry refs therefore resolve from the current
  /// primary lead instead of resurrecting an older row.
  static Future<void> syncWorkState(
    PartnerDatabase database,
    WorkState state,
  ) async {
    if (!await _hasTable(database, mainTable)) return;
    final scope = state.key.scope;
    final main = await database
        .customSelect(
          'SELECT record_version FROM $mainTable '
          'WHERE account_key = ? AND persona_key = ? AND work_id = ?',
          variables: <Variable<Object>>[
            Variable<String>(scope.account),
            Variable<String>(scope.persona),
            Variable<String>(state.key.workId),
          ],
        )
        .getSingleOrNull();
    if (main == null) return;
    final existing = <String, String>{};
    if (await _hasTable(database, itemsTable)) {
      final rows = await database
          .customSelect(
            'SELECT item_ref, lead_id FROM $itemsTable '
            'WHERE account_key = ? AND persona_key = ? AND work_id = ?',
            variables: <Variable<Object>>[
              Variable<String>(scope.account),
              Variable<String>(scope.persona),
              Variable<String>(state.key.workId),
            ],
          )
          .get();
      for (final row in rows) {
        final ref = _optionalText(row.data['item_ref']);
        final owner = _optionalText(row.data['lead_id']);
        if (ref != null && owner != null) existing[ref] = owner;
      }
    }
    final desired = _desiredItems(state);
    if (!_sameItems(existing, desired)) {
      await database.customStatement(
        'DELETE FROM $itemsTable '
        'WHERE account_key = ? AND persona_key = ? AND work_id = ?',
        <Object?>[scope.account, scope.persona, state.key.workId],
      );
      for (final entry in desired.entries) {
        final kind = entry.key == state.key.workId ? 'work' : 'inquiry';
        await database.customStatement(
          'INSERT INTO $itemsTable ('
          'account_key, persona_key, work_id, item_kind, item_ref, '
          'lead_id, updated_at'
          ') VALUES (?, ?, ?, ?, ?, ?, ?)',
          <Object?>[
            scope.account,
            scope.persona,
            state.key.workId,
            kind,
            entry.key,
            entry.value,
            state.changedAt.toUtc().microsecondsSinceEpoch,
          ],
        );
      }
    }
    final pending = _validPending(state, state.pendingTransfer);
    await database.customStatement(
      'UPDATE $mainTable SET record_version = ?, '
      'pending_transfer_json = ?, updated_at = ? '
      'WHERE account_key = ? AND persona_key = ? AND work_id = ?',
      <Object?>[
        state.version,
        pending == null ? null : jsonEncode(_pendingJson(pending)),
        state.changedAt.toUtc().microsecondsSinceEpoch,
        scope.account,
        scope.persona,
        state.key.workId,
      ],
    );
  }

  static Future<void> writeReceipt({
    required PartnerDatabase database,
    required WorkScope scope,
    required String actionId,
    required String fingerprint,
    required Mutation result,
    required DateTime now,
  }) async {
    await database.customStatement(
      'INSERT OR IGNORE INTO $receiptsTable ('
      'account_key, persona_key, action_id, fingerprint, outcome, '
      'record_version, reason, changed_ids_json, created_at'
      ') VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        scope.account,
        scope.persona,
        actionId,
        fingerprint,
        result.status.name,
        result.currentVersion,
        result.reason,
        jsonEncode(result.changedIds),
        now.microsecondsSinceEpoch,
      ],
    );
  }

  static Future<List<WorkOwnershipEvent>> readHistory(
    PartnerDatabase database,
    WorkScope scope,
    String workId,
  ) async {
    if (!await _hasTable(database, eventsTable)) {
      return const <WorkOwnershipEvent>[];
    }
    final rows = await database
        .customSelect(
          'SELECT sequence, owner_generation, owner_lead_id, kind, '
          'items_json, actor_ref, action_id, created_at FROM $eventsTable '
          'WHERE account_key = ? AND persona_key = ? AND work_id = ? '
          'ORDER BY sequence ASC',
          variables: <Variable<Object>>[
            Variable<String>(scope.account),
            Variable<String>(scope.persona),
            Variable<String>(workId),
          ],
        )
        .get();
    return List<WorkOwnershipEvent>.unmodifiable([
      for (final row in rows)
        WorkOwnershipEvent(
          sequence: _int(row.data['sequence']),
          workId: workId,
          ownerGeneration: _int(row.data['owner_generation']),
          ownerId: _optionalText(row.data['owner_lead_id']),
          kind: _optionalText(row.data['kind']) ?? 'unknown',
          itemRefs: _strings(row.data['items_json']),
          actorRef: _optionalText(row.data['actor_ref']) ?? '',
          actionId: _optionalText(row.data['action_id']) ?? '',
          createdAt: DateTime.fromMicrosecondsSinceEpoch(
            _int(row.data['created_at']),
            isUtc: true,
          ),
        ),
    ]);
  }

  static Future<void> _insertEvent(
    PartnerDatabase database, {
    required WorkScope scope,
    required String workId,
    required int ownerGeneration,
    required String? ownerId,
    required String kind,
    required Iterable<String> itemRefs,
    required String actorRef,
    required String actionId,
    required DateTime now,
  }) async {
    await database.customStatement(
      'INSERT OR IGNORE INTO $eventsTable ('
      'account_key, persona_key, work_id, owner_generation, owner_lead_id, '
      'kind, items_json, actor_ref, action_id, created_at'
      ') VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        scope.account,
        scope.persona,
        workId,
        ownerGeneration,
        ownerId,
        kind,
        jsonEncode(itemRefs.toList(growable: false)),
        actorRef,
        actionId,
        now.microsecondsSinceEpoch,
      ],
    );
  }

  static Future<bool> _hasTable(PartnerDatabase database, String table) async {
    final rows = await database
        .customSelect(
          "SELECT 1 AS found FROM sqlite_master "
          "WHERE type = 'table' AND name = ? LIMIT 1",
          variables: <Variable<Object>>[Variable<String>(table)],
        )
        .get();
    return rows.isNotEmpty;
  }

  static Future<({bool main, bool items})> _existingTables(
    PartnerDatabase database,
  ) async {
    final rows = await database
        .customSelect(
          "SELECT name FROM sqlite_master WHERE type = 'table' "
          'AND name IN (?, ?)',
          variables: <Variable<Object>>[
            Variable<String>(mainTable),
            Variable<String>(itemsTable),
          ],
        )
        .get();
    var main = false;
    var items = false;
    for (final QueryRow row in rows) {
      final String? name = _optionalText(row.data['name']);
      if (name == mainTable) main = true;
      if (name == itemsTable) items = true;
    }
    return (main: main, items: items);
  }

  static Set<String> _validItemRefs(WorkState state) => <String>{
    state.key.workId,
    if (state.stage == WorkStage.open)
      for (final String question in state.progress.questions)
        '${state.key.workId}:$question',
  };

  static Map<String, String> _desiredItems(WorkState state) {
    final result = <String, String>{};
    final String? primary = state.leadId;
    final String? workOwner = primary ?? state.itemLeadIds[state.key.workId];
    if (workOwner != null) result[state.key.workId] = workOwner;
    if (state.stage != WorkStage.open) return result;
    for (final String question in state.progress.questions) {
      final String ref = '${state.key.workId}:$question';
      final String? owner = state.itemLeadIds[ref] ?? primary;
      if (owner != null) result[ref] = owner;
    }
    return result;
  }

  static PendingWorkTransfer? _validPending(
    WorkState state,
    PendingWorkTransfer? pending,
  ) {
    if (pending == null ||
        state.stage != WorkStage.open ||
        pending.expectedOwnerGeneration != state.ownerGeneration ||
        pending.acceptedRev != state.current.rev) {
      return null;
    }
    final valid = _validItemRefs(state);
    final refs = pending.itemRefs
        .where(valid.contains)
        .toSet()
        .toList(growable: false);
    if (refs.isEmpty) return null;
    if (refs.length == pending.itemRefs.length) return pending;
    return PendingWorkTransfer(
      toLeadId: pending.toLeadId,
      itemRefs: refs,
      expectedOwnerGeneration: pending.expectedOwnerGeneration,
      acceptedRev: pending.acceptedRev,
      requestedAt: pending.requestedAt,
    );
  }

  static bool _sameItems(Map<String, String> left, Map<String, String> right) {
    if (left.length != right.length) return false;
    for (final entry in left.entries) {
      if (right[entry.key] != entry.value) return false;
    }
    return true;
  }

  static Map<String, Object?> _pendingJson(PendingWorkTransfer pending) =>
      <String, Object?>{
        'toLeadId': pending.toLeadId,
        'itemRefs': pending.itemRefs,
        'expectedOwnerGeneration': pending.expectedOwnerGeneration,
        'acceptedRev': pending.acceptedRev,
        'requestedAtMicros': pending.requestedAt.toUtc().microsecondsSinceEpoch,
      };

  static PendingWorkTransfer? _decodePending(Object? raw) {
    if (raw is! String || raw.trim().isEmpty) return null;
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final String toLeadId = '${decoded['toLeadId'] ?? ''}'.trim();
      final List<String> items = _strings(decoded['itemRefs']);
      final Object? expected = decoded['expectedOwnerGeneration'];
      final Object? accepted = decoded['acceptedRev'];
      final Object? at = decoded['requestedAtMicros'];
      if (toLeadId.isEmpty ||
          items.isEmpty ||
          expected is! int ||
          accepted is! int ||
          at is! int) {
        return null;
      }
      return PendingWorkTransfer(
        toLeadId: toLeadId,
        itemRefs: items,
        expectedOwnerGeneration: expected,
        acceptedRev: accepted,
        requestedAt: DateTime.fromMicrosecondsSinceEpoch(at, isUtc: true),
      );
    } on FormatException {
      return null;
    }
  }

  static List<String> _strings(Object? raw) {
    Object? value = raw;
    if (value is String) {
      try {
        value = jsonDecode(value);
      } on FormatException {
        return const <String>[];
      }
    }
    if (value is! List) return const <String>[];
    return List<String>.unmodifiable(
      value
          .whereType<String>()
          .map((String text) => text.trim())
          .where((String text) => text.isNotEmpty),
    );
  }

  static String? _optionalText(Object? raw) {
    if (raw is! String) return null;
    final value = raw.trim();
    return value.isEmpty ? null : value;
  }

  static int _int(Object? raw) => raw is int ? raw : 0;
}
