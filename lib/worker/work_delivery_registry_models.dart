part of 'work_delivery_registry.dart';

final class _DeclaredRequirement {
  const _DeclaredRequirement({
    required this.work,
    required this.rev,
    required this.sourceRef,
    required this.authorityDigest,
    required this.messageDigest,
    required this.requirements,
    required this.recordedAt,
  });

  final WorkKey work;
  final int rev;
  final String sourceRef;
  final String authorityDigest;
  final String messageDigest;
  final TrustedWorkRequirements requirements;
  final String recordedAt;

  Map<String, Object?> toJson() => <String, Object?>{
    'schema': 1,
    'kind': 'work-requirement',
    'work': WorkDeliveryRegistry._workToJson(work),
    'rev': rev,
    'sourceRef': sourceRef,
    'authorityDigest': authorityDigest,
    'messageDigest': messageDigest,
    'requirements': requirements.toJson(),
    'recordedAt': recordedAt,
  };

  static _DeclaredRequirement? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final map = WorkDeliveryRegistry._stringMap(raw);
    final work = WorkDeliveryRegistry._workFromJson(map['work']);
    final rev = map['rev'];
    final sourceRef = WorkDeliveryRegistry._optionalString(map['sourceRef']);
    final authority = WorkDeliveryRegistry._optionalString(
      map['authorityDigest'],
    );
    final message = WorkDeliveryRegistry._optionalString(map['messageDigest']);
    final requirements = TrustedWorkRequirements.fromJson(map['requirements']);
    final recordedAt = WorkDeliveryRegistry._optionalString(map['recordedAt']);
    if (map['schema'] != 1 ||
        map['kind'] != 'work-requirement' ||
        work == null ||
        rev is! int ||
        rev < 1 ||
        sourceRef == null ||
        authority == null ||
        message == null ||
        requirements == null ||
        recordedAt == null) {
      return null;
    }
    return _DeclaredRequirement(
      work: work,
      rev: rev,
      sourceRef: sourceRef,
      authorityDigest: authority,
      messageDigest: message,
      requirements: requirements,
      recordedAt: recordedAt,
    );
  }
}

final class _InputDeclaration {
  const _InputDeclaration({
    required this.scope,
    required this.source,
    required this.inputScope,
    required this.messageId,
    required this.messageDigest,
    required this.requirements,
    required this.recordedAt,
  });

  final WorkScope scope;
  final SourceKey source;
  final String inputScope;
  final String messageId;
  final String messageDigest;
  final TrustedWorkRequirements requirements;
  final String recordedAt;

  Map<String, Object?> toJson() => <String, Object?>{
    'schema': 1,
    'kind': 'input-requirement',
    'scope': WorkDeliveryRegistry._scopeToJson(scope),
    'source': WorkDeliveryRegistry._sourceToJson(source),
    'inputScope': inputScope,
    'messageId': messageId,
    'messageDigest': messageDigest,
    'requirements': requirements.toJson(),
    'recordedAt': recordedAt,
  };

  static _InputDeclaration? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final map = WorkDeliveryRegistry._stringMap(raw);
    final scope = WorkDeliveryRegistry._scopeFromJson(map['scope']);
    final source = WorkDeliveryRegistry._sourceFromJson(map['source']);
    final inputScope = WorkDeliveryRegistry._optionalString(map['inputScope']);
    final messageId = WorkDeliveryRegistry._optionalString(map['messageId']);
    final digest = WorkDeliveryRegistry._optionalString(map['messageDigest']);
    final requirements = TrustedWorkRequirements.fromJson(map['requirements']);
    final recordedAt = WorkDeliveryRegistry._optionalString(map['recordedAt']);
    if (map['schema'] != 1 ||
        map['kind'] != 'input-requirement' ||
        scope == null ||
        source == null ||
        inputScope == null ||
        messageId == null ||
        digest == null ||
        requirements == null ||
        recordedAt == null) {
      return null;
    }
    return _InputDeclaration(
      scope: scope,
      source: source,
      inputScope: inputScope,
      messageId: messageId,
      messageDigest: digest,
      requirements: requirements,
      recordedAt: recordedAt,
    );
  }
}

/// Trusted association from one observed material event to its real work round,
/// required part/material and material version. Reports may point at bytes, but
/// they never create or modify this record.
final class WorkDeliveryAuthorization {
  const WorkDeliveryAuthorization({
    required this.candidateId,
    required this.work,
    required this.rev,
    required this.partId,
    required this.materialId,
    required this.version,
    required this.versionRef,
    required this.recordedAt,
  });

  final String candidateId;
  final WorkKey work;
  final int rev;
  final String partId;
  final String materialId;
  final int version;
  final String? versionRef;
  final String recordedAt;

  Map<String, Object?> toJson() => <String, Object?>{
    'schema': 1,
    'kind': 'work-delivery-authorization',
    'candidateId': candidateId,
    'work': WorkDeliveryRegistry._workToJson(work),
    'rev': rev,
    'partId': partId,
    'materialId': materialId,
    'version': version,
    if (versionRef != null) 'versionRef': versionRef,
    'recordedAt': recordedAt,
  };

  static WorkDeliveryAuthorization? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final map = WorkDeliveryRegistry._stringMap(raw);
    final candidateId = WorkDeliveryRegistry._optionalString(
      map['candidateId'],
    );
    final work = WorkDeliveryRegistry._workFromJson(map['work']);
    final rev = map['rev'];
    final partId = WorkDeliveryRegistry._optionalString(map['partId']);
    final materialId = WorkDeliveryRegistry._optionalString(map['materialId']);
    final version = map['version'];
    final versionRef = WorkDeliveryRegistry._optionalString(map['versionRef']);
    final recordedAt = WorkDeliveryRegistry._optionalString(map['recordedAt']);
    if (map['schema'] != 1 ||
        map['kind'] != 'work-delivery-authorization' ||
        candidateId == null ||
        !RegExp(r'^wmc_[0-9a-f]{64}$').hasMatch(candidateId) ||
        work == null ||
        rev is! int ||
        rev < 1 ||
        partId == null ||
        materialId == null ||
        version is! int ||
        version < 1 ||
        (map.containsKey('versionRef') && versionRef == null) ||
        recordedAt == null) {
      return null;
    }
    return WorkDeliveryAuthorization(
      candidateId: candidateId,
      work: work,
      rev: rev,
      partId: partId,
      materialId: materialId,
      version: version,
      versionRef: versionRef,
      recordedAt: recordedAt,
    );
  }
}
