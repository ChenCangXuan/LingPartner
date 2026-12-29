part of 'mail_execution_ledger.dart';

/// 外发动作对调用方可见的业务状态。
enum MailExecutionState {
  prepared('prepared'),
  pendingApproval('pending_approval'),
  authorized('authorized'),
  submitting('submitting'),
  serviceAccepted('service_accepted'),
  archiveFailed('archive_failed'),
  archived('archived'),
  receiptConfirmed('receipt_confirmed'),
  declined('declined'),
  unknown('unknown'),
  cancelled('cancelled');

  const MailExecutionState(this.wire);

  final String wire;

  bool get hasServiceAcceptance =>
      this == serviceAccepted ||
      this == archiveFailed ||
      this == archived ||
      this == receiptConfirmed;

  bool get isUnresolved =>
      this == prepared ||
      this == pendingApproval ||
      this == authorized ||
      this == submitting ||
      this == unknown ||
      this == serviceAccepted ||
      this == archiveFailed;

  EngineStatus get engineStatus => switch (this) {
    prepared ||
    pendingApproval ||
    authorized ||
    cancelled => EngineStatus.pending,
    submitting => EngineStatus.running,
    serviceAccepted ||
    archiveFailed ||
    archived ||
    receiptConfirmed => EngineStatus.committed,
    declined => EngineStatus.failed,
    unknown => EngineStatus.unknown,
  };

  static MailExecutionState parse(Object? value) {
    if (value is String) {
      for (final MailExecutionState state in values) {
        if (state.wire == value) return state;
      }
    }
    throw StateError('mail_execution_ledger_corrupt:state');
  }
}

String _mailRecordDigest(Map<String, Object?> body) =>
    sha256.convert(utf8.encode(CanonicalJson.encode(body))).toString();

/// 一条外发动作的持久事实，不保存邮件正文和附件字节。
class MailActionRecord {
  const MailActionRecord({
    required this.actionId,
    required this.accountId,
    required this.deviceId,
    required this.runtimeId,
    required this.verb,
    required this.recipientDigest,
    required this.contentVersion,
    required this.state,
    required this.remainingUses,
    required this.createdAt,
    required this.updatedAt,
    required this.revision,
    this.reasonCode,
    this.messageId,
    this.acceptedAt,
    this.archived = false,
    this.archiveFailure,
    this.grantId,
    this.sideEffectStartedAt,
    this.evidenceRef,
  });

  final String actionId;
  final String accountId;
  final String deviceId;
  final String runtimeId;
  final String verb;
  final String recipientDigest;
  final String contentVersion;
  final MailExecutionState state;
  final String? reasonCode;
  final String? messageId;
  final String? acceptedAt;
  final bool archived;
  final String? archiveFailure;
  final String? grantId;
  final int remainingUses;
  final DateTime? sideEffectStartedAt;
  final String? evidenceRef;
  final DateTime createdAt;
  final DateTime updatedAt;
  final int revision;

  bool get hasSideEffectStarted => sideEffectStartedAt != null;

  MailActionRecord copyWith({
    String? runtimeId,
    MailExecutionState? state,
    Object? reasonCode = _unset,
    Object? messageId = _unset,
    Object? acceptedAt = _unset,
    bool? archived,
    Object? archiveFailure = _unset,
    Object? grantId = _unset,
    int? remainingUses,
    DateTime? sideEffectStartedAt,
    Object? evidenceRef = _unset,
    required DateTime updatedAt,
  }) => MailActionRecord(
    actionId: actionId,
    accountId: accountId,
    deviceId: deviceId,
    runtimeId: runtimeId ?? this.runtimeId,
    verb: verb,
    recipientDigest: recipientDigest,
    contentVersion: contentVersion,
    state: state ?? this.state,
    reasonCode: identical(reasonCode, _unset)
        ? this.reasonCode
        : reasonCode as String?,
    messageId: identical(messageId, _unset)
        ? this.messageId
        : messageId as String?,
    acceptedAt: identical(acceptedAt, _unset)
        ? this.acceptedAt
        : acceptedAt as String?,
    archived: archived ?? this.archived,
    archiveFailure: identical(archiveFailure, _unset)
        ? this.archiveFailure
        : archiveFailure as String?,
    grantId: identical(grantId, _unset) ? this.grantId : grantId as String?,
    remainingUses: remainingUses ?? this.remainingUses,
    sideEffectStartedAt: sideEffectStartedAt ?? this.sideEffectStartedAt,
    evidenceRef: identical(evidenceRef, _unset)
        ? this.evidenceRef
        : evidenceRef as String?,
    createdAt: createdAt,
    updatedAt: updatedAt,
    revision: revision + 1,
  );

  Map<String, Object?> toJson() {
    _validate();
    final Map<String, Object?> body = <String, Object?>{
      'actionId': actionId,
      'accountId': accountId,
      'deviceId': deviceId,
      'runtimeId': runtimeId,
      'verb': verb,
      'recipientDigest': recipientDigest,
      'contentVersion': contentVersion,
      'state': state.wire,
      if (reasonCode != null) 'reasonCode': reasonCode,
      if (messageId != null) 'messageId': messageId,
      if (acceptedAt != null) 'acceptedAt': acceptedAt,
      'archived': archived,
      if (archiveFailure != null) 'archiveFailure': archiveFailure,
      if (grantId != null) 'grantId': grantId,
      'remainingUses': remainingUses,
      if (sideEffectStartedAt != null)
        'sideEffectStartedAt': sideEffectStartedAt!.toIso8601String(),
      if (evidenceRef != null) 'evidenceRef': evidenceRef,
      'createdAt': createdAt.toIso8601String(),
      'updatedAt': updatedAt.toIso8601String(),
      'revision': revision,
    };
    return <String, Object?>{...body, 'integrity': _mailRecordDigest(body)};
  }

