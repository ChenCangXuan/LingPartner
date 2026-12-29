part of 'chat_attachment_service.dart';

const String _attachmentChanged = 'attachment-content-changed';
const int _readChunkBytes = 64 * 1024;
final RegExp _sha256Pattern = RegExp(r'^[0-9a-f]{64}$');

final class _DigestCollector implements Sink<crypto.Digest> {
  crypto.Digest? value;

  @override
  void add(crypto.Digest data) {
    value = data;
  }

  @override
  void close() {}
}

typedef _FileSnapshot = ({String sha256, int size, Uint8List head});

String? _normalizeContentSha256(String? value) {
  final String normalized = (value ?? '').trim().toLowerCase();
  return _sha256Pattern.hasMatch(normalized) ? normalized : null;
}

Future<_FileSnapshot> _snapshotFile(
  File file, {
  required int previewBytes,
  int? maxBytes,
  int? expectedSize,
}) async {
  if ((maxBytes != null && maxBytes <= 0) ||
      (expectedSize != null && expectedSize <= 0)) {
    throw const FormatException(_attachmentChanged);
  }
  final RandomAccessFile handle = await file.open();
  try {
    final int length = await handle.length();
    if (length <= 0 || (maxBytes != null && length > maxBytes)) {
      throw const FormatException(_attachmentChanged);
    }
    if (expectedSize != null && length != expectedSize) {
      throw const FormatException(_attachmentChanged);
    }
    final BytesBuilder head = BytesBuilder(copy: false);
    final _DigestCollector collector = _DigestCollector();
    final ByteConversionSink input = crypto.sha256.startChunkedConversion(
      collector,
    );
    int total = 0;
    bool closed = false;
    try {
      while (total < length) {
        final int remaining = length - total;
        final Uint8List chunk = await handle.read(
          remaining < _readChunkBytes ? remaining : _readChunkBytes,
        );
        if (chunk.isEmpty) throw const FormatException(_attachmentChanged);
        total += chunk.length;
        input.add(chunk);
        if (previewBytes > 0 && head.length < previewBytes) {
          final int previewLeft = previewBytes - head.length;
          head.add(
            chunk.length <= previewLeft ? chunk : chunk.sublist(0, previewLeft),
          );
        }
      }
      final Uint8List extra = await handle.read(1);
      if (extra.isNotEmpty || await handle.length() != length) {
        throw const FormatException(_attachmentChanged);
      }
      input.close();
      closed = true;
    } finally {
      if (!closed) input.close();
    }
    final crypto.Digest? digest = collector.value;
    if (digest == null) throw const FormatException(_attachmentChanged);
    return (sha256: digest.toString(), size: length, head: head.takeBytes());
  } finally {
    await handle.close();
  }
}

bool _matchesFrozenContent(
  List<int> bytes, {
  required int? expectedSize,
  required String? expectedSha256,
}) {
  if (bytes.isEmpty) return false;
  if (expectedSize != null && bytes.length != expectedSize) return false;
  final String? digest = _normalizeContentSha256(expectedSha256);
  if (digest == null) return false;
  return crypto.sha256.convert(bytes).toString() == digest;
}

Uint8List _readFrozenPathSync(
  String path, {
  required int? expectedSize,
  required String? expectedSha256,
  int? maxBytes,
}) {
  final int? bound = expectedSize ?? maxBytes;
  if (bound == null ||
      bound <= 0 ||
      (maxBytes != null && maxBytes <= 0) ||
      (expectedSize != null && maxBytes != null && expectedSize > maxBytes)) {
    return Uint8List(0);
  }
  RandomAccessFile? handle;
  try {
    final File file = File(path);
    if (!file.existsSync()) return Uint8List(0);
    final String? digest = _normalizeContentSha256(expectedSha256);
    if (digest == null) return Uint8List(0);
    handle = file.openSync();
    final int length = handle.lengthSync();
    if (length <= 0 ||
        length > bound ||
        (expectedSize != null && length != expectedSize)) {
      return Uint8List(0);
    }
    final BytesBuilder builder = BytesBuilder(copy: false);
    final _DigestCollector collector = _DigestCollector();
    final ByteConversionSink input = crypto.sha256.startChunkedConversion(
      collector,
    );
    int total = 0;
    bool closed = false;
    try {
      while (total < length) {
        final int remaining = length - total;
        final Uint8List chunk = handle.readSync(
          remaining < _readChunkBytes ? remaining : _readChunkBytes,
        );
        if (chunk.isEmpty) return Uint8List(0);
        total += chunk.length;
        builder.add(chunk);
        input.add(chunk);
      }
      if (handle.readSync(1).isNotEmpty || handle.lengthSync() != length) {
        return Uint8List(0);
      }
      input.close();
      closed = true;
    } finally {
      if (!closed) input.close();
    }
    if (total != length ||
        builder.length != length ||
        collector.value?.toString() != digest) {
      return Uint8List(0);
    }
    return builder.takeBytes();
  } on FileSystemException {
    return Uint8List(0);
  } finally {
    handle?.closeSync();
  }
}

Future<Uint8List> _readFrozenPath(
  String path, {
  required int? expectedSize,
  required String? expectedSha256,
  int? maxBytes,
}) async {
  final int? bound = expectedSize ?? maxBytes;
  if (bound == null ||
      bound <= 0 ||
      (maxBytes != null && maxBytes <= 0) ||
      (expectedSize != null && maxBytes != null && expectedSize > maxBytes)) {
    throw const FormatException(_attachmentChanged);
  }
  RandomAccessFile? handle;
  try {
    final File file = File(path);
    if (!await file.exists()) return Uint8List(0);
    final String? digest = _normalizeContentSha256(expectedSha256);
    if (digest == null) throw const FormatException(_attachmentChanged);
    handle = await file.open();
    final int length = await handle.length();
    if (length <= 0) return Uint8List(0);
    if (length > bound) throw const FormatException(_attachmentChanged);
    if (expectedSize != null && length != expectedSize) {
      throw const FormatException(_attachmentChanged);
    }
    final BytesBuilder builder = BytesBuilder(copy: false);
    final _DigestCollector collector = _DigestCollector();
    final ByteConversionSink input = crypto.sha256.startChunkedConversion(
      collector,
    );
    int total = 0;
    bool closed = false;
    try {
      while (total < length) {
        final int remaining = length - total;
        final Uint8List chunk = await handle.read(
          remaining < _readChunkBytes ? remaining : _readChunkBytes,
        );
        if (chunk.isEmpty) throw const FormatException(_attachmentChanged);
        total += chunk.length;
        builder.add(chunk);
        input.add(chunk);
      }
      final Uint8List extra = await handle.read(1);
      if (extra.isNotEmpty || await handle.length() != length) {
        throw const FormatException(_attachmentChanged);
      }
      input.close();
      closed = true;
    } catch (_) {
      if (!closed) input.close();
      rethrow;
    }
    final Uint8List bytes = builder.takeBytes();
    if (bytes.isEmpty) return bytes;
    if (total != length || collector.value?.toString() != digest) {
      throw const FormatException(_attachmentChanged);
    }
    return bytes;
  } on FileSystemException {
    return Uint8List(0);
  } finally {
    await handle?.close();
  }
}
