import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../core/work/work_types.dart';
import '../data/db/work_links.dart' show SourceKey;
import 'work_evidence.dart';
import 'work_original_rules.dart';

part 'work_delivery_models.dart';
part 'work_delivery_registry_models.dart';

/// App-private durable declarations and candidate hints. It is intentionally
/// not a database table: the existing work schema stores work state, while
/// this boundary carries source identity and immutable rule declarations.
final class WorkDeliveryRegistry {
  WorkDeliveryRegistry._(
    this._requirementsDir,
    this._inputsDir,
    this._candidatesDir,
    this._authorizationsDir,
  );

  static final Map<String, Future<WorkDeliveryRegistry>> _pool = {};
  static final RegExp _safeFile = RegExp(
    r'^(?:wdr|wdi|wmc|wdv)_[0-9a-f]{64}\.json$',
  );

  final String _requirementsDir;
  final String _inputsDir;
  final String _candidatesDir;
  final String _authorizationsDir;
  final Map<String, _DeclaredRequirement> _requirements = {};
  final Map<String, _InputDeclaration> _inputs = {};
  final Map<String, WorkDeliveryAuthorization> _authorizations = {};
  final Set<String> _authorizationConflicts = {};

  static Future<WorkDeliveryRegistry> open({required String filesDir}) {
    final raw = p.normalize(p.absolute(filesDir.trim()));
    return _pool[raw] ??= _open(raw);
  }

  /// Drops only the in-process handle cache so tests and hot recovery reopen
  /// declarations from the durable private files.
  static void resetForTesting() {
    _pool.clear();
  }

  static Future<WorkDeliveryRegistry> _open(String filesDir) async {
    if (filesDir.trim().isEmpty) throw ArgumentError('Missing filesDir');
    final base = Directory(filesDir);
    await base.create(recursive: true);
    final realBase = await base.resolveSymbolicLinks();
    final root = Directory(p.join(realBase, 'work_delivery'));
    await _ensureDirectory(root, realBase);
    final requirements = Directory(p.join(root.path, 'requirements'));
    final inputs = Directory(p.join(root.path, 'inputs'));
    final candidates = Directory(p.join(root.path, 'candidates'));
    final authorizations = Directory(p.join(root.path, 'authorizations'));
    await _ensureDirectory(requirements, root.path);
    await _ensureDirectory(inputs, root.path);
    await _ensureDirectory(candidates, root.path);
    await _ensureDirectory(authorizations, root.path);
    final registry = WorkDeliveryRegistry._(
      requirements.path,
      inputs.path,
      candidates.path,
      authorizations.path,
    );
    await registry._loadRequirements();
    await registry._loadInputs();
    await registry._loadAuthorizations();
    return registry;
  }

  static Future<void> _ensureDirectory(Directory directory, String root) async {
    final type = await FileSystemEntity.type(
      directory.path,
      followLinks: false,
    );
    if (type == FileSystemEntityType.link ||
        type != FileSystemEntityType.notFound &&
            type != FileSystemEntityType.directory) {
      throw StateError('unsafe work delivery directory');
    }
    if (type == FileSystemEntityType.notFound) {
      await directory.create(recursive: false);
    }
    final rootReal = await Directory(root).resolveSymbolicLinks();
    final real = await directory.resolveSymbolicLinks();
    if (real == rootReal || !p.isWithin(rootReal, real)) {
      throw StateError('work delivery outside private root');
    }
  }

  Future<void> _loadRequirements() async {
    for (final file in await _jsonFiles(_requirementsDir)) {
      final decoded = await _readJson(file);
      final item = _DeclaredRequirement.fromJson(decoded);
      if (item == null) continue;
      final key = _fileKey(item.toJson());
      final expected = _requirementFileName(item);
      if (p.basename(file.path) != expected) continue;
      _requirements[key] = item;
    }
  }

  Future<void> _loadInputs() async {
    for (final file in await _jsonFiles(_inputsDir)) {
      final decoded = await _readJson(file);
      final item = _InputDeclaration.fromJson(decoded);
      if (item == null) continue;
      final expected = _inputFileName(item);
      if (p.basename(file.path) != expected) continue;
      _inputs[_inputKey(
            item.scope,
            item.source,
            item.inputScope,
            item.messageId,
          )] =
          item;
    }
  }

