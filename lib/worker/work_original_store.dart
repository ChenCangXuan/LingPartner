import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../core/work/work_types.dart';
import '../data/db/databases.dart';
import '../data/db/work_links.dart' show SourceKey;
import 'work_evidence.dart';
import 'work_original_files.dart';
import 'work_original_rules.dart';

part 'work_original_records.dart';
part 'work_original_access.dart';

typedef WorkOriginalRuleSource = WorkOriginalRule? Function(ArtifactRef ref);

/// Trusted, revocable access supplied by the authenticated worker adapter.
/// Library ids are not self-authorizing; every read rechecks this grant.
abstract interface class WorkOriginalAccess {
  bool get current;
  bool allows(WorkKey work);
  bool allowsLibrary(WorkKey work, String libraryId);
}

/// Typed failure for the trusted intake boundary. It never includes a path.
final class WorkOriginalException implements Exception {
  const WorkOriginalException(this.code);
  final String code;

  @override
  String toString() => 'WorkOriginalException($code)';
}

/// Production adapter for [WorkAuthority.readOriginal] and inspect.
///
/// It is constructed only by the authenticated worker adapter with one
/// verified account, persona, source, owner and producer. Callers hand it
/// bytes or a library row id, never a filesystem path. Originals and their
/// immutable provenance live under the app-private file-library root.
final class WorkOriginalStore {
  WorkOriginalStore._({
    required RecordsDatabase recordsDatabase,
    required String rootPath,
    required this.scope,
    required this.source,
    required this.owner,
    required this.producer,
    required this.access,
    required this.clock,
    required this.ruleFor,
  }) : _records = recordsDatabase,
       _rootPath = rootPath,
       _files = WorkOriginalFiles(rootPath);

  static const String _metadataDir = 'work_originals';
  static final RegExp _safeRef = RegExp(r'^wo_[0-9a-f]{64}$');
  static final RegExp _safeSha = RegExp(r'^[0-9a-f]{64}$');

  final RecordsDatabase _records;
  final String _rootPath;
  final WorkScope scope;
  final SourceKey source;
  final String owner;
  final String producer;
  final WorkOriginalAccess access;
  final DateTime Function() clock;
  final WorkOriginalRuleSource? ruleFor;
  final WorkOriginalFiles _files;

  static Future<WorkOriginalStore> open({
    required RecordsDatabase recordsDatabase,
    required String filesDir,
    required WorkScope scope,
    required SourceKey source,
    required String owner,
    required String producer,
    required WorkOriginalAccess access,
    DateTime Function()? clock,
    WorkOriginalRuleSource? ruleFor,
  }) async {
    if (filesDir.trim().isEmpty ||
        scope.account.trim().isEmpty ||
        scope.persona.trim().isEmpty ||
        source.provider.trim().isEmpty ||
        source.account.trim().isEmpty ||
        source.device.trim().isEmpty ||
        source.service.trim().isEmpty ||
        owner.trim().isEmpty ||
        producer.trim().isEmpty) {
      throw ArgumentError('Missing work original identity');
    }
    final root = await WorkOriginalFiles.prepareRoot(filesDir);
    await Directory(p.join(root, _metadataDir)).create(recursive: true);
    return WorkOriginalStore._(
      recordsDatabase: recordsDatabase,
      rootPath: root,
      scope: scope,
      source: source,
      owner: owner,
      producer: producer,
      access: access,
      clock: clock ?? DateTime.now,
      ruleFor: ruleFor,
    );
  }

  bool authorizes(WorkKey work) => _authorizedFor(work);

