part of 'work_delivery_bridge.dart';

typedef _DeliveryCandidateUpdate = Future<void> Function({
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
});

extension _WorkDeliveryBridgeDrive on WorkDeliveryBridge {
  Future<AssignmentWorkRuntimeLease?> _drive(
    AssignmentWorkRuntimeLease lease,
    WorkMaterialCandidate initial,
    _DeliveryProof proof,
    _DeliveryCandidateUpdate update,
  ) async {
    var candidate = initial;
    final work = lease.work;
    if (candidate.invalidHint) {
      await update(status: 'pending', reason: 'invalid-structured-hint');
      return null;
    }
    var state = await lease.opened.runtime.read(work);
    final assignment = await _liveAssignment(lease.bindingRow, proof.verified);
    if (state == null || assignment == null || !_sameProof(proof)) {
      await update(status: 'pending', reason: 'authorization-pending');
      return null;
    }
    final originalSource = await _isBoundOriginalSource(
      lease.bindingRow,
      candidate,
    );
    if (!_sameProof(proof)) {
      await update(status: 'pending', reason: 'authorization-changed');
      return null;
    }
    final expectedSessionId = assignment.sessionId;
    if (state.progress.frozen) {
      await update(status: 'pending', reason: 'work-frozen');
      return null;
    }
    if (state.stage != WorkStage.open) {
      await update(status: 'pending', reason: 'work-not-open');
      return null;
    }
    final registry = await _registry;
    final authorization = registry.deliveryAuthorization(candidate.id);
    if (authorization != null && authorization.work != work) {
      await update(
        status: 'pending',
        reason: 'delivery-authorization-mismatch',
      );
      return null;
    }
    final currentRequirements = registry.requirementsFor(
      work: work,
      rev: state.current.rev,
      sourceRef: state.current.sourceRef,
    );
    final explicitUserCurrent =
        currentRequirements?.origin == WorkRequirementOrigin.explicitUser;
    final int? rev =
        authorization?.rev ??
        (state.current.rev == 1 || explicitUserCurrent
            ? state.current.rev
            : null);
    if (rev == null) {
      await update(status: 'pending', reason: 'delivery-round-unverified');
      return null;
    }
    if (rev != state.current.rev) {
      await update(
        status: rev < state.current.rev ? 'stale' : 'pending',
        reason: rev < state.current.rev
            ? 'work-revision'
            : 'work-revision-unavailable',
        observedRev: rev,
      );
      return null;
    }
    final requirements = currentRequirements;
    if (requirements == null) {
      await update(status: 'pending', reason: 'rule-missing');
      return null;
    }
    final sourceFailure = await _deliverySourceFailure(
      binding: lease.bindingRow,
      candidate: candidate,
      proof: proof,
      expectedSessionId: expectedSessionId,
      originalSource: originalSource,
    );
    if (sourceFailure != null) {
      await update(
        status: 'pending',
        reason: _deliverySourceReason(
          sourceFailure,
          authorized: authorization != null,
        ),
      );
      return null;
    }
    if (candidate.libraryId != null) {
      return _deliverLibrary(
        lease: lease,
        candidate: candidate,
        state: state,
        rev: rev,
        requirements: requirements,
        authorization: authorization,
        proof: proof,
        expectedSessionId: expectedSessionId,
        update: update,
      );
    }
    final read = await _WorkDeliveryBridgeRead(this)._readCandidateBytes(
      lease,
      candidate,
      proof,
      expectedSessionId,
      originalSource,
    );
    final material = read.material;
    if (material == null) {
      await update(
        status: 'pending',
        reason: read.failure ?? 'original-not-read',
      );
      return null;
    }
    final afterRead = await _deliverySourceFailure(
      binding: lease.bindingRow,
      candidate: candidate,
      proof: proof,
      expectedSessionId: expectedSessionId,
      originalSource: material.originalSource,
    );
    if (afterRead != null) {
      await update(
        status: 'pending',
        reason: _deliverySourceReason(
          afterRead,
          authorized: authorization != null,
        ),
      );
      return null;
    }
    return _deliverBytes(
      lease: lease,
      candidate: candidate,
      state: state,
      rev: rev,
      requirements: requirements,
      authorization: authorization,
      material: material,
      proof: proof,
      expectedSessionId: expectedSessionId,
      update: update,
    );
  }

