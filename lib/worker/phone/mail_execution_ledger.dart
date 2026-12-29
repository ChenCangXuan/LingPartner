/// 实际外发动作的持久账本。
///
/// 每个动作在调用邮件服务前先留下身份、内容版本与收件人摘要，授权只授予
/// 当前动作一次。状态迁移复用引擎账本的五态规则。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart'
    show getApplicationSupportDirectory;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:uuid/uuid.dart';

import '../../data/db/databases.dart' show ensureSqliteLibraryBinding;
import '../../data/db/db_names.dart' show PartnerDb;
import '../../writechain/engine_ledger.dart';
import '../../writechain/payload_hash.dart' show CanonicalJson;

part 'mail_execution_record.dart';
part 'mail_execution_store.dart';

String? _intentConflict(
  MailActionRecord record,
  String actionId,
  String deviceId,
  MailActionIntent? intent,
) {
  if (intent == null) return null;
  if (intent.actionId != actionId ||
      intent.deviceId != deviceId ||
      !intent.sameContent(record)) {
    return 'mail_action_conflict';
  }
  return null;
}

/// 动作账本的唯一修改入口。
class MailActionLedger {
  MailActionLedger({
    required MailExecutionStore store,
    String? deviceId,
    String? runtimeId,
    DateTime Function()? clock,
  }) : this._(
         store,
         deviceId,
         runtimeId ?? const Uuid().v4(),
         clock ?? DateTime.now,
       );

  MailActionLedger._(this.store, this._deviceId, this.runtimeId, this._clock);

  final MailExecutionStore store;
  final String? _deviceId;
  final String runtimeId;
  final DateTime Function() _clock;

  Future<String> resolveDeviceId() async => _deviceId ?? await store.deviceId();

  Future<MailActionRecord?> find(String actionId) => store.transact(
    (MailExecutionTransaction transaction) => transaction.find(actionId),
  );

  Future<List<MailActionRecord>> all() => store.transact(
    (MailExecutionTransaction transaction) =>
        List<MailActionRecord>.of(transaction.records),
  );

  Future<MailExecutionClaim> claim(
    MailActionIntent intent,
  ) => store.transact<MailExecutionClaim>((
    MailExecutionTransaction transaction,
  ) {
    final MailActionRecord? existing = transaction.find(intent.actionId);
    if (existing != null) {
      if (!intent.sameContent(existing)) {
        return MailExecutionClaim(
          MailExecutionClaimKind.conflict,
          existing,
          code: 'mail_action_conflict',
        );
      }
      if (existing.deviceId != intent.deviceId) {
        return MailExecutionClaim(
          MailExecutionClaimKind.ownerMismatch,
          existing,
          code: 'mail_action_owned_by_other_device',
        );
      }
      if (existing.runtimeId != runtimeId) {
        if (existing.state == MailExecutionState.submitting) {
          final MailActionRecord interrupted = existing.copyWith(
            state: MailExecutionState.unknown,
            reasonCode: 'interrupted_after_attempt',
            updatedAt: _clock(),
          );
          transaction.put(interrupted);
          return MailExecutionClaim(
            MailExecutionClaimKind.existing,
            interrupted,
          );
        }
        if (existing.state == MailExecutionState.authorized) {
          final MailActionRecord reset = existing.copyWith(
            runtimeId: runtimeId,
            state: MailExecutionState.prepared,
            reasonCode: 'authorization_not_transferable',
            grantId: null,
            remainingUses: 0,
            updatedAt: _clock(),
          );
          transaction.put(reset);
          return MailExecutionClaim(MailExecutionClaimKind.existing, reset);
        }
        if (existing.state == MailExecutionState.prepared ||
            existing.state == MailExecutionState.pendingApproval) {
          final MailActionRecord resumed = existing.copyWith(
            runtimeId: runtimeId,
            updatedAt: _clock(),
          );
          transaction.put(resumed);
          return MailExecutionClaim(MailExecutionClaimKind.existing, resumed);
        }
      }
      return MailExecutionClaim(MailExecutionClaimKind.existing, existing);
    }

    for (final MailActionRecord other in transaction.records) {
      if ('${other.accountId}\u0000${other.verb}\u0000${other.recipientDigest}\u0000${other.contentVersion}' !=
          intent.dedupeKey) {
        continue;
      }
      if (other.state == MailExecutionState.submitting &&
          other.runtimeId != runtimeId) {
        final MailActionRecord interrupted = other.copyWith(
          state: MailExecutionState.unknown,
          reasonCode: 'interrupted_after_attempt',
          updatedAt: _clock(),
        );
        transaction.put(interrupted);
        return MailExecutionClaim(
          MailExecutionClaimKind.blockedByUnresolved,
          interrupted,
          code: 'mail_action_unresolved',
        );
      }
      if (other.state.isUnresolved) {
        return MailExecutionClaim(
          MailExecutionClaimKind.blockedByUnresolved,
          other,
          code: 'mail_action_unresolved',
        );
      }
    }

    final DateTime now = _clock();
    final MailActionRecord created = MailActionRecord(
      actionId: intent.actionId,
      accountId: intent.accountId,
      deviceId: intent.deviceId,
      runtimeId: runtimeId,
      verb: intent.verb,
      recipientDigest: intent.recipientDigest,
      contentVersion: intent.contentVersion,
      state: MailExecutionState.prepared,
      remainingUses: 0,
      createdAt: now,
      updatedAt: now,
      revision: 0,
    );
    transaction.put(created);
    return MailExecutionClaim(MailExecutionClaimKind.created, created);
  });

