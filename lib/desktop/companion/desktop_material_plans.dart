part of 'desktop_plans.dart';

final _attachmentToken = RegExp(r'\{\{附件([1-9][0-9]{0,2})\}\}');

typedef _MaterialPlanDraft = ({
  FrozenStep step,
  List<DesktopNoteMaterial> staged,
});

extension DesktopPlansMaterials on DesktopPlans {
  Future<String> _proposeWithMaterials(
    RpcValues proposal, {
    RpcValues? current,
  }) async {
    final source = Map<String, Object?>.of(proposal);
    final rawBatch = source.remove(DesktopChatMaterialBatch.proposalKey);
    final DesktopChatMaterialBatch? batch;
    if (rawBatch == null) {
      batch = null;
    } else if (rawBatch is DesktopChatMaterialBatch) {
      batch = rawBatch;
    } else {
      throw const FormatException();
    }
    if (source.containsKey('workId') ||
        source.containsKey('workVersion') ||
        source.containsKey('fileIds')) {
      throw const FormatException();
    }
    final revise = source['kind'] == 'revise';
    if (revise && current == null) throw const FormatException();
    final merged = <String, Object?>{
      ...source,
      if (revise) ...{
        'workId': current!['workId'],
        'workVersion': current['version'],
        if (current['fileIds'] != null) 'fileIds': current['fileIds'],
        'title': current['title'],
      },
    };
    final prepared = await _prepareMaterialDraft(merged, batch);
    try {
      final frozen = await _store.freeze(
        personaKey: _persona,
        sessionId: _session,
        contractVersion: _contract,
        steps: [prepared.step],
      );
      return frozen.planId;
    } catch (_) {
      await _notes.materialStore.discardStages(prepared.staged);
      rethrow;
    }
  }

  Future<_MaterialPlanDraft> _prepareMaterialDraft(
    RpcValues source,
    DesktopChatMaterialBatch? batch,
  ) async {
    if (source['kind'] == 'collection') {
      if (batch == null) throw const FormatException();
      return _prepareCollectionDraft(source, batch);
    }
    if (!source.containsKey('materials')) {
      final body = source['body'];
      if (body is String && body.contains('{{附件')) {
        throw const FormatException();
      }
      return (step: _draft(source), staged: const <DesktopNoteMaterial>[]);
    }
    if (batch == null ||
        source['kind'] != 'note' ||
        source['body'] is! String) {
      throw const FormatException();
    }
    final body = source['body'] as String;
    final rawMaterials = source['materials'];
    if (rawMaterials is! List ||
        rawMaterials.isEmpty ||
        rawMaterials.length > batch.materials.length) {
      throw const FormatException();
    }
    final requested = <int, bool>{};
    final orderedSlots = <int>[];
    for (final raw in rawMaterials) {
      if (raw is! Map ||
          raw.length != 2 ||
          !raw.containsKey('attachment') ||
          !raw.containsKey('save')) {
        throw const FormatException();
      }
      final slot = raw['attachment'];
      final save = raw['save'];
      if (slot is! int ||
          slot < 1 ||
          slot > batch.materials.length ||
          save is! bool ||
          requested.containsKey(slot)) {
        throw const FormatException();
      }
      requested[slot] = save;
      orderedSlots.add(slot);
    }
    final withoutTokens = body.replaceAll(_attachmentToken, '');
    if (withoutTokens.contains('{{附件')) throw const FormatException();
    final placed = <int>{};
    for (final match in _attachmentToken.allMatches(body)) {
      final slot = int.parse(match[1]!);
      if (slot < 1 || slot > batch.materials.length) {
        throw const FormatException();
      }
      placed.add(slot);
    }
    if (placed.any((slot) => !requested.containsKey(slot))) {
      throw const FormatException();
    }
    if (requested.entries.any(
      (entry) => !entry.value && !placed.contains(entry.key),
    )) {
      throw const FormatException();
    }
    final prepared = await _notes.materialStore.prepareForNote([
      for (final slot in orderedSlots)
        DesktopMaterialInput(
          slot: slot,
          name: batch.materials[slot - 1].name,
          mime: batch.materials[slot - 1].mime,
          bytes: batch.materials[slot - 1].bytes,
          saveToLibrary: requested[slot]!,
          inserted: placed.contains(slot),
        ),
    ], reservations: batch.reservations);
    try {
      // “沿用已有资料”只允许复用。模型不能把一次性处理或正文引用提升为收藏。
      for (final slot in orderedSlots) {
        if (requested[slot] == true && !batch.requested.contains(slot)) {
          final id = prepared.bySlot[slot];
          final item = prepared.materials.singleWhere((m) => m.id == id);
          if (!item.reused) throw const FormatException();
        }
      }
      final resolvedBody = body.replaceAllMapped(_attachmentToken, (match) {
        final slot = int.parse(match[1]!);
        final item = batch.materials[slot - 1];
        return DesktopNoteFile(
          prepared.bySlot[slot]!,
          item.name,
          item.size,
          item.digest,
        ).linkWithLabel(item.name);
      });
      final ready = Map<String, Object?>.of(source)
        ..['body'] = resolvedBody
        ..['materials'] = [
          for (final material in prepared.materials) material.wire,
        ];
      return (step: _draft(ready), staged: prepared.materials);
    } catch (_) {
      await _notes.materialStore.discardStages(prepared.materials);
      rethrow;
    }
  }

