import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:path/path.dart' as p;

import '../../core/work/work_policy.dart' show followUps;
import '../../core/work/work_types.dart';
import '../../data/db/databases.dart';
import '../../data/db/work_store.dart';
import '../../worker/work_delivery_registry.dart';
import '../../worker/work_delivery_support.dart';
import '../../worker/work_evidence.dart';
import '../../worker/work_original_files.dart';
import '../../worker/work_original_store.dart';
import '../../worker/work_query.dart' show WorkLabels;
import '../desktop_work_rpc.dart';
import '../windows_storage_host.dart';

part 'desktop_delivery_files.dart';

const _part = 'work';
const _prefix = 'desktop-exports/';
// A manually adopted original has no model session. Its own committed
// material is the durable receipt, never a temporary path or a folder scan.
const _adoptedPrefix = '${_prefix}picked-';
String _hash(List<int> bytes) => sha256.convert(bytes).toString();
String _digest(Object value) => _hash(utf8.encode(jsonEncode(value)));

/// Only for the desktop writer's built-in executor. The scope, device, attempt
/// and output paths come from the scheduler, never from the model's response.
final class DesktopDelivery {
  DesktopDelivery({
    required PartnerDatabase database,
    required WorkScope scope,
    required String device,
    required Directory root,
    RecordsDatabase? recordsDatabase,
  }) : _database = database,
       _scope = scope,
       _device = device,
       _root = root.absolute,
       _records = recordsDatabase,
       _store = PartnerWorkStore(database, scope, device);

  final PartnerDatabase _database;
  final WorkScope _scope;
  final String _device;
  final Directory _root;
  final RecordsDatabase? _records;
  final PartnerWorkStore _store;

  Future<WorkState?> _read(String workId) async {
    final state = await _store.read((scope: _scope, workId: workId));
    if (state == null ||
        state.ownerId != DesktopWork.ownerId ||
        state.current.parts.length != 1 ||
        !state.current.parts.containsKey(_part) ||
        !const {
          'desktop/create',
          'desktop/update',
          'desktop/reopen',
        }.contains(state.current.sourceRef)) {
      return null;
    }
    return state;
  }

  void _requireActive(WorkState state) {
    final progress = state.progress;
    if (state.stage != WorkStage.open ||
        progress.phase != WorkPhase.active ||
        progress.blocked ||
        progress.questions.isNotEmpty ||
        progress.operations.isNotEmpty ||
        state.pendingTransfer != null) {
      throw StateError('delivery-inactive');
    }
  }

  /// Capture together with the request before running the executor. The
  /// version returned by work.read for that same request works as well.
  Future<int> captureVersion(String workId) async {
    final state = await _read(workId);
    if (state == null) throw StateError('delivery-not-found');
    _requireActive(state);
    if (state.current.materials.isNotEmpty) {
      throw StateError('delivery-already-presented');
    }
    return state.version;
  }

  /// Whether [materialId] is the immutable identity minted for [attemptId].
  bool matchesAttempt(String materialId, String attemptId) =>
      attemptId.trim().isNotEmpty &&
      materialId == '$_prefix${_digest(attemptId)}';

  /// Completes an already presented delivery from its immutable manifest.
  /// This never creates a new material and never asks the model to write again.
  Future<bool> resumePresented({
    required String workId,
    required String attemptId,
  }) async {
    if (attemptId.trim().isEmpty) {
      throw ArgumentError('delivery-missing-input');
    }
    return _resumeMaterial(workId, '$_prefix${_digest(attemptId)}');
  }

  bool isAdopted(String id) =>
      id.startsWith(_adoptedPrefix) &&
      RegExp(r'^[a-f0-9]{64}$').hasMatch(id.substring(_adoptedPrefix.length));

  Future<bool> resumeAdopted(String workId, String materialId) async {
    if (!isAdopted(materialId)) return false;
    return _resumeMaterial(workId, materialId);
  }