  /// Writes producer bytes into the private CAS and binds one exact material
  /// version. The same version with different bytes is rejected, not replaced.
  Future<ArtifactRef> registerBytes({
    required WorkKey work,
    required int rev,
    required String partId,
    required String materialId,
    required int version,
    required Uint8List bytes,
    required String fileName,
  }) async {
    _checkIdentity(
      work: work,
      rev: rev,
      partId: partId,
      materialId: materialId,
      version: version,
    );
    if (!_authorizedFor(work)) {
      throw const WorkOriginalException('not-authorized');
    }
    if (bytes.isEmpty) {
      throw const WorkOriginalException('empty-original');
    }
    final sha = sha256.convert(bytes).toString();
    final originalRef = _mintRef(work, partId, materialId, version);
    final existing = await _readMetadata(originalRef);
    if (existing != null) {
      if (!existing.sameContent(
        work: work,
        partId: partId,
        materialId: materialId,
        version: version,
        sha256: sha,
        byteLength: bytes.length,
      )) {
        throw const WorkOriginalException('version-conflict');
      }
      if (existing.rev != rev) {
        throw const WorkOriginalException('revision-conflict');
      }
      await _ensureStoredBytes(existing.storagePath, bytes, sha);
      if (!_authorizedFor(work)) {
        throw const WorkOriginalException('not-authorized');
      }
      return _artifactRef(existing, rev);
    }
    if (!_authorizedFor(work)) {
      throw const WorkOriginalException('not-authorized');
    }
    final stored = await _storeBytes(bytes, fileName);
    final metadata = _WorkOriginalMetadata(
      originalRef: originalRef,
      work: work,
      rev: rev,
      part: partId,
      material: materialId,
      version: version,
      owner: owner,
      producer: producer,
      source: source,
      sha256: sha,
      byteLength: bytes.length,
      storagePath: stored,
      fileName: _displayName(fileName),
      sourceLibraryId: null,
      createdAt: clock().toUtc().toIso8601String(),
    );
    if (!_authorizedFor(work)) {
      throw const WorkOriginalException('not-authorized');
    }
    await _persistMetadata(metadata);
    return _artifactRef(metadata, rev);
  }

  /// Adopts an existing app file-library entry after reading its real private
  /// bytes and verifying its recorded digest and size. The library id is the
  /// only caller input; no path is accepted.
  Future<ArtifactRef> registerFromLibrary({
    required WorkKey work,
    required int rev,
    required String partId,
    required String materialId,
    required int version,
    required String libraryId,
  }) async {
    _checkIdentity(
      work: work,
      rev: rev,
      partId: partId,
      materialId: materialId,
      version: version,
    );
    if (!_authorizedFor(work)) {
      throw const WorkOriginalException('not-authorized');
    }
    final id = libraryId.trim();
    if (id.isEmpty) {
      throw const WorkOriginalException('library-missing');
    }
    if (!access.allowsLibrary(work, id)) {
      throw const WorkOriginalException('not-authorized');
    }
    final row =
        await (_records.select(_records.fileLibraryEntriesV2)
              ..where((table) => table.id.equals(id))
              ..limit(1))
            .getSingleOrNull();
    if (row == null) {
      throw const WorkOriginalException('library-missing');
    }
    if (row.deletedAt != null) {
      throw const WorkOriginalException('library-deleted');
    }
    final file = await _resolveLibraryFile(row.originalFileUri);
    if (file == null) {
      throw const WorkOriginalException('outside-private-storage');
    }
    final bytes = await _readFileBytes(file);
    if (bytes == null || bytes.isEmpty) {
      throw const WorkOriginalException('unreadable');
    }
    final sha = sha256.convert(bytes).toString();
    if (row.contentSha256 != sha || row.originalFileSize != bytes.length) {
      throw const WorkOriginalException('content-mismatch');
    }
    final originalRef = _mintRef(work, partId, materialId, version);
    final existing = await _readMetadata(originalRef);
    if (existing != null) {
      if (!existing.sameContent(
        work: work,
        partId: partId,
        materialId: materialId,
        version: version,
        sha256: sha,
        byteLength: bytes.length,
      )) {
        throw const WorkOriginalException('version-conflict');
      }
      if (existing.rev != rev ||
          (existing.sourceLibraryId != null &&
              existing.sourceLibraryId != id)) {
        throw const WorkOriginalException('revision-conflict');
      }
      await _ensureStoredBytes(existing.storagePath, bytes, sha);
      if (!_authorizedForLibrary(work, id)) {
        throw const WorkOriginalException('not-authorized');
      }
      return _artifactRef(existing, rev);
    }
    if (!_authorizedForLibrary(work, id)) {
      throw const WorkOriginalException('not-authorized');
    }
    final name = row.originalFileName.trim().isNotEmpty
        ? row.originalFileName
        : row.title;
    final stored = await _storeBytes(bytes, name);
    final metadata = _WorkOriginalMetadata(
      originalRef: originalRef,
      work: work,
      rev: rev,
      part: partId,
      material: materialId,
      version: version,
      owner: owner,
      producer: producer,
      source: source,
      sha256: sha,
      byteLength: bytes.length,
      storagePath: stored,
      fileName: _displayName(name),
      sourceLibraryId: id,
      createdAt: clock().toUtc().toIso8601String(),
    );
    if (!_authorizedForLibrary(work, id)) {
      throw const WorkOriginalException('not-authorized');
    }
    await _persistMetadata(metadata);
    return _artifactRef(metadata, rev);
  }

