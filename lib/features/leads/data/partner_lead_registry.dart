import 'dart:convert';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../../core/work/work_types.dart' show WorkScope;
import '../../../data/db/databases.dart';
import '../../../data/sync/lead_avatar_sync_recorder.dart';
import '../../../data/sync/sync_change_models.dart';
import '../domain/lead_models.dart';
import '../domain/lead_palette.dart';
import 'lead_handover.dart';
import 'partner_lead_schema.dart';

part 'partner_lead_command_support.dart';

abstract interface class LeadRegistry {
  Future<List<Lead>> listLeads(LeadScope scope, {String query = ''});

  Future<Lead?> readLead(LeadScope scope, String leadId);

  Future<LeadCommandResult> appointLead(
    LeadScope scope, {
    required String actionId,
    required String name,
    required String mandate,
    String exclusions = '',
    List<String> workspaceRefs = const <String>[],
    List<String> skillRefs = const <String>[],
    String? defaultEngine,
    int expectedRev = 0,
    LeadAvatarChoice? avatar,
  });

  Future<LeadCommandResult> reviseLead(
    LeadScope scope, {
    required String leadId,
    required String actionId,
    required int expectedMandateRev,
    required String name,
    required String mandate,
    String exclusions = '',
    List<String> workspaceRefs = const <String>[],
    List<String> skillRefs = const <String>[],
    String? defaultEngine,
  });

  Future<LeadCommandResult> setLeadAvatar(
    LeadScope scope, {
    required String leadId,
    required String actionId,
    required int expectedAvatarRev,
    required String paletteKey,
    LeadAvatarSource source = LeadAvatarSource.picked,
  });

  Future<LeadCommandResult> setLeadStatus(
    LeadScope scope, {
    required String leadId,
    required String actionId,
    required int expectedMandateRev,
    required LeadStatusAction action,
    Iterable<LeadHandoverItem> handoverItems = const <LeadHandoverItem>[],
  });

  Future<List<LeadHandoverItem>> inspectHandover(
    LeadScope scope,
    String leadId,
  );
}

final class PartnerLeadRegistry implements LeadRegistry {
  PartnerLeadRegistry(
    this._database, {
    DateTime Function()? clock,
    int Function(int max)? nextInt,
    String Function()? newId,
    this._handoverInspector,
    this.workScopeProvider,
    this._outbox,
  }) : _clock = clock ?? DateTime.now,
       _nextInt = nextInt ?? math.Random.secure().nextInt,
       _newId = newId ?? (() => const Uuid().v4());

  final PartnerDatabase _database;
  final DateTime Function() _clock;
  final int Function(int max) _nextInt;
  final String Function() _newId;
  final LeadHandoverInspector? _handoverInspector;

  /// 待送变化登记端口。为空时不登记任何跨端记录，只写本地。
  final SyncOutboxRecorder? _outbox;

  /// 在入站落地期间执行 [action]，其间的本地写入不登记待送变化。
  Future<T> applyInbound<T>(Future<T> Function() action) async {
    final SyncOutboxRecorder? recorder = _outbox;
    if (recorder == null) return action();
    return recorder.withoutOutbound(action);
  }

  /// Resolves the work storage scopes proven for one roster scope.
  ///
  /// The roster and the work graph keep their own released storage keys, so
  /// open items cannot be located from the roster key alone. Returning null
  /// or an empty list means nothing was proven: retirement must then fail
  /// closed instead of treating the lead as free of open items.
  final Future<Iterable<WorkScope>?> Function(LeadScope scope)?
  workScopeProvider;
  Future<void>? _schemaReady;

  static const String _leadsTable = PartnerLeadSchema.leadsTable;
  static const String _receiptsTable = PartnerLeadSchema.receiptsTable;
  static const String _changesTable = PartnerLeadSchema.changesTable;

  Future<void> _ensureSchema() async {
    final Future<void>? existing = _schemaReady;
    if (existing != null) {
      await existing;
      return;
    }
    final Future<void> pending = PartnerLeadSchema.ensure(_database);
    _schemaReady = pending;
    try {
      await pending;
    } catch (_) {
      _schemaReady = null;
      rethrow;
    }
  }

