part of 'work_delivery_bridge.dart';

final class _Hints {
  const _Hints({
    this.workId,
    this.workRev,
    this.partId,
    this.materialId,
    this.version,
    this.libraryId,
    this.attachmentIndex,
    this.invalid = false,
  });
  final String? workId;
  final int? workRev;
  final String? partId;
  final String? materialId;
  final int? version;
  final String? libraryId;
  final int? attachmentIndex;
  final bool invalid;
}

List<Map<String, Object?>?>? _matchRawProof(
  List<ProofItem> proof,
  Object? rawProof,
) {
  if (rawProof is! List) return null;
  final candidates = <(ProofKind, String), List<Map<String, Object?>>>{};
  for (final entry in rawProof) {
    if (entry is! Map) continue;
    final raw = <String, Object?>{
      for (final item in entry.entries) '${item.key}': item.value,
    };
    final kind = ProofKind.tryParse(raw['kind']);
    final label = raw['label'];
    final value = raw['value'];
    if (kind == null ||
        label is! String ||
        value is! String ||
        label.trim().isEmpty ||
        value.trim().isEmpty) {
      continue;
    }
    final rawPath = raw['pathOrUrl'] ?? raw['path_or_url'];
    if (rawPath != null && (rawPath is! String || rawPath.trim().isEmpty)) {
      continue;
    }
    candidates
        .putIfAbsent((kind, value.trim()), () => <Map<String, Object?>>[])
        .add(raw);
  }
  final matched = <Map<String, Object?>?>[];
  for (final item in proof) {
    final pool = candidates[(item.kind, item.value.trim())];
    Map<String, Object?>? exact;
    while (pool != null && pool.isNotEmpty) {
      final raw = pool.removeLast();
      if (_rawMatchesProof(raw, item)) {
        exact = raw;
        break;
      }
    }
    matched.add(exact);
  }
  return matched;
}

bool _rawMatchesProof(Map<String, Object?> raw, ProofItem item) {
  final kind = ProofKind.tryParse(raw['kind']);
  final label = raw['label'];
  final value = raw['value'];
  if (kind != item.kind ||
      label is! String ||
      value is! String ||
      label.trim() != item.label.trim() ||
      value.trim() != item.value.trim()) {
    return false;
  }
  final rawPath = raw['pathOrUrl'] ?? raw['path_or_url'];
  String? path;
  if (rawPath != null) {
    if (rawPath is! String) return false;
    final trimmed = rawPath.trim();
    if (trimmed.isEmpty) return false;
    path = trimmed;
  }
  final expectedRaw = item.pathOrUrl?.trim();
  final expected = expectedRaw == null || expectedRaw.isEmpty
      ? null
      : expectedRaw;
  return path == expected;
}

_Hints _readHints(Map<String, Object?> raw) {
  var invalid = false;
  String? readString(List<String> keys) {
    for (final key in keys) {
      if (!raw.containsKey(key)) continue;
      final value = raw[key];
      if (value == null) return null;
      if (value is String && value.trim().isNotEmpty) return value.trim();
      invalid = true;
      return null;
    }
    return null;
  }

  int? readInt(List<String> keys) {
    for (final key in keys) {
      if (!raw.containsKey(key)) continue;
      final value = raw[key];
      if (value == null) return null;
      if (value is int) return value;
      if (value is String) {
        final parsed = int.tryParse(value.trim());
        if (parsed != null) return parsed;
      }
      invalid = true;
      return null;
    }
    return null;
  }

  return _Hints(
    workId: readString(const ['workId', 'work_id']),
    workRev: readInt(const ['workRev', 'work_rev']),
    partId: readString(const ['partId', 'part_id']),
    materialId: readString(const ['materialId', 'material_id']),
    version: readInt(const ['version', 'materialVersion', 'material_version']),
    libraryId: readString(const ['libraryId', 'library_id']),
    attachmentIndex: readInt(const ['attachmentIndex', 'attachment_index']),
    invalid: invalid,
  );
}

final class _RegisteredMaterialCollector implements WorkCollector {
  const _RegisteredMaterialCollector({
    required this.registry,
    required this.work,
    required this.revision,
  });
  final WorkDeliveryRegistry registry;
  final WorkKey work;
  final int revision;

  @override
  Future<ArtifactRef?> request(DueAction action, Part part) =>
      _find(action, part.id);

  @override
  Future<ArtifactRef?> lookup(DueAction action) => _find(action, action.partId);

  Future<ArtifactRef?> _find(DueAction action, String? partId) async {
    if (action.key != work || action.rev != revision || partId == null) {
      return null;
    }
    final candidates = await registry.candidates(
      statuses: const {'pending'},
      work: work,
      limit: null,
    );
    final found = <ArtifactRef>[];
    for (final candidate in candidates) {
      if (candidate.work != work ||
          candidate.observedRev != revision ||
          candidate.partId != partId ||
          candidate.original == null) {
        continue;
      }
      final ref = candidate.original!;
      if (ref.rev == action.rev && !found.any((item) => item.matches(ref))) {
        found.add(ref);
      }
    }
    return found.length == 1 ? found.single : null;
  }
}

final class _MissingOwnerDisplay implements OwnerDisplayPort {
  const _MissingOwnerDisplay();
  @override
  Future<OwnerDisplay?> lookup(OwnerDisplay expected) async => null;
  @override
  Future<OwnerDisplay?> show(OwnerDisplay expected) async => null;
}

bool _validVerifiedSource(VerifiedWorkSource? value) =>
    value != null &&
    value.account.trim().isNotEmpty &&
    value.device.trim().isNotEmpty &&
    value.service.trim().isNotEmpty;

String _baseName(String raw) {
  final normalized = raw.replaceAll('\\', '/');
  final index = normalized.lastIndexOf('/');
  final name = index >= 0 ? normalized.substring(index + 1) : normalized;
  return name.trim().isEmpty ? 'original' : name.trim();
}

bool _terminalOriginalFailure(String code) =>
    code == 'version-conflict' ||
    code == 'revision-conflict' ||
    code == 'content-mismatch';
