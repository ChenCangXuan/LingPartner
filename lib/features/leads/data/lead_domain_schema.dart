/// 负责人领域（对话、问询、归属交接、长期义务与专业经验）的持久表。
///
/// 全部落在既有伙伴库 [PartnerDatabase] 里，按账户与伙伴作用域分隔，
/// 不另建可独立关单的第二业务库。各表以幂等方式惰性创建。
library;

import '../../../data/db/databases.dart';

abstract final class LeadDomainSchema {
  static const String dialogues = 'lead_dialogues';
  static const String dialogueMessages = 'lead_dialogue_messages';
  static const String executionBindings = 'lead_execution_bindings';
  static const String consultations = 'lead_consultations';
  static const String consultationActions = 'lead_consultation_actions';
  static const String consultationReplies = 'lead_consultation_replies';
  static const String contentGrants = 'lead_content_grants';
  static const String duties = 'lead_duties';
  static const String dutyOccurrences = 'lead_duty_occurrences';
  static const String dutyReceipts = 'lead_duty_receipts';
  static const String practices = 'lead_practices';
  static const String practiceEvidence = 'lead_practice_evidence';
  static const String practiceOverrides = 'lead_practice_overrides';
  static const String plans = 'lead_plans';
  static const String planItems = 'lead_plan_items';
  static const String planRevisions = 'lead_plan_revisions';
  static const String planLateResults = 'lead_plan_late_results';
  static const String ownerStates = 'lead_owner_states';
  static const String ownerTransfers = 'lead_owner_transfers';
  static const String writerFences = 'lead_writer_fences';
  static const String writerResults = 'lead_writer_results';
  static const String sendGates = 'lead_send_gates';
  static const String sendAttempts = 'lead_send_attempts';

