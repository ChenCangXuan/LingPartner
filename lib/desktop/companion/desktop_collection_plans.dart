part of 'desktop_plans.dart';

const _collectionProofKey = 'collectionEvidence';
const _collectionProofFields = {'requestDigest', 'requested', 'bindings'};
const _collectionBindingFields = {'attachment', 'id', 'sha256'};
final _collectionDigest = RegExp(r'^[a-f0-9]{64}$');
final _collectionMaterialId = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

bool _validCollectionRequestDigest(Object? value) =>
    value is String &&
    value.isNotEmpty &&
    value.length <= 256 &&
    value.trim() == value &&
    !RegExp(r'[\x00-\x1f\x7f]').hasMatch(value);

List<int> _collectionRequestedSlots(
  RpcValues source,
  DesktopChatMaterialBatch batch,
) {
  if (source['kind'] != 'collection' ||
      source.keys.any((key) => key != 'kind' && key != 'materials') ||
      !_validCollectionRequestDigest(batch.requestDigest) ||
      batch.requested.isEmpty ||
      batch.requested.length > DesktopNoteFile.maxCount ||
      batch.requested.any(
        (slot) => slot < 1 || slot > batch.materials.length,
      )) {
    throw const FormatException();
  }
  final expected = batch.requested.toList()..sort();
  if (!source.containsKey('materials')) {
    return List<int>.unmodifiable(expected);
  }
  final rawMaterials = source['materials'];
  if (rawMaterials is! List ||
      rawMaterials.isEmpty ||
      rawMaterials.length != expected.length) {
    throw const FormatException();
  }
  final returned = <int>{};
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
        !batch.requested.contains(slot) ||
        save is! bool ||
        !save ||
        !returned.add(slot)) {
      throw const FormatException();
    }
  }
  if (returned.length != expected.length || !returned.containsAll(expected)) {
    throw const FormatException();
  }
  return List<int>.unmodifiable(expected);
}

Map<String, Object?> _collectionDraftPayload({
  required String requestDigest,
  required List<int> requested,
  required List<DesktopNoteMaterial> materials,
  required Map<int, String> bySlot,
}) {
  if (!_validCollectionRequestDigest(requestDigest) ||
      requested.isEmpty ||
      requested.length > DesktopNoteFile.maxCount ||
      materials.isEmpty ||
      materials.length > DesktopNoteFile.maxCount ||
      bySlot.length != requested.length) {
    throw const FormatException();
  }
  final byId = <String, DesktopNoteMaterial>{};
  final hashToId = <String, String>{};
  for (final material in materials) {
    if (!material.saveToLibrary ||
        material.inserted ||
        (material.reused && material.stage != null) ||
        byId.containsKey(material.id) ||
        hashToId.putIfAbsent(material.hash, () => material.id) != material.id) {
      throw const FormatException();
    }
    byId[material.id] = material;
  }
  final order = <String>[];
  final bindings = <Map<String, Object?>>[];
  for (var index = 0; index < requested.length; index++) {
    final slot = requested[index];
    if (slot < 1 || (index > 0 && slot <= requested[index - 1])) {
      throw const FormatException();
    }
    final id = bySlot[slot];
    final material = id == null ? null : byId[id];
    if (id == null || material == null) throw const FormatException();
    if (!order.contains(id)) order.add(id);
    bindings.add({'attachment': slot, 'id': id, 'sha256': material.hash});
  }
  if (order.length != materials.length) throw const FormatException();
  for (var index = 0; index < materials.length; index++) {
    if (order[index] != materials[index].id) {
      throw const FormatException();
    }
  }
  return <String, Object?>{
    'kind': 'collection',
    'title': _collectionTitle(materials),
    'body': _collectionBody(materials),
    'materials': [for (final material in materials) material.wire],
    _collectionProofKey: <String, Object?>{
      'requestDigest': requestDigest,
      'requested': List<int>.unmodifiable(requested),
      'bindings': List<Map<String, Object?>>.unmodifiable(bindings),
    },
  };
}

