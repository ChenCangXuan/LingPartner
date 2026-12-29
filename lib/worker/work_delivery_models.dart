part of 'work_delivery_registry.dart';

/// Where an explicit requirement declaration came from. Unknown or inferred
/// text never reaches this type.
enum WorkRequirementOrigin { explicitUser, controlledApplication }

sealed class WorkRuleSpec {
  const WorkRuleSpec();
  WorkOriginalRule toRule();
  Map<String, Object?> toJson();

  static WorkRuleSpec? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final map = WorkDeliveryRegistry._stringMap(raw);
    final kind = map['kind'];
    if (kind is! String) return null;
    return switch (kind) {
      'table' => TableRuleSpec.fromJson(map),
      'text' => TextRuleSpec.fromJson(map),
      'digest' => DigestRuleSpec.fromJson(map),
      _ => null,
    };
  }
}

final class TableRuleSpec extends WorkRuleSpec {
  const TableRuleSpec({
    required this.expectedRows,
    required this.requiredColumns,
    this.delimiter = ',',
    this.amountColumn,
    this.expectedTotal,
    this.uniqueColumn,
    this.expectedUniqueValues,
  });

  final int expectedRows;
  final List<String> requiredColumns;
  final String delimiter;
  final String? amountColumn;
  final String? expectedTotal;
  final String? uniqueColumn;
  final List<String>? expectedUniqueValues;

  @override
  WorkOriginalRule toRule() => TableEvidenceRule(
    expectedRows: expectedRows,
    requiredColumns: List.unmodifiable(requiredColumns),
    delimiter: delimiter,
    amountColumn: amountColumn,
    expectedTotal: expectedTotal,
    uniqueColumn: uniqueColumn,
    expectedUniqueValues: expectedUniqueValues == null
        ? null
        : Set.unmodifiable(expectedUniqueValues!),
  );

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'kind': 'table',
    'expectedRows': expectedRows,
    'requiredColumns': requiredColumns,
    'delimiter': delimiter,
    if (amountColumn != null) 'amountColumn': amountColumn,
    if (expectedTotal != null) 'expectedTotal': expectedTotal,
    if (uniqueColumn != null) 'uniqueColumn': uniqueColumn,
    if (expectedUniqueValues != null)
      'expectedUniqueValues': expectedUniqueValues,
  };

  static TableRuleSpec? fromJson(Map<String, Object?> map) {
    final rows = map['expectedRows'];
    final columns = WorkDeliveryRegistry._stringList(map['requiredColumns']);
    final delimiter = map['delimiter'];
    final amount = WorkDeliveryRegistry._optionalString(map['amountColumn']);
    final total = WorkDeliveryRegistry._optionalString(map['expectedTotal']);
    final unique = WorkDeliveryRegistry._optionalString(map['uniqueColumn']);
    final values = map['expectedUniqueValues'] == null
        ? null
        : WorkDeliveryRegistry._stringList(map['expectedUniqueValues']);
    if (rows is! int ||
        rows < 1 ||
        columns == null ||
        columns.isEmpty ||
        columns.any((item) => item.isEmpty) ||
        columns.toSet().length != columns.length ||
        delimiter is! String ||
        delimiter.length != 1 ||
        (map.containsKey('amountColumn') && amount == null) ||
        (map.containsKey('expectedTotal') && total == null) ||
        (map.containsKey('uniqueColumn') && unique == null) ||
        ((amount == null) != (total == null)) ||
        (map.containsKey('expectedUniqueValues') &&
            (values == null || values.any((item) => item.isEmpty))) ||
        (values != null && unique == null)) {
      return null;
    }
    return TableRuleSpec(
      expectedRows: rows,
      requiredColumns: columns,
      delimiter: delimiter,
      amountColumn: amount,
      expectedTotal: total,
      uniqueColumn: unique,
      expectedUniqueValues: values,
    );
  }
}

final class TextRuleSpec extends WorkRuleSpec {
  const TextRuleSpec(this.sections);
  final List<RequiredTextSection> sections;

