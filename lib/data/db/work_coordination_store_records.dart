part of 'work_coordination_store.dart';

abstract final class PartnerWorkCoordinationRecords {
  static Future<CoordinationStoredReceipt?> readReceipt(
    PartnerDatabase database,
    WorkScope scope,
    String actionId,
  ) async {
    final row = await database
        .customSelect(
          'SELECT fingerprint, status, current_version, reason, '
          'changed_ids_json FROM ${PartnerWorkCoordinationStore.receiptsTable} '
          'WHERE account_key = ? AND persona_key = ? AND action_id = ?',
          variables: <Variable<Object>>[
            Variable<String>(scope.account),
            Variable<String>(scope.persona),
            Variable<String>(actionId),
          ],
        )
        .getSingleOrNull();
    if (row == null) return null;
    return CoordinationStoredReceipt(
      fingerprint: _text(row.data['fingerprint']),
      status: _status(row.data['status']),
      currentVersion: _int(row.data['current_version']),
      reason: _optional(row.data['reason']),
      changedIds: _strings(row.data['changed_ids_json']),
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
      'INSERT OR IGNORE INTO ${PartnerWorkCoordinationStore.receiptsTable} ('
      'account_key, persona_key, action_id, fingerprint, status, '
      'current_version, reason, changed_ids_json, created_at'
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

  static Future<CoordinationStoredMember?> readMember({
    required PartnerDatabase database,
    required WorkScope scope,
    required String workId,
    required String memberId,
  }) async {
    final row = await database
        .customSelect(
          'SELECT * FROM ${PartnerWorkCoordinationStore.membersTable} '
          'WHERE account_key = ? AND persona_key = ? AND work_id = ? '
          'AND member_id = ?',
          variables: <Variable<Object>>[
            Variable<String>(scope.account),
            Variable<String>(scope.persona),
            Variable<String>(workId),
            Variable<String>(memberId),
          ],
        )
        .getSingleOrNull();
    return row == null ? null : _member(row);
  }

  static Future<void> writeMember({
    required PartnerDatabase database,
    required WorkScope scope,
    required String workId,
    required CoordinationStoredMember member,
  }) async {
    await database.customStatement(
      'INSERT INTO ${PartnerWorkCoordinationStore.membersTable} ('
      'account_key, persona_key, work_id, member_id, role, status, '
      'discussion_access, private_chat_access, approval_access, '
      'write_access, material_refs_json, updated_at'
      ') VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(account_key, persona_key, work_id, member_id) DO UPDATE SET '
      'role = excluded.role, status = excluded.status, '
      'discussion_access = excluded.discussion_access, '
      'private_chat_access = excluded.private_chat_access, '
      'approval_access = excluded.approval_access, '
      'write_access = excluded.write_access, '
      'material_refs_json = excluded.material_refs_json, '
      'updated_at = excluded.updated_at',
      <Object?>[
        scope.account,
        scope.persona,
        workId,
        member.memberId,
        member.role,
        member.status,
        member.discussion ? 1 : 0,
        member.privateChat ? 1 : 0,
        member.approval ? 1 : 0,
        member.writeAccess ? 1 : 0,
        jsonEncode(member.materialRefs),
        member.updatedAt.microsecondsSinceEpoch,
      ],
    );
  }

  static Future<CoordinationStoredAssignment?> readAssignment({
    required PartnerDatabase database,
    required WorkScope scope,
    required String workId,
    required String assignmentId,
  }) async {
    final row = await database
        .customSelect(
          'SELECT * FROM ${PartnerWorkCoordinationStore.assignmentsTable} '
          'WHERE account_key = ? AND persona_key = ? AND work_id = ? '
          'AND assignment_id = ?',
          variables: <Variable<Object>>[
            Variable<String>(scope.account),
            Variable<String>(scope.persona),
            Variable<String>(workId),
            Variable<String>(assignmentId),
          ],
        )
        .getSingleOrNull();
    return row == null ? null : _assignment(row);
  }

  static Future<void> writeAssignment({
    required PartnerDatabase database,
    required WorkScope scope,
    required String workId,
    required CoordinationStoredAssignment assignment,
  }) async {
    await database.customStatement(
      'INSERT INTO ${PartnerWorkCoordinationStore.assignmentsTable} ('
      'account_key, persona_key, work_id, assignment_id, revision, lead_id, '
      'executor, role, parent_assignment_id, channels_json, payload_ref, '
      'payload_digest, status, result_source_json, result_ref, '
      'native_request, result_digest, reviewer, review_basis_json, '
      'review_outcome, transfer_status, created_at, updated_at'
      ') VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(account_key, persona_key, work_id, assignment_id) '
      'DO UPDATE SET status = excluded.status, '
      'executor = excluded.executor, '
      'result_source_json = excluded.result_source_json, '
      'result_ref = excluded.result_ref, '
      'native_request = excluded.native_request, '
      'result_digest = excluded.result_digest, '
      'reviewer = excluded.reviewer, '
      'review_basis_json = excluded.review_basis_json, '
      'review_outcome = excluded.review_outcome, '
      'transfer_status = excluded.transfer_status, '
      'updated_at = excluded.updated_at',
      <Object?>[
        scope.account,
        scope.persona,
        workId,
        assignment.assignmentId,
        assignment.revision,
        assignment.leadId,
        assignment.executor,
        assignment.role,
        assignment.parentAssignmentId,
        jsonEncode(assignment.channels),
        assignment.payloadRef,
        assignment.payloadDigest,
        assignment.status,
        assignment.resultSource == null
            ? null
            : jsonEncode(_sourceJson(assignment.resultSource!)),
        assignment.resultRef,
        assignment.nativeRequest,
        assignment.resultDigest,
        assignment.reviewer,
        jsonEncode(assignment.reviewBasisRefs),
        assignment.reviewOutcome,
        assignment.transferStatus,
        assignment.createdAt.microsecondsSinceEpoch,
        assignment.updatedAt.microsecondsSinceEpoch,
      ],
    );
  }

  static Future<CoordinationStoredTransfer?> readTransfer({
    required PartnerDatabase database,
    required WorkScope scope,
    required String actionId,
  }) async {
    final row = await database
        .customSelect(
          'SELECT * FROM ${PartnerWorkCoordinationStore.transfersTable} '
          'WHERE account_key = ? AND persona_key = ? AND action_id = ?',
          variables: <Variable<Object>>[
            Variable<String>(scope.account),
            Variable<String>(scope.persona),
            Variable<String>(actionId),
          ],
        )
        .getSingleOrNull();
    return row == null ? null : _transfer(row);
  }

  /// Reads one approval recorded by the trusted side.
  static Future<CoordinationStoredApproval?> readApproval({
    required PartnerDatabase database,
    required WorkScope scope,
    required String approvalId,
  }) async {
    final row = await database
        .customSelect(
          'SELECT * FROM ${PartnerWorkCoordinationStore.approvalsTable} '
          'WHERE account_key = ? AND persona_key = ? AND approval_id = ?',
          variables: <Variable<Object>>[
            Variable<String>(scope.account),
            Variable<String>(scope.persona),
            Variable<String>(approvalId),
          ],
        )
        .getSingleOrNull();
    return row == null ? null : _approval(row);
  }

  /// Records one approval for exactly one content.
  ///
  /// A replay of the same approval id with the same content keeps the first
  /// record. A different content for the same id is refused so an approval
  /// can never be re-pointed at another delivery.
  static Future<bool> writeApproval({
    required PartnerDatabase database,
    required WorkScope scope,
    required CoordinationStoredApproval approval,
  }) async {
    final prior = await readApproval(
      database: database,
      scope: scope,
      approvalId: approval.approvalId,
    );
    if (prior != null) {
      return prior.approverId == approval.approverId &&
          prior.actionId == approval.actionId &&
          prior.verb == approval.verb &&
          prior.assignmentId == approval.assignmentId &&
          prior.revision == approval.revision &&
          prior.layer == approval.layer &&
          prior.recipient == approval.recipient &&
          prior.payloadRef == approval.payloadRef &&
          prior.payloadDigest == approval.payloadDigest &&
          _sameStrings(prior.materialRefs, approval.materialRefs);
    }
    await database.customStatement(
      'INSERT INTO ${PartnerWorkCoordinationStore.approvalsTable} ('
      'account_key, persona_key, approval_id, action_id, approver_id, verb, '
      'assignment_id, revision, layer, recipient, payload_ref, '
      'payload_digest, material_refs_json, created_at'
      ') VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        scope.account,
        scope.persona,
        approval.approvalId,
        approval.actionId,
        approval.approverId,
        approval.verb,
        approval.assignmentId,
        approval.revision,
        approval.layer,
        approval.recipient,
        approval.payloadRef,
        approval.payloadDigest,
        jsonEncode(approval.materialRefs),
        approval.createdAt.microsecondsSinceEpoch,
      ],
    );
    return true;
  }

  static bool _sameStrings(List<String> left, List<String> right) {
    if (left.length != right.length) return false;
    for (var index = 0; index < left.length; index++) {
      if (left[index] != right[index]) return false;
    }
    return true;
  }

  static Future<void> writeTransfer({
    required PartnerDatabase database,
    required WorkScope scope,
    required String workId,
    required CoordinationStoredTransfer transfer,
  }) async {
    await database.customStatement(
      'INSERT INTO ${PartnerWorkCoordinationStore.transfersTable} ('
      'account_key, persona_key, work_id, action_id, assignment_id, revision, '
      'from_executor, to_executor, old_writer_can_write, outcome_known, '
      'prior_action_effective, approval_refs_json, status, write_allowed, '
      'approval_transferred, requires_fresh_approval, created_at'
      ') VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        scope.account,
        scope.persona,
        workId,
        transfer.actionId,
        transfer.assignmentId,
        transfer.revision,
        transfer.fromExecutor,
        transfer.toExecutor,
        transfer.oldWriterCanWrite ? 1 : 0,
        transfer.outcomeKnown ? 1 : 0,
        transfer.priorActionEffective ? 1 : 0,
        jsonEncode(transfer.approvalRefs),
        transfer.status,
        transfer.writeAllowed ? 1 : 0,
        transfer.approvalTransferred ? 1 : 0,
        transfer.requiresFreshApproval ? 1 : 0,
        transfer.createdAt.microsecondsSinceEpoch,
      ],
    );
  }

  static Future<void> writeMessage({
    required PartnerDatabase database,
    required WorkScope scope,
    required String workId,
    required CoordinationStoredMessage message,
  }) async {
    await database.customStatement(
      'INSERT OR IGNORE INTO ${PartnerWorkCoordinationStore.messagesTable} ('
      'account_key, persona_key, work_id, message_id, action_id, revision, '
      'audience, sender, sender_role, recipient, kind, body, '
      'material_refs_json, created_at'
      ') VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        scope.account,
        scope.persona,
        workId,
        message.messageId,
        message.actionId,
        message.revision,
        message.audience,
        message.sender,
        message.senderRole,
        message.recipient,
        message.kind,
        message.body,
        jsonEncode(message.materialRefs),
        message.createdAt.microsecondsSinceEpoch,
      ],
    );
  }
}
