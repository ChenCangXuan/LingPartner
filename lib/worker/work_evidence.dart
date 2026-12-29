import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../core/work/work_types.dart';
import '../data/db/work_links.dart' show SourceKey;

/// The reference is minted by the material store. A mutable display path
/// alone cannot identify an original, even if the path is still readable.
final class ArtifactRef {
  const ArtifactRef({
    required this.work,
    required this.rev,
    required this.part,
    required this.material,
    required this.version,
    required this.originalRef,
  });
  final WorkKey work;
  final int rev;
  final String part;
  final String material;
  final int version;
  final String originalRef;

  bool matches(ArtifactRef other) =>
      work == other.work &&
      rev == other.rev &&
      part == other.part &&
      material == other.material &&
      version == other.version &&
      originalRef == other.originalRef;
}

final class VerifiedArtifact {
  const VerifiedArtifact(
    this.ref, {
    required this.readable,
    required this.producer,
    this.owner,
    this.source,
    this.contentSha256 = '',
    this.byteLength = 0,
    this.bytes,
    this.fileName,
    this.inheritanceRef,
  });
  final ArtifactRef ref;
  final bool readable;
  final String producer;
  final String? owner;
  final SourceKey? source;
  final String contentSha256;
  final int byteLength;
  final Uint8List? bytes;
  final String? fileName;

  /// Present only when an explicit, confirmed carry authorizes this original
  /// for a later requirement revision.
  final String? inheritanceRef;

  /// A bound artifact carries one immutable byte snapshot. Older test doubles
  /// may omit these fields; production adapters must supply all of them.
  bool get hasSnapshotFields =>
      contentSha256.isNotEmpty || byteLength != 0 || bytes != null;

  bool get hasValidSnapshot {
    final data = bytes;
    if (data == null || data.isEmpty || contentSha256.isEmpty) return false;
    if (byteLength != data.length) return false;
    return sha256.convert(data).toString() == contentSha256;
  }

  /// Binds the verifier's conclusion to one exact original, version, source,
  /// producer and byte digest. Changing any field changes the binding key.
  String get bindingKey {
    final origin = source;
    return jsonEncode([
      ref.work.scope.account,
      ref.work.scope.persona,
      ref.work.workId,
      ref.rev,
      ref.part,
      ref.material,
      ref.version,
      ref.originalRef,
      producer,
      owner,
      origin?.provider,
      origin?.account,
      origin?.device,
      origin?.service,
      contentSha256,
      byteLength,
      inheritanceRef,
    ]);
  }
}

final class EvidenceVerdict {
  const EvidenceVerdict(
    this.proofRef,
    this.passed, {
    this.subject,
    this.method = '',
    this.basis = '',
  });
  final String proofRef;
  final bool passed;

  /// Required for a bound byte snapshot. It must equal the inspected
  /// artifact's [VerifiedArtifact.bindingKey].
  final String? subject;
  final String method;
  final String basis;
}

typedef ReadOriginal = Future<VerifiedArtifact?> Function(ArtifactRef expected);
typedef InspectOriginal = Future<EvidenceVerdict?> Function(
  VerifiedArtifact original,
);