  @override
  WorkOriginalRule toRule() =>
      TextEvidenceRule(sections: List.unmodifiable(sections));

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'kind': 'text',
    'sections': <Map<String, Object?>>[
      for (final section in sections)
        <String, Object?>{
          'label': section.label,
          'minimumCharacters': section.minimumCharacters,
          'requiredTokens': section.requiredTokens,
        },
    ],
  };

  static TextRuleSpec? fromJson(Map<String, Object?> map) {
    final raw = map['sections'];
    if (raw is! List || raw.isEmpty) return null;
    final sections = <RequiredTextSection>[];
    for (final entry in raw) {
      if (entry is! Map) return null;
      final item = WorkDeliveryRegistry._stringMap(entry);
      final label = WorkDeliveryRegistry._optionalString(item['label']);
      final minimum = item['minimumCharacters'];
      final tokens = WorkDeliveryRegistry._stringList(item['requiredTokens']);
      if (label == null ||
          minimum is! int ||
          minimum < 1 ||
          tokens == null ||
          tokens.any((value) => value.isEmpty)) {
        return null;
      }
      sections.add(
        RequiredTextSection(
          label,
          minimumCharacters: minimum,
          requiredTokens: tokens,
        ),
      );
    }
    return TextRuleSpec(sections);
  }
}

/// Exact digest rule for binary or format-specific controlled declarations.
final class DigestRuleSpec extends WorkRuleSpec {
  const DigestRuleSpec(this.sha256, {this.byteLength});
  final String sha256;
  final int? byteLength;

  @override
  WorkOriginalRule toRule() => _DigestEvidenceRule(sha256, byteLength);

  @override
  Map<String, Object?> toJson() => <String, Object?>{
    'kind': 'digest',
    'sha256': sha256,
    if (byteLength != null) 'byteLength': byteLength,
  };

  static DigestRuleSpec? fromJson(Map<String, Object?> map) {
    final digest = WorkDeliveryRegistry._optionalString(map['sha256']);
    final length = map['byteLength'];
    if (digest == null ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(digest) ||
        (map.containsKey('byteLength') && (length is! int || length < 1))) {
      return null;
    }
    return DigestRuleSpec(digest, byteLength: length as int?);
  }
}

final class _DigestEvidenceRule extends WorkOriginalRule {
  const _DigestEvidenceRule(this.expectedSha256, this.expectedLength);
  final String expectedSha256;
  final int? expectedLength;

  @override
  String get method =>
      expectedLength == null ? 'sha256' : 'sha256;bytes=$expectedLength';

  @override
  WorkRuleResult evaluate(Uint8List bytes) {
    final actual = sha256.convert(bytes).toString();
    final passed =
        actual == expectedSha256 &&
        (expectedLength == null || bytes.length == expectedLength);
    return WorkRuleResult(
      passed: passed,
      basis: 'sha256=$actual;bytes=${bytes.length}',
    );
  }
}

/// One required part and the exact source aliases an application declared for
/// it. Aliases are compared for equality only, never as content keywords.
final class WorkRequirementPart {
  WorkRequirementPart({
    required this.id,
    required this.textRef,
    required this.materialId,
    this.version,
    this.versionRef,
    Iterable<String> dependsOn = const [],
    Iterable<String> aliases = const [],
    Iterable<String> allowedLibraryIds = const [],
    this.rule,
  }) : dependsOn = List.unmodifiable(dependsOn),
       aliases = List.unmodifiable(aliases),
       allowedLibraryIds = List.unmodifiable(allowedLibraryIds);

  final String id;
  final String textRef;
  final String materialId;
  final int? version;
  final String? versionRef;
  final List<String> dependsOn;
  final List<String> aliases;
  final List<String> allowedLibraryIds;
  final WorkRuleSpec? rule;