  Future<bool> _resumeMaterial(String workId, String id) async {
    final state = await _read(workId);
    if (state == null) throw StateError('delivery-not-found');
    final material = state.current.materials[_part];
    if (material == null || material.id != id) return false;
    if (material.version < 1) throw StateError('delivery-invalid');
    if (state.stage == WorkStage.done) {
      if (!state.current.verified(_part)) {
        throw StateError('delivery-incomplete');
      }
      return true;
    }
    if (state.stage != WorkStage.open) return false;
    _requireActive(state);

    await _withRuntime(state, (opened, support) async {
      if (material.producer != opened.producer) {
        throw StateError('delivery-source');
      }
      final registry = await support.registry;
      final declared = registry.requirementsFor(
        work: state.key,
        rev: state.current.rev,
        sourceRef: state.current.sourceRef,
      );
      if (declared != null &&
          (declared.origin != WorkRequirementOrigin.controlledApplication ||
              declared.originRef != id)) {
        throw StateError('delivery-requirements-conflict');
      }
      final ref = ArtifactRef(
        work: state.key,
        rev: state.current.rev,
        part: _part,
        material: material.id,
        version: material.version,
        originalRef: material.evidenceRef,
      );
      final manifest = await opened.originals.readOriginal(ref);
      final bytes = manifest?.bytes;
      if (manifest == null ||
          manifest.inheritanceRef != null ||
          !manifest.readable ||
          !manifest.hasValidSnapshot ||
          bytes == null ||
          bytes.isEmpty) {
        throw StateError('delivery-manifest-mismatch');
      }
      final rule = DigestRuleSpec(_hash(bytes), byteLength: bytes.length);
      await _readFiles(_root, opened.originals, ref, rule);
      await _complete(state, opened, support, ref, rule, recovery: true);
    });
    return true;
  }

  /// Returns after independent verification and normal close. Never confirms
  /// display. Omitting [expectedVersion] accepts only the original create at v1.
  Future<void> deliver({
    required String workId,
    required String attemptId,
    required List<File> files,
    required String summary,
    int? expectedVersion,
    bool adopted = false,
  }) async {
    if (attemptId.trim().isEmpty || files.isEmpty) {
      throw ArgumentError('delivery-missing-input');
    }
    final inputs = List<File>.of(files, growable: false);
    final base = expectedVersion ?? 1;
    final id = '${adopted ? _adoptedPrefix : _prefix}${_digest(attemptId)}';
    final state = await _read(workId);
    if (state == null) throw StateError('delivery-not-found');
    final material = state.current.materials[_part];
    if (material == null) {
      if (state.version != base) throw StateError('delivery-stale');
      // A command id is scoped to the work, not to the revision. A consumed
      // attempt cannot be rebound even if the caller supplies the new base.
      if (await _store.replay(state.key, '$id/present', null) != null) {
        throw StateError('delivery-attempt-used');
      }
    } else if (material.id != id || material.version != base) {
      throw StateError('delivery-stale');
    }
    if (state.stage != WorkStage.done) _requireActive(state);

    await _withRuntime(state, (opened, support) async {
      if (material != null && material.producer != opened.producer) {
        throw StateError('delivery-source');
      }
      final registry = await support.registry;
      final declared = registry.requirementsFor(
        work: state.key,
        rev: state.current.rev,
        sourceRef: state.current.sourceRef,
      );
      if (declared != null &&
          (declared.origin != WorkRequirementOrigin.controlledApplication ||
              declared.originRef != id ||
              material == null)) {
        throw StateError('delivery-requirements-conflict');
      }
      final batch = await _archive(
        _root,
        opened.originals,
        state,
        id,
        base,
        inputs,
        summary,
      );
      final ref = batch.ref;
      final runtime = opened.runtime;
      if (material == null) {
        _applied(await runtime.present('$id/present', base, ref));
      }

      await _complete(state, opened, support, ref, batch.rule);
    });
  }

  /// 首次交付与中断恢复共用同一套核对与回执，恢复不再提交原件。
  Future<void> _complete(
    WorkState state,
    OpenedWorkRuntime opened,
    WorkDeliverySupport support,
    ArtifactRef ref,
    DigestRuleSpec rule, {
    bool recovery = false,
  }) async {
    final id = ref.material;
    final suffix = recovery ? '/resume' : '';
    final registry = await support.registry;
    // Only the winning presentation may bind a rule for this revision.
    // A rejected stale attempt cannot poison another delivery's rule.
    var current = await _requireMaterial(ref, opened);
    if (current.stage != WorkStage.done) {
      _requireActive(current);
      await _declare(support, state, ref, rule);
      await _readFiles(_root, opened.originals, ref, rule);
      if (current.current.checks[_part] == null) {
        _applied(
          await opened.runtime.verify(
            '$id/verify/${current.version}$suffix',
            current.version,
            ref,
          ),
        );
        current = await _requireMaterial(ref, opened);
      }
    }
    await _checkedFiles(_root, current, opened, ref, registry);
    if (current.stage != WorkStage.done) {
      _requireActive(current);
      if (!followUps(current).any((a) => a.kind == FollowUpKind.close)) {
        throw StateError('delivery-not-closable');
      }
      _applied(
        await opened.runtime.intent(
          WorkCommand(
            state.key,
            '$id/close/${current.version}$suffix',
            current.version,
            ref.rev,
            state.current.sourceRef,
            const CloseWork(),
          ),
        ),
      );
    }
    final done = await _requireMaterial(ref, opened);
    if (done.stage != WorkStage.done || !done.current.verified(_part)) {
      throw StateError('delivery-incomplete');
    }
  }