  Future<AssignmentWorkRuntimeLease?> _deliverLibrary({
    required AssignmentWorkRuntimeLease lease,
    required WorkMaterialCandidate candidate,
    required WorkState state,
    required int rev,
    required TrustedWorkRequirements requirements,
    required WorkDeliveryAuthorization? authorization,
    required _DeliveryProof proof,
    required String expectedSessionId,
    required _DeliveryCandidateUpdate update,
  }) async {
    final registry = await _registry;
    final libraryId = candidate.libraryId!;
    final library = await support.libraryMaterial(libraryId);
    if (library == null || library.deleted) {
      await update(
        status: 'pending',
        reason: library == null ? 'library-missing' : 'library-deleted',
      );
      return null;
    }
    final spec = _partFor(
      requirements,
      authorization: authorization,
      actualFileName: library.fileName,
    );
    if (spec == null) {
      await update(status: 'pending', reason: 'mapping-missing-or-ambiguous');
      return null;
    }
    if (spec.rule == null) {
      await update(status: 'pending', reason: 'rule-missing');
      return null;
    }
    if (!state.current.parts.containsKey(spec.id)) {
      await update(status: 'pending', reason: 'part-missing');
      return null;
    }
    final version = _verifiedVersion(
      spec,
      authorization,
      actualVersion: library.version,
      actualVersionRef: library.versionRef,
    );
    if (version == null) {
      await update(status: 'pending', reason: 'material-version-unverified');
      return null;
    }
    if (WorkDeliveryBridge._olderVersionExists(
      state,
      spec.id,
      spec.materialId,
      version,
    )) {
      await update(status: 'stale', reason: 'material-version');
      return null;
    }
    if (!spec.allowedLibraryIds.contains(libraryId) ||
        !registry.allowsLibrary(lease.work, libraryId)) {
      await update(status: 'denied', reason: 'library-not-authorized');
      return null;
    }
    if (!await _deliverySourceCurrent(
      binding: lease.bindingRow,
      candidate: candidate,
      proof: proof,
      expectedSessionId: expectedSessionId,
      originalSource: false,
    )) {
      await update(status: 'pending', reason: 'source-session-changed');
      return null;
    }
    await update(
      status: 'pending',
      reason: 'material-mapping',
      observedRev: rev,
      partId: spec.id,
      materialId: spec.materialId,
      version: version,
    );
    candidate = (await registry.candidate(candidate.id)) ?? candidate;
    if (candidate.original != null &&
        candidate.contentSha256 != null &&
        candidate.observedRev == rev) {
      final saved = await lease.opened.originals.readOriginal(
        candidate.original!,
      );
      if (saved != null && saved.contentSha256 == candidate.contentSha256) {
        await _presentAndVerify(
          lease,
          candidate,
          spec,
          saved.ref,
          proof,
          expectedSessionId,
          false,
          update,
        );
        return _sameProof(proof) ? lease : null;
      }
    }
    ArtifactRef registered;
    try {
      registered = await lease.opened.originals.registerFromLibrary(
        work: lease.work,
        rev: rev,
        partId: spec.id,
        materialId: spec.materialId,
        version: version,
        libraryId: libraryId,
      );
    } on WorkOriginalException catch (error) {
      await update(
        status: _terminalOriginalFailure(error.code)
            ? 'content-conflict'
            : 'pending',
        reason: 'library-${error.code}',
      );
      return null;
    }
    final saved = await lease.opened.originals.readOriginal(registered);
    if (saved == null || !_sameProof(proof)) {
      await update(status: 'pending', reason: 'original-unreadable');
      return null;
    }
    await update(
      status: 'pending',
      reason: 'original-registered',
      observedRev: rev,
      originalPart: spec.id,
      originalMaterial: spec.materialId,
      originalVersion: version,
      originalRef: registered.originalRef,
      contentSha256: saved.contentSha256,
    );
    await _presentAndVerify(
      lease,
      candidate,
      spec,
      registered,
      proof,
      expectedSessionId,
      false,
      update,
    );
    return _sameProof(proof) ? lease : null;
  }