  Future<MailLedgerTransition> markPendingApproval({
    required String actionId,
    required String runtimeId,
    required String reasonCode,
  }) => _mutate(actionId, (MailActionRecord record) {
    if (record.runtimeId != runtimeId ||
        (record.state != MailExecutionState.prepared &&
            record.state != MailExecutionState.pendingApproval &&
            record.state != MailExecutionState.authorized)) {
      return MailLedgerTransition(record, code: 'mail_action_not_ready');
    }
    return MailLedgerTransition(
      record.copyWith(
        state: MailExecutionState.pendingApproval,
        reasonCode: reasonCode,
        grantId: null,
        remainingUses: 0,
        updatedAt: _clock(),
      ),
    );
  });

  Future<MailLedgerTransition> grant({
    required String actionId,
    required String deviceId,
    required String runtimeId,
    MailActionIntent? intent,
  }) => _mutate(actionId, (MailActionRecord record) {
    if (record.deviceId != deviceId) {
      return MailLedgerTransition(
        record,
        code: 'mail_action_owned_by_other_device',
      );
    }
    final String? conflict = _intentConflict(
      record,
      actionId,
      deviceId,
      intent,
    );
    if (conflict != null) {
      return MailLedgerTransition(record, code: conflict);
    }
    if (record.runtimeId != runtimeId ||
        (record.state != MailExecutionState.prepared &&
            record.state != MailExecutionState.pendingApproval)) {
      return MailLedgerTransition(record, code: 'mail_authorization_invalid');
    }
    return MailLedgerTransition(
      record.copyWith(
        state: MailExecutionState.authorized,
        reasonCode: null,
        grantId: 'grant:${const Uuid().v4()}',
        remainingUses: 1,
        updatedAt: _clock(),
      ),
    );
  });

  Future<MailLedgerTransition> decline({
    required String actionId,
    required String runtimeId,
    required String reasonCode,
    bool fromSubmit = false,
  }) => _mutate(actionId, (MailActionRecord record) {
    if (record.runtimeId != runtimeId) {
      return MailLedgerTransition(record, code: 'mail_action_runtime_mismatch');
    }
    if (record.state == MailExecutionState.declined) {
      return MailLedgerTransition(record);
    }
    const Set<MailExecutionState> allowed = <MailExecutionState>{
      MailExecutionState.prepared,
      MailExecutionState.pendingApproval,
      MailExecutionState.authorized,
    };
    if (!allowed.contains(record.state) &&
        !(fromSubmit && record.state == MailExecutionState.submitting)) {
      return MailLedgerTransition(record, code: 'mail_decline_not_allowed');
    }
    return MailLedgerTransition(
      record.copyWith(
        state: MailExecutionState.declined,
        reasonCode: reasonCode,
        remainingUses: 0,
        updatedAt: _clock(),
      ),
    );
  });

  Future<MailLedgerTransition> beginSubmit({
    required String actionId,
    required String deviceId,
    required String runtimeId,
    MailActionIntent? intent,
  }) => _mutate(actionId, (MailActionRecord record) {
    if (record.deviceId != deviceId) {
      return MailLedgerTransition(
        record,
        code: 'mail_action_owned_by_other_device',
      );
    }
    final String? conflict = _intentConflict(
      record,
      actionId,
      deviceId,
      intent,
    );
    if (conflict != null) {
      return MailLedgerTransition(record, code: conflict);
    }
    if (record.runtimeId != runtimeId ||
        record.state != MailExecutionState.authorized ||
        record.remainingUses != 1 ||
        record.grantId == null) {
      return MailLedgerTransition(record, code: 'mail_grant_unavailable');
    }
    final DateTime now = _clock();
    final String? denial = EngineLedgerRules.checkAutoTransition(
      EngineStatus.pending,
      EngineStatus.running,
      sideEffectStarted: true,
    );
    if (denial != null) {
      return MailLedgerTransition(record, code: denial);
    }
    return MailLedgerTransition(
      record.copyWith(
        state: MailExecutionState.submitting,
        reasonCode: null,
        remainingUses: 0,
        sideEffectStartedAt: record.sideEffectStartedAt ?? now,
        updatedAt: now,
      ),
    );
  });

