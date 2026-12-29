import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart'
    show CompressionType, InputMemoryStream, ZipDirectory;
import 'package:crypto/crypto.dart' show sha256;
import 'package:image/image.dart' as image;

import '../../core/partner/partner_attachment_mime.dart';
import 'partner_link_base.dart';

typedef PartnerAttachmentInfo = ({
  String name,
  String mime,
  int size,
  String digest,
});

/// 普通电脑对话只带用户选中的原件。没有路径、资料库编号、预览文字或工具参数。
final class PartnerChatAttachment {
  PartnerChatAttachment._(this.name, this.mime, this.bytes)
    : digest = sha256.convert(bytes).toString();

  // 旧端内联预算也用于限制纯文本总量。工作簿与电脑读表器的输入上限一致。
  static const maxBytes = 256 * 1024;
  static const maxWorkbookBytes = 1024 * 1024;
  static const maxBatchBytes = 10 * 1024 * 1024;
  static const maxPixels = 64 * 1024 * 1024;
  static const maxSide = 12288;
  static const maxCount = 4;
  static const limits = '每条最多 4 个附件，合计 10 MiB，单份 XLSX 1 MiB，文本合计 256 KiB';
  static const pictureRejected = '带图请求未被接受，请核对图片支持或移除图片再发。';
  static const workbookMime = PartnerAttachmentMime.workbookMime;

  final String name, mime, digest;
  final Uint8List bytes;
  bool get isImage => mime.startsWith('image/');

  static final _unsafe = RegExp(
    r'[\x00-\x1f\x7f-\x9f\\/:*?"<>|\u2028-\u202e\u2066-\u2069]',
  );