  Future<AssignmentWorkRuntimeLease?> _deliverBytes({
    required AssignmentWorkRuntimeLease lease,
    required WorkMaterialCandidate candidate,
    required WorkState state,
    required int rev,
    required TrustedWorkRequirements requirements,
    required WorkDeliveryAuthorization? authorization,
    required _CandidateMaterial material,
    required _DeliveryProof proof,
    required String expectedSessionId,
    required _DeliveryCandidateUpdate update,
  }) async {
    final registry = await _registry;
    final spec = _partFor(
      requirements,
      authorization: authorization,
      actualFileName: material.fileName,
    );
    if (spec == null) {
      await update(status: 'pending', reason: 'mapping-missing-or-ambiguous');
      return null;
    }
    if (spec.rule == null) {
      await update(status: 'pending', reason: 'rule-missing');
      return null;
    }
    if (!state.current.parts.containsKey(spec.id)) {
      await update(status: 'pending', reason: 'part-missing');
      return null;
    }
    final version = _verifiedVersion(
      spec,
      authorization,
      actualVersion: null,
      actualVersionRef: material.versionRef,
    );
    if (version == null) {
      await update(status: 'pending', reason: 'material-version-unverified');
      return null;
    }
    if (WorkDeliveryBridge._olderVersionExists(
      state,
      spec.id,
      spec.materialId,
      version,
    )) {
      await update(status: 'stale', reason: 'material-version');
      return null;
    }
    if (!await _deliverySourceCurrent(
      binding: lease.bindingRow,
      candidate: candidate,
      proof: proof,
      expectedSessionId: expectedSessionId,
      originalSource: material.originalSource,
    )) {
      await update(status: 'pending', reason: 'authorization-changed');
      return null;
    }
    await update(
      status: 'pending',
      reason: 'material-mapping',
      observedRev: rev,
      partId: spec.id,
      materialId: spec.materialId,
      version: version,
    );
    candidate = (await registry.candidate(candidate.id)) ?? candidate;
    if (candidate.original != null &&
        candidate.contentSha256 != null &&
        candidate.observedRev == rev) {
      final saved = await lease.opened.originals.readOriginal(
        candidate.original!,
      );
      if (saved != null && saved.contentSha256 == candidate.contentSha256) {
        await _presentAndVerify(
          lease,
          candidate,
          spec,
          saved.ref,
          proof,
          expectedSessionId,
          material.originalSource,
          update,
        );
        return _sameProof(proof) ? lease : null;
      }
    }
    final registered = await _WorkDeliveryBridgeRead(this)._registerBytes(
      lease,
      candidate,
      spec,
      version,
      rev,
      material,
      proof,
      update,
    );
    if (registered == null) return null;
    await _presentAndVerify(
      lease,
      candidate,
      spec,
      registered,
      proof,
      expectedSessionId,
      material.originalSource,
      update,
    );
    return _sameProof(proof) ? lease : null;
  }

  WorkRequirementPart? _partFor(
    TrustedWorkRequirements requirements, {
    required WorkDeliveryAuthorization? authorization,
    required String actualFileName,
  }) {
    if (authorization == null) {
      return _selectPart(requirements, actualFileName);
    }
    final exact = requirements.parts
        .where(
          (part) =>
              part.id == authorization.partId &&
              part.materialId == authorization.materialId,
        )
        .toList();
    return exact.length == 1 ? exact.single : null;
  }

  int? _verifiedVersion(
    WorkRequirementPart spec,
    WorkDeliveryAuthorization? authorization, {
    required int? actualVersion,
    required String? actualVersionRef,
  }) {
    final ref = actualVersionRef?.trim();
    if (authorization != null) {
      if (actualVersion != null && actualVersion != authorization.version) {
        return null;
      }
      final expectedRef = authorization.versionRef;
      if (actualVersion == null &&
          (expectedRef == null || ref == null || ref != expectedRef)) {
        return null;
      }
      if (expectedRef != null && (ref == null || ref != expectedRef)) {
        return null;
      }
      return authorization.version;
    }
    if (actualVersion != null) {
      if (actualVersion < 1 ||
          spec.version == null ||
          spec.version != actualVersion ||
          (spec.versionRef != null &&
              (ref == null || ref != spec.versionRef))) {
        return null;
      }
      return actualVersion;
    }
    if (spec.version == null ||
        spec.version! < 1 ||
        spec.versionRef == null ||
        ref == null ||
        ref != spec.versionRef) {
      return null;
    }
    return spec.version;
  }

