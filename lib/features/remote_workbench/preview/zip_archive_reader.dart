/// ZIP 尾部 64 KiB 秒开目录树解析器（纯 Dart，支持 ZIP64 与 Info-ZIP `0x7075` 中文路径）。
///
/// 不下载整包：先 `stat` 取总长度，再只读末尾 `<= 64 KiB + 22 B` 定位 EOCD /
/// ZIP64 EOCD 并拉取中央目录区，几十 KB 即可浏览数 GB 压缩包的层级目录树。
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;

/// 读取指定字节窗口 `[offset, offset + length)`。
typedef ZipReadAt = Future<Uint8List> Function(int offset, int length);

/// 压缩包内单条目录项。
class ZipArchiveEntry {
  const ZipArchiveEntry({
    required this.path,
    required this.size,
    required this.packed,
    this.encrypted = false,
  });

  final String path;
  final int size;
  final int packed;
  final bool encrypted;

  bool get isFolder => path.endsWith('/');

  String get name {
    final String trimmed = isFolder ? path.substring(0, path.length - 1) : path;
    final int cut = trimmed.lastIndexOf('/');
    return cut < 0 ? trimmed : trimmed.substring(cut + 1);
  }

  String get parent {
    final String trimmed = isFolder ? path.substring(0, path.length - 1) : path;
    final int cut = trimmed.lastIndexOf('/');
    return cut < 0 ? '' : trimmed.substring(0, cut);
  }
}

/// 压缩包目录树节点（供层级浏览与面包屑渲染）。
class ZipTreeItem {
  const ZipTreeItem({
    required this.name,
    required this.fullPath,
    required this.isFolder,
    this.size = 0,
    this.childCount = 0,
    this.encrypted = false,
    this.entry,
  });

  final String name;
  final String fullPath;
  final bool isFolder;
  final int size;
  final int childCount;
  final bool encrypted;
  final ZipArchiveEntry? entry;
}

class ZipListingException implements Exception {
  const ZipListingException(this.code);

  /// `not-zip` 或 `too-large`。
  final String code;

  @override
  String toString() => 'ZipListingException($code)';
}

const int _kEndSignature = 0x06054b50;
const int _kEnd64Locator = 0x07064b50;
const int _kEnd64Signature = 0x06064b50;
const int _kEntrySignature = 0x02014b50;

/// 仅通过尾部与中央目录分窗读取解析 ZIP 全部条目。
Future<List<ZipArchiveEntry>> readZipListing(
  ZipReadAt readAt,
  int size, {
  int window = 256 * 1024,
  int maxDirectoryBytes = 32 * 1024 * 1024,
}) async {
  if (size < 22) throw const ZipListingException('not-zip');
  final int tailLength = min(size, 22 + 0xffff);
  final int tailStart = size - tailLength;
  final Uint8List tail = await _readFully(readAt, tailStart, tailLength, window);
  final ByteData tailData = ByteData.sublistView(tail);
  int? end;
  int? fits;
  for (int i = tail.length - 22; i >= 0; i--) {
    if (tailData.getUint32(i, Endian.little) != _kEndSignature) continue;
    final int stop = i + 22 + tailData.getUint16(i + 20, Endian.little);
    if (stop == tail.length) {
      end = i;
      break;
    }
    if (stop < tail.length) fits ??= i;
  }
  end ??= fits;
  if (end == null) throw const ZipListingException('not-zip');

  int count = tailData.getUint16(end + 10, Endian.little);
  int directorySize = tailData.getUint32(end + 12, Endian.little);
  int directoryOffset = tailData.getUint32(end + 16, Endian.little);

  if (count == 0xffff ||
      directorySize == 0xffffffff ||
      directoryOffset == 0xffffffff) {
    final ByteData? locator = end >= 20
        ? ByteData.sublistView(tail, end - 20, end)
        : tailStart + end >= 20
        ? ByteData.sublistView(
            await _readFully(readAt, tailStart + end - 20, 20, window),
          )
        : null;
    if (locator == null ||
        locator.lengthInBytes < 20 ||
        locator.getUint32(0, Endian.little) != _kEnd64Locator) {
      throw const ZipListingException('not-zip');
    }
    final int at = _uint64(locator, 8);
    if (at < 0 || at + 56 > size) throw const ZipListingException('not-zip');
    final ByteData record = ByteData.sublistView(
      await _readFully(readAt, at, 56, window),
    );
    if (record.lengthInBytes < 56 ||
        record.getUint32(0, Endian.little) != _kEnd64Signature) {
      throw const ZipListingException('not-zip');
    }
    count = _uint64(record, 32);
    directorySize = _uint64(record, 40);
    directoryOffset = _uint64(record, 48);
  }
  if (directorySize > maxDirectoryBytes) {
    throw const ZipListingException('too-large');
  }
  if (directoryOffset < 0 || directoryOffset + directorySize > size) {
    throw const ZipListingException('not-zip');
  }
  final Uint8List directory = await _readFully(
    readAt,
    directoryOffset,
    directorySize,
    window,
  );
  final List<ZipArchiveEntry> entries = parseZipDirectory(directory);
  if (entries.length < count) throw const ZipListingException('not-zip');
  return entries;
}

