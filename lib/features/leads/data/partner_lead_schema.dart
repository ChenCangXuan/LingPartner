import 'dart:convert';

import 'package:drift/drift.dart';

import '../../../data/db/databases.dart';
import '../domain/lead_models.dart';

abstract final class PartnerLeadSchema {
  static const String leadsTable = 'partner_leads';
  static const String receiptsTable = 'partner_lead_receipts';
  static const String changesTable = 'partner_lead_changes';

  static Future<void> ensure(PartnerDatabase database) async {
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $leadsTable ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'lead_id TEXT NOT NULL, '
      'name TEXT NOT NULL, '
      'mandate TEXT NOT NULL, '
      'exclusions TEXT NOT NULL, '
      'workspace_refs_json TEXT NOT NULL, '
      'skill_refs_json TEXT NOT NULL, '
      'default_engine TEXT, '
      'mandate_rev INTEGER NOT NULL, '
      'status TEXT NOT NULL, '
      'avatar_key TEXT NOT NULL, '
      "avatar_source TEXT NOT NULL DEFAULT 'suggested', "
      'avatar_rev INTEGER NOT NULL, '
      "handover_items_json TEXT NOT NULL DEFAULT '[]', "
      'created_at INTEGER NOT NULL, '
      'updated_at INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, lead_id)'
      ')',
    );
    await _ensureColumn(
      database,
      'avatar_source',
      "TEXT NOT NULL DEFAULT 'suggested'",
    );
    await _ensureColumn(
      database,
      'handover_items_json',
      "TEXT NOT NULL DEFAULT '[]'",
    );
    await database.customStatement(
      'CREATE INDEX IF NOT EXISTS idx_partner_leads_scope_status '
      'ON $leadsTable (account_key, persona_key, status, updated_at DESC)',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $receiptsTable ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'action_id TEXT NOT NULL, '
      'fingerprint TEXT NOT NULL, '
      'result_json TEXT NOT NULL, '
      'created_at INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, action_id)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $changesTable ('
      'change_seq INTEGER PRIMARY KEY AUTOINCREMENT, '
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'lead_id TEXT NOT NULL, '
      'action_id TEXT NOT NULL, '
      'kind TEXT NOT NULL, '
      'payload_json TEXT NOT NULL, '
      'created_at INTEGER NOT NULL, '
      'UNIQUE (account_key, persona_key, action_id)'
      ')',
    );
  }

  static Future<void> _ensureColumn(
    PartnerDatabase database,
    String name,
    String definition,
  ) async {
    final List<QueryRow> rows = await database
        .customSelect('PRAGMA table_info($leadsTable)')
        .get();
    final Set<String> columns = rows
        .map((QueryRow row) => row.data['name'])
        .whereType<String>()
        .toSet();
    if (columns.contains(name)) return;
    await database.customStatement(
      'ALTER TABLE $leadsTable ADD COLUMN $name $definition',
    );
  }

  static Lead? leadFromRow(QueryRow row) {
    final Object? account = row.data['account_key'];
    final Object? persona = row.data['persona_key'];
    final Object? leadId = row.data['lead_id'];
    final Object? name = row.data['name'];
    final Object? mandate = row.data['mandate'];
    final Object? exclusions = row.data['exclusions'];
    final Object? workspaces = row.data['workspace_refs_json'];
    final Object? skills = row.data['skill_refs_json'];
    final Object? defaultEngine = row.data['default_engine'];
    final Object? mandateRev = row.data['mandate_rev'];
    final Object? status = row.data['status'];
    final Object? avatarKey = row.data['avatar_key'];
    final Object? avatarSource = row.data['avatar_source'];
    final Object? avatarRev = row.data['avatar_rev'];
    final Object? handover = row.data['handover_items_json'];
    final Object? createdAt = row.data['created_at'];
    final Object? updatedAt = row.data['updated_at'];
    if (account is! String ||
        persona is! String ||
        leadId is! String ||
        name is! String ||
        mandate is! String ||
        exclusions is! String ||
        workspaces is! String ||
        skills is! String ||
        mandateRev is! int ||
        status is! String ||
        avatarKey is! String ||
        avatarRev is! int ||
        createdAt is! int ||
        updatedAt is! int) {
      return null;
    }
    return Lead(
      id: leadId,
      name: name,
      mandate: mandate,
      exclusions: exclusions,
      workspaceRefs: _decodeList(workspaces),
      skillRefs: _decodeList(skills),
      defaultEngine: defaultEngine is String && defaultEngine.trim().isNotEmpty
          ? defaultEngine
          : null,
      mandateRev: mandateRev,
      status: LeadStatus.fromWire(status),
      avatarKey: avatarKey,
      avatarSource: LeadAvatarSource.fromWire(
        avatarSource is String ? avatarSource : null,
      ),
      avatarRev: avatarRev,
      handoverItems: _decodeHandover(handover is String ? handover : '[]'),
      createdAt: DateTime.fromMicrosecondsSinceEpoch(createdAt, isUtc: true),
      updatedAt: DateTime.fromMicrosecondsSinceEpoch(updatedAt, isUtc: true),
    );
  }

  static List<String> _decodeList(String raw) {
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! List) return const <String>[];
      return decoded
          .whereType<String>()
          .map((String value) => value.trim())
          .where((String value) => value.isNotEmpty)
          .toList(growable: false);
    } on FormatException {
      return const <String>[];
    }
  }

  static List<LeadHandoverItem> _decodeHandover(String raw) {
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! List) return const <LeadHandoverItem>[];
      final Set<LeadHandoverItem> seen = <LeadHandoverItem>{};
      final List<LeadHandoverItem> items = <LeadHandoverItem>[];
      for (final Object? entry in decoded) {
        final LeadHandoverItem? item = LeadHandoverItem.fromJson(entry);
        if (item != null && seen.add(item)) items.add(item);
        if (items.length == 64) break;
      }
      return items;
    } on FormatException {
      return const <LeadHandoverItem>[];
    }
  }
}