  @override
  Future<List<Lead>> listLeads(LeadScope scope, {String query = ''}) async {
    if (!scope.isValid) return const <Lead>[];
    await _ensureSchema();
    final List<QueryRow> rows = await _database
        .customSelect(
          'SELECT * FROM $_leadsTable '
          'WHERE account_key = ? AND persona_key = ? '
          'ORDER BY CASE status '
          "WHEN 'active' THEN 0 WHEN 'paused' THEN 1 "
          "WHEN 'transferPending' THEN 2 ELSE 3 END, "
          'updated_at DESC, name COLLATE NOCASE ASC',
          variables: <Variable<Object>>[
            Variable<String>(scope.account),
            Variable<String>(scope.persona),
          ],
        )
        .get();
    final List<Lead> leads = rows
        .map(PartnerLeadSchema.leadFromRow)
        .whereType<Lead>()
        .toList(growable: false);
    final String needle = query.trim().toLowerCase();
    if (needle.isEmpty) return leads;
    return leads
        .where((Lead lead) => _matches(lead, needle))
        .toList(growable: false);
  }

  @override
  Future<Lead?> readLead(LeadScope scope, String leadId) async {
    if (!scope.isValid || leadId.trim().isEmpty) return null;
    await _ensureSchema();
    final QueryRow? row = await _database
        .customSelect(
          'SELECT * FROM $_leadsTable '
          'WHERE account_key = ? AND persona_key = ? AND lead_id = ?',
          variables: <Variable<Object>>[
            Variable<String>(scope.account),
            Variable<String>(scope.persona),
            Variable<String>(leadId),
          ],
        )
        .getSingleOrNull();
    return row == null ? null : PartnerLeadSchema.leadFromRow(row);
  }

  @override
  Future<LeadCommandResult> appointLead(
    LeadScope scope, {
    required String actionId,
    required String name,
    required String mandate,
    String exclusions = '',
    List<String> workspaceRefs = const <String>[],
    List<String> skillRefs = const <String>[],
    String? defaultEngine,
    int expectedRev = 0,
    LeadAvatarChoice? avatar,
  }) async {
    if (!scope.isValid) return const LeadCommandResult.denied('scope');
    if (!_validAction(actionId)) {
      return const LeadCommandResult.denied('action-id');
    }
    if (expectedRev != 0) return const LeadCommandResult.stale(null);
    final String cleanName = name.trim();
    final String cleanMandate = mandate.trim();
    if (cleanName.isEmpty || cleanName.length > 80) {
      return const LeadCommandResult.denied('name');
    }
    if (cleanMandate.isEmpty || cleanMandate.length > 1200) {
      return const LeadCommandResult.denied('mandate');
    }
    final String cleanExclusions = exclusions.trim();
    if (cleanExclusions.length > 1200) {
      return const LeadCommandResult.denied('exclusions');
    }
    final List<String> cleanWorkspaces = _cleanList(workspaceRefs);
    final List<String> cleanSkills = _cleanList(skillRefs);
    final String? cleanEngine = _cleanOptional(defaultEngine);
    if (avatar != null && !LeadPaletteCatalog.contains(avatar.paletteKey)) {
      return const LeadCommandResult.denied('palette');
    }
    await _ensureSchema();
    final String fingerprint = _fingerprint(<Object?>[
      'appoint',
      scope.account,
      scope.persona,
      cleanName,
      cleanMandate,
      cleanExclusions,
      cleanWorkspaces,
      cleanSkills,
      cleanEngine,
      expectedRev,
      avatar?.paletteKey,
      avatar?.source.wireValue,
    ]);
    return _database.transaction(() async {
      final _Receipt? prior = await _readReceipt(scope, actionId);
      if (prior != null) return _replay(prior, fingerprint);
      final List<Lead> existing = await _listForScope(scope);
      final String avatarKey =
          avatar?.paletteKey ??
          LeadPaletteCatalog.suggestKey(leads: existing, nextInt: _nextInt);
      final LeadAvatarSource avatarSource =
          avatar?.source ?? LeadAvatarSource.suggested;
      final DateTime now = _clock().toUtc();
      String leadId = _newId();
      while (await _leadExists(scope, leadId)) {
        leadId = _newId();
      }
      final Lead lead = Lead(
        id: leadId,
        name: cleanName,
        mandate: cleanMandate,
        exclusions: cleanExclusions,
        workspaceRefs: cleanWorkspaces,
        skillRefs: cleanSkills,
        defaultEngine: cleanEngine,
        mandateRev: 1,
        status: LeadStatus.active,
        avatarKey: avatarKey,
        avatarSource: avatarSource,
        avatarRev: 1,
        createdAt: now,
        updatedAt: now,
      );
      await _insertLead(scope, lead);
      await _writeReceipt(scope, actionId, fingerprint, lead, now);
      await _recordChange(scope, leadId, actionId, 'appoint', lead, now);
      return LeadCommandResult.applied(lead);
    });
  }