  Future<void> _presentAndVerify(
    AssignmentWorkRuntimeLease lease,
    WorkMaterialCandidate candidate,
    WorkRequirementPart spec,
    ArtifactRef ref,
    _DeliveryProof proof,
    String expectedSessionId,
    bool originalSource,
    _DeliveryCandidateUpdate update,
  ) async {
    final runtime = lease.opened.runtime;
    final work = lease.work;
    var sourceUnchanged = await _deliverySourceCurrent(
      binding: lease.bindingRow,
      candidate: candidate,
      proof: proof,
      expectedSessionId: expectedSessionId,
      originalSource: originalSource,
    );
    sourceUnchanged =
        sourceUnchanged &&
        originalSource ==
            await _isBoundOriginalSource(lease.bindingRow, candidate);
    if (!sourceUnchanged) {
      await update(status: 'pending', reason: 'source-session-changed');
      return;
    }
    var state = await runtime.read(work);
    if (state == null) {
      await update(status: 'pending', reason: 'authorization-changed');
      return;
    }
    if (state.current.rev != ref.rev) {
      await update(status: 'stale', reason: 'work-revision');
      return;
    }
    if (state.progress.frozen) {
      await update(status: 'pending', reason: 'work-frozen');
      return;
    }
    if (state.stage != WorkStage.open) {
      await update(status: 'pending', reason: 'work-not-open');
      return;
    }
    final material = state.current.materials[spec.id];
    final alreadyPresented =
        material != null &&
        material.id == spec.materialId &&
        material.version == ref.version &&
        material.evidenceRef == ref.originalRef;
    if (!alreadyPresented) {
      if (WorkDeliveryBridge._olderVersionExists(
        state,
        spec.id,
        spec.materialId,
        ref.version,
      )) {
        await update(status: 'stale', reason: 'material-version');
        return;
      }
      final baseVersion = state.version;
      await update(
        status: 'presented',
        reason: 'presenting',
        baseVersion: baseVersion,
      );
      final presented = await runtime.present(
        'work-delivery:present:${candidate.id}',
        baseVersion,
        ref,
      );
      sourceUnchanged = await _deliverySourceCurrent(
        binding: lease.bindingRow,
        candidate: candidate,
        proof: proof,
        expectedSessionId: expectedSessionId,
        originalSource: originalSource,
      );
      sourceUnchanged =
          sourceUnchanged &&
          originalSource ==
              await _isBoundOriginalSource(lease.bindingRow, candidate);
      if (!sourceUnchanged) {
        await update(status: 'pending', reason: 'source-session-changed');
        return;
      }
      if (presented.status == MutationStatus.denied) {
        await update(status: 'pending', reason: 'present-pending');
        return;
      }
      if (presented.status == MutationStatus.stale) {
        await update(status: 'stale', reason: 'present-stale');
        return;
      }
      if (presented.status != MutationStatus.applied &&
          presented.status != MutationStatus.duplicate) {
        await update(
          status: 'pending',
          reason: 'present-${presented.status.name}',
        );
        return;
      }
      state = await runtime.read(work);
      if (state == null) {
        await update(status: 'pending', reason: 'state-changed');
        return;
      }
      final now = state.current.materials[spec.id];
      if (now == null ||
          now.id != spec.materialId ||
          now.version != ref.version ||
          now.evidenceRef != ref.originalRef) {
        await update(status: 'stale', reason: 'present-superseded');
        return;
      }
    } else if (candidate.status != 'presented') {
      await update(
        status: 'presented',
        reason: 'already-presented',
        baseVersion: state.version,
      );
    }

    final check = state.current.checks[spec.id];
    if (check != null &&
        check.materialId == spec.materialId &&
        check.version == ref.version) {
      await update(
        status: check.passed ? 'verified' : 'rejected',
        reason: check.passed ? 'rule-passed' : 'rule-failed',
        proofRef: check.evidenceRef,
      );
      return;
    }
    sourceUnchanged = await _deliverySourceCurrent(
      binding: lease.bindingRow,
      candidate: candidate,
      proof: proof,
      expectedSessionId: expectedSessionId,
      originalSource: originalSource,
    );
    sourceUnchanged =
        sourceUnchanged &&
        originalSource ==
            await _isBoundOriginalSource(lease.bindingRow, candidate);
    if (!sourceUnchanged) {
      await update(status: 'pending', reason: 'source-session-changed');
      return;
    }
    final verifyBase = state.version;
    await update(
      status: 'presented',
      reason: 'verifying',
      verifyBaseVersion: verifyBase,
    );
    final checked = await runtime.verify(
      'work-delivery:verify:${candidate.id}',
      verifyBase,
      ref,
    );
    sourceUnchanged = await _deliverySourceCurrent(
      binding: lease.bindingRow,
      candidate: candidate,
      proof: proof,
      expectedSessionId: expectedSessionId,
      originalSource: originalSource,
    );
    sourceUnchanged =
        sourceUnchanged &&
        originalSource ==
            await _isBoundOriginalSource(lease.bindingRow, candidate);
    if (!sourceUnchanged) {
      await update(status: 'pending', reason: 'source-session-changed');
      return;
    }
    final after = await runtime.read(work);
    final verdict = after?.current.checks[spec.id];
    if (after != null &&
        after.current.materials[spec.id]?.evidenceRef == ref.originalRef &&
        verdict != null &&
        verdict.materialId == spec.materialId &&
        verdict.version == ref.version) {
      await update(
        status: verdict.passed ? 'verified' : 'rejected',
        reason: verdict.passed ? 'rule-passed' : 'rule-failed',
        proofRef: verdict.evidenceRef,
      );
      return;
    }
    await update(status: 'pending', reason: 'verify-${checked.status.name}');
  }

