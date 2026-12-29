/// 受管附件版本的清单、分块摘要与断点区间。
///
/// 每个版本以 `blobId + scope` 识别，不凭文件名或内容摘要跨权限范围复用。
/// 预览有独立标识，不能把「预览已到」当成原件已到。清单只描述字节与校验，
/// 不承载附件原文、本机路径或密钥。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

part 'blob_manifest_ranges.dart';

/// 逻辑块首选大小。底层传输再按协商出的单帧上限切子块。
const int kBlobLogicalChunkBytes = 256 * 1024;

/// 单帧协商上限的默认参考值。
const int kBlobDefaultMaxFrameBytes = 64 * 1024;

/// 权限范围常量。范围只是隔离键，不是可信身份来源。
abstract final class BlobScopes {
  static const String private = 'private';
  static const String workspace = 'workspace';
  static const String shared = 'shared';
  static const String restricted = 'restricted';
}

enum BlobRole { original, preview }

/// 版本用途标记。受限资料默认只自动送预览与状态。
const String kBlobPreviewIdSuffix = '#preview';

String blobPreviewIdOf(String blobId) => '$blobId$kBlobPreviewIdSuffix';

bool isBlobPreviewId(String blobId) => blobId.endsWith(kBlobPreviewIdSuffix);

/// 字节的 SHA-256 十六进制摘要。
String blobSha256Hex(List<int> bytes) => sha256.convert(bytes).toString();

/// 把一段字节切分为逻辑块并给出每块摘要。
List<String> blobChunkDigests(
  List<int> bytes, {
  int chunkSize = kBlobLogicalChunkBytes,
}) {
  if (chunkSize <= 0) throw ArgumentError.value(chunkSize, 'chunkSize');
  if (bytes.isEmpty) return const <String>[];
  final List<String> digests = <String>[];
  for (int offset = 0; offset < bytes.length; offset += chunkSize) {
    final int end = offset + chunkSize < bytes.length
        ? offset + chunkSize
        : bytes.length;
    digests.add(blobSha256Hex(bytes.sublist(offset, end)));
  }
  return List<String>.unmodifiable(digests);
}

/// 一个受管附件版本。
final class BlobManifest {
  BlobManifest({
    required this.blobId,
    required this.mediaType,
    required this.length,
    required this.digest,
    required this.scope,
    int? chunkCount,
    this.chunkSize = kBlobLogicalChunkBytes,
    List<String> chunkDigests = const <String>[],
    List<BlobRange> receivedRanges = const <BlobRange>[],
    this.fileName,
    this.role = BlobRole.original,
    this.restricted = false,
    this.createdAtMs,
    this.expiresAtMs,
  }) : chunkCount = chunkCount ?? _expectedChunkCount(length, chunkSize),
       chunkDigests = List<String>.unmodifiable(chunkDigests),
       receivedRanges = normalizeBlobRanges(receivedRanges, maxLength: length) {
    if (blobId.trim().isEmpty) {
      throw ArgumentError.value(blobId, 'blobId');
    }
    if (mediaType.trim().isEmpty) {
      throw ArgumentError.value(mediaType, 'mediaType');
    }
    if (scope.trim().isEmpty) {
      throw ArgumentError.value(scope, 'scope');
    }
    if (length < 0) throw ArgumentError.value(length, 'length');
    if (chunkSize <= 0) throw ArgumentError.value(chunkSize, 'chunkSize');
    final int expected = _expectedChunkCount(length, chunkSize);
    if (this.chunkCount != expected) {
      throw ArgumentError.value(chunkCount, 'chunkCount');
    }
    if (this.chunkDigests.isNotEmpty && this.chunkDigests.length != expected) {
      throw ArgumentError.value(chunkDigests.length, 'chunkDigests');
    }
  }

  final String blobId;
  final String mediaType;
  final int length;

  /// 全件 SHA-256 十六进制摘要。
  final String digest;

  /// 权限范围。存储与读取凭证都按它隔离。
  final String scope;
  final int chunkCount;
  final int chunkSize;

  /// 每个逻辑块的 SHA-256 十六进制摘要，顺序与块序号一致。
  final List<String> chunkDigests;
  final List<BlobRange> receivedRanges;

  /// 仅用于展示；不参与存储寻址，也不作为版本身份。
  final String? fileName;
  final BlobRole role;
  final bool restricted;
  final int? createdAtMs;
  final int? expiresAtMs;

  static int _expectedChunkCount(int length, int chunkSize) =>
      length == 0 ? 0 : (length + chunkSize - 1) ~/ chunkSize;

  bool get isPreview => role == BlobRole.preview || isBlobPreviewId(blobId);

  bool get isRestricted => restricted || scope == BlobScopes.restricted;

