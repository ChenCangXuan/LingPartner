/// 邮件实际外发的唯一协调入口。
///
/// 授权、占用和发送分开提交。服务已接收后只允许补归档；回执未知或动作冲突
/// 时不会再次调用传输层。
library;

import 'mail_execution_ledger.dart';

class MailExecutionAuthorization {
  const MailExecutionAuthorization.allowed({this.waitedMs = 0})
    : allowed = true,
      declineReason = null,
      retryable = false;

  const MailExecutionAuthorization.denied(
    String this.declineReason, {
    this.waitedMs = 0,
    this.retryable = false,
  }) : allowed = false;

  final bool allowed;
  final String? declineReason;
  final int waitedMs;
  final bool retryable;
}

class MailExecutionTransportResult {
  const MailExecutionTransportResult({
    required this.state,
    this.messageId,
    this.acceptedAt,
    this.archived = false,
    this.declineReason,
    this.archiveFailure,
  });

  final String state;
  final String? messageId;
  final String? acceptedAt;
  final bool archived;
  final String? declineReason;
  final String? archiveFailure;

  bool get accepted => state == 'sent';
}

class MailSendRejectedException implements Exception {
  const MailSendRejectedException(this.reasonCode);

  final String reasonCode;

  @override
  String toString() => 'mail_send_rejected:$reasonCode';
}

class MailExecutionRunResult {
  const MailExecutionRunResult(
    this.record, {
    this.blockedCode,
    this.sendAttempted = false,
    this.archiveAttempted = false,
  });

  final MailActionRecord record;
  final String? blockedCode;
  final bool sendAttempted;
  final bool archiveAttempted;
}

class MailExecutionGate {
  const MailExecutionGate(this.ledger);

  final MailActionLedger ledger;

  Future<MailExecutionRunResult> execute({
    required MailActionIntent intent,
    required Future<MailExecutionAuthorization> Function() authorize,
    required Future<MailExecutionTransportResult> Function() dispatch,
    Future<MailExecutionTransportResult> Function(String? messageId)?
    repairArchive,
    Future<String?> Function()? beforeDispatch,
  }) async {
    final MailExecutionClaim claim = await ledger.claim(intent);
    if (claim.kind == MailExecutionClaimKind.conflict) {
      return MailExecutionRunResult(
        claim.record,
        blockedCode: claim.code ?? 'mail_action_conflict',
      );
    }
    if (claim.kind == MailExecutionClaimKind.ownerMismatch) {
      return MailExecutionRunResult(
        claim.record,
        blockedCode: claim.code ?? 'mail_action_owned_by_other_device',
      );
    }
    if (claim.kind == MailExecutionClaimKind.blockedByUnresolved) {
      return MailExecutionRunResult(
        claim.record,
        blockedCode: claim.code ?? 'mail_action_unresolved',
      );
    }

    final MailActionRecord claimed = claim.record;
    switch (claimed.state) {
      case MailExecutionState.prepared:
      case MailExecutionState.pendingApproval:
        return _authorizeAndRun(
          intent: intent,
          record: claimed,
          authorize: authorize,
          dispatch: dispatch,
          repairArchive: repairArchive,
          beforeDispatch: beforeDispatch,
        );
      case MailExecutionState.authorized:
        return _dispatchAuthorized(
          intent: intent,
          record: claimed,
          dispatch: dispatch,
          repairArchive: repairArchive,
          beforeDispatch: beforeDispatch,
        );
      case MailExecutionState.serviceAccepted:
      case MailExecutionState.archiveFailed:
        return _repairAccepted(
          deviceId: intent.deviceId,
          record: claimed,
          repairArchive: repairArchive,
        );
      case MailExecutionState.submitting:
        return MailExecutionRunResult(
          claimed,
          blockedCode: 'mail_action_in_progress',
        );
      case MailExecutionState.unknown:
      case MailExecutionState.archived:
      case MailExecutionState.receiptConfirmed:
      case MailExecutionState.declined:
      case MailExecutionState.cancelled:
        return MailExecutionRunResult(claimed);
    }
  }

  Future<MailExecutionRunResult> _authorizeAndRun({
    required MailActionIntent intent,
    required MailActionRecord record,
    required Future<MailExecutionAuthorization> Function() authorize,
    required Future<MailExecutionTransportResult> Function() dispatch,
    Future<MailExecutionTransportResult> Function(String? messageId)?
    repairArchive,
    Future<String?> Function()? beforeDispatch,
  }) async {
    final MailExecutionAuthorization authorization = await authorize();
    if (!authorization.allowed) {
      final String reason = authorization.declineReason ?? 'user_declined';
      if (authorization.retryable) {
        final MailLedgerTransition pending = await ledger.markPendingApproval(
          actionId: intent.actionId,
          runtimeId: ledger.runtimeId,
          reasonCode: reason,
        );
        return MailExecutionRunResult(
          pending.record,
          blockedCode: pending.code,
        );
      }
      final MailLedgerTransition declined = await ledger.decline(
        actionId: intent.actionId,
        runtimeId: ledger.runtimeId,
        reasonCode: reason,
      );
      return MailExecutionRunResult(
        declined.record,
        blockedCode: declined.code,
      );
    }
    final MailLedgerTransition granted = await ledger.grant(
      actionId: intent.actionId,
      deviceId: intent.deviceId,
      runtimeId: ledger.runtimeId,
      intent: intent,
    );
    if (!granted.ok) {
      return MailExecutionRunResult(granted.record, blockedCode: granted.code);
    }
    return _dispatchAuthorized(
      intent: intent,
      record: granted.record,
      dispatch: dispatch,
      repairArchive: repairArchive,
      beforeDispatch: beforeDispatch,
    );
  }