  Future<void> _advance(
    AssignmentWorkRuntimeLease lease,
    _DeliveryProof proof,
  ) async {
    if (!_sameProof(proof)) return;
    final runtime = lease.opened.runtime;
    final state = await runtime.read(lease.work);
    if (state == null || state.progress.frozen) return;
    final allVerified =
        state.current.parts.isNotEmpty &&
        state.current.parts.keys.every(
          (part) =>
              state.current.materials[part] != null &&
              state.current.checks[part]?.passed == true,
        );
    if (allVerified) return;
    await runtime.advance(
      lease.work,
      _clock(),
      collector: _RegisteredMaterialCollector(
        registry: await _registry,
        work: lease.work,
        revision: state.current.rev,
      ),
      display: const _MissingOwnerDisplay(),
      limit: 8,
    );
    final after = await runtime.read(lease.work);
    if (after == null || !_sameProof(proof)) return;
    final registry = await _registry;
    final pending = await registry.candidates(
      statuses: const {'pending'},
      work: lease.work,
      limit: null,
    );
    for (final candidate in pending) {
      final part = candidate.originalPart;
      final materialId = candidate.originalMaterial;
      final version = candidate.originalVersion;
      final ref = candidate.originalRef;
      if (candidate.work != lease.work ||
          candidate.observedRev != after.current.rev ||
          part == null ||
          materialId == null ||
          version == null ||
          ref == null) {
        continue;
      }
      final material = after.current.materials[part];
      final check = after.current.checks[part];
      if (material == null ||
          material.id != materialId ||
          material.version != version ||
          material.evidenceRef != ref ||
          check == null ||
          check.materialId != materialId ||
          check.version != version) {
        continue;
      }
      await registry.update(
        candidate.withUpdate(
          status: check.passed ? 'verified' : 'rejected',
          reason: check.passed ? 'rule-passed' : 'rule-failed',
          proofRef: check.evidenceRef,
        ),
      );
    }
  }
}