  Part get part => Part(id, textRef, dependsOn: dependsOn);

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'textRef': textRef,
    'materialId': materialId,
    if (version != null) 'version': version,
    if (versionRef != null) 'versionRef': versionRef,
    'dependsOn': dependsOn,
    'aliases': aliases,
    'allowedLibraryIds': allowedLibraryIds,
    if (rule != null) 'rule': rule!.toJson(),
  };

  static WorkRequirementPart? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final map = WorkDeliveryRegistry._stringMap(raw);
    final id = WorkDeliveryRegistry._optionalString(map['id']);
    final textRef = WorkDeliveryRegistry._optionalString(map['textRef']);
    final materialId = WorkDeliveryRegistry._optionalString(map['materialId']);
    final version = map['version'];
    final versionRef = WorkDeliveryRegistry._optionalString(map['versionRef']);
    final deps = WorkDeliveryRegistry._stringList(map['dependsOn']);
    final aliases = WorkDeliveryRegistry._stringList(map['aliases']);
    final libraries = WorkDeliveryRegistry._stringList(
      map['allowedLibraryIds'],
    );
    if (id == null ||
        textRef == null ||
        materialId == null ||
        deps == null ||
        aliases == null ||
        libraries == null ||
        (map.containsKey('version') && (version is! int || version < 1)) ||
        (map.containsKey('versionRef') && versionRef == null) ||
        deps.toSet().length != deps.length ||
        aliases.any((value) => value.isEmpty) ||
        libraries.any((value) => value.isEmpty)) {
      return null;
    }
    final rule = map['rule'] == null
        ? null
        : WorkRuleSpec.fromJson(map['rule']);
    if (map['rule'] != null && rule == null) return null;
    return WorkRequirementPart(
      id: id,
      textRef: textRef,
      materialId: materialId,
      version: version as int?,
      versionRef: versionRef,
      dependsOn: deps,
      aliases: aliases,
      allowedLibraryIds: libraries,
      rule: rule,
    );
  }
}

/// A declaration supplied by a trusted user action or a controlled application.
final class TrustedWorkRequirements {
  TrustedWorkRequirements({
    required this.origin,
    required this.originRef,
    required Iterable<WorkRequirementPart> parts,
  }) : parts = List.unmodifiable(parts);

  final WorkRequirementOrigin origin;
  final String originRef;
  final List<WorkRequirementPart> parts;

  bool get isValid {
    final ids = <String>{};
    for (final part in parts) {
      if (part.id.trim().isEmpty ||
          part.textRef.trim().isEmpty ||
          part.materialId.trim().isEmpty ||
          (part.version != null && part.version! < 1) ||
          !ids.add(part.id) ||
          part.dependsOn.any((id) => id.trim().isEmpty)) {
        return false;
      }
    }
    return originRef.trim().isNotEmpty && parts.isNotEmpty;
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'origin': origin.name,
    'originRef': originRef.trim(),
    'parts': [for (final part in parts) part.toJson()],
  };

  static TrustedWorkRequirements? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final map = WorkDeliveryRegistry._stringMap(raw);
    final originName = map['origin'];
    final originRef = WorkDeliveryRegistry._optionalString(map['originRef']);
    final rawParts = map['parts'];
    if (originName is! String || originRef == null || rawParts is! List) {
      return null;
    }
    final origins = WorkRequirementOrigin.values
        .where((value) => value.name == originName)
        .toList();
    if (origins.length != 1) return null;
    final origin = origins.single;
    final parts = <WorkRequirementPart>[];
    for (final entry in rawParts) {
      final part = WorkRequirementPart.fromJson(entry);
      if (part == null) return null;
      parts.add(part);
    }
    final result = TrustedWorkRequirements(
      origin: origin,
      originRef: originRef,
      parts: parts,
    );
    return result.isValid ? result : null;
  }
}

/// Durable material hint. It is never a verification result.
final class WorkMaterialCandidate {
  const WorkMaterialCandidate({
    required this.id,
    required this.work,
    required this.assignmentId,
    required this.sessionId,
    required this.eventRef,
    required this.observedAt,
    required this.historical,
    required this.fileName,
    required this.status,
    required this.reason,
    this.requestedWorkId,
    this.requestedWorkRev,
    this.partId,
    this.materialId,
    this.version,
    this.libraryId,
    this.attachmentIndex,
    this.pathHint,
    this.invalidHint = false,
    this.observedRev,
    this.baseVersion,
    this.verifyBaseVersion,
    this.originalPart,
    this.originalMaterial,
    this.originalVersion,
    this.originalRef,
    this.contentSha256,
    this.proofRef,
  });