  static MailActionRecord fromJson(Object? raw) {
    if (raw is! Map) {
      throw StateError('mail_execution_ledger_corrupt:entry');
    }
    final Map<String, Object?> fields = <String, Object?>{};
    for (final MapEntry<Object?, Object?> entry in raw.entries) {
      if (entry.key is! String) {
        throw StateError('mail_execution_ledger_corrupt:key');
      }
      if (entry.key != 'integrity') {
        fields[entry.key as String] = entry.value;
      }
    }
    final Object? integrity = raw['integrity'];
    if (integrity is! String ||
        integrity.isEmpty ||
        integrity != _mailRecordDigest(fields)) {
      throw StateError('mail_execution_ledger_corrupt:integrity');
    }
    String requiredString(String key) {
      final Object? value = fields[key];
      if (value is! String || value.isEmpty) {
        throw StateError('mail_execution_ledger_corrupt:$key');
      }
      return value;
    }

    String? optionalString(String key) {
      final Object? value = fields[key];
      if (value == null) return null;
      if (value is! String) {
        throw StateError('mail_execution_ledger_corrupt:$key');
      }
      return value;
    }

    DateTime requiredDate(String key) {
      final DateTime? parsed = DateTime.tryParse(requiredString(key));
      if (parsed == null) {
        throw StateError('mail_execution_ledger_corrupt:$key');
      }
      return parsed;
    }

    final Object? remaining = fields['remainingUses'];
    final Object? revision = fields['revision'];
    final Object? archived = fields['archived'];
    if (remaining is! int || remaining < 0) {
      throw StateError('mail_execution_ledger_corrupt:remainingUses');
    }
    if (revision is! int || revision < 0) {
      throw StateError('mail_execution_ledger_corrupt:revision');
    }
    if (archived is! bool) {
      throw StateError('mail_execution_ledger_corrupt:archived');
    }
    final String? marker = optionalString('sideEffectStartedAt');
    final DateTime? sideEffectStartedAt = marker == null
        ? null
        : DateTime.tryParse(marker);
    if (marker != null && sideEffectStartedAt == null) {
      throw StateError('mail_execution_ledger_corrupt:sideEffectStartedAt');
    }
    final MailActionRecord record = MailActionRecord(
      actionId: requiredString('actionId'),
      accountId: requiredString('accountId'),
      deviceId: requiredString('deviceId'),
      runtimeId: requiredString('runtimeId'),
      verb: requiredString('verb'),
      recipientDigest: requiredString('recipientDigest'),
      contentVersion: requiredString('contentVersion'),
      state: MailExecutionState.parse(fields['state']),
      reasonCode: optionalString('reasonCode'),
      messageId: optionalString('messageId'),
      acceptedAt: optionalString('acceptedAt'),
      archived: archived,
      archiveFailure: optionalString('archiveFailure'),
      grantId: optionalString('grantId'),
      remainingUses: remaining,
      sideEffectStartedAt: sideEffectStartedAt,
      evidenceRef: optionalString('evidenceRef'),
      createdAt: requiredDate('createdAt'),
      updatedAt: requiredDate('updatedAt'),
      revision: revision,
    );
    record._validate();
    return record;
  }

  void _validate() {
    Never corrupt(String field) =>
        throw StateError('mail_execution_ledger_corrupt:$field');

    if (revision < 0) corrupt('revision');
    if (remainingUses < 0 || remainingUses > 1) corrupt('remainingUses');
    switch (state) {
      case MailExecutionState.prepared:
      case MailExecutionState.pendingApproval:
      case MailExecutionState.cancelled:
        if (hasSideEffectStarted ||
            grantId != null ||
            remainingUses != 0 ||
            archived) {
          corrupt('state');
        }
      case MailExecutionState.authorized:
        if (hasSideEffectStarted ||
            grantId == null ||
            remainingUses != 1 ||
            archived) {
          corrupt('state');
        }
      case MailExecutionState.submitting:
      case MailExecutionState.unknown:
        if (!hasSideEffectStarted ||
            grantId == null ||
            remainingUses != 0 ||
            archived) {
          corrupt('state');
        }
      case MailExecutionState.serviceAccepted:
      case MailExecutionState.archiveFailed:
        if (!hasSideEffectStarted ||
            grantId == null ||
            remainingUses != 0 ||
            archived ||
            (state == MailExecutionState.serviceAccepted &&
                archiveFailure != null)) {
          corrupt('state');
        }
      case MailExecutionState.archived:
        if (!hasSideEffectStarted ||
            grantId == null ||
            remainingUses != 0 ||
            !archived ||
            archiveFailure != null) {
          corrupt('state');
        }
      case MailExecutionState.receiptConfirmed:
        if (!hasSideEffectStarted ||
            grantId == null ||
            remainingUses != 0 ||
            evidenceRef == null ||
            evidenceRef!.isEmpty ||
            (archived && archiveFailure != null)) {
          corrupt('state');
        }
      case MailExecutionState.declined:
        if (remainingUses != 0 ||
            archived ||
            (hasSideEffectStarted && grantId == null)) {
          corrupt('state');
        }
    }
  }
}

const Object _unset = Object();