/// 解析 ZIP 中央目录字节流为条目列表。
List<ZipArchiveEntry> parseZipDirectory(Uint8List directory) {
  final ByteData data = ByteData.sublistView(directory);
  final List<ZipArchiveEntry> entries = <ZipArchiveEntry>[];
  int at = 0;
  while (at + 46 <= directory.length &&
      data.getUint32(at, Endian.little) == _kEntrySignature) {
    final int flags = data.getUint16(at + 8, Endian.little);
    int packed = data.getUint32(at + 20, Endian.little);
    int size = data.getUint32(at + 24, Endian.little);
    final int nameLength = data.getUint16(at + 28, Endian.little);
    final int extraLength = data.getUint16(at + 30, Endian.little);
    final int commentLength = data.getUint16(at + 32, Endian.little);
    final int nameStart = at + 46;
    final int extraStart = nameStart + nameLength;
    final int next = extraStart + extraLength + commentLength;
    if (next > directory.length) break;
    final Uint8List rawName = Uint8List.sublistView(
      directory,
      nameStart,
      extraStart,
    );
    String? unicodeName;
    int field = extraStart;
    while (field + 4 <= extraStart + extraLength) {
      final int id = data.getUint16(field, Endian.little);
      final int length = data.getUint16(field + 2, Endian.little);
      final int body = field + 4;
      if (body + length > extraStart + extraLength) break;
      if (id == 0x0001) {
        int read = body;
        if (size == 0xffffffff && read + 8 <= body + length) {
          size = _uint64(data, read);
          read += 8;
        }
        if (packed == 0xffffffff && read + 8 <= body + length) {
          packed = _uint64(data, read);
        }
      } else if (id == 0x7075 && length > 5 && data.getUint8(body) == 1) {
        if (data.getUint32(body + 1, Endian.little) == getCrc32(rawName)) {
          unicodeName = utf8.decode(
            Uint8List.sublistView(directory, body + 5, body + length),
            allowMalformed: true,
          );
        }
      }
      field = body + length;
    }
    final String name =
        unicodeName ?? _decodeName(rawName, utf8Flag: (flags & 0x0800) != 0);
    final String cleanPath = name.replaceAll('\\', '/').replaceFirst(
      RegExp(r'^/+'),
      '',
    );
    if (cleanPath.isNotEmpty) {
      entries.add(
        ZipArchiveEntry(
          path: cleanPath,
          size: size,
          packed: packed,
          encrypted: (flags & 0x0001) != 0,
        ),
      );
    }
    at = next;
  }
  return entries;
}