  /// 系统选择器偶尔返回通用 MIME。线上只允许经原件校验后的规范值。
  factory PartnerChatAttachment.pick(String name, String mime, Uint8List data) {
    final expected = _type(name, data.length);
    if (!PartnerAttachmentMime.accepts(expected, mime)) {
      partnerLinkInvalid('文件类型和扩展名不一致，请重新选择原件');
    }
    final bytes = Uint8List.fromList(data).asUnmodifiableView();
    try {
      if (expected == workbookMime) {
        _workbook(bytes);
      } else if (expected.startsWith('image/')) {
        _picture(bytes, png: expected == 'image/png');
      } else {
        final text = utf8.decode(bytes);
        if (text.trim().isEmpty ||
            RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]').hasMatch(text)) {
          throw const FormatException();
        }
      }
    } on Object {
      partnerLinkInvalid('无法核实文件内容，请选择完整、格式正确的原件');
    }
    return PartnerChatAttachment._(name, expected, bytes);
  }

  static String _type(String name, int size) {
    if (size <= 0 || size > maxBatchBytes) partnerLinkInvalid(limits);
    final dot = name.lastIndexOf('.');
    if (dot < 1 ||
        name.startsWith('.') ||
        name.length > 128 ||
        name.trim() != name ||
        _unsafe.hasMatch(name) ||
        utf8.decode(utf8.encode(name)) != name) {
      partnerLinkInvalid('请使用不带路径和特殊符号的文件名');
    }
    final expected = PartnerAttachmentMime
        .byExtension[name.substring(dot + 1).toLowerCase()];
    if (expected == null) {
      partnerLinkInvalid('支持 JPG、PNG、XLSX、CSV、TSV 和 UTF-8 文本或 Markdown');
    }
    if ((expected.startsWith('text/') && size > maxBytes) ||
        (expected == workbookMime && size > maxWorkbookBytes)) {
      partnerLinkInvalid(limits);
    }
    return expected;
  }

  static void _picture(Uint8List bytes, {required bool png}) {
    final image.Decoder decoder = png
        ? image.PngDecoder(maxPixels: maxPixels)
        : image.JpegDecoder(maxPixels: maxPixels);
    if (!decoder.isValidFile(bytes)) throw const FormatException();
    final info = decoder.startDecode(bytes);
    final end = ByteData.sublistView(bytes);
    if (info == null ||
        info.width <= 0 ||
        info.height <= 0 ||
        info.width > maxSide ||
        info.height > maxSide ||
        info.width * info.height > maxPixels ||
        (png
            ? end.getUint32(bytes.length - 8) != 0x49454e44 ||
                  end.getUint32(bytes.length - 4) != 0xae426082
            : end.getUint16(bytes.length - 2) != 0xffd9)) {
      throw const FormatException();
    }
  }

  // 只检查容器类型，不解压到磁盘。能否读取首表由电脑的有界工作簿解析器判断。
  static void _workbook(Uint8List bytes) {
    if (ByteData.sublistView(bytes).getUint32(0) != 0x504b0304) {
      throw const FormatException();
    }
    final names = <String>{};
    for (final entry in ZipDirectory().headers(
      InputMemoryStream(bytes),
      verify: true,
    )) {
      final name = entry.filename;
      if (names.length >= 1024 ||
          name.length > 512 ||
          !names.add(name) ||
          name.startsWith('/') ||
          name.contains('\\') ||
          name.contains(':') ||
          name.split('/').contains('..') ||
          entry.generalPurposeBitFlag.isOdd ||
          name.toLowerCase().endsWith('vbaproject.bin')) {
        throw const FormatException();
      }
      if (name == '[Content_Types].xml') {
        final file = entry.file;
        if (file == null ||
            entry.uncompressedSize <= 0 ||
            entry.uncompressedSize > maxBytes ||
            file.uncompressedSize != entry.uncompressedSize ||
            file.flags.isOdd ||
            (file.compressionMethod != CompressionType.none &&
                file.compressionMethod != CompressionType.deflate)) {
          throw const FormatException();
        }
        file.verify = true;
        final manifest = utf8.decode(file.getStream().toUint8List());
        if (!manifest.contains('/xl/workbook.xml') ||
            !manifest.contains('$workbookMime.main+xml') ||
            manifest.contains('macroEnabled')) {
          throw const FormatException();
        }
      }
    }
    if (!names.containsAll(const {
          '[Content_Types].xml',
          'xl/workbook.xml',
          'xl/_rels/workbook.xml.rels',
        }) ||
        !names.any(
          (name) => name.startsWith('xl/worksheets/') && name.endsWith('.xml'),
        )) {
      throw const FormatException();
    }
  }

  Map<String, Object?> get metadata => {
    'name': name,
    'mime': mime,
    'size': bytes.length,
    'sha256': digest,
  };

  Map<String, Object?> toWire() => {...metadata, 'data': base64Encode(bytes)};

  static int _budget(Iterable<({String mime, int size})> parts) {
    var total = 0;
    var text = 0;
    for (final part in parts) {
      total += part.size;
      if (part.mime.startsWith('text/')) text += part.size;
      if (total > maxBatchBytes || text > maxBytes) partnerLinkInvalid(limits);
    }
    return total;
  }

  static int checkBatch(List<PartnerChatAttachment> files) {
    if (files.isEmpty || files.length > maxCount) partnerLinkInvalid(limits);
    return _budget(files.map((f) => (mime: f.mime, size: f.bytes.length)));
  }

  // 先校验整份清单，收件方再按文件分配空间。只有新传输才允许清单与内容分开。
  static List<PartnerAttachmentInfo> manifest(Object? value) {
    if (value is! List || value.isEmpty || value.length > maxCount) {
      partnerLinkInvalid();
    }
    final entries = <PartnerAttachmentInfo>[];
    for (final raw in value) {
      final map = partnerLinkObject(raw, const {
        'name',
        'mime',
        'size',
        'sha256',
      });
      final name = map['name'];
      final mime = map['mime'];
      final size = map['size'];
      final digest = map['sha256'];
      if (name is! String ||
          size is! int ||
          mime is! String ||
          mime != _type(name, size) ||
          digest is! String ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(digest)) {
        partnerLinkInvalid();
      }
      entries.add((name: name, mime: mime, size: size, digest: digest));
    }
    final total = _budget(entries.map((e) => (mime: e.mime, size: e.size)));
    if (total <= maxBytes) partnerLinkInvalid();
    return List.unmodifiable(entries);
  }

  static List<PartnerChatAttachment> decode(
    Object? value, {
    bool draft = false,
  }) {
    // 仅进程内经分片校验后能拿到原件对象。旧版设备 JSON 仍只能内联小附件。
    if (value is List<PartnerChatAttachment>) {
      checkBatch(value);
      return List.unmodifiable(value);
    }
    if (value is! List || value.isEmpty || value.length > maxCount) {
      partnerLinkInvalid();
    }
    var remaining = draft ? maxBatchBytes : maxBytes;
    final files = <PartnerChatAttachment>[];
    for (final raw in value) {
      final map = partnerLinkObject(raw, const {
        'name',
        'mime',
        'size',
        'sha256',
        'data',
      });
      final name = map['name'];
      final mime = map['mime'];
      final size = map['size'];
      final data = map['data'];
      if (name is! String ||
          mime is! String ||
          size is! int ||
          size <= 0 ||
          size > remaining ||
          data is! String ||
          data.length != ((size + 2) ~/ 3) * 4) {
        partnerLinkInvalid();
      }
      try {
        final bytes = base64Decode(data);
        if (bytes.length != size || base64Encode(bytes) != data) {
          partnerLinkInvalid();
        }
        final file = PartnerChatAttachment.pick(name, mime, bytes);
        if (mime != file.mime || file.digest != map['sha256']) {
          partnerLinkInvalid();
        }
        remaining -= bytes.length;
        files.add(file);
      } on FormatException {
        partnerLinkInvalid();
      }
    }
    checkBatch(files);
    return List.unmodifiable(files);
  }

  /// 会话取自已认证的通道。文件顺序、同名文件和正文都是本条回执的一部分。
  static String requestDigest({
    required String sessionId,
    required String persona,
    required String operationId,
    required int version,
    required String text,
    required List<PartnerChatAttachment> files,
  }) => sha256
      .convert(
        utf8.encode(
          jsonEncode([
            'desktop.chat.send/1',
            sessionId,
            persona,
            operationId,
            version,
            text,
            for (final file in files) file.metadata,
          ]),
        ),
      )
      .toString();
}