  /// Reads one exact registered original from private storage and captures an
  /// immutable byte snapshot. Missing, replaced, out-of-scope or misbound
  /// originals return null and never fall back to another file or identity.
  Future<VerifiedArtifact?> readOriginal(ArtifactRef expected) async {
    try {
      if (!_validExpected(expected) || !_authorizedFor(expected.work)) {
        return null;
      }
      final metadata = await _readMetadata(expected.originalRef);
      if (metadata == null ||
          !_matchesBase(metadata, expected) ||
          !_authorizedForLibraryIfNeeded(metadata)) {
        return null;
      }
      final effective = await _effectiveRevision(metadata, expected.rev);
      if (effective == null || !_authorizedForLibraryIfNeeded(metadata)) {
        return null;
      }
      final file = await _resolvePrivateRelative(metadata.storagePath);
      if (file == null) return null;
      final bytes = await _readFileBytes(file);
      if (bytes == null ||
          bytes.length != metadata.byteLength ||
          sha256.convert(bytes).toString() != metadata.sha256) {
        return null;
      }
      if (!_authorizedForLibraryIfNeeded(metadata)) return null;
      return VerifiedArtifact(
        ArtifactRef(
          work: metadata.work,
          rev: effective.rev,
          part: metadata.part,
          material: metadata.material,
          version: metadata.version,
          originalRef: metadata.originalRef,
        ),
        readable: true,
        producer: metadata.producer,
        owner: metadata.owner,
        source: metadata.source,
        contentSha256: metadata.sha256,
        byteLength: metadata.byteLength,
        bytes: Uint8List.fromList(bytes),
        fileName: metadata.fileName,
        inheritanceRef: effective.inheritanceRef,
      );
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
  }

  /// Evaluates the trusted rule against the captured snapshot only after
  /// confirming the registered private file still holds those exact bytes.
  /// The verdict is bound to the whole artifact identity and byte digest.
  Future<EvidenceVerdict?> inspect(VerifiedArtifact original) async {
    try {
      if (!original.readable ||
          !original.hasValidSnapshot ||
          !_authorizedFor(original.ref.work)) {
        return null;
      }
      final metadata = await _readMetadata(original.ref.originalRef);
      if (metadata == null ||
          !_matchesBase(metadata, original.ref) ||
          !_authorizedForLibraryIfNeeded(metadata)) {
        return null;
      }
      final effective = await _effectiveRevision(metadata, original.ref.rev);
      if (effective == null ||
          effective.inheritanceRef != original.inheritanceRef ||
          !_authorizedForLibraryIfNeeded(metadata)) {
        return null;
      }
      if (original.producer != metadata.producer ||
          original.owner != metadata.owner ||
          original.source != metadata.source ||
          original.contentSha256 != metadata.sha256 ||
          original.byteLength != metadata.byteLength) {
        return null;
      }
      final file = await _resolvePrivateRelative(metadata.storagePath);
      if (file == null) return null;
      final current = await _readFileBytes(file);
      if (current == null ||
          current.length != original.byteLength ||
          sha256.convert(current).toString() != original.contentSha256) {
        return null;
      }
      if (!_authorizedForLibraryIfNeeded(metadata)) return null;
      final rule = ruleFor?.call(original.ref);
      if (rule == null ||
          rule.method.trim().isEmpty ||
          original.bytes == null) {
        return null;
      }
      final result = rule.evaluate(original.bytes!);
      if (result.basis.trim().isEmpty) return null;
      final proof = sha256.convert(
        utf8.encode(
          jsonEncode([
            original.bindingKey,
            rule.method,
            result.basis,
            result.passed,
          ]),
        ),
      );
      return EvidenceVerdict(
        'wo-proof/${proof.toString()}',
        result.passed,
        subject: original.bindingKey,
        method: rule.method,
        basis: result.basis,
      );
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
  }

  /// Records an explicit owner-approved carry for an unchanged original.
  /// [original] must identify the real origin revision; callers cannot relabel
  /// it by passing a later revision. [basisRef] is persisted with the carry
  /// and participates in every later verdict binding.
  Future<String> authorizeCarry({
    required ArtifactRef original,
    required int targetRev,
    required String basisRef,
    required String authorizedBy,
  }) async {
    if (!_authorizedFor(original.work)) {
      throw const WorkOriginalException('not-authorized');
    }
    final metadata = await _readMetadata(original.originalRef);
    if (metadata == null || !_matchesBase(metadata, original)) {
      throw const WorkOriginalException('unreadable');
    }
    if (original.rev != metadata.rev) {
      throw const WorkOriginalException('revision-conflict');
    }
    if (!_authorizedForLibraryIfNeeded(metadata)) {
      throw const WorkOriginalException('not-authorized');
    }
    final basis = basisRef.trim();
    final authority = authorizedBy.trim();
    if (targetRev <= metadata.rev || basis.isEmpty || authority.isEmpty) {
      throw const WorkOriginalException('invalid-carry');
    }
    final carryRef = _carryRef(
      metadata.originalRef,
      targetRev,
      basis,
      authority,
    );
    final carry = _WorkOriginalCarry(
      carryRef: carryRef,
      originalRef: metadata.originalRef,
      originRev: metadata.rev,
      targetRev: targetRev,
      work: metadata.work,
      part: metadata.part,
      material: metadata.material,
      version: metadata.version,
      basisRef: basis,
      authorizedBy: authority,
      createdAt: clock().toUtc().toIso8601String(),
    );
    if (!_authorizedForLibraryIfNeeded(metadata)) {
      throw const WorkOriginalException('not-authorized');
    }
    await _persistCarry(carry);
    return carryRef;
  }

  String _carryPathKey(String originalRef, int targetRev) =>
      WorkOriginalFiles.carryPathKey(originalRef, targetRev);

  String _carryRef(
    String originalRef,
    int targetRev,
    String basisRef,
    String authorizedBy,
  ) => WorkOriginalFiles.carryRef(
    originalRef,
    targetRev,
    basisRef,
    authorizedBy,
  );

  String _mintRef(
    WorkKey work,
    String partId,
    String materialId,
    int version,
  ) => WorkOriginalFiles.mintRef(
    work: work,
    partId: partId,
    materialId: materialId,
    version: version,
    owner: owner,
    producer: producer,
    source: source,
  );

  ArtifactRef _artifactRef(_WorkOriginalMetadata metadata, int rev) =>
      ArtifactRef(
        work: metadata.work,
        rev: rev,
        part: metadata.part,
        material: metadata.material,
        version: metadata.version,
        originalRef: metadata.originalRef,
      );

  Future<String> _storeBytes(Uint8List bytes, String fileName) async {
    if (await _privateRootRealPath() == null) {
      throw const WorkOriginalException('outside-private-storage');
    }
    final name = _displayName(fileName);
    final extension = _safeExtension(name);
    final sha = sha256.convert(bytes).toString();
    final storagePath = '$sha$extension';
    await _ensureStoredBytes(storagePath, bytes, sha);
    return storagePath;
  }

  Future<void> _ensureStoredBytes(
    String storagePath,
    Uint8List bytes,
    String sha,
  ) async {
    if (!WorkOriginalFiles.isSafeStorageName(storagePath)) {
      throw const WorkOriginalException('unreadable');
    }
    final existing = await _files.resolveRelative(storagePath);
    if (existing != null) {
      final current = await _readFileBytes(existing);
      if (current != null &&
          current.length == bytes.length &&
          sha256.convert(current).toString() == sha) {
        return;
      }
    }
    final root = await _privateRootRealPath();
    if (root == null) {
      throw const WorkOriginalException('outside-private-storage');
    }
    final path = p.normalize(p.join(root, storagePath));
    if (!_isWithinRoot(root, path)) {
      throw const WorkOriginalException('outside-private-storage');
    }
    await _files.publishBytes(storagePath, bytes);
    final written = await _files.resolveRelative(storagePath);
    final content = written == null ? null : await _readFileBytes(written);
    if (content == null ||
        content.length != bytes.length ||
        sha256.convert(content).toString() != sha) {
      throw const WorkOriginalException('content-mismatch');
    }
  }

  Future<void> _persistMetadata(_WorkOriginalMetadata metadata) async {
    await _serializeMetadata(metadata.originalRef, () async {
      await _persistMetadataLocked(metadata);
    });
  }

  Future<void> _persistMetadataLocked(_WorkOriginalMetadata metadata) async {
    if (!_authorizedForLibraryIfNeeded(metadata)) {
      throw const WorkOriginalException('not-authorized');
    }
    final path = p.join(
      _rootPath,
      _metadataDir,
      '${metadata.originalRef}.json',
    );
    final existing = await _readMetadata(metadata.originalRef);
    if (existing != null) {
      if (!existing.sameMetadata(metadata)) {
        throw const WorkOriginalException('version-conflict');
      }
      return;
    }
    if (await _files.createExclusiveJson(
      path,
      metadata.toJson(),
      replaceUnreadable: true,
    )) {
      return;
    }
    for (var attempt = 0; attempt < 40; attempt++) {
      final raced = await _readMetadata(metadata.originalRef);
      if (raced != null) {
        if (!raced.sameMetadata(metadata)) {
          throw const WorkOriginalException('version-conflict');
        }
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    throw const WorkOriginalException('version-conflict');
  }

  Future<void> _persistCarry(_WorkOriginalCarry carry) async {
    final key = 'carry_${carry.originalRef}_${carry.targetRev}';
    await _serializeMetadata(key, () async {
      await _persistCarryLocked(carry);
    });
  }

  Future<void> _persistCarryLocked(_WorkOriginalCarry carry) async {
    final metadata = await _readMetadata(carry.originalRef);
    if (metadata == null ||
        !_authorizedForLibraryIfNeeded(metadata) ||
        !_carryMatches(carry, metadata)) {
      throw const WorkOriginalException('not-authorized');
    }
    final existing = await _readCarry(carry.originalRef, carry.targetRev);
    if (existing != null) {
      if (!existing.sameCarry(carry)) {
        throw const WorkOriginalException('carry-conflict');
      }
      return;
    }
    final path = p.join(
      _rootPath,
      _metadataDir,
      'carry_${_carryPathKey(carry.originalRef, carry.targetRev)}.json',
    );
    if (await _files.createExclusiveJson(
      path,
      carry.toJson(),
      replaceUnreadable: true,
    )) {
      return;
    }
    for (var attempt = 0; attempt < 40; attempt++) {
      final raced = await _readCarry(carry.originalRef, carry.targetRev);
      if (raced != null) {
        if (!raced.sameCarry(carry)) {
          throw const WorkOriginalException('carry-conflict');
        }
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    throw const WorkOriginalException('carry-conflict');
  }

  Future<void> _serializeMetadata(
    String key,
    Future<void> Function() action,
  ) async {
    await _files.serialize(p.join(_rootPath, _metadataDir, key), action);
  }

  Future<_WorkOriginalCarry?> _readCarry(
    String originalRef,
    int targetRev,
  ) async {
    if (!_safeRef.hasMatch(originalRef) || targetRev < 1) return null;
    final pathKey = _carryPathKey(originalRef, targetRev);
    final path = p.join(_rootPath, _metadataDir, 'carry_$pathKey.json');
    try {
      final decoded = await _files.readJson(path);
      if (decoded == null) return null;
      final carry = _WorkOriginalCarry.fromJson(decoded);
      if (carry == null ||
          carry.carryRef !=
              _carryRef(
                carry.originalRef,
                carry.targetRev,
                carry.basisRef,
                carry.authorizedBy,
              ) ||
          carry.originalRef != originalRef ||
          carry.targetRev != targetRev ||
          carry.originRev >= carry.targetRev) {
        return null;
      }
      return carry;
    } on FormatException {
      return null;
    } on FileSystemException {
      return null;
    }
  }

  Future<_WorkOriginalMetadata?> _readMetadata(String originalRef) async {
    if (!_safeRef.hasMatch(originalRef)) return null;
    final path = p.join(_rootPath, _metadataDir, '$originalRef.json');
    try {
      final decoded = await _files.readJson(path);
      if (decoded == null) return null;
      final metadata = _WorkOriginalMetadata.fromJson(decoded);
      if (metadata == null) return null;
      if (metadata.originalRef != originalRef ||
          metadata.rev < 1 ||
          metadata.owner != owner ||
          metadata.producer != producer ||
          metadata.source != source ||
          metadata.work.scope != scope ||
          (metadata.sourceLibraryId != null &&
              metadata.sourceLibraryId!.trim().isEmpty) ||
          !_safeSha.hasMatch(metadata.sha256) ||
          metadata.byteLength <= 0 ||
          !WorkOriginalFiles.isSafeStorageName(metadata.storagePath) ||
          _mintRef(
                metadata.work,
                metadata.part,
                metadata.material,
                metadata.version,
              ) !=
              originalRef) {
        return null;
      }
      return metadata;
    } on FormatException {
      return null;
    } on FileSystemException {
      return null;
    }
  }

  Future<File?> _resolveLibraryFile(String uri) =>
      _files.resolveLibraryUri(uri);

  Future<File?> _resolvePrivateRelative(String relative) =>
      _files.resolveRelative(relative);

  Future<String?> _privateRootRealPath() => _files.privateRootRealPath();

  bool _isWithinRoot(String root, String candidate) =>
      _files.isWithinRoot(root, candidate);

  Future<Uint8List?> _readFileBytes(File file) => _files.readBytes(file);
}