  Future<MailLedgerTransition> recordTransportOutcome({
    required String actionId,
    required String runtimeId,
    required MailExecutionState state,
    String? messageId,
    String? acceptedAt,
    bool archived = false,
    String? archiveFailure,
  }) => _mutate(actionId, (MailActionRecord record) {
    if (record.runtimeId != runtimeId ||
        record.state != MailExecutionState.submitting ||
        !record.hasSideEffectStarted) {
      return MailLedgerTransition(record, code: 'mail_submit_not_active');
    }
    const Set<MailExecutionState> acceptedStates = <MailExecutionState>{
      MailExecutionState.serviceAccepted,
      MailExecutionState.archiveFailed,
      MailExecutionState.archived,
    };
    if (!acceptedStates.contains(state)) {
      return MailLedgerTransition(record, code: 'mail_outcome_invalid');
    }
    final String? denial = EngineLedgerRules.checkAutoTransition(
      EngineStatus.running,
      EngineStatus.committed,
      sideEffectStarted: true,
    );
    if (denial != null) {
      return MailLedgerTransition(record, code: denial);
    }
    return MailLedgerTransition(
      record.copyWith(
        state: state,
        reasonCode: null,
        messageId: messageId,
        acceptedAt: acceptedAt,
        archived: archived,
        archiveFailure: state == MailExecutionState.archived
            ? null
            : archiveFailure,
        updatedAt: _clock(),
      ),
    );
  });

  Future<MailLedgerTransition> markUnknown({
    required String actionId,
    required String runtimeId,
    required String reasonCode,
  }) => _mutate(actionId, (MailActionRecord record) {
    if (record.runtimeId != runtimeId ||
        record.state != MailExecutionState.submitting) {
      return MailLedgerTransition(record, code: 'mail_submit_not_active');
    }
    final String? denial = EngineLedgerRules.checkAutoTransition(
      EngineStatus.running,
      EngineStatus.unknown,
      sideEffectStarted: true,
    );
    if (denial != null) {
      return MailLedgerTransition(record, code: denial);
    }
    return MailLedgerTransition(
      record.copyWith(
        state: MailExecutionState.unknown,
        reasonCode: reasonCode,
        remainingUses: 0,
        updatedAt: _clock(),
      ),
    );
  });

  Future<MailLedgerTransition> applyArchiveResult({
    required String actionId,
    required String deviceId,
    required String runtimeId,
    required bool archived,
    String? archiveFailure,
  }) => _mutate(actionId, (MailActionRecord record) {
    if (record.deviceId != deviceId) {
      return MailLedgerTransition(
        record,
        code: 'mail_action_owned_by_other_device',
      );
    }
    if (record.state != MailExecutionState.serviceAccepted &&
        record.state != MailExecutionState.archiveFailed) {
      return MailLedgerTransition(record, code: 'mail_archive_not_retryable');
    }
    final String? denial = EngineLedgerRules.checkAutoTransition(
      EngineStatus.committed,
      EngineStatus.committed,
      sideEffectStarted: true,
    );
    if (denial != null) {
      return MailLedgerTransition(record, code: denial);
    }
    return MailLedgerTransition(
      record.copyWith(
        runtimeId: runtimeId,
        state: archived
            ? MailExecutionState.archived
            : MailExecutionState.archiveFailed,
        reasonCode: archived ? null : record.reasonCode,
        archived: archived,
        archiveFailure: archived
            ? null
            : archiveFailure ?? 'archive_retry_failed',
        updatedAt: _clock(),
      ),
    );
  });