  bool get isComplete => length == 0
      ? receivedRanges.isEmpty
      : receivedRanges.length == 1 &&
            receivedRanges.first.start == 0 &&
            receivedRanges.first.end == length;

  int get receivedBytes => blobRangesCoveredBytes(receivedRanges);

  String digestShort([int length = 12]) =>
      digest.length <= length ? digest : digest.substring(0, length);

  int chunkStart(int index) => index * chunkSize;

  int chunkLength(int index) {
    final int start = chunkStart(index);
    if (start >= length) return 0;
    final int end = start + chunkSize;
    return (end > length ? length : end) - start;
  }

  int chunkEnd(int index) => chunkStart(index) + chunkLength(index);

  List<BlobRange> get missingRanges =>
      blobMissingRanges(length, receivedRanges);

  /// 第 [index] 个逻辑块是否已完整落进暂存。
  bool isChunkCovered(int index) {
    if (index < 0 || index >= chunkCount) return false;
    final int start = chunkStart(index);
    final int end = chunkEnd(index);
    for (final BlobRange range in receivedRanges) {
      if (range.start <= start && range.end >= end) return true;
    }
    return length == 0 && index == 0;
  }

  int get receivedChunkCount {
    if (length == 0) return isComplete ? 0 : 0;
    int count = 0;
    for (int index = 0; index < chunkCount; index++) {
      if (isChunkCovered(index)) count++;
    }
    return count;
  }

  String? chunkDigestFor(int index) {
    if (index < 0 || index >= chunkDigests.length) return null;
    return chunkDigests[index];
  }

  BlobManifest withReceivedRanges(
    Iterable<BlobRange> ranges, {
    String? digest,
  }) => BlobManifest(
    blobId: blobId,
    mediaType: mediaType,
    length: length,
    digest: digest ?? this.digest,
    scope: scope,
    chunkCount: chunkCount,
    chunkSize: chunkSize,
    chunkDigests: chunkDigests,
    receivedRanges: normalizeBlobRanges(ranges, maxLength: length),
    fileName: fileName,
    role: role,
    restricted: restricted,
    createdAtMs: createdAtMs,
    expiresAtMs: expiresAtMs,
  );

  BlobManifest withReceived(int start, int end, {String? digest}) =>
      withReceivedRanges(<BlobRange>[
        ...receivedRanges,
        BlobRange(start, end),
      ], digest: digest);

  String? validate() {
    if (blobId.trim().isEmpty) return 'blobId';
    if (mediaType.trim().isEmpty) return 'mediaType';
    if (scope.trim().isEmpty) return 'scope';
    if (length < 0) return 'length';
    if (!_isSha256Hex(digest)) return 'digest';
    if (chunkSize <= 0) return 'chunkSize';
    final int expected = _expectedChunkCount(length, chunkSize);
    if (chunkCount != expected) return 'chunkCount';
    if (chunkDigests.isNotEmpty) {
      if (chunkDigests.length != expected) return 'chunkDigests';
      for (final String item in chunkDigests) {
        if (!_isSha256Hex(item)) return 'chunkDigests';
      }
    }
    for (final BlobRange range in receivedRanges) {
      if (range.start < 0 || range.end > length || range.end < range.start) {
        return 'receivedRanges';
      }
    }
    return null;
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'blobId': blobId,
    'mediaType': mediaType,
    'length': length,
    'digest': digest,
    'scope': scope,
    'chunkSize': chunkSize,
    'chunkCount': chunkCount,
    'chunkDigests': chunkDigests,
    'receivedRanges': <Object?>[
      for (final BlobRange range in receivedRanges) range.toJson(),
    ],
    if (fileName != null) 'fileName': fileName,
    'role': role.name,
    if (restricted) 'restricted': true,
    if (createdAtMs != null) 'createdAtMs': createdAtMs,
    if (expiresAtMs != null) 'expiresAtMs': expiresAtMs,
  };