  @override
  Future<LeadCommandResult> reviseLead(
    LeadScope scope, {
    required String leadId,
    required String actionId,
    required int expectedMandateRev,
    required String name,
    required String mandate,
    String exclusions = '',
    List<String> workspaceRefs = const <String>[],
    List<String> skillRefs = const <String>[],
    String? defaultEngine,
  }) async {
    if (!scope.isValid) return const LeadCommandResult.denied('scope');
    if (!_validAction(actionId) || expectedMandateRev < 1) {
      return const LeadCommandResult.denied('action-id');
    }
    final String cleanName = name.trim();
    final String cleanMandate = mandate.trim();
    if (cleanName.isEmpty || cleanName.length > 80) {
      return const LeadCommandResult.denied('name');
    }
    if (cleanMandate.isEmpty || cleanMandate.length > 1200) {
      return const LeadCommandResult.denied('mandate');
    }
    final String cleanExclusions = exclusions.trim();
    if (cleanExclusions.length > 1200) {
      return const LeadCommandResult.denied('exclusions');
    }
    final List<String> cleanWorkspaces = _cleanList(workspaceRefs);
    final List<String> cleanSkills = _cleanList(skillRefs);
    final String? cleanEngine = _cleanOptional(defaultEngine);
    await _ensureSchema();
    final String fingerprint = _fingerprint(<Object?>[
      'revise',
      scope.account,
      scope.persona,
      leadId,
      expectedMandateRev,
      cleanName,
      cleanMandate,
      cleanExclusions,
      cleanWorkspaces,
      cleanSkills,
      cleanEngine,
    ]);
    return _database.transaction(() async {
      final _Receipt? prior = await _readReceipt(scope, actionId);
      if (prior != null) return _replay(prior, fingerprint);
      final Lead? current = await _readLead(scope, leadId);
      if (current == null) return const LeadCommandResult.denied('not-found');
      if (current.isRetired) {
        return LeadCommandResult.denied('retired', current: current);
      }
      if (current.mandateRev != expectedMandateRev) {
        return LeadCommandResult.stale(current);
      }
      final bool changed =
          current.name != cleanName ||
          current.mandate != cleanMandate ||
          current.exclusions != cleanExclusions ||
          !_sameList(current.workspaceRefs, cleanWorkspaces) ||
          !_sameList(current.skillRefs, cleanSkills) ||
          current.defaultEngine != cleanEngine;
      final DateTime now = _clock().toUtc();
      final Lead next = changed
          ? current.copyWith(
              name: cleanName,
              mandate: cleanMandate,
              exclusions: cleanExclusions,
              workspaceRefs: cleanWorkspaces,
              skillRefs: cleanSkills,
              defaultEngine: cleanEngine,
              clearDefaultEngine: cleanEngine == null,
              mandateRev: current.mandateRev + 1,
              updatedAt: now,
            )
          : current;
      if (changed) {
        await _updateLead(scope, next);
        await _recordChange(scope, leadId, actionId, 'revise', next, now);
      }
      await _writeReceipt(scope, actionId, fingerprint, next, now);
      return LeadCommandResult.applied(next);
    });
  }