  static Future<void> ensure(PartnerDatabase database) async {
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $dialogues ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'dialogue_id TEXT NOT NULL, '
      'kind TEXT NOT NULL, '
      'lead_id TEXT, '
      'address_key TEXT NOT NULL, '
      'participant_refs_json TEXT NOT NULL, '
      'created_at INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, dialogue_id), '
      'UNIQUE (account_key, persona_key, address_key)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $dialogueMessages ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'dialogue_id TEXT NOT NULL, '
      'client_message_id TEXT NOT NULL, '
      'message_ref TEXT NOT NULL, '
      'seq INTEGER NOT NULL, '
      'origin TEXT NOT NULL, '
      'body_ref TEXT NOT NULL, '
      'quote_ref TEXT, '
      'work_ref TEXT, '
      'created_at INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, dialogue_id, client_message_id)'
      ')',
    );
    await database.customStatement(
      'CREATE INDEX IF NOT EXISTS idx_lead_dialogue_messages_seq '
      'ON $dialogueMessages (account_key, persona_key, dialogue_id, seq)',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $executionBindings ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'work_id TEXT NOT NULL, '
      'part_id TEXT NOT NULL, '
      'execution_generation INTEGER NOT NULL, '
      'tool TEXT NOT NULL, '
      'session_ref TEXT NOT NULL, '
      'cursor TEXT NOT NULL, '
      'checkpoint_ref TEXT NOT NULL, '
      'state TEXT NOT NULL, '
      'created_at INTEGER NOT NULL, '
      'updated_at INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, work_id, part_id, '
      'execution_generation)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $consultations ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'request_id TEXT NOT NULL, '
      'work_id TEXT NOT NULL, '
      'rev INTEGER NOT NULL, '
      'part_id TEXT, '
      'execution_generation INTEGER NOT NULL, '
      'initiator TEXT NOT NULL, '
      'recipient TEXT NOT NULL, '
      'parent_id TEXT, '
      'root_id TEXT NOT NULL, '
      'kind TEXT NOT NULL, '
      'originals_json TEXT NOT NULL, '
      'materials_json TEXT NOT NULL, '
      'visibility TEXT NOT NULL, '
      'state TEXT NOT NULL, '
      'due_at INTEGER, '
      'action_id TEXT NOT NULL, '
      'question_key TEXT NOT NULL, '
      'created_at INTEGER NOT NULL, '
      'updated_at INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, request_id)'
      ')',
    );
    await database.customStatement(
      'CREATE INDEX IF NOT EXISTS idx_lead_consultations_work '
      'ON $consultations (account_key, persona_key, work_id, rev, state)',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $consultationActions ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'action_id TEXT NOT NULL, '
      'request_id TEXT NOT NULL, '
      'created_at INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, action_id)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $consultationReplies ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'request_id TEXT NOT NULL, '
      'message_id TEXT NOT NULL, '
      'message_ref TEXT NOT NULL, '
      'by_ref TEXT NOT NULL, '
      'to_ref TEXT NOT NULL, '
      'body_ref TEXT NOT NULL, '
      'restricted INTEGER NOT NULL, '
      'attachments_json TEXT NOT NULL, '
      'terminal INTEGER NOT NULL, '
      'created_at INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, request_id, message_id)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $contentGrants ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'lead_id TEXT NOT NULL, '
      'can_read_private INTEGER NOT NULL, '
      'can_read_roster INTEGER NOT NULL, '
      'can_read_restricted_attachments INTEGER NOT NULL, '
      'updated_at INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, lead_id)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $duties ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'duty_id TEXT NOT NULL, '
      'lead_id TEXT NOT NULL, '
      'rule_ref TEXT NOT NULL, '
      'time_zone TEXT NOT NULL, '
      'series TEXT NOT NULL, '
      'occurrence TEXT NOT NULL, '
      'next_check INTEGER, '
      'last_observed TEXT NOT NULL, '
      'condition TEXT NOT NULL, '
      'work_ref TEXT, '
      'state TEXT NOT NULL, '
      'created_at INTEGER NOT NULL, '
      'updated_at INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, duty_id)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $dutyOccurrences ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'duty_id TEXT NOT NULL, '
      'occurrence TEXT NOT NULL, '
      'state TEXT NOT NULL, '
      'inspected INTEGER NOT NULL, '
      'source_version TEXT NOT NULL, '
      'follow_up_count INTEGER NOT NULL, '
      'next_check INTEGER, '
      'updated_at INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, duty_id, occurrence)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $dutyReceipts ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'receipt_id TEXT NOT NULL, '
      'duty_id TEXT NOT NULL, '
      'occurrence TEXT NOT NULL, '
      'source_session_ref TEXT NOT NULL, '
      'verified INTEGER NOT NULL, '
      'created_at INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, receipt_id)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $practices ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'practice_id TEXT NOT NULL, '
      'lead_id TEXT NOT NULL, '
      'subject TEXT NOT NULL, '
      'value_ref TEXT NOT NULL, '
      'value_num INTEGER NOT NULL, '
      'scope_ref TEXT NOT NULL, '
      'valid_from INTEGER NOT NULL, '
      'review_at INTEGER, '
      'status TEXT NOT NULL, '
      'supersedes TEXT, '
      "origin TEXT NOT NULL DEFAULT 'observed', "
      "visibility_scope TEXT NOT NULL DEFAULT 'scope', "
      'allowed_audience TEXT, '
      'needs_review INTEGER NOT NULL DEFAULT 0, '
      'reason TEXT, '
      'created_at INTEGER NOT NULL, '
      'updated_at INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, practice_id)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $practiceEvidence ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'practice_id TEXT NOT NULL, '
      'evidence_ref TEXT NOT NULL, '
      'occurrence_ref TEXT NOT NULL, '
      'source_ref TEXT NOT NULL, '
      'forwarded INTEGER NOT NULL, '
      'matter_ref TEXT, '
      'invalidated_at INTEGER, '
      'invalidated_reason TEXT, '
      'created_at INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, practice_id, evidence_ref)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $practiceOverrides ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'lead_id TEXT NOT NULL, '
      'subject TEXT NOT NULL, '
      'occurrence_ref TEXT NOT NULL, '
      'value_num INTEGER NOT NULL, '
      'value_ref TEXT NOT NULL, '
      'created_at INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, lead_id, subject, '
      'occurrence_ref)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $plans ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'work_id TEXT NOT NULL, '
      'title TEXT NOT NULL, '
      'roster_version INTEGER NOT NULL, '
      'people INTEGER NOT NULL, '
      'amount_per_person INTEGER NOT NULL, '
      'revision INTEGER NOT NULL, '
      'accepted_revision INTEGER NOT NULL, '
      'hold_sends INTEGER NOT NULL, '
      'status TEXT NOT NULL, '
      'relevant_rechecks INTEGER NOT NULL, '
      'created_at INTEGER NOT NULL, '
      'updated_at INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, work_id)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $planItems ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'work_id TEXT NOT NULL, '
      'item_ref TEXT NOT NULL, '
      'kind TEXT NOT NULL, '
      'value_ref TEXT NOT NULL, '
      'numeric_value INTEGER NOT NULL, '
      'dependency_keys_json TEXT NOT NULL, '
      'verified INTEGER NOT NULL, '
      'updated_revision INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, work_id, item_ref)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $planRevisions ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'work_id TEXT NOT NULL, '
      'revision INTEGER NOT NULL, '
      'source_version INTEGER NOT NULL, '
      'source_ref TEXT NOT NULL, '
      'accepted INTEGER NOT NULL, '
      'changed_keys_json TEXT NOT NULL, '
      'rechecked_items_json TEXT NOT NULL, '
      'created_at INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, work_id, revision)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $planLateResults ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'work_id TEXT NOT NULL, '
      'source_revision INTEGER NOT NULL, '
      'payload_ref TEXT NOT NULL, '
      'accepted INTEGER NOT NULL, '
      'recorded_at INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, work_id, source_revision, '
      'payload_ref)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $ownerStates ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'work_id TEXT NOT NULL, '
      'owner_lead_id TEXT NOT NULL, '
      'owner_generation INTEGER NOT NULL, '
      'accepted_rev INTEGER NOT NULL, '
      'updated_at INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, work_id)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $ownerTransfers ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'transfer_id TEXT NOT NULL, '
      'action_id TEXT NOT NULL, '
      'work_id TEXT NOT NULL, '
      'item_refs_json TEXT NOT NULL, '
      'from_lead_id TEXT NOT NULL, '
      'to_lead_id TEXT NOT NULL, '
      'expected_owner_generation INTEGER NOT NULL, '
      'state TEXT NOT NULL, '
      'old_writer_stopped INTEGER NOT NULL, '
      'requires_verification INTEGER NOT NULL, '
      'created_at INTEGER NOT NULL, '
      'updated_at INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, transfer_id), '
      'UNIQUE (account_key, persona_key, action_id)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $writerFences ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'work_id TEXT NOT NULL, '
      'generation INTEGER NOT NULL, '
      'writer_ref TEXT NOT NULL, '
      'fenced INTEGER NOT NULL, '
      'updated_at INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, work_id, generation)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $writerResults ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'work_id TEXT NOT NULL, '
      'result_id TEXT NOT NULL, '
      'writer_ref TEXT NOT NULL, '
      'generation INTEGER NOT NULL, '
      'accepted INTEGER NOT NULL, '
      'reason TEXT NOT NULL, '
      'recorded_at INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, work_id, result_id)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $sendGates ('
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'sender_ref TEXT NOT NULL, '
      'channel_ref TEXT NOT NULL, '
      'work_id TEXT NOT NULL, '
      'stopped INTEGER NOT NULL, '
      'updated_at INTEGER NOT NULL, '
      'PRIMARY KEY (account_key, persona_key, sender_ref, channel_ref, work_id)'
      ')',
    );
    await database.customStatement(
      'CREATE TABLE IF NOT EXISTS $sendAttempts ('
      'attempt_id INTEGER PRIMARY KEY AUTOINCREMENT, '
      'account_key TEXT NOT NULL, '
      'persona_key TEXT NOT NULL, '
      'sender_ref TEXT NOT NULL, '
      'channel_ref TEXT NOT NULL, '
      'work_id TEXT NOT NULL, '
      'authorized INTEGER NOT NULL, '
      'stopped INTEGER NOT NULL, '
      'sent INTEGER NOT NULL, '
      'reason TEXT NOT NULL, '
      'created_at INTEGER NOT NULL'
      ')',
    );
    for (final (String column, String definition) in <(String, String)>[
      ('origin', "TEXT NOT NULL DEFAULT 'observed'"),
      ('visibility_scope', "TEXT NOT NULL DEFAULT 'scope'"),
      ('allowed_audience', 'TEXT'),
      ('needs_review', 'INTEGER NOT NULL DEFAULT 0'),
      ('reason', 'TEXT'),
    ]) {
      await _ensureColumn(database, practices, column, definition);
    }
    for (final (String column, String definition) in <(String, String)>[
      ('matter_ref', 'TEXT'),
      ('invalidated_at', 'INTEGER'),
      ('invalidated_reason', 'TEXT'),
    ]) {
      await _ensureColumn(database, practiceEvidence, column, definition);
    }
  }

  static Future<void> _ensureColumn(
    PartnerDatabase database,
    String table,
    String column,
    String definition,
  ) async {
    final rows = await database.customSelect('PRAGMA table_info($table)').get();
    if (rows.any((row) => row.data['name'] == column)) return;
    await database.customStatement(
      'ALTER TABLE $table ADD COLUMN $column $definition',
    );
  }
}