  Future<void> _loadAuthorizations() async {
    for (final file in await _jsonFiles(_authorizationsDir)) {
      final decoded = await _readJson(file);
      final item = WorkDeliveryAuthorization.fromJson(decoded);
      if (item == null) continue;
      final name = p.basename(file.path);
      if (name != _authorizationFileName(item) &&
          name != _legacyAuthorizationFileName(item.candidateId)) {
        continue;
      }
      final key = _authorizationKey(item.candidateId, item.rev);
      final existing = _authorizations[key];
      if (existing != null && !_sameAuthorization(existing, item)) {
        _authorizations.remove(key);
        _authorizationConflicts.add(key);
        continue;
      }
      if (!_authorizationConflicts.contains(key)) {
        _authorizations[key] = item;
      }
    }
  }

  Future<List<File>> _jsonFiles(String directory) async {
    final result = <File>[];
    await for (final entity in Directory(directory).list(followLinks: false)) {
      if (entity is File && _safeFile.hasMatch(p.basename(entity.path))) {
        result.add(entity);
      }
    }
    result.sort((a, b) => a.path.compareTo(b.path));
    return result;
  }

  Future<Object?> _readJson(File file) async {
    try {
      final type = await FileSystemEntity.type(file.path, followLinks: false);
      if (type != FileSystemEntityType.file) return null;
      return jsonDecode(await file.readAsString());
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
  }

  Future<void> _writeOnce(String path, Map<String, Object?> data) async {
    final file = File(path);
    final existing = await _readJson(file);
    if (existing != null) {
      if (_stable(existing) != _stable(data)) {
        throw StateError('work delivery conflict');
      }
      return;
    }
    final temp = File('$path.tmp.${DateTime.now().microsecondsSinceEpoch}');
    try {
      await temp.writeAsString(jsonEncode(data), flush: true);
      try {
        await temp.rename(path);
      } on FileSystemException {
        final raced = await _readJson(file);
        if (raced == null) rethrow;
        if (_stable(raced) != _stable(data)) {
          throw StateError('work delivery conflict');
        }
      }
    } finally {
      if (await temp.exists()) {
        try {
          await temp.delete();
        } on FileSystemException {
          // A racing writer may already have renamed it.
        }
      }
    }
  }

  Future<void> _replace(String path, Map<String, Object?> data) async {
    final temp = File('$path.tmp.${DateTime.now().microsecondsSinceEpoch}');
    try {
      await temp.writeAsString(jsonEncode(data), flush: true);
      final target = File(path);
      try {
        await temp.rename(path);
      } on FileSystemException {
        if (await target.exists()) await target.delete();
        await temp.rename(path);
      }
    } finally {
      if (await temp.exists()) {
        try {
          await temp.delete();
        } on FileSystemException {
          // Ignore cleanup races.
        }
      }
    }
  }

  static bool _isSource(SourceKey source) =>
      source.provider.trim().isNotEmpty &&
      source.account.trim().isNotEmpty &&
      source.device.trim().isNotEmpty &&
      source.service.trim().isNotEmpty;

  static String _inputKey(
    WorkScope scope,
    SourceKey source,
    String inputScope,
    String messageId,
  ) => sha256
      .convert(
        utf8.encode(
          jsonEncode([
            scope.account,
            scope.persona,
            source.provider,
            source.account,
            source.device,
            source.service,
            inputScope,
            messageId,
          ]),
        ),
      )
      .toString();

  static String _inputFileName(_InputDeclaration item) =>
      'wdi_${_inputKey(item.scope, item.source, item.inputScope, item.messageId)}.json';

  static String _requirementFileName(_DeclaredRequirement item) {
    final digest = sha256
        .convert(
          utf8.encode(
            jsonEncode([
              item.work.scope.account,
              item.work.scope.persona,
              item.work.workId,
              item.rev,
              item.sourceRef,
              item.authorityDigest,
            ]),
          ),
        )
        .toString();
    return 'wdr_$digest.json';
  }

  static String _fileKey(Object value) => _stable(value);

  static String _stable(Object? value) {
    if (value is Map) {
      final keys = value.keys.map((k) => k.toString()).toList()..sort();
      return '{${keys.map((k) => '${jsonEncode(k)}:${_stable(value[k])}').join(',')}}';
    }
    if (value is List) return '[${value.map(_stable).join(',')}]';
    return jsonEncode(value);
  }

  Future<void> declareInput({
    required WorkScope scope,
    required SourceKey source,
    required String inputScope,
    required String messageId,
    required String messageDigest,
    required TrustedWorkRequirements requirements,
    required DateTime recordedAt,
  }) async {
    if (!requirements.isValid ||
        !_isSource(source) ||
        scope.account.trim().isEmpty ||
        scope.persona.trim().isEmpty ||
        inputScope.trim().isEmpty ||
        messageId.trim().isEmpty ||
        messageDigest.trim().isEmpty) {
      throw ArgumentError('invalid trusted requirements');
    }
    final item = _InputDeclaration(
      scope: scope,
      source: source,
      inputScope: inputScope,
      messageId: messageId,
      messageDigest: messageDigest,
      requirements: requirements,
      recordedAt: recordedAt.toUtc().toIso8601String(),
    );
    final existing = _inputs[_inputKey(scope, source, inputScope, messageId)];
    if (existing != null) {
      if (existing.scope != scope ||
          existing.source != source ||
          existing.inputScope != inputScope ||
          existing.messageId != messageId ||
          existing.messageDigest != messageDigest ||
          _stable(existing.requirements.toJson()) !=
              _stable(requirements.toJson())) {
        throw StateError('work delivery conflict');
      }
      return;
    }
    final file = p.join(_inputsDir, _inputFileName(item));
    await _writeOnce(file, item.toJson());
    _inputs[_inputKey(scope, source, inputScope, messageId)] = item;
  }

  TrustedWorkRequirements? inputRequirements({
    required WorkScope scope,
    required SourceKey source,
    required String inputScope,
    required String messageId,
    required String messageDigest,
  }) {
    final item = _inputs[_inputKey(scope, source, inputScope, messageId)];
    if (item == null || item.messageDigest != messageDigest) return null;
    return item.requirements;
  }

  Future<void> bindRequirements({
    required WorkKey work,
    required int rev,
    required String sourceRef,
    required String authorityDigest,
    required String messageDigest,
    required TrustedWorkRequirements requirements,
    required DateTime recordedAt,
  }) async {
    if (!requirements.isValid ||
        rev < 1 ||
        work.workId.trim().isEmpty ||
        sourceRef.trim().isEmpty ||
        authorityDigest.trim().isEmpty ||
        messageDigest.trim().isEmpty) {
      throw ArgumentError('invalid work requirements');
    }
    final item = _DeclaredRequirement(
      work: work,
      rev: rev,
      sourceRef: sourceRef,
      authorityDigest: authorityDigest,
      messageDigest: messageDigest,
      requirements: requirements,
      recordedAt: recordedAt.toUtc().toIso8601String(),
    );
    final file = p.join(_requirementsDir, _requirementFileName(item));
    final existing = _DeclaredRequirement.fromJson(await _readJson(File(file)));
    if (existing != null) {
      if (existing.work != work ||
          existing.rev != rev ||
          existing.sourceRef != sourceRef ||
          existing.authorityDigest != authorityDigest ||
          existing.messageDigest != messageDigest ||
          _stable(existing.requirements.toJson()) !=
              _stable(requirements.toJson())) {
        throw StateError('work delivery conflict');
      }
      _requirements[_stable(existing.toJson())] = existing;
      return;
    }
    await _writeOnce(file, item.toJson());
    _requirements[_stable(item.toJson())] = item;
  }

  TrustedWorkRequirements? requirementsFor({
    required WorkKey work,
    required int rev,
    required String sourceRef,
  }) {
    final matches = _requirements.values
        .where(
          (item) =>
              item.work == work &&
              item.rev == rev &&
              item.sourceRef == sourceRef,
        )
        .toList();
    if (matches.isEmpty) return null;
    final declarations = <String, TrustedWorkRequirements>{};
    for (final item in matches) {
      declarations[_stable(item.requirements.toJson())] = item.requirements;
    }
    return declarations.length == 1 ? declarations.values.single : null;
  }

  WorkRequirementPart? requirementFor({
    required WorkKey work,
    required int rev,
    required String sourceRef,
    required String partId,
  }) {
    final requirements = requirementsFor(
      work: work,
      rev: rev,
      sourceRef: sourceRef,
    );
    if (requirements == null) return null;
    final matches = requirements.parts.where((item) => item.id == partId);
    return matches.length == 1 ? matches.single : null;
  }

  Future<void> authorizeDelivery({
    required String candidateId,
    required WorkKey work,
    required int rev,
    required String partId,
    required String materialId,
    required int version,
    String? versionRef,
    DateTime? recordedAt,
  }) async {
    final id = candidateId.trim();
    final part = partId.trim();
    final material = materialId.trim();
    final ref = versionRef?.trim();
    if (!RegExp(r'^wmc_[0-9a-f]{64}$').hasMatch(id) ||
        work.scope.account.trim().isEmpty ||
        work.scope.persona.trim().isEmpty ||
        work.workId.trim().isEmpty ||
        rev < 1 ||
        part.isEmpty ||
        material.isEmpty ||
        version < 1 ||
        (versionRef != null && (ref == null || ref.isEmpty))) {
      throw ArgumentError('invalid trusted delivery authorization');
    }
    final item = WorkDeliveryAuthorization(
      candidateId: id,
      work: work,
      rev: rev,
      partId: part,
      materialId: material,
      version: version,
      versionRef: ref,
      recordedAt: (recordedAt ?? DateTime.now()).toUtc().toIso8601String(),
    );
    final key = _authorizationKey(id, rev);
    if (_authorizationConflicts.contains(key)) {
      throw ArgumentError('conflicting trusted delivery authorization');
    }
    final existing = _authorizations[key];
    if (existing != null) {
      if (!_sameAuthorization(existing, item)) {
        throw ArgumentError('conflicting trusted delivery authorization');
      }
      await _reopenStaleCandidate(item);
      return;
    }
    final file = p.join(_authorizationsDir, _authorizationFileName(item));
    await _writeOnce(file, item.toJson());
    _authorizations[key] = item;
    await _reopenStaleCandidate(item);
  }

  Future<void> _reopenStaleCandidate(
    WorkDeliveryAuthorization authorization,
  ) async {
    final candidate = await this.candidate(authorization.candidateId);
    if (candidate == null ||
        candidate.work != authorization.work ||
        candidate.status != 'stale' ||
        candidate.reason != 'work-revision') {
      return;
    }
    final file = p.join(_candidatesDir, '${candidate.id}.json');
    await _replace(
      file,
      candidate
          .withUpdate(status: 'pending', reason: 'delivery-round-reauthorized')
          .toJson(),
    );
  }

  WorkDeliveryAuthorization? deliveryAuthorization(String candidateId) {
    WorkDeliveryAuthorization? latest;
    for (final entry in _authorizations.entries) {
      final item = entry.value;
      if (item.candidateId != candidateId ||
          _authorizationConflicts.contains(entry.key)) {
        continue;
      }
      if (latest == null || item.rev > latest.rev) latest = item;
    }
    return latest;
  }

  static String _authorizationKey(String candidateId, int rev) =>
      '$candidateId:$rev';

  static bool _sameAuthorization(
    WorkDeliveryAuthorization left,
    WorkDeliveryAuthorization right,
  ) =>
      left.candidateId == right.candidateId &&
      left.work == right.work &&
      left.rev == right.rev &&
      left.partId == right.partId &&
      left.materialId == right.materialId &&
      left.version == right.version &&
      left.versionRef == right.versionRef;

  static String _authorizationFileName(WorkDeliveryAuthorization item) {
    final digest = sha256.convert(
      utf8.encode(jsonEncode([item.candidateId, item.rev])),
    );
    return 'wdv_$digest.json';
  }

  static String _legacyAuthorizationFileName(String candidateId) =>
      'wdv_${sha256.convert(utf8.encode(jsonEncode([candidateId]))).toString()}.json';

  WorkOriginalRule? ruleFor(ArtifactRef ref) {
    final matches = _requirements.values
        .where((item) => item.work == ref.work && item.rev == ref.rev)
        .toList();
    if (matches.isEmpty) return null;
    final unique = <String, WorkRuleSpec?>{};
    for (final item in matches) {
      partFor:
      for (final part in item.requirements.parts) {
        if (part.id == ref.part) {
          unique[_stable(part.rule?.toJson())] = part.rule;
          break partFor;
        }
      }
    }
    if (unique.length != 1) return null;
    return unique.values.single?.toRule();
  }

  bool allowsLibrary(WorkKey work, String libraryId) {
    final id = libraryId.trim();
    if (id.isEmpty) return false;
    return _requirements.values.any(
      (item) =>
          item.work == work &&
          item.requirements.parts.any(
            (part) => part.allowedLibraryIds.contains(id),
          ),
    );
  }

  Future<WorkMaterialCandidate> observe(WorkMaterialCandidate candidate) async {
    if (candidate.id.trim().isEmpty) {
      throw ArgumentError('missing candidate id');
    }
    final file = p.join(_candidatesDir, '${candidate.id}.json');
    await _writeOnce(file, candidate.toJson());
    return (await _readCandidate(File(file))) ?? candidate;
  }

  Future<List<WorkMaterialCandidate>> candidates({
    Iterable<String>? statuses,
    int? limit = 32,
    WorkKey? work,
  }) async {
    if (limit != null && limit <= 0) {
      return const <WorkMaterialCandidate>[];
    }
    final allowed = statuses?.toSet();
    final result = <WorkMaterialCandidate>[];
    for (final file in await _jsonFiles(_candidatesDir)) {
      final item = await _readCandidate(file);
      if (item == null) continue;
      if (allowed != null && !allowed.contains(item.status)) continue;
      if (work != null && item.work != work) continue;
      result.add(item);
      if (limit != null && result.length >= limit) break;
    }
    return result;
  }

  Future<WorkMaterialCandidate?> candidate(String id) async {
    if (!RegExp(r'^wmc_[0-9a-f]{64}$').hasMatch(id)) return null;
    return _readCandidate(File(p.join(_candidatesDir, '$id.json')));
  }

  Future<WorkMaterialCandidate?> _readCandidate(File file) async {
    if (!_safeFile.hasMatch(p.basename(file.path))) return null;
    final decoded = await _readJson(file);
    final item = WorkMaterialCandidate.fromJson(decoded);
    if (item == null || '${item.id}.json' != p.basename(file.path)) return null;
    return item;
  }

  Future<WorkMaterialCandidate> update(WorkMaterialCandidate candidate) async {
    final file = p.join(_candidatesDir, '${candidate.id}.json');
    await _replace(file, candidate.toJson());
    return candidate;
  }

  static Map<String, Object?> _workToJson(WorkKey work) => {
    'account': work.scope.account,
    'persona': work.scope.persona,
    'workId': work.workId,
  };

  static WorkKey? _workFromJson(Object? raw) {
    if (raw is! Map) return null;
    final map = _stringMap(raw);
    final account = _optionalString(map['account']);
    final persona = _optionalString(map['persona']);
    final workId = _optionalString(map['workId']);
    if (account == null || persona == null || workId == null) return null;
    return (scope: (account: account, persona: persona), workId: workId);
  }

  static Map<String, Object?> _scopeToJson(WorkScope scope) => {
    'account': scope.account,
    'persona': scope.persona,
  };

  static WorkScope? _scopeFromJson(Object? raw) {
    if (raw is! Map) return null;
    final map = _stringMap(raw);
    final account = _optionalString(map['account']);
    final persona = _optionalString(map['persona']);
    if (account == null || persona == null) return null;
    return (account: account, persona: persona);
  }

  static Map<String, Object?> _sourceToJson(SourceKey source) => {
    'provider': source.provider,
    'account': source.account,
    'device': source.device,
    'service': source.service,
  };

  static SourceKey? _sourceFromJson(Object? raw) {
    if (raw is! Map) return null;
    final map = _stringMap(raw);
    final provider = _optionalString(map['provider']);
    final account = _optionalString(map['account']);
    final device = _optionalString(map['device']);
    final service = _optionalString(map['service']);
    if (provider == null ||
        account == null ||
        device == null ||
        service == null) {
      return null;
    }
    return (
      provider: provider,
      account: account,
      device: device,
      service: service,
    );
  }

  static String? _optionalString(Object? value) =>
      value is String && value.trim().isNotEmpty ? value.trim() : null;

  static List<String>? _stringList(Object? raw) {
    if (raw is! List) return null;
    final out = <String>[];
    for (final item in raw) {
      if (item is! String) return null;
      out.add(item.trim());
    }
    return out;
  }

  static Map<String, Object?> _stringMap(Map raw) => {
    for (final entry in raw.entries) '${entry.key}': entry.value,
  };
}

String workRequirementDigest(TrustedWorkRequirements requirements) =>
    sha256.convert(utf8.encode(jsonEncode(requirements.toJson()))).toString();

String workCandidateId({
  required WorkKey work,
  required String assignmentId,
  required String sessionId,
  required String eventRef,
  required int itemIndex,
}) =>
    'wmc_${sha256.convert(utf8.encode(jsonEncode([work.scope.account, work.scope.persona, work.workId, assignmentId, sessionId, eventRef, itemIndex]))).toString()}';