  @override
  Future<LeadCommandResult> setLeadAvatar(
    LeadScope scope, {
    required String leadId,
    required String actionId,
    required int expectedAvatarRev,
    required String paletteKey,
    LeadAvatarSource source = LeadAvatarSource.picked,
  }) async {
    if (!scope.isValid) return const LeadCommandResult.denied('scope');
    if (!_validAction(actionId) || expectedAvatarRev < 1) {
      return const LeadCommandResult.denied('action-id');
    }
    if (!LeadPaletteCatalog.contains(paletteKey)) {
      return const LeadCommandResult.denied('palette');
    }
    await _ensureSchema();
    final SyncOutboxRecorder? outbox = _outbox;
    if (outbox != null) {
      // 建表必须在写事务之外完成。
      await outbox.prepare();
    }
    final String fingerprint = _fingerprint(<Object?>[
      'avatar',
      scope.account,
      scope.persona,
      leadId,
      expectedAvatarRev,
      paletteKey,
      source.wireValue,
    ]);
    return _database.transaction(() async {
      final _Receipt? prior = await _readReceipt(scope, actionId);
      if (prior != null) return _replay(prior, fingerprint);
      final Lead? current = await _readLead(scope, leadId);
      if (current == null) return const LeadCommandResult.denied('not-found');
      if (current.isRetired) {
        return LeadCommandResult.denied('retired', current: current);
      }
      if (current.avatarRev != expectedAvatarRev) {
        return LeadCommandResult.stale(current);
      }
      final DateTime now = _clock().toUtc();
      final bool colorChanged = current.avatarKey != paletteKey;
      final bool sourceChanged = current.avatarSource != source;
      final Lead next = !colorChanged && !sourceChanged
          ? current
          : current.copyWith(
              avatarKey: paletteKey,
              avatarSource: source,
              avatarRev: colorChanged
                  ? current.avatarRev + 1
                  : current.avatarRev,
              updatedAt: now,
            );
      if (!identical(next, current)) {
        await _updateLead(scope, next);
        if (colorChanged) {
          await _recordChange(scope, leadId, actionId, 'avatar', next, now);
          if (outbox != null) {
            // 未配置或无权时返回 skipped，本地写入照常成立；登记本身失败会
            // 连同本地写入一起回滚。
            await outbox.record(
              LeadAvatarSyncRecorder.draftFor(
                account: scope.account,
                persona: scope.persona,
                leadId: leadId,
                actionId: actionId,
                baseAvatarRev: current.avatarRev,
                nextAvatarRev: next.avatarRev,
                paletteKey: paletteKey,
                occurredAt: now,
              ),
            );
          }
        }
      }
      await _writeReceipt(scope, actionId, fingerprint, next, now);
      return LeadCommandResult.applied(next);
    });
  }

  @override
  Future<LeadCommandResult> setLeadStatus(
    LeadScope scope, {
    required String leadId,
    required String actionId,
    required int expectedMandateRev,
    required LeadStatusAction action,
    Iterable<LeadHandoverItem> handoverItems = const <LeadHandoverItem>[],
  }) async {
    if (!scope.isValid) return const LeadCommandResult.denied('scope');
    if (!_validAction(actionId) || expectedMandateRev < 1) {
      return const LeadCommandResult.denied('action-id');
    }
    await _ensureSchema();
    final List<LeadHandoverItem> supplied = cleanLeadHandoverItems(
      handoverItems,
    );
    final String fingerprint = _fingerprint(<Object?>[
      'status',
      scope.account,
      scope.persona,
      leadId,
      expectedMandateRev,
      action.wireValue,
      supplied
          .map((LeadHandoverItem item) => '${item.kind.wireValue}:${item.ref}')
          .toList(growable: false),
    ]);
    return _database.transaction(() async {
      final _Receipt? prior = await _readReceipt(scope, actionId);
      if (prior != null) return _replay(prior, fingerprint);
      final Lead? current = await _readLead(scope, leadId);
      if (current == null) return const LeadCommandResult.denied('not-found');
      if (current.mandateRev != expectedMandateRev) {
        return LeadCommandResult.stale(current);
      }
      final DateTime now = _clock().toUtc();
      if (current.isRetired) {
        if (action != LeadStatusAction.retire) {
          return LeadCommandResult.denied('retired', current: current);
        }
        await _writeReceipt(scope, actionId, fingerprint, current, now);
        return LeadCommandResult.applied(current);
      }
      List<LeadHandoverItem> unresolved = const <LeadHandoverItem>[];
      if (action == LeadStatusAction.retire ||
          action == LeadStatusAction.transferPending) {
        unresolved = supplied.isEmpty
            ? await _inspectOpenItems(scope, leadId)
            : supplied;
      }
      if (action == LeadStatusAction.transferPending && unresolved.isEmpty) {
        return LeadCommandResult.denied('no-handover', current: current);
      }
      LeadStatus? nextStatus;
      List<LeadHandoverItem> nextHandover = current.handoverItems;
      switch ((current.status, action)) {
        case (LeadStatus.active, LeadStatusAction.pause):
          nextStatus = LeadStatus.paused;
        case (LeadStatus.paused, LeadStatusAction.pause):
          nextStatus = LeadStatus.paused;
        case (LeadStatus.active, LeadStatusAction.resume):
          nextStatus = LeadStatus.active;
        case (LeadStatus.paused, LeadStatusAction.resume):
          nextStatus = LeadStatus.active;
        case (LeadStatus.transferPending, LeadStatusAction.resume):
          nextStatus = LeadStatus.active;
          nextHandover = const <LeadHandoverItem>[];
        case (_, LeadStatusAction.retire):
          nextStatus = unresolved.isEmpty
              ? LeadStatus.retired
              : LeadStatus.transferPending;
          nextHandover = unresolved;
        case (_, LeadStatusAction.transferPending):
          nextStatus = LeadStatus.transferPending;
          nextHandover = unresolved;
        default:
          nextStatus = null;
      }
      if (nextStatus == null) {
        return LeadCommandResult.denied('invalid-transition', current: current);
      }
      final bool changed =
          current.status != nextStatus ||
          !sameLeadHandover(current.handoverItems, nextHandover);
      final Lead next = changed
          ? current.copyWith(
              status: nextStatus,
              handoverItems: nextHandover,
              mandateRev: current.mandateRev + 1,
              updatedAt: now,
            )
          : current;
      if (changed) {
        await _updateLead(scope, next);
        await _recordChange(
          scope,
          leadId,
          actionId,
          nextStatus == LeadStatus.transferPending
              ? LeadStatusAction.transferPending.wireValue
              : action.wireValue,
          next,
          now,
        );
      }
      await _writeReceipt(scope, actionId, fingerprint, next, now);
      return LeadCommandResult.applied(next);
    });
  }

