part of 'work_coordination_store.dart';

abstract final class PartnerWorkCoordinationSnapshot {
  static Future<CoordinationStoredSnapshot> readSnapshot({
    required PartnerDatabase database,
    required WorkScope scope,
    required String workId,
  }) async {
    final memberRows = await database
        .customSelect(
          'SELECT * FROM ${PartnerWorkCoordinationStore.membersTable} '
          'WHERE account_key = ? AND persona_key = ? AND work_id = ? '
          'ORDER BY member_id',
          variables: <Variable<Object>>[
            Variable<String>(scope.account),
            Variable<String>(scope.persona),
            Variable<String>(workId),
          ],
        )
        .get();
    final assignmentRows = await database
        .customSelect(
          'SELECT * FROM ${PartnerWorkCoordinationStore.assignmentsTable} '
          'WHERE account_key = ? AND persona_key = ? AND work_id = ? '
          'ORDER BY revision DESC, assignment_id',
          variables: <Variable<Object>>[
            Variable<String>(scope.account),
            Variable<String>(scope.persona),
            Variable<String>(workId),
          ],
        )
        .get();
    final transferRows = await database
        .customSelect(
          'SELECT * FROM ${PartnerWorkCoordinationStore.transfersTable} '
          'WHERE account_key = ? AND persona_key = ? AND work_id = ? '
          'ORDER BY created_at, action_id',
          variables: <Variable<Object>>[
            Variable<String>(scope.account),
            Variable<String>(scope.persona),
            Variable<String>(workId),
          ],
        )
        .get();
    final eventRows = await database
        .customSelect(
          'SELECT * FROM ${PartnerWorkCoordinationStore.eventsTable} '
          'WHERE account_key = ? AND persona_key = ? AND work_id = ? '
          'ORDER BY sequence',
          variables: <Variable<Object>>[
            Variable<String>(scope.account),
            Variable<String>(scope.persona),
            Variable<String>(workId),
          ],
        )
        .get();
    final messageRows = await database
        .customSelect(
          'SELECT * FROM ${PartnerWorkCoordinationStore.messagesTable} '
          'WHERE account_key = ? AND persona_key = ? AND work_id = ? '
          'ORDER BY sequence',
          variables: <Variable<Object>>[
            Variable<String>(scope.account),
            Variable<String>(scope.persona),
            Variable<String>(workId),
          ],
        )
        .get();
    return CoordinationStoredSnapshot(
      members: List<CoordinationStoredMember>.unmodifiable(
        memberRows.map(_member),
      ),
      assignments: List<CoordinationStoredAssignment>.unmodifiable(
        assignmentRows.map(_assignment),
      ),
      transfers: List<CoordinationStoredTransfer>.unmodifiable(
        transferRows.map(_transfer),
      ),
      history: List<CoordinationStoredEvent>.unmodifiable(
        eventRows.map(_event),
      ),
      messages: List<CoordinationStoredMessage>.unmodifiable(
        messageRows.map(_message),
      ),
    );
  }
}