Map<String, Object?> _collectionDraftProof(
  RpcValues source,
  List<DesktopNoteMaterial> materials,
) {
  final rawTitle = source['title'];
  final rawBody = source['body'];
  if (rawTitle is! String ||
      rawBody is! String ||
      rawTitle != _collectionTitle(materials) ||
      rawBody != _collectionBody(materials)) {
    throw const FormatException();
  }
  final rawProof = source[_collectionProofKey];
  if (rawProof is! Map<String, Object?> ||
      rawProof.length != _collectionProofFields.length ||
      !_collectionProofFields.every(rawProof.containsKey)) {
    throw const FormatException();
  }
  final requestDigest = rawProof['requestDigest'];
  final rawRequested = rawProof['requested'];
  final rawBindings = rawProof['bindings'];
  if (!_validCollectionRequestDigest(requestDigest) ||
      rawRequested is! List ||
      rawRequested.isEmpty ||
      rawRequested.length > DesktopNoteFile.maxCount ||
      rawBindings is! List ||
      rawBindings.length != rawRequested.length) {
    throw const FormatException();
  }
  final byId = <String, DesktopNoteMaterial>{};
  final hashToId = <String, String>{};
  for (final material in materials) {
    if (!material.saveToLibrary ||
        material.inserted ||
        (material.reused && material.stage != null) ||
        byId.containsKey(material.id) ||
        hashToId.putIfAbsent(material.hash, () => material.id) != material.id) {
      throw const FormatException();
    }
    byId[material.id] = material;
  }
  final requested = <int>[];
  final bindings = <Map<String, Object?>>[];
  final order = <String>[];
  for (var index = 0; index < rawRequested.length; index++) {
    final slot = rawRequested[index];
    if (slot is! int ||
        slot < 1 ||
        (requested.isNotEmpty && slot <= requested.last)) {
      throw const FormatException();
    }
    requested.add(slot);
    final rawBinding = rawBindings[index];
    if (rawBinding is! Map<String, Object?> ||
        rawBinding.length != _collectionBindingFields.length ||
        !_collectionBindingFields.every(rawBinding.containsKey)) {
      throw const FormatException();
    }
    final attachment = rawBinding['attachment'];
    final id = rawBinding['id'];
    final sha256 = rawBinding['sha256'];
    if (attachment is! int ||
        attachment != slot ||
        id is! String ||
        !_collectionMaterialId.hasMatch(id) ||
        sha256 is! String ||
        !_collectionDigest.hasMatch(sha256)) {
      throw const FormatException();
    }
    final material = byId[id];
    if (material == null || material.hash != sha256) {
      throw const FormatException();
    }
    if (!order.contains(id)) order.add(id);
    bindings.add({'attachment': attachment, 'id': id, 'sha256': sha256});
  }
  if (order.length != materials.length) throw const FormatException();
  for (var index = 0; index < materials.length; index++) {
    if (order[index] != materials[index].id) {
      throw const FormatException();
    }
  }
  return <String, Object?>{
    'requestDigest': requestDigest,
    'requested': List<int>.unmodifiable(requested),
    'bindings': List<Map<String, Object?>>.unmodifiable(bindings),
  };
}

String _collectionTitle(List<DesktopNoteMaterial> materials) {
  final reused = materials.where((material) => material.reused).length;
  final action = reused == 0
      ? '存入资料库'
      : reused == materials.length
      ? '沿用资料库已有资料'
      : '存入或沿用资料库';
  final raw = materials.length == 1
      ? '$action：${materials.first.name}'
      : '$action：${materials.first.name} 等 ${materials.length} 份';
  if (raw.length <= 256) return raw;
  final clipped = StringBuffer();
  for (final rune in raw.runes) {
    final value = String.fromCharCode(rune);
    if (clipped.length + value.length + 1 > 256) break;
    clipped.write(value);
  }
  clipped.write('…');
  return clipped.toString();
}

String _collectionBody(List<DesktopNoteMaterial> materials) => [
  for (final material in materials)
    '${material.reused ? '沿用资料库已有资料' : '存入资料库'}：${material.name}',
].join('\n');
