import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../core/work/work_account_scope.dart';
import '../core/work/work_types.dart';
import '../data/db/databases.dart';
import '../data/db/work_links.dart' show SourceKey;
import '../router/input_ref.dart';
import 'work_delivery_material_reader.dart';
import 'work_delivery_registry.dart';
import 'work_original_store.dart';
import 'work_query.dart' show WorkLabels;
import 'work_runtime.dart';

final class OpenedWorkRuntime {
  const OpenedWorkRuntime({
    required this.runtime,
    required this.originals,
    required this.scope,
    required this.source,
    required this.owner,
    required this.producer,
    required this.verifier,
  });

  final WorkRuntime runtime;
  final WorkOriginalStore originals;
  final WorkScope scope;
  final SourceKey source;
  final String owner;
  final String producer;
  final String verifier;
}

final class WorkLibraryMaterial {
  const WorkLibraryMaterial({
    required this.id,
    required this.fileName,
    required this.version,
    required this.versionRef,
    required this.deleted,
  });

  final String id;
  final String fileName;
  final int version;
  final String versionRef;
  final bool deleted;
}

/// Production construction inputs for the original store and work graph.
///
/// The support never guesses requirements from prose. A trusted adapter first
/// records an explicit structured declaration for an exact captured [InputRef]
/// or for one current work revision. Without such a declaration, original
/// checks remain pending.
final class WorkDeliverySupport {
  WorkDeliverySupport({
    required String filesDir,
    required this.recordsDatabase,
    this.remoteFiles,
  }) : filesDir = filesDir.trim();

  final String filesDir;
  final RecordsDatabase Function() recordsDatabase;
  final WorkRemoteFileReader? remoteFiles;

  WorkDeliverySupport withRemoteFiles(WorkRemoteFileReader? reader) =>
      WorkDeliverySupport(
        filesDir: filesDir,
        recordsDatabase: recordsDatabase,
        remoteFiles: reader,
      );
  Future<WorkDeliveryRegistry>? _registry;

  Future<WorkDeliveryRegistry> get registry =>
      _registry ??= WorkDeliveryRegistry.open(filesDir: filesDir);

  Future<WorkLibraryMaterial?> libraryMaterial(String libraryId) async {
    final id = libraryId.trim();
    if (id.isEmpty) return null;
    final row = await (recordsDatabase().select(
      recordsDatabase().fileLibraryEntriesV2,
    )..where((table) => table.id.equals(id))).getSingleOrNull();
    if (row == null) return null;
    final name = row.originalFileName.trim().isNotEmpty
        ? row.originalFileName.trim()
        : row.title.trim();
    return WorkLibraryMaterial(
      id: row.id,
      fileName: name.isEmpty ? 'original' : name,
      version: row.version,
      versionRef: row.contentSha256.trim(),
      deleted: row.deletedAt != null,
    );
  }

  String producerFor(SourceKey source) =>
      'worker-original:${source.provider}:${source.device}:${source.service}';

  String verifierFor(SourceKey source) =>
      'work-verifier:${source.provider}:${source.device}:${source.service}';

  static String inputDigest(InputRef inputRef) =>
      sha256.convert(utf8.encode(jsonEncode(inputRef.toJson()))).toString();

  /// Trusted user/application adapter entry. The declaration is tied to the
  /// exact immutable input identity and the authenticated source.
  Future<void> declareInputRequirements({
    required WorkScope scope,
    required SourceKey source,
    required InputRef inputRef,
    required TrustedWorkRequirements requirements,
    DateTime Function()? clock,
  }) async {
    if (inputRef.persona != scope.persona ||
        inputRef.scope.trim().isEmpty ||
        inputRef.messageId.trim().isEmpty) {
      throw ArgumentError('input identity does not match work scope');
    }
    final store = await registry;
    await store.declareInput(
      scope: scope,
      source: source,
      inputScope: inputRef.scope,
      messageId: inputRef.messageId,
      messageDigest: inputDigest(inputRef),
      requirements: requirements,
      recordedAt: (clock ?? DateTime.now)(),
    );
  }

