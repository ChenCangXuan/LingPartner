part of 'work_original_store.dart';

extension _WorkOriginalAccessChecks on WorkOriginalStore {
  void _checkIdentity({
    required WorkKey work,
    required int rev,
    required String partId,
    required String materialId,
    required int version,
  }) {
    if (work.scope != scope ||
        work.workId.trim().isEmpty ||
        rev < 1 ||
        partId.trim().isEmpty ||
        materialId.trim().isEmpty ||
        version < 1) {
      throw const WorkOriginalException('invalid-identity');
    }
  }

  bool _validExpected(ArtifactRef expected) =>
      expected.work.scope == scope &&
      expected.work.workId.trim().isNotEmpty &&
      expected.rev >= 1 &&
      expected.part.trim().isNotEmpty &&
      expected.material.trim().isNotEmpty &&
      expected.version >= 1 &&
      WorkOriginalStore._safeRef.hasMatch(expected.originalRef);

  bool _authorizedFor(WorkKey work) =>
      (access.current && access.allows(work)) && work.scope == scope;

  bool _authorizedForLibrary(WorkKey work, String libraryId) =>
      _authorizedFor(work) && access.allowsLibrary(work, libraryId);

  bool _authorizedForLibraryIfNeeded(_WorkOriginalMetadata metadata) {
    final libraryId = metadata.sourceLibraryId;
    return libraryId == null || _authorizedForLibrary(metadata.work, libraryId);
  }

  bool _matchesBase(_WorkOriginalMetadata metadata, ArtifactRef expected) =>
      metadata.work == expected.work &&
      metadata.part == expected.part &&
      metadata.material == expected.material &&
      metadata.version == expected.version &&
      metadata.originalRef == expected.originalRef &&
      metadata.owner == owner &&
      metadata.producer == producer &&
      metadata.source == source;

  Future<({int rev, String? inheritanceRef})?> _effectiveRevision(
    _WorkOriginalMetadata metadata,
    int requestedRev,
  ) async {
    if (requestedRev < metadata.rev) return null;
    if (requestedRev == metadata.rev) {
      return (rev: requestedRev, inheritanceRef: null);
    }
    final carry = await _readCarry(metadata.originalRef, requestedRev);
    if (carry == null || !_carryMatches(carry, metadata)) return null;
    return (rev: requestedRev, inheritanceRef: carry.carryRef);
  }

  bool _carryMatches(
    _WorkOriginalCarry carry,
    _WorkOriginalMetadata metadata,
  ) =>
      carry.originalRef == metadata.originalRef &&
      carry.originRev == metadata.rev &&
      carry.targetRev > carry.originRev &&
      carry.work == metadata.work &&
      carry.part == metadata.part &&
      carry.material == metadata.material &&
      carry.version == metadata.version &&
      carry.basisRef.trim().isNotEmpty &&
      carry.authorizedBy.trim().isNotEmpty &&
      carry.carryRef ==
          _carryRef(
            carry.originalRef,
            carry.targetRev,
            carry.basisRef,
            carry.authorizedBy,
          );
}