  static BlobManifest fromJson(Object? raw) {
    if (raw is! Map) throw const FormatException('blob-manifest');
    final Object? blobId = raw['blobId'];
    final Object? mediaType = raw['mediaType'];
    final Object? length = raw['length'];
    final Object? digest = raw['digest'];
    final Object? scope = raw['scope'];
    final Object? chunkSize = raw['chunkSize'];
    final Object? chunkCount = raw['chunkCount'];
    if (blobId is! String ||
        mediaType is! String ||
        length is! int ||
        digest is! String ||
        scope is! String) {
      throw const FormatException('blob-manifest-fields');
    }
    final List<String> chunks = <String>[];
    final Object? rawChunks = raw['chunkDigests'];
    if (rawChunks != null) {
      if (rawChunks is! List) throw const FormatException('chunkDigests');
      for (final Object? item in rawChunks) {
        if (item is! String) throw const FormatException('chunkDigests');
        chunks.add(item);
      }
    }
    final List<BlobRange> ranges = <BlobRange>[];
    final Object? rawRanges = raw['receivedRanges'];
    if (rawRanges != null) {
      if (rawRanges is! List) throw const FormatException('receivedRanges');
      for (final Object? item in rawRanges) {
        final BlobRange? range = BlobRange.tryParse(item);
        if (range == null) throw const FormatException('receivedRanges');
        ranges.add(range);
      }
    }
    final Object? rawRole = raw['role'];
    final BlobRole role = switch (rawRole) {
      'preview' => BlobRole.preview,
      'original' || null => BlobRole.original,
      _ => throw const FormatException('role'),
    };
    final BlobManifest manifest = BlobManifest(
      blobId: blobId,
      mediaType: mediaType,
      length: length,
      digest: digest,
      scope: scope,
      chunkSize: chunkSize is int ? chunkSize : kBlobLogicalChunkBytes,
      chunkCount: chunkCount is int ? chunkCount : null,
      chunkDigests: chunks,
      receivedRanges: ranges,
      fileName: raw['fileName'] is String ? raw['fileName'] as String : null,
      role: role,
      restricted: raw['restricted'] == true,
      createdAtMs: raw['createdAtMs'] is int ? raw['createdAtMs'] as int : null,
      expiresAtMs: raw['expiresAtMs'] is int ? raw['expiresAtMs'] as int : null,
    );
    final String? invalid = manifest.validate();
    if (invalid != null) throw FormatException(invalid);
    return manifest;
  }

  static BlobManifest? tryFromJson(Object? raw) {
    try {
      return fromJson(raw);
    } on Object {
      return null;
    }
  }
}

bool _isSha256Hex(String value) => RegExp(r'^[0-9a-f]{64}$').hasMatch(value);

/// 由字节构造完整清单，自动计算全件与每块摘要。
BlobManifest buildBlobManifest({
  required String blobId,
  required String mediaType,
  required List<int> bytes,
  required String scope,
  String? fileName,
  int chunkSize = kBlobLogicalChunkBytes,
  BlobRole role = BlobRole.original,
  bool restricted = false,
  DateTime? createdAt,
  DateTime? expiresAt,
}) => BlobManifest(
  blobId: blobId,
  mediaType: mediaType,
  length: bytes.length,
  digest: blobSha256Hex(bytes),
  scope: scope,
  chunkSize: chunkSize,
  chunkDigests: blobChunkDigests(bytes, chunkSize: chunkSize),
  fileName: fileName,
  role: role,
  restricted: restricted,
  createdAtMs: createdAt?.toUtc().millisecondsSinceEpoch,
  expiresAtMs: expiresAt?.toUtc().millisecondsSinceEpoch,
);

/// 流式读取真实文件后构造清单，不把整份大文件留在内存里。
Future<BlobManifest> buildBlobManifestFromFile({
  required String blobId,
  required String mediaType,
  required File file,
  required String scope,
  String? fileName,
  int chunkSize = kBlobLogicalChunkBytes,
  BlobRole role = BlobRole.original,
  bool restricted = false,
  DateTime? createdAt,
  DateTime? expiresAt,
}) async {
  if (chunkSize <= 0) throw ArgumentError.value(chunkSize, 'chunkSize');
  final int length = await file.length();
  final List<String> chunkDigests = <String>[];
  final _DigestCapture wholeCapture = _DigestCapture();
  final ByteConversionSink wholeSink = sha256.startChunkedConversion(
    wholeCapture,
  );
  if (length == 0) {
    wholeSink.close();
  } else {
    final RandomAccessFile handle = await file.open(mode: FileMode.read);
    try {
      final List<int> buffer = List<int>.filled(chunkSize, 0);
      int readTotal = 0;
      while (readTotal < length) {
        final int want = (length - readTotal) < chunkSize
            ? (length - readTotal)
            : chunkSize;
        int chunkFilled = 0;
        final _DigestCapture chunkCapture = _DigestCapture();
        final ByteConversionSink chunkSink = sha256.startChunkedConversion(
          chunkCapture,
        );
        while (chunkFilled < want) {
          final int got = await handle.readInto(
            buffer,
            chunkFilled,
            want - chunkFilled,
          );
          if (got <= 0) break;
          chunkFilled += got;
        }
        if (chunkFilled <= 0) break;
        final Uint8List piece = Uint8List.fromList(
          buffer.sublist(0, chunkFilled),
        );
        chunkSink.add(piece);
        chunkSink.close();
        wholeSink.add(piece);
        chunkDigests.add(chunkCapture.value?.toString() ?? '');
        readTotal += chunkFilled;
      }
    } finally {
      await handle.close();
    }
    wholeSink.close();
  }
  final String digest = wholeCapture.value?.toString() ?? '';
  return BlobManifest(
    blobId: blobId,
    mediaType: mediaType,
    length: length,
    digest: digest,
    scope: scope,
    chunkSize: chunkSize,
    chunkDigests: chunkDigests,
    fileName: fileName,
    role: role,
    restricted: restricted,
    createdAtMs: createdAt?.toUtc().millisecondsSinceEpoch,
    expiresAtMs: expiresAt?.toUtc().millisecondsSinceEpoch,
  );
}

