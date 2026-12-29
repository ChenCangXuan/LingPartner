part of 'work_original_store.dart';

String? _recordText(Object? value) =>
    value is String && value.trim().isNotEmpty ? value : null;

String _displayName(String value) {
  final base = p.basename(value.trim().replaceAll('\\', '/'));
  if (base.isEmpty || base == '.' || base == '..') return 'original';
  return base.length > 255 ? base.substring(0, 255) : base;
}

String _safeExtension(String name) {
  final extension = p.extension(name);
  return RegExp(r'^\.[A-Za-z0-9]{1,8}$').hasMatch(extension)
      ? extension.toLowerCase()
      : '';
}

final class _WorkOriginalMetadata {
  const _WorkOriginalMetadata({
    required this.originalRef,
    required this.work,
    required this.rev,
    required this.part,
    required this.material,
    required this.version,
    required this.owner,
    required this.producer,
    required this.source,
    required this.sha256,
    required this.byteLength,
    required this.storagePath,
    required this.fileName,
    required this.sourceLibraryId,
    required this.createdAt,
  });

  final String originalRef;
  final WorkKey work;
  final int rev;
  final String part;
  final String material;
  final int version;
  final String owner;
  final String producer;
  final SourceKey source;
  final String sha256;
  final int byteLength;
  final String storagePath;
  final String fileName;
  final String? sourceLibraryId;
  final String createdAt;

  bool sameContent({
    required WorkKey work,
    required String partId,
    required String materialId,
    required int version,
    required String sha256,
    required int byteLength,
  }) =>
      this.work == work &&
      part == partId &&
      material == materialId &&
      this.version == version &&
      this.sha256 == sha256 &&
      this.byteLength == byteLength;

  bool sameMetadata(_WorkOriginalMetadata other) =>
      originalRef == other.originalRef &&
      work == other.work &&
      rev == other.rev &&
      part == other.part &&
      material == other.material &&
      version == other.version &&
      owner == other.owner &&
      producer == other.producer &&
      source == other.source &&
      sha256 == other.sha256 &&
      byteLength == other.byteLength &&
      storagePath == other.storagePath &&
      sourceLibraryId == other.sourceLibraryId;

  Map<String, Object?> toJson() => {
    'schema': 1,
    'originalRef': originalRef,
    'work': {
      'account': work.scope.account,
      'persona': work.scope.persona,
      'workId': work.workId,
    },
    'rev': rev,
    'part': part,
    'material': material,
    'version': version,
    'owner': owner,
    'producer': producer,
    'source': {
      'provider': source.provider,
      'account': source.account,
      'device': source.device,
      'service': source.service,
    },
    'sha256': sha256,
    'byteLength': byteLength,
    'storagePath': storagePath,
    'fileName': fileName,
    'sourceLibraryId': sourceLibraryId,
    'createdAt': createdAt,
  };

  static _WorkOriginalMetadata? fromJson(Map<String, dynamic> data) {
    if (data['schema'] != 1) return null;
    final work = data['work'];
    final source = data['source'];
    if (work is! Map<String, dynamic> || source is! Map<String, dynamic>) {
      return null;
    }
    final originalRef = _recordText(data['originalRef']);
    final account = _recordText(work['account']);
    final persona = _recordText(work['persona']);
    final workId = _recordText(work['workId']);
    final rev = data['rev'];
    final part = _recordText(data['part']);
    final material = _recordText(data['material']);
    final version = data['version'];
    final owner = _recordText(data['owner']);
    final producer = _recordText(data['producer']);
    final provider = _recordText(source['provider']);
    final sourceAccount = _recordText(source['account']);
    final device = _recordText(source['device']);
    final service = _recordText(source['service']);
    final sha256 = _recordText(data['sha256']);
    final byteLength = data['byteLength'];
    final storagePath = _recordText(data['storagePath']);
    final fileName = _recordText(data['fileName']);
    final createdAt = _recordText(data['createdAt']);
    final rawLibrary = data['sourceLibraryId'];
    final sourceLibraryId = rawLibrary == null ? null : _recordText(rawLibrary);
    if (originalRef == null ||
        account == null ||
        persona == null ||
        workId == null ||
        rev is! int ||
        rev < 1 ||
        part == null ||
        material == null ||
        version is! int ||
        version < 1 ||
        owner == null ||
        producer == null ||
        provider == null ||
        sourceAccount == null ||
        device == null ||
        service == null ||
        sha256 == null ||
        byteLength is! int ||
        byteLength <= 0 ||
        storagePath == null ||
        fileName == null ||
        (rawLibrary != null && sourceLibraryId == null) ||
        createdAt == null) {
      return null;
    }
    return _WorkOriginalMetadata(
      originalRef: originalRef,
      work: (scope: (account: account, persona: persona), workId: workId),
      rev: rev,
      part: part,
      material: material,
      version: version,
      owner: owner,
      producer: producer,
      source: (
        provider: provider,
        account: sourceAccount,
        device: device,
        service: service,
      ),
      sha256: sha256,
      byteLength: byteLength,
      storagePath: storagePath,
      fileName: fileName,
      sourceLibraryId: sourceLibraryId,
      createdAt: createdAt,
    );
  }
}