  Future<MailLedgerTransition> recordLateOutcome({
    required String actionId,
    required MailExecutionState state,
    required String evidenceRef,
    String? messageId,
    String? acceptedAt,
    bool archived = false,
    String? archiveFailure,
  }) => _mutate(actionId, (MailActionRecord record) {
    if (evidenceRef.trim().isEmpty) {
      return MailLedgerTransition(record, code: 'mail_evidence_required');
    }
    if (record.state != MailExecutionState.unknown) {
      if (record.state == state) return MailLedgerTransition(record);
      return MailLedgerTransition(
        record,
        code: 'mail_unknown_already_resolved',
      );
    }
    if (!state.hasServiceAcceptance) {
      return MailLedgerTransition(record, code: 'mail_late_outcome_invalid');
    }
    final ResolveResult resolved = EngineLedgerRules.resolve(
      action: EngineActionSnapshot(
        operationId: 'mail:${record.actionId}',
        status: EngineStatus.unknown,
        sideEffectStartedAt: record.sideEffectStartedAt,
      ),
      kind: ResolveKind.confirmedSuccess,
    );
    if (!resolved.allowed) {
      return MailLedgerTransition(
        record,
        code: resolved.denialCode ?? 'mail_resolve_denied',
      );
    }
    return MailLedgerTransition(
      record.copyWith(
        state: state,
        reasonCode: null,
        messageId: messageId ?? record.messageId,
        acceptedAt: acceptedAt ?? record.acceptedAt,
        archived: archived || state == MailExecutionState.archived,
        archiveFailure: archived || state == MailExecutionState.archived
            ? null
            : archiveFailure,
        evidenceRef: evidenceRef,
        updatedAt: _clock(),
      ),
    );
  });

  Future<MailLedgerTransition> confirmReceipt({
    required String actionId,
    required String evidenceRef,
  }) => _mutate(actionId, (MailActionRecord record) {
    if (evidenceRef.trim().isEmpty) {
      return MailLedgerTransition(record, code: 'mail_evidence_required');
    }
    if (record.state == MailExecutionState.receiptConfirmed) {
      return MailLedgerTransition(record);
    }
    const Set<MailExecutionState> allowed = <MailExecutionState>{
      MailExecutionState.unknown,
      MailExecutionState.serviceAccepted,
      MailExecutionState.archiveFailed,
      MailExecutionState.archived,
    };
    if (!allowed.contains(record.state)) {
      return MailLedgerTransition(record, code: 'mail_receipt_not_allowed');
    }
    if (record.state == MailExecutionState.unknown) {
      final ResolveResult resolved = EngineLedgerRules.resolve(
        action: EngineActionSnapshot(
          operationId: 'mail:${record.actionId}',
          status: EngineStatus.unknown,
          sideEffectStartedAt: record.sideEffectStartedAt,
        ),
        kind: ResolveKind.confirmedSuccess,
      );
      if (!resolved.allowed) {
        return MailLedgerTransition(
          record,
          code: resolved.denialCode ?? 'mail_resolve_denied',
        );
      }
    }
    return MailLedgerTransition(
      record.copyWith(
        state: MailExecutionState.receiptConfirmed,
        reasonCode: null,
        evidenceRef: evidenceRef,
        updatedAt: _clock(),
      ),
    );
  });

  Future<MailLedgerTransition> cancel({
    required String actionId,
    required String deviceId,
    required String runtimeId,
    required String reasonCode,
  }) => _mutate(actionId, (MailActionRecord record) {
    if (record.deviceId != deviceId) {
      return MailLedgerTransition(
        record,
        code: 'mail_action_owned_by_other_device',
      );
    }
    if (record.runtimeId != runtimeId) {
      return MailLedgerTransition(record, code: 'mail_action_runtime_mismatch');
    }
    if (record.state == MailExecutionState.cancelled) {
      return MailLedgerTransition(record);
    }
    if (record.hasSideEffectStarted ||
        record.state == MailExecutionState.submitting ||
        record.state == MailExecutionState.unknown ||
        record.state.hasServiceAcceptance) {
      return MailLedgerTransition(
        record,
        code: 'cancel_after_side_effect_started',
      );
    }
    const Set<MailExecutionState> allowed = <MailExecutionState>{
      MailExecutionState.prepared,
      MailExecutionState.pendingApproval,
      MailExecutionState.authorized,
    };
    if (!allowed.contains(record.state)) {
      return MailLedgerTransition(record, code: 'mail_cancel_not_allowed');
    }
    final String? denial = EngineLedgerRules.checkDisposition(
      disposition: Disposition.cancelled,
      status: EngineStatus.pending,
      sideEffectStarted: false,
      reasonCode: reasonCode,
    );
    if (denial != null) {
      return MailLedgerTransition(record, code: denial);
    }
    return MailLedgerTransition(
      record.copyWith(
        state: MailExecutionState.cancelled,
        reasonCode: reasonCode,
        grantId: null,
        remainingUses: 0,
        updatedAt: _clock(),
      ),
    );
  });

  Future<MailLedgerTransition> _mutate(
    String actionId,
    MailLedgerTransition Function(MailActionRecord record) update,
  ) => store.transact<MailLedgerTransition>((
    MailExecutionTransaction transaction,
  ) {
    final MailActionRecord? record = transaction.find(actionId);
    if (record == null) {
      throw StateError('mail_execution_ledger_missing:$actionId');
    }
    final MailLedgerTransition result = update(record);
    if (identical(result.record, record)) return result;
    transaction.put(result.record);
    return result;
  });
}