  final String id;
  final WorkKey work;
  final String assignmentId;
  final String sessionId;
  final String eventRef;
  final String observedAt;
  final bool historical;
  final String fileName;
  final String status;
  final String reason;
  final String? requestedWorkId;
  final int? requestedWorkRev;
  final String? partId;
  final String? materialId;
  final int? version;
  final String? libraryId;
  final int? attachmentIndex;
  final String? pathHint;
  final bool invalidHint;
  final int? observedRev;
  final int? baseVersion;
  final int? verifyBaseVersion;
  final String? originalPart;
  final String? originalMaterial;
  final int? originalVersion;
  final String? originalRef;
  final String? contentSha256;
  final String? proofRef;

  bool get isTerminal =>
      status == 'verified' ||
      status == 'rejected' ||
      status == 'stale' ||
      status == 'denied' ||
      status == 'historical' ||
      status == 'content-conflict';

  ArtifactRef? get original {
    final part = originalPart;
    final material = originalMaterial;
    final version = originalVersion;
    final ref = originalRef;
    if (part == null || material == null || version == null || ref == null) {
      return null;
    }
    return ArtifactRef(
      work: work,
      rev: observedRev ?? 1,
      part: part,
      material: material,
      version: version,
      originalRef: ref,
    );
  }

  WorkMaterialCandidate withUpdate({
    String? status,
    String? reason,
    int? observedRev,
    int? baseVersion,
    int? verifyBaseVersion,
    String? partId,
    String? materialId,
    int? version,
    String? originalPart,
    String? originalMaterial,
    int? originalVersion,
    String? originalRef,
    String? contentSha256,
    String? proofRef,
  }) => WorkMaterialCandidate(
    id: id,
    work: work,
    assignmentId: assignmentId,
    sessionId: sessionId,
    eventRef: eventRef,
    observedAt: observedAt,
    historical: historical,
    fileName: fileName,
    status: status ?? this.status,
    reason: reason ?? this.reason,
    requestedWorkId: requestedWorkId,
    requestedWorkRev: requestedWorkRev,
    partId: partId ?? this.partId,
    materialId: materialId ?? this.materialId,
    version: version ?? this.version,
    libraryId: libraryId,
    attachmentIndex: attachmentIndex,
    pathHint: pathHint,
    invalidHint: invalidHint,
    observedRev: observedRev ?? this.observedRev,
    baseVersion: baseVersion ?? this.baseVersion,
    verifyBaseVersion: verifyBaseVersion ?? this.verifyBaseVersion,
    originalPart: originalPart ?? this.originalPart,
    originalMaterial: originalMaterial ?? this.originalMaterial,
    originalVersion: originalVersion ?? this.originalVersion,
    originalRef: originalRef ?? this.originalRef,
    contentSha256: contentSha256 ?? this.contentSha256,
    proofRef: proofRef ?? this.proofRef,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'schema': 1,
    'kind': 'material-candidate',
    'id': id,
    'work': WorkDeliveryRegistry._workToJson(work),
    'assignmentId': assignmentId,
    'sessionId': sessionId,
    'eventRef': eventRef,
    'observedAt': observedAt,
    'historical': historical,
    'fileName': fileName,
    'status': status,
    'reason': reason,
    if (requestedWorkId != null) 'requestedWorkId': requestedWorkId,
    if (requestedWorkRev != null) 'requestedWorkRev': requestedWorkRev,
    if (partId != null) 'partId': partId,
    if (materialId != null) 'materialId': materialId,
    if (version != null) 'version': version,
    if (libraryId != null) 'libraryId': libraryId,
    if (attachmentIndex != null) 'attachmentIndex': attachmentIndex,
    if (pathHint != null) 'pathHint': pathHint,
    'invalidHint': invalidHint,
    if (observedRev != null) 'observedRev': observedRev,
    if (baseVersion != null) 'baseVersion': baseVersion,
    if (verifyBaseVersion != null) 'verifyBaseVersion': verifyBaseVersion,
    if (originalPart != null) 'originalPart': originalPart,
    if (originalMaterial != null) 'originalMaterial': originalMaterial,
    if (originalVersion != null) 'originalVersion': originalVersion,
    if (originalRef != null) 'originalRef': originalRef,
    if (contentSha256 != null) 'contentSha256': contentSha256,
    if (proofRef != null) 'proofRef': proofRef,
  };

