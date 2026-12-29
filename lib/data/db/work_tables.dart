import 'package:drift/drift.dart';

/// Work identifiers are only unique inside a verified account and persona.
mixin _WorkIdentity on Table {
  TextColumn get accountKey => text()();
  TextColumn get personaKey => text()();
  TextColumn get workId => text()();
}

@DataClassName('WorkRootRow')
class WorkRoots extends Table with _WorkIdentity {
  TextColumn get ownerId => text()();
  IntColumn get recordVersion => integer()();
  IntColumn get revision => integer()();
  IntColumn get changedMicros => integer()();
  TextColumn get progressJson => text()();
  TextColumn get noticeId => text().nullable()();
  IntColumn get receivedMicros => integer().nullable()();

  @override
  Set<Column<Object>> get primaryKey => {accountKey, personaKey, workId};
}

/// Each revision stores its requirement references and corresponding evidence.
/// Earlier revisions are immutable. No source message body or attachment bytes.
@DataClassName('WorkRevisionRow')
class WorkRevisions extends Table with _WorkIdentity {
  IntColumn get revision => integer()();
  TextColumn get sourceRef => text()();
  TextColumn get partsJson => text()();
  TextColumn get materialsJson => text()();
  TextColumn get checksJson => text()();
  TextColumn get retiredJson => text()();

  @override
  List<String> get customConstraints => [
    'FOREIGN KEY (account_key, persona_key, work_id) REFERENCES work_roots (account_key, persona_key, work_id)',
  ];

  @override
  Set<Column<Object>> get primaryKey => {
    accountKey,
    personaKey,
    workId,
    revision,
  };
}

@DataClassName('WorkReceiptRow')
class WorkReceipts extends Table with _WorkIdentity {
  TextColumn get commandId => text()();
  TextColumn get fingerprint => text()();
  IntColumn get recordVersion => integer()();
  TextColumn get outcome => text()();
  TextColumn get reason => text().nullable()();
  TextColumn get changedIdsJson => text()();

  @override
  Set<Column<Object>> get primaryKey => {
    accountKey,
    personaKey,
    workId,
    commandId,
  };
}

@DataClassName('WorkFollowUpRow')
class WorkFollowUps extends Table with _WorkIdentity {
  TextColumn get actionId => text()();
  IntColumn get revision => integer()();
  TextColumn get kind => text()();
  TextColumn get partId => text().nullable()();
  IntColumn get dueMicros => integer()();
  TextColumn get claimant => text().nullable()();
  IntColumn get claimedMicros => integer().nullable()();

  @override
  List<String> get customConstraints => [
    'FOREIGN KEY (account_key, persona_key, work_id, revision) REFERENCES work_revisions (account_key, persona_key, work_id, revision)',
  ];

  @override
  Set<Column<Object>> get primaryKey => {
    accountKey,
    personaKey,
    workId,
    actionId,
  };
}

@DataClassName('WorkSessionLinkRow')
class WorkSessionLinks extends Table with _WorkIdentity {
  TextColumn get provider => text()();
  TextColumn get sourceAccount => text()();
  TextColumn get device => text()();
  TextColumn get service => text()();
  TextColumn get nativeSession => text()();
  TextColumn get originRef => text()();
  IntColumn get firstTurn => integer()();
  IntColumn get endTurn => integer().nullable()();

  @override
  List<String> get customConstraints => [
    'FOREIGN KEY (account_key, persona_key, work_id) REFERENCES work_roots (account_key, persona_key, work_id)',
    'CHECK (first_turn >= 0 AND (end_turn IS NULL OR end_turn > first_turn))',
  ];

  @override
  Set<Column<Object>> get primaryKey => {
    accountKey,
    personaKey,
    provider,
    sourceAccount,
    device,
    service,
    nativeSession,
    originRef,
  };
}
