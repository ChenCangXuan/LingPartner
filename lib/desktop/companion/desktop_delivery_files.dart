part of 'desktop_delivery.dart';

typedef _Result = ({String name, File file});
const _copies = '.desktop-delivery';
final _windows = Platform.isWindows ? WindowsStorageHost() : null;

bool _safeName(String name) =>
    name.isNotEmpty &&
    name.length <= 255 &&
    name == name.trim() &&
    !name.endsWith('.') &&
    !name.contains(RegExp(r'[\\/:*?"<>|\x00-\x1f]')) &&
    !RegExp(
      r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)',
      caseSensitive: false,
    ).hasMatch(name);

Future<void> _regular(FileSystemEntity item) async {
  final type = await FileSystemEntity.type(item.path, followLinks: false);
  final expected = item is File
      ? FileSystemEntityType.file
      : FileSystemEntityType.directory;
  if (type != expected ||
      (_windows?.redirected(item.path) ?? false) ||
      !p.equals(await item.resolveSymbolicLinks(), item.absolute.path)) {
    throw StateError('delivery-unsafe-path');
  }
  // Includes the desktop single-link and private ACL checks.
  _windows?.checkChild(item);
}

Future<Directory> _directory(Directory parent, String name) async {
  final child = Directory(p.join(parent.path, name));
  if (await FileSystemEntity.type(child.path, followLinks: false) ==
      FileSystemEntityType.notFound) {
    await child.create();
  }
  await _regular(child);
  return child;
}

Future<void> _checkStorage(Directory root) async {
  await _regular(root);
  final library = await _directory(root, 'file_library');
  await _directory(library, 'work_originals');
  final registry = await _directory(root, 'work_delivery');
  // WorkDeliveryRegistry caches open handles. Recheck its directories also
  // when reusing a handle after a storage change.
  for (final name in [
    'requirements',
    'inputs',
    'candidates',
    'authorizations',
  ]) {
    await _directory(registry, name);
  }
}

Future<File> _input(Directory root, File source) async {
  final exports = Directory(p.join(root.path, 'exports'));
  final path = source.absolute.path;
  if (!p.isWithin(exports.path, path) || p.split(path).contains('..')) {
    throw StateError('delivery-outside-exports');
  }
  final segments = p.split(p.relative(path, from: exports.path));
  if (segments.isEmpty ||
      segments.first.toLowerCase() == _copies ||
      !segments.every(_safeName)) {
    throw StateError('delivery-unsafe-path');
  }
  var directory = exports;
  await _regular(directory);
  for (final segment in segments.take(segments.length - 1)) {
    directory = Directory(p.join(directory.path, segment));
    await _regular(directory);
  }
  final file = File(p.join(directory.path, segments.last));
  await _regular(file);
  return file;
}

/// The one existing requirement receives one immutable manifest. Its members
/// are real originals with individual identities, never paths into exports.
Future<({ArtifactRef ref, DigestRuleSpec rule})> _archive(
  Directory root,
  WorkOriginalStore store,
  WorkState state,
  String id,
  int base,
  List<File> inputs,
  String summary,
) async {
  final sources = <File>[];
  final names = <String>{};
  for (final input in inputs) {
    final file = await _input(root, input);
    final name = p.basename(file.path);
    if (!names.add(name.toLowerCase())) {
      throw StateError('delivery-duplicate-name');
    }
    if (await file.length() == 0) throw StateError('delivery-empty-file');
    sources.add(file);
  }
  final entries = <Map<String, Object>>[];
  for (final (index, file) in sources.indexed) {
    final name = p.basename(file.path);
    await _regular(file);
    final bytes = await file.readAsBytes();
    if (bytes.isEmpty) throw StateError('delivery-empty-file');
    final digest = _hash(bytes);
    final member = await store.registerBytes(
      work: state.key,
      rev: state.current.rev,
      partId: _part,
      materialId: '$id/$index',
      version: base,
      bytes: bytes,
      fileName: name,
    );
    await _regular(file);
    if (await file.length() != bytes.length ||
        (await sha256.bind(file.openRead()).first).toString() != digest) {
      throw StateError('delivery-source-changed');
    }
    entries.add({
      'name': name,
      'original': member.originalRef,
      'bytes': bytes.length,
      'sha256': digest,
    });
  }
  final manifest = utf8.encode(
    jsonEncode({
      'schema': 1,
      'revision': state.current.rev,
      'version': base,
      'attempt': id,
      // The summary is neither a verdict nor a report to persist.
      'summaryDigest': _digest(summary),
      'files': entries,
    }),
  );
  final ref = await store.registerBytes(
    work: state.key,
    rev: state.current.rev,
    partId: _part,
    materialId: id,
    version: base,
    bytes: manifest,
    fileName: 'delivery.json',
  );
  return (
    ref: ref,
    rule: DigestRuleSpec(_hash(manifest), byteLength: manifest.length),
  );
}