  @override
  Future<List<LeadHandoverItem>> inspectHandover(
    LeadScope scope,
    String leadId,
  ) async {
    if (!scope.isValid || leadId.trim().isEmpty) {
      return const <LeadHandoverItem>[];
    }
    await _ensureSchema();
    return _inspectOpenItems(scope, leadId);
  }

  Future<List<LeadHandoverItem>> _inspectOpenItems(
    LeadScope scope,
    String leadId,
  ) async {
    if (_handoverInspector != null) {
      return inspectLeadHandover(
        _database,
        scope,
        leadId,
        inspector: _handoverInspector,
      );
    }
    if (scope.isLocal) {
      return const <LeadHandoverItem>[];
    }
    final provider = workScopeProvider;
    final Iterable<WorkScope>? proven = provider == null
        ? null
        : await provider(scope);
    if (proven == null) {
      throw const LeadHandoverUnverified('work-scope-unproven');
    }
    return inspectLeadHandover(_database, scope, leadId, workScopes: proven);
  }

  Future<List<Lead>> _listForScope(LeadScope scope) async {
    final List<QueryRow> rows = await _database
        .customSelect(
          'SELECT * FROM $_leadsTable '
          'WHERE account_key = ? AND persona_key = ?',
          variables: <Variable<Object>>[
            Variable<String>(scope.account),
            Variable<String>(scope.persona),
          ],
        )
        .get();
    return rows
        .map(PartnerLeadSchema.leadFromRow)
        .whereType<Lead>()
        .toList(growable: false);
  }