  static WorkMaterialCandidate? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final map = WorkDeliveryRegistry._stringMap(raw);
    final work = WorkDeliveryRegistry._workFromJson(map['work']);
    final id = WorkDeliveryRegistry._optionalString(map['id']);
    final assignmentId = WorkDeliveryRegistry._optionalString(
      map['assignmentId'],
    );
    final sessionId = WorkDeliveryRegistry._optionalString(map['sessionId']);
    final eventRef = WorkDeliveryRegistry._optionalString(map['eventRef']);
    final observedAt = WorkDeliveryRegistry._optionalString(map['observedAt']);
    final fileName = WorkDeliveryRegistry._optionalString(map['fileName']);
    final status = WorkDeliveryRegistry._optionalString(map['status']);
    final reason = WorkDeliveryRegistry._optionalString(map['reason']);
    final historical = map['historical'];
    final invalidHint = map['invalidHint'];
    if (map['schema'] != 1 ||
        map['kind'] != 'material-candidate' ||
        work == null ||
        id == null ||
        assignmentId == null ||
        sessionId == null ||
        eventRef == null ||
        observedAt == null ||
        fileName == null ||
        status == null ||
        reason == null ||
        historical is! bool ||
        invalidHint is! bool) {
      return null;
    }
    int? optionalInt(String key) {
      final value = map[key];
      if (value == null) return null;
      return value is int ? value : -2147483648;
    }

    final requestedRev = optionalInt('requestedWorkRev');
    final version = optionalInt('version');
    final attachmentIndex = optionalInt('attachmentIndex');
    final observedRev = optionalInt('observedRev');
    final baseVersion = optionalInt('baseVersion');
    final verifyBaseVersion = optionalInt('verifyBaseVersion');
    final originalVersion = optionalInt('originalVersion');
    if ([
      requestedRev,
      version,
      attachmentIndex,
      observedRev,
      baseVersion,
      verifyBaseVersion,
      originalVersion,
    ].any((value) => value == -2147483648)) {
      return null;
    }
    return WorkMaterialCandidate(
      id: id,
      work: work,
      assignmentId: assignmentId,
      sessionId: sessionId,
      eventRef: eventRef,
      observedAt: observedAt,
      historical: historical,
      fileName: fileName,
      status: status,
      reason: reason,
      requestedWorkId: WorkDeliveryRegistry._optionalString(
        map['requestedWorkId'],
      ),
      requestedWorkRev: requestedRev,
      partId: WorkDeliveryRegistry._optionalString(map['partId']),
      materialId: WorkDeliveryRegistry._optionalString(map['materialId']),
      version: version,
      libraryId: WorkDeliveryRegistry._optionalString(map['libraryId']),
      attachmentIndex: attachmentIndex,
      pathHint: WorkDeliveryRegistry._optionalString(map['pathHint']),
      invalidHint: invalidHint,
      observedRev: observedRev,
      baseVersion: baseVersion,
      verifyBaseVersion: verifyBaseVersion,
      originalPart: WorkDeliveryRegistry._optionalString(map['originalPart']),
      originalMaterial: WorkDeliveryRegistry._optionalString(
        map['originalMaterial'],
      ),
      originalVersion: originalVersion,
      originalRef: WorkDeliveryRegistry._optionalString(map['originalRef']),
      contentSha256: WorkDeliveryRegistry._optionalString(map['contentSha256']),
      proofRef: WorkDeliveryRegistry._optionalString(map['proofRef']),
    );
  }
}
