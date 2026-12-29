import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:ffi/ffi.dart';
import 'package:image/image.dart' as image;
import 'package:path/path.dart' as path;

import '../../remote/partner_link/partner_chat_attachment.dart';
import '../companion/desktop_documents.dart';

const int _readChunkBytes = 64 * 1024;
const int _maxClipboardDibBytes = 64 * 1024 * 1024;
const int _maxClipboardDecodedBytes = 64 * 1024 * 1024;
const Set<String> _imageExtensions = <String>{'.jpg', '.jpeg', '.png'};

int _attachmentMaxBytes(String value) {
  if (_imageExtensions.contains(path.extension(value).toLowerCase())) {
    return PartnerChatAttachment.maxBatchBytes;
  }
  return DesktopDocuments.limitsForPath(value).maxBytes;
}

final class _DigestCollector implements Sink<crypto.Digest> {
  crypto.Digest? value;

  @override
  void add(crypto.Digest data) {
    value = data;
  }

  @override
  void close() {}
}

final class _FrozenFile {
  const _FrozenFile({required this.size, required this.sha256});

  final int size;
  final String sha256;

  static _FrozenFile capture(String value, int maxBytes) {
    if (FileSystemEntity.typeSync(value, followLinks: false) !=
            FileSystemEntityType.file ||
        maxBytes <= 0) {
      throw const FormatException();
    }
    final RandomAccessFile handle = File(value).openSync();
    try {
      final int length = handle.lengthSync();
      if (length <= 0 || length > maxBytes) throw const FormatException();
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
          if (chunk.isEmpty) throw const FileSystemException();
          total += chunk.length;
          input.add(chunk);
        }
        if (handle.readSync(1).isNotEmpty) throw const FormatException();
        input.close();
        closed = true;
      } finally {
        if (!closed) input.close();
      }
      final crypto.Digest? digest = collector.value;
      if (total != length || digest == null || handle.lengthSync() != length) {
        throw const FileSystemException();
      }
      return _FrozenFile(size: length, sha256: digest.toString());
    } finally {
      handle.closeSync();
    }
  }

  static Uint8List readVerified(
    String value, {
    required int size,
    required String sha256,
    required int maxBytes,
  }) {
    if (size <= 0 ||
        maxBytes <= 0 ||
        size > maxBytes ||
        FileSystemEntity.typeSync(value, followLinks: false) !=
            FileSystemEntityType.file) {
      throw const FormatException();
    }
    final RandomAccessFile handle = File(value).openSync();
    try {
      final int length = handle.lengthSync();
      if (length <= 0 || length > maxBytes || length != size) {
        throw const FormatException();
      }
      final BytesBuilder builder = BytesBuilder(copy: false);
      final _DigestCollector collector = _DigestCollector();
      final ByteConversionSink input = crypto.sha256.startChunkedConversion(
        collector,
      );
      int total = 0;
      bool closed = false;
      try {
        while (total < size) {
          final int remaining = size - total;
          final Uint8List chunk = handle.readSync(
            remaining < _readChunkBytes ? remaining : _readChunkBytes,
          );
          if (chunk.isEmpty) throw const FormatException();
          total += chunk.length;
          builder.add(chunk);
          input.add(chunk);
        }
        if (handle.readSync(1).isNotEmpty) throw const FormatException();
        input.close();
        closed = true;
      } finally {
        if (!closed) input.close();
      }
      final crypto.Digest? digest = collector.value;
      if (digest == null ||
          digest.toString() != sha256 ||
          handle.lengthSync() != size) {
        throw const FormatException();
      }
      return builder.takeBytes();
    } finally {
      handle.closeSync();
    }
  }
}

/// [file] is a lightweight reference. Production selection uses [captureFile]
/// to freeze its size and SHA-256 off the UI isolate before adding it.
/// Clipboard images exist only in memory.
class DesktopPartnerAttachment {
  const DesktopPartnerAttachment.file(String value, this.name)
    : path = value,
      bytes = null,
      _clipboardDib = null,
      _frozen = null;

  const DesktopPartnerAttachment.image(Uint8List data, this.name)
    : bytes = data,
      _clipboardDib = null,
      path = null,
      _frozen = null;

  DesktopPartnerAttachment._captured(this.name, this.path, this._frozen)
    : bytes = null,
      _clipboardDib = null;

  DesktopPartnerAttachment.clipboardDib(Uint8List pixels)
    : name = '剪贴板图片.png',
      path = null,
      bytes = null,
      _frozen = null,
      _clipboardDib = Uint8List.fromList(pixels);

  final Uint8List? _clipboardDib;