  Future<bool> _leadExists(LeadScope scope, String leadId) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT 1 AS found FROM $_leadsTable '
          'WHERE account_key = ? AND persona_key = ? AND lead_id = ? LIMIT 1',
          variables: <Variable<Object>>[
            Variable<String>(scope.account),
            Variable<String>(scope.persona),
            Variable<String>(leadId),
          ],
        )
        .getSingleOrNull();
    return row != null;
  }

  Future<Lead?> _readLead(LeadScope scope, String leadId) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT * FROM $_leadsTable '
          'WHERE account_key = ? AND persona_key = ? AND lead_id = ?',
          variables: <Variable<Object>>[
            Variable<String>(scope.account),
            Variable<String>(scope.persona),
            Variable<String>(leadId),
          ],
        )
        .getSingleOrNull();
    return row == null ? null : PartnerLeadSchema.leadFromRow(row);
  }

  Future<void> _insertLead(LeadScope scope, Lead lead) async {
    await _database.customStatement(
      'INSERT INTO $_leadsTable ('
      'account_key, persona_key, lead_id, name, mandate, exclusions, '
      'workspace_refs_json, skill_refs_json, default_engine, mandate_rev, '
      'status, avatar_key, avatar_source, avatar_rev, handover_items_json, '
      'created_at, updated_at'
      ') VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        scope.account,
        scope.persona,
        lead.id,
        lead.name,
        lead.mandate,
        lead.exclusions,
        jsonEncode(lead.workspaceRefs),
        jsonEncode(lead.skillRefs),
        lead.defaultEngine,
        lead.mandateRev,
        lead.status.wireValue,
        lead.avatarKey,
        lead.avatarSource.wireValue,
        lead.avatarRev,
        jsonEncode(
          lead.handoverItems
              .map((LeadHandoverItem item) => item.toJson())
              .toList(growable: false),
        ),
        lead.createdAt.microsecondsSinceEpoch,
        lead.updatedAt.microsecondsSinceEpoch,
      ],
    );
  }

  Future<void> _updateLead(LeadScope scope, Lead lead) async {
    await _database.customStatement(
      'UPDATE $_leadsTable SET '
      'name = ?, mandate = ?, exclusions = ?, workspace_refs_json = ?, '
      'skill_refs_json = ?, default_engine = ?, mandate_rev = ?, status = ?, '
      'avatar_key = ?, avatar_source = ?, avatar_rev = ?, '
      'handover_items_json = ?, updated_at = ? '
      'WHERE account_key = ? AND persona_key = ? AND lead_id = ?',
      <Object?>[
        lead.name,
        lead.mandate,
        lead.exclusions,
        jsonEncode(lead.workspaceRefs),
        jsonEncode(lead.skillRefs),
        lead.defaultEngine,
        lead.mandateRev,
        lead.status.wireValue,
        lead.avatarKey,
        lead.avatarSource.wireValue,
        lead.avatarRev,
        jsonEncode(
          lead.handoverItems
              .map((LeadHandoverItem item) => item.toJson())
              .toList(growable: false),
        ),
        lead.updatedAt.microsecondsSinceEpoch,
        scope.account,
        scope.persona,
        lead.id,
      ],
    );
  }

  Future<_Receipt?> _readReceipt(LeadScope scope, String actionId) async {
    final QueryRow? row = await _database
        .customSelect(
          'SELECT fingerprint, result_json FROM $_receiptsTable '
          'WHERE account_key = ? AND persona_key = ? AND action_id = ?',
          variables: <Variable<Object>>[
            Variable<String>(scope.account),
            Variable<String>(scope.persona),
            Variable<String>(actionId),
          ],
        )
        .getSingleOrNull();
    if (row == null) return null;
    final Object? fingerprint = row.data['fingerprint'];
    final Object? result = row.data['result_json'];
    if (fingerprint is! String || result is! String) return null;
    return _Receipt(fingerprint, result);
  }

  LeadCommandResult _replay(_Receipt receipt, String fingerprint) {
    if (receipt.fingerprint != fingerprint) {
      return const LeadCommandResult.conflict();
    }
    final Lead? lead = Lead.fromJson(jsonDecode(receipt.resultJson));
    if (lead == null) {
      return const LeadCommandResult.denied('receipt-corrupt');
    }
    return LeadCommandResult.duplicate(lead);
  }

  Future<void> _writeReceipt(
    LeadScope scope,
    String actionId,
    String fingerprint,
    Lead lead,
    DateTime now,
  ) async {
    await _database.customStatement(
      'INSERT INTO $_receiptsTable '
      '(account_key, persona_key, action_id, fingerprint, result_json, created_at) '
      'VALUES (?, ?, ?, ?, ?, ?)',
      <Object?>[
        scope.account,
        scope.persona,
        actionId,
        fingerprint,
        jsonEncode(lead.toJson()),
        now.microsecondsSinceEpoch,
      ],
    );
  }

  Future<void> _recordChange(
    LeadScope scope,
    String leadId,
    String actionId,
    String kind,
    Lead lead,
    DateTime now,
  ) async {
    await _database.customStatement(
      'INSERT INTO $_changesTable '
      '(account_key, persona_key, lead_id, action_id, kind, payload_json, created_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        scope.account,
        scope.persona,
        leadId,
        actionId,
        kind,
        jsonEncode(lead.toJson()),
        now.microsecondsSinceEpoch,
      ],
    );
  }
}