final class _WorkOriginalCarry {
  const _WorkOriginalCarry({
    required this.carryRef,
    required this.originalRef,
    required this.originRev,
    required this.targetRev,
    required this.work,
    required this.part,
    required this.material,
    required this.version,
    required this.basisRef,
    required this.authorizedBy,
    required this.createdAt,
  });

  final String carryRef;
  final String originalRef;
  final int originRev;
  final int targetRev;
  final WorkKey work;
  final String part;
  final String material;
  final int version;
  final String basisRef;
  final String authorizedBy;
  final String createdAt;

  bool sameCarry(_WorkOriginalCarry other) =>
      carryRef == other.carryRef &&
      originalRef == other.originalRef &&
      originRev == other.originRev &&
      targetRev == other.targetRev &&
      work == other.work &&
      part == other.part &&
      material == other.material &&
      version == other.version &&
      basisRef == other.basisRef &&
      authorizedBy == other.authorizedBy;

  Map<String, Object?> toJson() => {
    'schema': 1,
    'carryRef': carryRef,
    'originalRef': originalRef,
    'originRev': originRev,
    'targetRev': targetRev,
    'work': {
      'account': work.scope.account,
      'persona': work.scope.persona,
      'workId': work.workId,
    },
    'part': part,
    'material': material,
    'version': version,
    'basisRef': basisRef,
    'authorizedBy': authorizedBy,
    'createdAt': createdAt,
  };

  static _WorkOriginalCarry? fromJson(Map<String, dynamic> data) {
    if (data['schema'] != 1) return null;
    final work = data['work'];
    if (work is! Map<String, dynamic>) return null;
    final carryRef = _recordText(data['carryRef']);
    final originalRef = _recordText(data['originalRef']);
    final originRev = data['originRev'];
    final targetRev = data['targetRev'];
    final account = _recordText(work['account']);
    final persona = _recordText(work['persona']);
    final workId = _recordText(work['workId']);
    final part = _recordText(data['part']);
    final material = _recordText(data['material']);
    final version = data['version'];
    final basisRef = _recordText(data['basisRef']);
    final authorizedBy = _recordText(data['authorizedBy']);
    final createdAt = _recordText(data['createdAt']);
    if (carryRef == null ||
        originalRef == null ||
        originRev is! int ||
        originRev < 1 ||
        targetRev is! int ||
        targetRev <= originRev ||
        account == null ||
        persona == null ||
        workId == null ||
        part == null ||
        material == null ||
        version is! int ||
        version < 1 ||
        basisRef == null ||
        authorizedBy == null ||
        createdAt == null) {
      return null;
    }
    return _WorkOriginalCarry(
      carryRef: carryRef,
      originalRef: originalRef,
      originRev: originRev,
      targetRev: targetRev,
      work: (scope: (account: account, persona: persona), workId: workId),
      part: part,
      material: material,
      version: version,
      basisRef: basisRef,
      authorizedBy: authorizedBy,
      createdAt: createdAt,
    );
  }
}