  static Future<DesktopPartnerAttachment> captureFile(
    String value,
    String name,
  ) async {
    final int maxBytes = _attachmentMaxBytes(value);
    final _FrozenFile frozen = await Isolate.run(
      () => _FrozenFile.capture(value, maxBytes),
    );
    return DesktopPartnerAttachment._captured(name, value, frozen);
  }

  static bool hasSupportedExtension(String value) {
    try {
      _attachmentMaxBytes(value);
      return true;
    } on FormatException {
      return false;
    }
  }

  final String name;
  final String? path;
  final Uint8List? bytes;
  final _FrozenFile? _frozen;

  bool get isFrozen => _frozen != null || bytes != null;

  int? get frozenSizeBytes => _frozen?.size;

  String? get contentSha256 => _frozen?.sha256;

  /// Reads one bounded snapshot and accepts it only when size and digest still
  /// match the content frozen when the attachment was selected.
  Future<Uint8List> readVerifiedBytes({int? maxBytes}) async {
    final Uint8List? memory = bytes;
    if (memory != null) {
      if (maxBytes != null && maxBytes <= 0) {
        throw const FormatException();
      }
      int? documented;
      try {
        documented = _attachmentMaxBytes(name);
      } on FormatException {
        if (maxBytes == null) rethrow;
      }
      final int allowed;
      if (maxBytes == null) {
        allowed = documented!;
      } else if (documented == null || maxBytes < documented) {
        allowed = maxBytes;
      } else {
        allowed = documented;
      }
      if (memory.isEmpty || allowed <= 0 || memory.length > allowed) {
        throw const FormatException();
      }
      return memory;
    }
    final String? source = path;
    final _FrozenFile? frozen = _frozen;
    if (source == null || frozen == null) {
      throw const FormatException();
    }
    try {
      if (maxBytes != null && maxBytes <= 0) {
        throw const FormatException();
      }
      final int documented = _attachmentMaxBytes(source);
      final int allowed = maxBytes != null && maxBytes < documented
          ? maxBytes
          : documented;
      if (frozen.size > allowed) throw const FormatException();
      final int size = frozen.size;
      final String sha256 = frozen.sha256;
      return await Isolate.run(
        () => _FrozenFile.readVerified(
          source,
          size: size,
          sha256: sha256,
          maxBytes: allowed,
        ),
      );
    } on FileSystemException {
      throw const FormatException();
    }
  }

  Future<PartnerChatAttachment> asChatOriginal() async {
    final String source = path ?? name;
    final int maxBytes = _attachmentMaxBytes(source);
    final Uint8List data = await readVerifiedBytes(maxBytes: maxBytes);
    return PartnerChatAttachment.pick(name, '', data);
  }

  // 复制完 DIB 即释放系统剪贴板，压缩不占用输入框所在的线程。
  Future<DesktopPartnerAttachment> prepareForChat() async {
    final dib = _clipboardDib;
    if (dib == null) return this;
    return Isolate.run(() => _clipboardImage(dib));
  }

  static DesktopPartnerAttachment _clipboardImage(Uint8List dib) {
    final int size = dib.length;
    if (size < 40 || size > _maxClipboardDibBytes) {
      throw const FormatException();
    }
    final ByteData view = ByteData.sublistView(dib);
    final int header = view.getUint32(0, Endian.little);
    final int width = view.getInt32(4, Endian.little);
    final int signedHeight = view.getInt32(8, Endian.little);
    final int bits = view.getUint16(14, Endian.little);
    final int compression = view.getUint32(16, Endian.little);
    final int palette = view.getUint32(32, Endian.little);
    if (header < 40 ||
        header > 124 ||
        width <= 0 ||
        signedHeight == 0 ||
        (bits != 24 && bits != 32) ||
        (compression != 0 && compression != 3)) {
      throw const FormatException();
    }
    final int height = signedHeight < 0 ? -signedHeight : signedHeight;
    if (width > PartnerChatAttachment.maxSide ||
        height > PartnerChatAttachment.maxSide ||
        width * height > PartnerChatAttachment.maxPixels) {
      throw const FormatException();
    }
    final int bytesPerPixel = bits == 32 ? 4 : 3;
    if (width * height * bytesPerPixel > _maxClipboardDecodedBytes) {
      throw const FormatException();
    }
    final int extraMasks = header == 40 && compression == 3 ? 12 : 0;
    final int paletteBytes = palette * 4;
    if (paletteBytes > size) throw const FormatException();
    final int offset = 14 + header + extraMasks + paletteBytes;
    if (offset < 14 || offset >= 14 + size) throw const FormatException();
    final int rowStride = ((width * bits + 31) ~/ 32) * 4;
    final int available = size - (offset - 14);
    if (rowStride <= 0 ||
        available < rowStride ||
        height > available ~/ rowStride) {
      throw const FormatException();
    }
    final Uint8List bmp = Uint8List(14 + size)..setRange(14, 14 + size, dib);
    ByteData.sublistView(bmp)
      ..setUint16(0, 0x4d42, Endian.little)
      ..setUint32(2, bmp.length, Endian.little)
      ..setUint32(10, offset, Endian.little);
    try {
      final image.BmpDecoder decoder = image.BmpDecoder(
        maxPixels: PartnerChatAttachment.maxPixels,
      );
      if (!decoder.isValidFile(bmp)) throw const FormatException();
      final image.Image? decoded = decoder.decode(bmp);
      if (decoded == null ||
          decoded.width != width ||
          decoded.height != height) {
        throw const FormatException();
      }
      final Uint8List png = image.encodePng(decoded);
      if (png.isEmpty || png.length > PartnerChatAttachment.maxBatchBytes) {
        throw const FormatException();
      }
      return DesktopPartnerAttachment.image(png, '剪贴板图片.png');
    } on FormatException {
      rethrow;
    } on Object {
      throw const FormatException();
    }
  }