  Future<TrustedWorkRequirements?> requirementsForInput({
    required WorkScope scope,
    required SourceKey source,
    required InputRef inputRef,
    required String messageDigest,
  }) async {
    if (inputDigest(inputRef) != messageDigest) return null;
    final store = await registry;
    return store.inputRequirements(
      scope: scope,
      source: source,
      inputScope: inputRef.scope,
      messageId: inputRef.messageId,
      messageDigest: messageDigest,
    );
  }

  Future<void> bindDeclaredRequirements({
    required WorkKey work,
    required int rev,
    required String sourceRef,
    required String authorityDigest,
    required String messageDigest,
    required TrustedWorkRequirements requirements,
    DateTime Function()? clock,
  }) async {
    final store = await registry;
    await store.bindRequirements(
      work: work,
      rev: rev,
      sourceRef: sourceRef,
      authorityDigest: authorityDigest,
      messageDigest: messageDigest,
      requirements: requirements,
      recordedAt: (clock ?? DateTime.now)(),
    );
  }

  /// A later trusted requirement revision is registered before the matching
  /// SetRequirements command. A revision without a declaration stays pending.
  Future<void> declareRevisionRequirements({
    required WorkKey work,
    required int rev,
    required String sourceRef,
    required String authorityDigest,
    required String messageDigest,
    required TrustedWorkRequirements requirements,
    DateTime Function()? clock,
  }) => bindDeclaredRequirements(
    work: work,
    rev: rev,
    sourceRef: sourceRef,
    authorityDigest: authorityDigest,
    messageDigest: messageDigest,
    requirements: requirements,
    clock: clock,
  );

  Future<OpenedWorkRuntime> openRuntime({
    ProvenAccountLink? provenLink,
    required PartnerDatabase database,
    required WorkScope scope,
    required SourceKey source,
    required String owner,
    required String localDevice,
    required DateTime Function() clock,
    required bool Function() current,
    required bool Function(WorkKey) allowsWork,
    required bool Function(String, WorkKey) boundAssignment,
    required WorkLabels? Function(WorkKey) labels,
  }) async {
    final records = recordsDatabase();
    final rules = await registry;
    final producer = producerFor(source);
    final verifier = verifierFor(source);
    final access = _DeliveryOriginalAccess(
      registry: rules,
      currentCheck: current,
      allowsWork: allowsWork,
    );
    final originals = await WorkOriginalStore.open(
      recordsDatabase: records,
      filesDir: filesDir,
      scope: scope,
      source: source,
      owner: owner,
      producer: producer,
      access: access,
      clock: clock,
      ruleFor: rules.ruleFor,
    );
    final runtime = WorkRuntime.authority(
      database,
      scope,
      current,
      labels,
      localDevice: localDevice,
      clock: clock,
      provenLink: provenLink,
      authority: WorkAuthority.withOriginals(
        owner: owner,
        producer: producer,
        verifier: verifier,
        source: source,
        boundAssignment: boundAssignment,
        originals: originals,
        taskAllowed: (_, _, _) => false,
      ),
    );
    return OpenedWorkRuntime(
      runtime: runtime,
      originals: originals,
      scope: scope,
      source: source,
      owner: owner,
      producer: producer,
      verifier: verifier,
    );
  }
}

final class _DeliveryOriginalAccess implements WorkOriginalAccess {
  const _DeliveryOriginalAccess({
    required this.registry,
    required this.currentCheck,
    required this.allowsWork,
  });

  final WorkDeliveryRegistry registry;
  final bool Function() currentCheck;
  final bool Function(WorkKey) allowsWork;

  @override
  bool get current => currentCheck();

  @override
  bool allows(WorkKey work) => currentCheck() && allowsWork(work);

  @override
  bool allowsLibrary(WorkKey work, String libraryId) =>
      allows(work) && registry.allowsLibrary(work, libraryId);
}