  Future<_MaterialPlanDraft> _prepareCollectionDraft(
    RpcValues source,
    DesktopChatMaterialBatch batch,
  ) async {
    final requested = _collectionRequestedSlots(source, batch);
    final prepared = await _notes.materialStore.prepareForNote([
      for (final slot in requested)
        DesktopMaterialInput(
          slot: slot,
          name: batch.materials[slot - 1].name,
          mime: batch.materials[slot - 1].mime,
          bytes: batch.materials[slot - 1].bytes,
          saveToLibrary: true,
          inserted: false,
        ),
    ], reservations: batch.reservations);
    try {
      final ready = _collectionDraftPayload(
        requestDigest: batch.requestDigest,
        requested: requested,
        materials: prepared.materials,
        bySlot: prepared.bySlot,
      );
      return (step: _draft(ready), staged: prepared.materials);
    } catch (_) {
      await _notes.materialStore.discardStages(prepared.materials);
      rethrow;
    }
  }

  Future<RpcValues> _savePlanNote(
    LocalRpcIdentity caller,
    FrozenStep step,
    String operationId,
    String noteId,
    String title,
    String body,
  ) async {
    final materials = _stepMaterials(step);
    if (materials.isEmpty) {
      return _notes.handle(caller, 'note.save', {
        'operationId': operationId,
        'expectedVersion': 0,
        'noteId': noteId,
        'title': title,
        'text': body,
      });
    }
    final result = await _notes.saveMaterialNote(
      caller: caller,
      noteId: noteId,
      operationId: operationId,
      title: title,
      text: body,
      materials: materials,
      clock: _clock,
    );
    await _notes.materialStore.discardStages(materials);
    return result;
  }

  Future<void> _discardMaterialStages(String id) async {
    try {
      final loaded = await _load(id);
      await _discardMaterialStagesFor(loaded.step);
    } on Object {
      // 只清理本计划独占的草稿原件，不把清理结果改成业务决定。
    }
  }

  Future<void> _discardMaterialStagesFor(FrozenStep step) =>
      _notes.materialStore.discardStages(_stepMaterials(step));

  Map<String, Object?> _viewPayload(FrozenStep step, String status) {
    final materials = _stepMaterials(step);
    if (step.payload.containsKey('briefTicket')) {
      return Map<String, Object?>.of(step.payload)
        ..remove('briefTicket')
        ..remove('afterPlans')
        ..remove('recipientName')
        ..remove('recipientId')
        ..remove('mandate');
    }
    if (materials.isEmpty) return step.payload;
    return {
      ...step.payload,
      'materials': [
        for (final material in materials)
          {
            ...material.publicWire,
            if (status == 'committed') 'result': _materialResult(material),
          },
      ],
    };
  }

  String _noteLedgerJson(
    FrozenStep step,
    String target,
    String title,
    String body,
  ) {
    final materials = _stepMaterials(step);
    return jsonEncode([
      target,
      1,
      title,
      body,
      if (materials.isNotEmpty)
        [for (final material in materials) material.publicWire],
    ]);
  }
}

List<DesktopNoteMaterial> _draftMaterials(
  RpcValues source,
  Object? kind,
  String body,
) {
  var materials = const <DesktopNoteMaterial>[];
  if (source.containsKey('materials')) {
    final raw = source['materials'];
    if ((kind != 'note' && kind != 'collection') ||
        !DesktopNoteMaterial.validList(raw)) {
      throw const FormatException();
    }
    materials = [
      for (final value in raw as List) DesktopNoteMaterial.parse(value)!,
    ];
  }
  if (kind == 'collection') {
    if (materials.isEmpty ||
        materials.any(
          (material) => !material.saveToLibrary || material.inserted,
        )) {
      throw const FormatException();
    }
    return materials;
  }
  final refs = PortableNoteAttachment.referenceIds(body);
  final inserted = {
    for (final material in materials)
      if (material.inserted) material.id,
  };
  if (refs.length != inserted.length || !refs.containsAll(inserted)) {
    throw const FormatException();
  }
  return materials;
}

List<Map<String, Object?>>? _wireMaterials(
  List<DesktopNoteMaterial> materials,
) => materials.isEmpty
    ? null
    : [for (final material in materials) material.wire];

List<DesktopNoteMaterial> _stepMaterials(FrozenStep step) {
  final raw = step.payload['materials'];
  if (raw is! List) return const <DesktopNoteMaterial>[];
  return [for (final value in raw) DesktopNoteMaterial.parse(value)!];
}

String _materialResult(DesktopNoteMaterial material) => material.reused
    ? 'reused'
    : material.saveToLibrary
    ? 'saved'
    : 'inserted';
