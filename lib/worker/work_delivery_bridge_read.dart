part of 'work_delivery_bridge.dart';

extension _WorkDeliveryBridgeRead on WorkDeliveryBridge {
  Future<_CandidateRead> _readCandidateBytes(
    AssignmentWorkRuntimeLease lease,
    WorkMaterialCandidate candidate,
    _DeliveryProof proof,
    String expectedSessionId,
    bool originalSource,
  ) async {
    final before = await _deliverySourceFailure(
      binding: lease.bindingRow,
      candidate: candidate,
      proof: proof,
      expectedSessionId: expectedSessionId,
      originalSource: originalSource,
    );
    if (before != null) {
      return (
        material: null,
        failure: _deliverySourceReason(before, authorized: false),
      );
    }
    if (originalSource) {
      final attachment = await _WorkDeliveryBridgeRead(this)
          ._attachmentBytes(lease, candidate);
      if (attachment == null) {
        return (material: null, failure: 'original-not-read');
      }
      return (
        material: (
          bytes: attachment.bytes,
          fileName: attachment.fileName,
          versionRef: attachment.versionRef,
          originalSource: true,
        ),
        failure: null,
      );
    }
    final remote = candidate.pathHint;
    final reader = support.remoteFiles;
    if (remote == null ||
        reader == null ||
        candidate.libraryId != null ||
        candidate.attachmentIndex != null) {
      return (material: null, failure: 'original-not-read');
    }
    final beforeRemote = await _deliverySourceFailure(
      binding: lease.bindingRow,
      candidate: candidate,
      proof: proof,
      expectedSessionId: expectedSessionId,
      originalSource: false,
    );
    if (beforeRemote != null) {
      return (
        material: null,
        failure: _deliverySourceReason(beforeRemote, authorized: false),
      );
    }
    final material = await reader.read(
      sessionId: expectedSessionId,
      path: remote,
      maxBytes: _maxOriginalBytes,
    );
    if (material == null) {
      return (material: null, failure: 'original-not-read');
    }
    final after = await _deliverySourceFailure(
      binding: lease.bindingRow,
      candidate: candidate,
      proof: proof,
      expectedSessionId: expectedSessionId,
      originalSource: false,
    );
    if (after != null) {
      return (
        material: null,
        failure: _deliverySourceReason(after, authorized: false),
      );
    }
    return (
      material: (
        bytes: material.bytes,
        fileName: material.fileName,
        versionRef: material.versionRef,
        originalSource: false,
      ),
      failure: null,
    );
  }

  Future<({Uint8List bytes, String fileName, String versionRef})?>
  _attachmentBytes(
    AssignmentWorkRuntimeLease lease,
    WorkMaterialCandidate candidate,
  ) async {
    final row = lease.bindingRow;
    final bound = await _boundAttachments(row);
    if (bound == null) return null;
    final attachments = bound.attachments;
    int? index = candidate.attachmentIndex;
    if (index == null && candidate.pathHint != null) {
      final hit = <int>[];
      for (var i = 0; i < attachments.length; i++) {
        final saved = attachments[i].localPath;
        if (saved == null) continue;
        if (p.equals(
          p.normalize(p.absolute(saved)),
          p.normalize(p.absolute(candidate.pathHint!)),
        )) {
          hit.add(i);
        }
      }
      if (hit.length != 1) return null;
      index = hit.single;
    }
    if (index == null || index < 0 || index >= attachments.length) return null;
    final attachment = attachments[index];
    final localPath = attachment.localPath;
    if (localPath == null || localPath.trim().isEmpty) return null;
    final root = await _privateAttachmentRoot();
    if (root == null) return null;
    try {
      final lexical = p.normalize(p.absolute(localPath));
      if (!p.isWithin(root.path, lexical)) return null;
      final type = await FileSystemEntity.type(localPath, followLinks: false);
      if (type != FileSystemEntityType.file) return null;
      final real = await File(localPath).resolveSymbolicLinks();
      if (!p.isWithin(root.path, real)) return null;
      final bytes = await File(localPath).readAsBytes();
      if (bytes.isEmpty || bytes.length > _maxOriginalBytes) return null;
      return (
        bytes: bytes,
        fileName: attachment.name,
        versionRef: bound.materialVersions[index],
      );
    } on FileSystemException {
      return null;
    }
  }

  Future<Directory?> _privateAttachmentRoot() async {
    try {
      final realBase = await Directory(support.filesDir).resolveSymbolicLinks();
      final directory = Directory(p.join(realBase, 'partner_chat_attachments'));
      final type = await FileSystemEntity.type(
        directory.path,
        followLinks: false,
      );
      if (type != FileSystemEntityType.directory) return null;
      final real = await directory.resolveSymbolicLinks();
      if (!p.isWithin(realBase, real)) return null;
      return Directory(real);
    } on FileSystemException {
      return null;
    }
  }

  Future<ArtifactRef?> _registerBytes(
    AssignmentWorkRuntimeLease lease,
    WorkMaterialCandidate candidate,
    WorkRequirementPart spec,
    int version,
    int rev,
    _CandidateMaterial material,
    _DeliveryProof proof,
    Future<void> Function({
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
    })
    update,
  ) async {
    final opened = lease.opened;
    final sha = sha256.convert(material.bytes).toString();
    final originalRef = WorkOriginalFiles.mintRef(
      work: lease.work,
      partId: spec.id,
      materialId: spec.materialId,
      version: version,
      owner: opened.owner,
      producer: opened.producer,
      source: opened.source,
    );
    final expected = ArtifactRef(
      work: lease.work,
      rev: rev,
      part: spec.id,
      material: spec.materialId,
      version: version,
      originalRef: originalRef,
    );
    await update(
      status: 'pending',
      reason: 'original-registering',
      observedRev: rev,
      originalPart: spec.id,
      originalMaterial: spec.materialId,
      originalVersion: version,
      originalRef: originalRef,
      contentSha256: sha,
    );
    final existing = await opened.originals.readOriginal(expected);
    if (existing != null) {
      if (existing.contentSha256 != sha) {
        await update(status: 'content-conflict', reason: 'same-version-bytes');
        return null;
      }
      return existing.ref;
    }
    try {
      final ref = await opened.originals.registerBytes(
        work: lease.work,
        rev: rev,
        partId: spec.id,
        materialId: spec.materialId,
        version: version,
        bytes: material.bytes,
        fileName: material.fileName,
      );
      final saved = await opened.originals.readOriginal(ref);
      if (saved == null || saved.contentSha256 != sha || !_sameProof(proof)) {
        await update(status: 'pending', reason: 'original-unreadable');
        return null;
      }
      return ref;
    } on WorkOriginalException catch (error) {
      final terminal =
          error.code == 'version-conflict' ||
          error.code == 'revision-conflict' ||
          error.code == 'content-mismatch';
      await update(
        status: terminal ? 'content-conflict' : 'pending',
        reason: 'original-${error.code}',
      );
      return null;
    }
  }
}