  Future<MailExecutionRunResult> _dispatchAuthorized({
    required MailActionIntent intent,
    required MailActionRecord record,
    required Future<MailExecutionTransportResult> Function() dispatch,
    Future<MailExecutionTransportResult> Function(String? messageId)?
    repairArchive,
    Future<String?> Function()? beforeDispatch,
  }) async {
    if (beforeDispatch != null) {
      final String? blocked = await beforeDispatch();
      if (blocked != null) {
        return MailExecutionRunResult(record, blockedCode: blocked);
      }
    }
    final MailLedgerTransition begun = await ledger.beginSubmit(
      actionId: intent.actionId,
      deviceId: intent.deviceId,
      runtimeId: ledger.runtimeId,
      intent: intent,
    );
    if (!begun.ok) {
      return MailExecutionRunResult(begun.record, blockedCode: begun.code);
    }

    final MailExecutionTransportResult outcome;
    try {
      outcome = await dispatch();
    } on MailSendRejectedException catch (error) {
      final MailLedgerTransition declined = await ledger.decline(
        actionId: intent.actionId,
        runtimeId: ledger.runtimeId,
        reasonCode: error.reasonCode,
        fromSubmit: true,
      );
      return MailExecutionRunResult(
        declined.record,
        sendAttempted: true,
        blockedCode: declined.code,
      );
    } on Object catch (error) {
      final MailLedgerTransition unknown = await ledger.markUnknown(
        actionId: intent.actionId,
        runtimeId: ledger.runtimeId,
        reasonCode: 'dispatch_exception:${error.runtimeType}',
      );
      return MailExecutionRunResult(
        unknown.record,
        sendAttempted: true,
        blockedCode: unknown.code,
      );
    }

    if (!outcome.accepted) {
      final MailLedgerTransition declined = await ledger.decline(
        actionId: intent.actionId,
        runtimeId: ledger.runtimeId,
        reasonCode: outcome.declineReason ?? 'service_declined',
        fromSubmit: true,
      );
      return MailExecutionRunResult(
        declined.record,
        sendAttempted: true,
        blockedCode: declined.code,
      );
    }

    final MailExecutionState acceptedState = outcome.archived
        ? MailExecutionState.archived
        : outcome.archiveFailure != null
        ? MailExecutionState.archiveFailed
        : MailExecutionState.serviceAccepted;
    final MailLedgerTransition recorded = await ledger.recordTransportOutcome(
      actionId: intent.actionId,
      runtimeId: ledger.runtimeId,
      state: acceptedState,
      messageId: outcome.messageId,
      acceptedAt: outcome.acceptedAt,
      archived: outcome.archived,
      archiveFailure: outcome.archiveFailure,
    );
    if (!recorded.ok) {
      return MailExecutionRunResult(
        recorded.record,
        sendAttempted: true,
        blockedCode: recorded.code,
      );
    }
    if (recorded.record.state == MailExecutionState.serviceAccepted &&
        repairArchive != null) {
      return _repairAccepted(
        deviceId: intent.deviceId,
        record: recorded.record,
        repairArchive: repairArchive,
        sendAttempted: true,
      );
    }
    return MailExecutionRunResult(recorded.record, sendAttempted: true);
  }

  Future<MailExecutionRunResult> _repairAccepted({
    required String deviceId,
    required MailActionRecord record,
    Future<MailExecutionTransportResult> Function(String? messageId)?
    repairArchive,
    bool sendAttempted = false,
  }) async {
    if (repairArchive == null) {
      return MailExecutionRunResult(record, sendAttempted: sendAttempted);
    }
    MailExecutionTransportResult? outcome;
    String? failure;
    try {
      outcome = await repairArchive(record.messageId);
      if (!outcome.accepted) {
        failure = outcome.declineReason ?? 'archive_retry_failed';
      }
    } on Object catch (error) {
      failure = 'archive_retry_failed:${error.runtimeType}';
    }
    final bool repairedArchived =
        outcome != null && outcome.accepted && outcome.archived;
    final MailLedgerTransition updated = await ledger.applyArchiveResult(
      actionId: record.actionId,
      deviceId: deviceId,
      runtimeId: ledger.runtimeId,
      archived: repairedArchived,
      archiveFailure: failure ?? outcome?.archiveFailure,
    );
    return MailExecutionRunResult(
      updated.record,
      sendAttempted: sendAttempted,
      archiveAttempted: true,
      blockedCode: updated.code,
    );
  }

  Future<MailExecutionRunResult> recordLateOutcome({
    required String actionId,
    required MailExecutionState state,
    required String evidenceRef,
    String? messageId,
    String? acceptedAt,
    bool archived = false,
    String? archiveFailure,
  }) async {
    final MailLedgerTransition result = await ledger.recordLateOutcome(
      actionId: actionId,
      state: state,
      evidenceRef: evidenceRef,
      messageId: messageId,
      acceptedAt: acceptedAt,
      archived: archived,
      archiveFailure: archiveFailure,
    );
    return MailExecutionRunResult(result.record, blockedCode: result.code);
  }

  Future<MailExecutionRunResult> confirmReceipt({
    required String actionId,
    required String evidenceRef,
  }) async {
    final MailLedgerTransition result = await ledger.confirmReceipt(
      actionId: actionId,
      evidenceRef: evidenceRef,
    );
    return MailExecutionRunResult(result.record, blockedCode: result.code);
  }

  Future<MailLedgerTransition> cancel(
    String actionId, {
    String reasonCode = 'user-cancelled',
  }) async {
    final String deviceId = await ledger.resolveDeviceId();
    return ledger.cancel(
      actionId: actionId,
      deviceId: deviceId,
      runtimeId: ledger.runtimeId,
      reasonCode: reasonCode,
    );
  }
}