  /// Synchronous so ordinary text paste can fall through to EditableText.
  static List<DesktopPartnerAttachment> paste() {
    if (!Platform.isWindows) return const [];
    return _WindowsClipboard.read();
  }
}

class _WindowsClipboard {
  static final _user = DynamicLibrary.open('user32.dll');
  static final _kernel = DynamicLibrary.open('kernel32.dll');
  static final _available = _user
      .lookupFunction<Int32 Function(Uint32), int Function(int)>(
        'IsClipboardFormatAvailable',
      );
  static final _get = _user
      .lookupFunction<
        Pointer<Void> Function(Uint32),
        Pointer<Void> Function(int)
      >('GetClipboardData');
  static final _open = _user
      .lookupFunction<
        Int32 Function(Pointer<Void>),
        int Function(Pointer<Void>)
      >('OpenClipboard');
  static final _close = _user.lookupFunction<Int32 Function(), int Function()>(
    'CloseClipboard',
  );
  static final _lock = _kernel
      .lookupFunction<
        Pointer<Uint8> Function(Pointer<Void>),
        Pointer<Uint8> Function(Pointer<Void>)
      >('GlobalLock');
  static final _unlock = _kernel
      .lookupFunction<
        Int32 Function(Pointer<Void>),
        int Function(Pointer<Void>)
      >('GlobalUnlock');
  static final _size = _kernel
      .lookupFunction<
        UintPtr Function(Pointer<Void>),
        int Function(Pointer<Void>)
      >('GlobalSize');
  static final _file = DynamicLibrary.open('shell32.dll')
      .lookupFunction<
        Uint32 Function(Pointer<Void>, Uint32, Pointer<Utf16>, Uint32),
        int Function(Pointer<Void>, int, Pointer<Utf16>, int)
      >('DragQueryFileW');

  static List<DesktopPartnerAttachment> read() {
    if (_open(nullptr) == 0) return const [];
    List<({String value, String name})>? dropped;
    try {
      final files = _get(15); // CF_HDROP
      if (files != nullptr) {
        final count = _file(files, 0xffffffff, nullptr, 0);
        dropped = using((arena) {
          final items = <({String value, String name})>[];
          for (var i = 0; i < count; i++) {
            final length = _file(files, i, nullptr, 0);
            if (length == 0) continue;
            final buffer = arena<Uint16>(length + 1).cast<Utf16>();
            if (_file(files, i, buffer, length + 1) != length) continue;
            final value = buffer.toDartString(length: length);
            items.add((value: value, name: path.basename(value)));
          }
          return items;
        });
      } else {
        // Prefer the clipboard's real text to a rich application's bitmap fallback.
        if (_available(13) != 0) return const []; // CF_UNICODETEXT
        final dib = _get(8); // CF_DIB
        if (dib == nullptr) return const [];
        final size = _size(dib);
        if (size < 40 || size > _maxClipboardDibBytes) {
          throw const FormatException();
        }
        final data = _lock(dib);
        if (data == nullptr) return const [];
        try {
          return [
            DesktopPartnerAttachment.clipboardDib(data.asTypedList(size)),
          ];
        } finally {
          _unlock(dib);
        }
      }
    } finally {
      _close();
    }
    if (dropped != null) {
      return [
        for (final item in dropped)
          DesktopPartnerAttachment.file(item.value, item.name),
      ];
    }
    return const [];
  }
}
