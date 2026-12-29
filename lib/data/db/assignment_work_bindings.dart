import 'package:drift/drift.dart';

/// One verified relation from an original user message to a real assignment.
///
/// The row stores references and an identity digest only. The original message
/// body stays in `session_history`; task titles and reports never grant access.
@DataClassName('AssignmentWorkBindingRow')
class AssignmentWorkBindings extends Table {
  TextColumn get accountKey => text()();
  TextColumn get personaKey => text()();
  TextColumn get workId => text()();
  TextColumn get provider => text()();
  TextColumn get sourceAccount => text()();
  TextColumn get device => text()();
  TextColumn get service => text()();
  TextColumn get scope => text()();
  TextColumn get messageId => text()();
  TextColumn get messageDigest => text()();
  TextColumn get assignmentId => text()();
  TextColumn get requestId => text()();
  TextColumn get authorityDigest => text()();
  IntColumn get createdAtMicros => integer()();
  IntColumn get revokedAtMicros => integer().nullable()();

  @override
  Set<Column<Object>> get primaryKey => {
    accountKey,
    personaKey,
    provider,
    sourceAccount,
    device,
    service,
    scope,
    messageId,
    assignmentId,
  };
}