/// 列出压缩包中指定目录 [currentDir] 下的直接子目录与子文件（目录在前、按名排序）。
List<ZipTreeItem> listZipDirectoryChildren(
  List<ZipArchiveEntry> entries,
  String currentDir,
) {
  final String prefix = currentDir.isEmpty
      ? ''
      : (currentDir.endsWith('/') ? currentDir : '$currentDir/');
  final Map<String, int> folderCounts = <String, int>{};
  final List<ZipTreeItem> files = <ZipTreeItem>[];
  for (final ZipArchiveEntry entry in entries) {
    if (!entry.path.startsWith(prefix)) continue;
    final String rest = entry.path.substring(prefix.length);
    if (rest.isEmpty) continue;
    final int slash = rest.indexOf('/');
    if (slash >= 0) {
      final String folderName = rest.substring(0, slash);
      if (folderName.isNotEmpty) {
        folderCounts[folderName] =
            (folderCounts[folderName] ?? 0) + (entry.isFolder ? 0 : 1);
      }
    } else if (!entry.isFolder) {
      files.add(
        ZipTreeItem(
          name: rest,
          fullPath: entry.path,
          isFolder: false,
          size: entry.size,
          encrypted: entry.encrypted,
          entry: entry,
        ),
      );
    }
  }
  final List<ZipTreeItem> folders = <ZipTreeItem>[
    for (final MapEntry<String, int> f in folderCounts.entries)
      ZipTreeItem(
        name: f.key,
        fullPath: '$prefix${f.key}',
        isFolder: true,
        childCount: f.value,
      ),
  ]..sort((ZipTreeItem a, ZipTreeItem b) => a.name.compareTo(b.name));
  files.sort((ZipTreeItem a, ZipTreeItem b) => a.name.compareTo(b.name));
  return <ZipTreeItem>[...folders, ...files];
}

/// 按文件名/路径关键字即时搜索压缩包内的文件条目。
List<ZipArchiveEntry> searchZipEntries(
  List<ZipArchiveEntry> entries,
  String query,
) {
  final String q = query.trim().toLowerCase();
  if (q.isEmpty) return const <ZipArchiveEntry>[];
  return entries
      .where(
        (ZipArchiveEntry e) => !e.isFolder && e.path.toLowerCase().contains(q),
      )
      .toList(growable: false);
}

String _decodeName(Uint8List raw, {required bool utf8Flag}) {
  if (utf8Flag) return utf8.decode(raw, allowMalformed: true);
  try {
    return utf8.decode(raw);
  } on FormatException {
    return String.fromCharCodes(
      raw.map((int b) => b < 0x80 ? b : _kCp437High.codeUnitAt(b - 0x80)),
    );
  }
}

const String _kCp437High =
    'ÇüéâäàåçêëèïîìÄÅÉæÆôöòûùÿÖÜ¢£¥₧ƒáíóúñÑªº¿⌐¬½¼¡«»'
    '░▒▓│┤╡╢╖╕╣║╗╝╜╛┐└┴┬├─┼╞╟╚╔╩╦╠═╬╧╨╤╥╙╘╒╓╫╪┘┌█▄▌▐▀'
    'αßΓπΣσµτΦΘΩδ∞φε∩≡±≥≤⌠⌡÷≈°∙·√ⁿ²■\u00a0';

int _uint64(ByteData data, int at) =>
    data.getUint32(at, Endian.little) +
    data.getUint32(at + 4, Endian.little) * 0x100000000;

Future<Uint8List> _readFully(
  ZipReadAt readAt,
  int offset,
  int length,
  int window,
) async {
  if (length <= 0) return Uint8List(0);
  final BytesBuilder out = BytesBuilder(copy: false);
  int at = offset;
  final int stop = offset + length;
  while (at < stop) {
    final Uint8List chunk = await readAt(at, min(window, stop - at));
    if (chunk.isEmpty) break;
    out.add(chunk);
    at += chunk.length;
  }
  return out.takeBytes();
}