final class _DigestCapture implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) {
    value = data;
  }

  @override
  void close() {}
}

/// 传输结算码。日志只写这些码，不写正文、路径或凭据。
enum BlobTransferCode {
  ok,
  queued,
  unavailable,
  unauthorized,
  forbidden,
  notHandshaken,
  invalid,
  interrupted,
  digestMismatch,
  pausedByBudget,
  stagingFull,
  lowDisk,
  restrictedOriginal,
  awaitingDirect,
  incomplete,
  cancelled,
  expired,
  referenced,
  notFound,
  duplicate,
}

/// 一次发送、接收或清理的结果。
final class BlobTransferResult {
  const BlobTransferResult({
    required this.code,
    this.blobId,
    this.message = '',
    this.bytes = 0,
    this.wireBytes = 0,
    this.frames = 0,
    this.estimatedBytes,
    this.warning = false,
    this.requiresConfirmation = false,
    this.duplicate = false,
  });

  final BlobTransferCode code;
  final String? blobId;
  final String message;
  final int bytes;
  final int wireBytes;
  final int frames;
  final int? estimatedBytes;
  final bool warning;
  final bool requiresConfirmation;
  final bool duplicate;

  bool get isSuccess =>
      code == BlobTransferCode.ok || code == BlobTransferCode.queued;
}

/// 一帧处理后的回执与需要回给对端的响应帧。
final class BlobTransferReceipt {
  const BlobTransferReceipt({
    required this.code,
    this.blobId,
    this.manifest,
    this.frames = const <Map<String, Object?>>[],
    this.receivedBytes = 0,
    this.duplicate = false,
    this.complete = false,
  });

  final BlobTransferCode code;
  final String? blobId;
  final BlobManifest? manifest;
  final List<Map<String, Object?>> frames;
  final int receivedBytes;
  final bool duplicate;
  final bool complete;
}

enum BlobOriginalState {
  absent,
  previewOnly,
  transferring,
  paused,
  ready,
  failed,
  expired,
}

enum BlobPreviewState { absent, ready }

/// 某版本当前的可用状态：预览与原件分开报告。
final class BlobTransferStatus {
  const BlobTransferStatus({
    required this.blobId,
    required this.scope,
    required this.previewState,
    required this.originalState,
    required this.receivedBytes,
    required this.totalBytes,
    required this.receivedChunks,
    required this.chunkCount,
    this.digestVerified = false,
    this.lastCode,
  });

  final String blobId;
  final String scope;
  final BlobPreviewState previewState;
  final BlobOriginalState originalState;
  final int receivedBytes;
  final int totalBytes;
  final int receivedChunks;
  final int chunkCount;
  final bool digestVerified;
  final BlobTransferCode? lastCode;

  bool get previewReady => previewState == BlobPreviewState.ready;

  bool get originalReady => originalState == BlobOriginalState.ready;

  bool get previewOnly =>
      previewReady &&
      originalState != BlobOriginalState.ready &&
      originalState != BlobOriginalState.transferring;

  double get progress =>
      totalBytes <= 0 ? (originalReady ? 1 : 0) : receivedBytes / totalBytes;
}

/// 传输优先级。小事件与预览先于原件，大件分片之间可穿插小事件。
enum BlobTransferPriority { high, preview, original }

/// 高优先级小事件类别。
enum BlobHighPriorityKind {
  stop,
  revoke,
  correction,
  originalQuestionAnswer,
  scheduleChange,
}

/// 一条已收到的优先级消息。
final class BlobPriorityMessage {
  const BlobPriorityMessage({
    required this.kind,
    required this.payload,
    required this.receivedAtMs,
  });

  final BlobHighPriorityKind kind;
  final Map<String, Object?> payload;
  final int receivedAtMs;
}

/// 可安全落正式日志的一条记录。
///
/// 只含事件名、blobId、字节数、摘要短码与结果码。
final class BlobTransferLogEntry {
  const BlobTransferLogEntry({
    required this.event,
    required this.code,
    this.blobId,
    this.bytes = 0,
    this.digestShort = '',
  });

  final String event;
  final BlobTransferCode code;
  final String? blobId;
  final int bytes;
  final String digestShort;

  String get line =>
      '$event blob=${blobId ?? '-'} bytes=$bytes '
      'digest=${digestShort.isEmpty ? '-' : digestShort} '
      'code=${code.name}';

  @override
  String toString() => line;
}
