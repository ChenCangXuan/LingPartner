import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../services/export/portable_note_exporter.dart';

/// 窗口与后台之间只传本篇附件身份、原名、大小和摘要，不传路径。
class DesktopNoteFile {
  const DesktopNoteFile(this.id, this.name, this.size, this.hash);

  static const chunkSize = 32768;
  static const maxBytes = 32 * 1024 * 1024;
  static const maxCount = 32;

  final String id, name, hash;
  final int size;

  bool get image => const {
    '.png',
    '.jpg',
    '.jpeg',
    '.webp',
    '.gif',
    '.bmp',
    '.heic',
    '.heif',
    '.svg',
    '.avif',
    '.tif',
    '.tiff',
  }.contains(p.extension(name).toLowerCase());

  String get kind => image
      ? 'image'
      : switch (p.extension(name).toLowerCase()) {
          '.pdf' => 'pdf',
          '.html' || '.htm' => 'html',
          _ => 'other',
        };

  bool matches(Uint8List bytes) =>
      size == bytes.length && hash == sha256.convert(bytes).toString();

  Map<String, Object?> get wire => {
    'id': id,
    'name': name,
    'size': size,
    'sha256': hash,
  };

  static DesktopNoteFile? parse(Object? raw, {bool missing = false}) {
    if (raw is! Map<String, Object?> || raw.length != 4) return null;
    final id = raw['id'],
        name = raw['name'],
        size = raw['size'],
        hash = raw['sha256'];
    if (id is! String ||
        !RegExp(r'^[a-zA-Z0-9_-]{1,128}$').hasMatch(id) ||
        name is! String ||
        name.trim().isEmpty ||
        name != name.trim() ||
        name.endsWith('.') ||
        utf8.encode(name).length > 255 ||
        RegExp(r'[\\/:*?"<>|\x00-\x1f]').hasMatch(name) ||
        RegExp(
          r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)',
          caseSensitive: false,
        ).hasMatch(name) ||
        size is! int ||
        hash is! String) {
      return null;
    }
    if (!(missing && size == 0 && hash.isEmpty) &&
        (size < 1 || !RegExp(r'^[a-f0-9]{64}$').hasMatch(hash))) {
      return null;
    }
    return DesktopNoteFile(id, name, size, hash);
  }

  static bool validList(Object? raw, {bool missing = false}) {
    if (raw is! List || raw.length > maxCount || (!missing && raw.isEmpty)) {
      return false;
    }
    final ids = <String>{};
    int total = 0;
    for (final value in raw) {
      final file = parse(value, missing: missing);
      if (file == null || !ids.add(file.id)) return false;
      total += file.size;
    }
    return missing || total <= maxBytes;
  }

  PortableNoteAttachment get attachment => PortableNoteAttachment(
    id: id,
    originalName: name,
    path: '',
    expectedSize: size,
    expectedSha256: hash,
  );

  String linkWithLabel(String text) {
    final label = text
        .replaceAll(r'\', r'\\')
        .replaceAll('[', r'\[')
        .replaceAll(']', r'\]');
    return '${image ? '!' : ''}[$label](${PortableNoteAttachment.uri(id)})';
  }
}

/// 用导出器识别有效链接，忽略代码示例。只给本篇已授权的项生成显示目标。
/// 不把正文中的路径、同名文件或一个裸 ID 当成访问凭证。
class DesktopNoteLinks {
  DesktopNoteLinks(
    String body,
    Iterable<DesktopNoteFile> files, {
    bool byIdOnly = false,
  }) {
    var prefix = 'note-asset/';
    int suffix = 0;
    while (body.contains(prefix)) {
      prefix = 'note-asset-$suffix/';
      suffix++;
    }
    final materials = <NoteShareMaterial>[];
    for (final file in files) {
      final key = '$prefix${materials.length}.bin';
      targets[key] = file;
      materials.add(
        NoteShareMaterial(
          id: file.id,
          title: file.name,
          originalName: byIdOnly ? '' : file.name,
          path: '',
          entryName: key,
        ),
      );
    }
    // 不改用户正文里自己写的同名提示。
    const skipped = '（未随包导出）';
    final placeholder = '${prefix}original';
    markdown = PortableNoteExporter.renderShare(
      body: body.replaceAll(skipped, placeholder),
      materials: materials,
    ).replaceAll(skipped, '（原件不可用）').replaceAll(placeholder, skipped);
    // 展示用的相对路径可由正文编码拼出，不能推断用户是否插入了某份原件。
    final explicit = byIdOnly
        ? PortableNoteAttachment.referenceIds(body)
        : null;
    for (final e in targets.entries) {
      if (explicit?.contains(e.value.id) ?? markdown.contains(e.key)) {
        inline.add(e.value.id);
      }
    }
  }

  late final String markdown;
  final targets = <String, DesktopNoteFile>{};
  final inline = <String>{};
}