Future<List<_Result>> _checkedFiles(
  Directory root,
  WorkState state,
  OpenedWorkRuntime opened,
  ArtifactRef ref,
  WorkDeliveryRegistry registry,
) async {
  final check = state.current.checks[_part];
  final declaration = registry.requirementsFor(
    work: ref.work,
    rev: ref.rev,
    sourceRef: state.current.sourceRef,
  );
  final part = declaration?.parts.singleOrNull;
  final rule = part?.rule;
  if (!state.current.verified(_part) ||
      check == null ||
      check.checkedBy != opened.verifier ||
      declaration == null ||
      declaration.origin != WorkRequirementOrigin.controlledApplication ||
      declaration.originRef != ref.material ||
      part == null ||
      part.id != _part ||
      part.materialId != ref.material ||
      part.version != ref.version ||
      part.versionRef != ref.originalRef ||
      rule is! DigestRuleSpec) {
    throw StateError('delivery-not-verified');
  }
  return _readFiles(
    root,
    opened.originals,
    ref,
    rule,
    proof: check.evidenceRef,
  );
}

Future<List<_Result>> _readFiles(
  Directory root,
  WorkOriginalStore store,
  ArtifactRef ref,
  DigestRuleSpec rule, {
  String? proof,
}) async {
  final original = await store.readOriginal(ref);
  if (original == null ||
      original.inheritanceRef != null ||
      original.contentSha256 != rule.sha256 ||
      original.byteLength != rule.byteLength) {
    throw StateError('delivery-manifest-mismatch');
  }
  if (proof != null) {
    final verdict = await store.inspect(original);
    if (verdict == null ||
        !verdict.passed ||
        verdict.subject != original.bindingKey ||
        verdict.proofRef != proof) {
      throw StateError('delivery-proof-mismatch');
    }
  }
  final manifest = jsonDecode(utf8.decode(original.bytes!));
  if (manifest is! Map<String, dynamic> ||
      manifest['schema'] != 1 ||
      manifest['revision'] != ref.rev ||
      manifest['version'] != ref.version ||
      manifest['attempt'] != ref.material) {
    throw StateError('delivery-invalid-manifest');
  }
  final entries = manifest['files'];
  if (entries is! List || entries.isEmpty) {
    throw StateError('delivery-missing-files');
  }
  final results = <_Result>[];
  final names = <String>{};
  for (final (index, entry) in entries.indexed) {
    if (entry is! Map<String, dynamic>) {
      throw StateError('delivery-invalid-entry');
    }
    final name = entry['name'];
    final originalRef = entry['original'];
    if (name is! String ||
        !_safeName(name) ||
        !names.add(name.toLowerCase()) ||
        originalRef is! String) {
      throw StateError('delivery-invalid-entry');
    }
    final member = await store.readOriginal(
      ArtifactRef(
        work: ref.work,
        rev: ref.rev,
        part: ref.part,
        material: '${ref.material}/$index',
        version: ref.version,
        originalRef: originalRef,
      ),
    );
    if (member == null ||
        member.inheritanceRef != null ||
        member.fileName != name ||
        member.contentSha256 != entry['sha256'] ||
        member.byteLength != entry['bytes']) {
      throw StateError('delivery-file-mismatch');
    }
    if (proof != null) {
      final file = await _openable(root, member, name);
      results.add((name: name, file: file));
    }
  }
  return List.unmodifiable(results);
}

// Give the user an editable copy with its real name and extension. Rebuild
// missing copies from verified bytes without exposing or editing the originals.
Future<File> _openable(
  Directory root,
  VerifiedArtifact member,
  String name,
) async {
  final exports = await _directory(root, 'exports');
  final copies = await _directory(exports, _copies);
  final key = _digest(member.bindingKey);
  for (var i = 0; ; i++) {
    final folder = await _directory(copies, i == 0 ? key : '$key-$i');
    final file = File(p.join(folder.path, name));
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      await WorkOriginalFiles(folder.path).publishBytes(name, member.bytes!);
    }
    await _regular(file);
    if (await file.length() == member.byteLength &&
        (await sha256.bind(file.openRead()).first).toString() ==
            member.contentSha256) {
      return file;
    }
    if (type == FileSystemEntityType.notFound) {
      throw StateError('delivery-copy-mismatch');
    }
    // A user edited the previous copy. Leave it intact.
  }
}