  /// Only the current verified material can expose an openable copy.
  /// Neither an export directory listing nor historical receipts are results.
  Future<List<({String name, File file})>> results(String workId) async {
    final state = await _read(workId);
    final material = state?.current.materials[_part];
    if (state == null ||
        material == null ||
        !material.id.startsWith(_prefix) ||
        !state.current.verified(_part) ||
        state.stage == WorkStage.cancelled) {
      return const [];
    }
    return _withRuntime(state, (opened, support) async {
      if (material.producer != opened.producer) return const <_Result>[];
      final ref = ArtifactRef(
        work: state.key,
        rev: state.current.rev,
        part: _part,
        material: material.id,
        version: material.version,
        originalRef: material.evidenceRef,
      );
      final files = await _checkedFiles(
        _root,
        state,
        opened,
        ref,
        await support.registry,
      );
      final latest = await _read(workId);
      if (latest == null ||
          latest.current.rev != ref.rev ||
          latest.stage == WorkStage.cancelled ||
          latest.current.materials[_part] != material ||
          latest.current.checks[_part] != state.current.checks[_part]) {
        return const <_Result>[];
      }
      return files;
    });
  }

  Future<WorkState> _requireMaterial(
    ArtifactRef ref,
    OpenedWorkRuntime opened,
  ) async {
    final state = await _read(ref.work.workId);
    final m = state?.current.materials[_part];
    if (state == null ||
        state.current.rev != ref.rev ||
        m == null ||
        m.id != ref.material ||
        m.version != ref.version ||
        m.evidenceRef != ref.originalRef ||
        m.producer != opened.producer) {
      throw StateError('delivery-stale');
    }
    return state;
  }

  static void _applied(Mutation mutation) {
    if (mutation.status != MutationStatus.applied &&
        mutation.status != MutationStatus.duplicate) {
      throw StateError('delivery-${mutation.status.name}');
    }
  }

  // The application rule certifies byte-for-byte delivery only. It does not
  // interpret the request, certify the contents or replace a user rule.
  Future<void> _declare(
    WorkDeliverySupport support,
    WorkState state,
    ArtifactRef ref,
    DigestRuleSpec rule,
  ) => support.bindDeclaredRequirements(
    work: state.key,
    rev: ref.rev,
    sourceRef: state.current.sourceRef,
    authorityDigest: _digest([
      _device,
      state.ownerId,
      ref.rev,
      ref.originalRef,
    ]),
    messageDigest: _digest(state.current.parts[_part]!.textRef),
    requirements: TrustedWorkRequirements(
      origin: WorkRequirementOrigin.controlledApplication,
      originRef: ref.material,
      parts: [
        WorkRequirementPart(
          id: _part,
          textRef: state.current.sourceRef,
          materialId: ref.material,
          version: ref.version,
          versionRef: ref.originalRef,
          rule: rule,
        ),
      ],
    ),
  );

  Future<T> _withRuntime<T>(
    WorkState state,
    Future<T> Function(OpenedWorkRuntime, WorkDeliverySupport) action,
  ) async {
    // WorkOriginalStore requires a records handle even for registerBytes.
    // Without a shared handle, use an empty, short-lived SQLite connection.
    // This byte-only adapter never imports or writes a library row.
    final records = _records ?? RecordsDatabase(NativeDatabase.memory());
    var current = true;
    try {
      await _checkStorage(_root);
      final support = WorkDeliverySupport(
        filesDir: _root.path,
        recordsDatabase: () => records,
      );
      final opened = await support.openRuntime(
        database: _database,
        scope: _scope,
        source: (
          provider: 'desktop',
          account: _scope.account,
          device: _device,
          service: 'builtin',
        ),
        owner: DesktopWork.ownerId,
        localDevice: _device,
        clock: DateTime.now,
        current: () => current,
        allowsWork: (key) => key == state.key,
        boundAssignment: (_, _) => false,
        labels: (key) =>
            key == state.key ? WorkLabels(title: key.workId) : null,
      );
      return await action(opened, support);
    } on FileSystemException {
      throw StateError('delivery-storage');
    } on FormatException {
      throw StateError('delivery-invalid-archive');
    } finally {
      current = false;
      if (_records == null) await records.close();
    }
  }
}
