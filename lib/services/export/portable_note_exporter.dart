/// 单篇 Markdown 离线导出。只依赖 Dart 和项目已有的文件、压缩与摘要库。
///
/// attachments 只传这篇笔记获准使用的原件。正文用 PortableNoteAttachment.uri
/// 生成链接目标，例如 ![图注](attachment://photo)。未在正文出现的附件列在篇末。
/// 已有目录结构的配套文件可指定 relativePath，保留 HTML 内部链接，不扫描相邻目录。
///
/// 先调用 plan，向用户列出 missing。默认 export 拒绝残缺包。用户同意后可指定
/// allowPartial，或重新用 withMaterials: false 准备纯正文。默认输出独立目录，
/// zip: true 在有原件时输出 ZIP，没有原件时直接取 markdownPath。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive_io.dart' show ZipFileEncoder;
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

part 'portable_note_markdown.dart';
part 'portable_note_assets.dart';

class PortableNoteAttachment {
  const PortableNoteAttachment({
    required this.id,
    required this.originalName,
    required this.path,
    this.label = '',
    this.relativePath = '',
    this.mediaType = '',
    this.expectedSha256 = '',
    this.expectedSize = 0,
  });

  final String id;
  final String originalName;
  final String label;

  /// 由调用方解析、授权的本机文件路径。空串表示原件暂不可用。
  final String path;

  /// 例如 assets/01-symbol.png。指定路径的原件按此位置保存。
  final String relativePath;
  final String mediaType;
  final String expectedSha256;
  final int expectedSize;

  static String uri(String id) => 'attachment://${Uri.encodeComponent(id)}'
      .replaceAll('(', '%28')
      .replaceAll(')', '%29');

  static String markdownLink(String id, String label, {required bool image}) {
    final text = _escapeLabel(
      label.trim().isEmpty ? (image ? '图片' : '文件') : label,
    );
    return "${image ? '!' : ''}[$text](${uri(id)})";
  }

  /// 用导出时相同的规则区分正文链接与代码示例。返回位置只用于排版，
  /// 调用方仍必须按本篇引用关系或本次主动选择查找资料。
  static Iterable<({int start, int end, String id, String label, bool image})>
  inlineReferences(String body) sync* {
    final parsed = _NoteLinks(body, const {});
    for (final link in parsed._links) {
      if (!link.explicit || (link.marker != '!' && link.marker != '')) continue;
      yield (
        start: link.start,
        end: link.end,
        id: link.id,
        label: link.label
            .replaceAll(r'\[', '[')
            .replaceAll(r'\]', ']')
            .replaceAll(r'\\', r'\'),
        image: link.marker == '!',
      );
    }
  }

  /// 引用式 Markdown、HTML 等位置仍在使用时，删除单处插图不能摘掉原件。
  static Set<String> referenceIds(String body) => {
    for (final link in _NoteLinks(body, const {})._links)
      if (link.explicit) link.id,
  };

  String get _title => label.trim().isEmpty ? originalName : label.trim();
}

class NoteSharePlan {
  const NoteSharePlan({
    required this.code,
    this.markdown = '',
    this.title = '',
    this.materials = const [],
    this.missing = const [],
    this.materialsSkipped = false,
    this.recoverableHashes = const {},
    this.recoverableSizes = const {},
    this.restoredNames = const {},
    this.legacyShare = false,
    this.sourceFingerprint = '',
  });

  final String code;
  final String markdown;
  final String title;
  final List<NoteShareMaterial> materials;
  final List<String> missing;
  final bool materialsSkipped;
  final Set<String> recoverableHashes;
  final Map<String, int> recoverableSizes;

  /// 需向用户展示的原名与恢复出的网页配套文件名。
  final Map<String, String> restoredNames;
  final bool legacyShare;
  final String sourceFingerprint;

  bool get ok => code == 'ok';
  bool get hasMaterials => materials.isNotEmpty;

  /// 确认期间正文、附件或缺件发生变化，须重新展示。
  bool sameDeliveryAs(NoteSharePlan other) =>
      ok &&
      other.ok &&
      sourceFingerprint == other.sourceFingerprint &&
      title == other.title &&
      markdown == other.markdown &&
      materials.length == other.materials.length &&
      materials.asMap().entries.every((e) {
        final a = e.value;
        final b = other.materials[e.key];
        return a.id == b.id &&
            a.sha256 == b.sha256 &&
            a.entryName == b.entryName;
      });
}

class NoteShareMaterial {
  const NoteShareMaterial({
    required this.title,
    required this.path,
    required this.entryName,
    this.id = '',
    this.originalName = '',
    this.mediaType = '',
    this.size = 0,
    this.sha256 = '',
    this.recoveredBytes,
  });

  final String id;
  final String title;
  final String path;
  final String entryName;
  final String originalName;
  final String mediaType;
  final int size;
  final String sha256;
  final Uint8List? recoveredBytes;

  Map<String, Object> _manifestEntry() => {
    'path': entryName,
    'originalName': originalName,
    'mediaType': mediaType,
    'label': title,
    'size': size,
    'sha256': sha256,
  };
}

class NoteShareExport {
  const NoteShareExport({
    required this.code,
    this.directory,
    this.markdownPath,
    this.zipPath,
    this.missing = const [],
  });

  final String code;
  final String? directory;
  final String? markdownPath;
  final String? zipPath;
  final List<String> missing;

  bool get ok => code == 'ok';
}

class PortableNoteExporter {
  const PortableNoteExporter();

  /// 文件选择器已授权的路径。仅返回缺件的校验值，不对资料库做任何写入。
  /// 未登记大小时沿用原生选择器临时复制上限，已知大小时只读匹配的文件。
  static Future<String?> verifyRecovery(NoteSharePlan plan, String path) async {
    if (path.isEmpty || plan.recoverableHashes.isEmpty) return null;
    final info = await _fingerprint(
      path,
      null,
      allowedSizes: {
        for (final hash in plan.recoverableHashes)
          plan.recoverableSizes[hash] ?? 0,
      },
    );
    if (info == null || !plan.recoverableHashes.contains(info.hash)) {
      return null;
    }
    final expected = plan.recoverableSizes[info.hash] ?? 0;
    if (expected > 0 && expected != info.size) return null;
    return info.hash;
  }

  Future<NoteSharePlan> plan({
    required String title,
    required String body,
    required Iterable<PortableNoteAttachment> attachments,
    bool withMaterials = true,
    bool legacyShare = false,
    Map<String, Uint8List> recovered = const {},
    Map<String, String> recoveredPaths = const {},
  }) async {
    final sources = <String, PortableNoteAttachment>{};
    final used = <String>{};
    final dir = legacyShare ? '附件' : 'assets';
    for (final source in attachments) {
      if (source.id.isEmpty || source.id.contains('\x00')) {
        return const NoteSharePlan(code: 'invalid_attachment');
      }
      final previous = sources[source.id];
      if (previous != null) {
        if (previous.path != source.path ||
            previous.expectedSha256 != source.expectedSha256 ||
            previous.relativePath != source.relativePath) {
          return const NoteSharePlan(code: 'conflicting_attachment');
        }
        continue;
      }
      sources[source.id] = source;
      final pinned = source.relativePath;
      if (pinned.isNotEmpty &&
          (!_validAssetPath(pinned, 'assets') ||
              !used.add(
                pinned.replaceFirst('assets/', '$dir/').toLowerCase(),
              ))) {
        return const NoteSharePlan(code: 'invalid_asset_path');
      }
    }
    var links = _NoteLinks(body, sources);
    final verified = <String, ({int size, String hash})>{};
    if (withMaterials) {
      for (final item in sources.values) {
        final expected = item.expectedSha256.toLowerCase();
        final canRecover = _isDigest(expected);
        final path = canRecover ? recoveredPaths[expected] : null;
        final bytes = canRecover ? recovered[expected] : null;
        final fingerprint = await _fingerprint(
          path ?? item.path,
          bytes,
          allowedSizes: path != null ? {item.expectedSize} : null,
        );
        if (fingerprint == null ||
            (expected.isNotEmpty && fingerprint.hash != expected) ||
            (item.expectedSize > 0 && fingerprint.size != item.expectedSize)) {
          continue;
        }
        verified[item.id] = fingerprint;
      }
    }
    final bundle = await _numberedAssets(
      links,
      sources,
      verified,
      recovered,
      recoveredPaths,
    );
    if (bundle.names.isNotEmpty) {
      used.addAll(
        bundle.names.values.map(
          (e) => e.replaceFirst('assets/', '$dir/').toLowerCase(),
        ),
      );
      links = _NoteLinks(
        body,
        sources,
        aliases: {
          for (final item in bundle.names.entries) item.value: item.key,
        },
      );
    }
    final restoredNames = <String, String>{};
    final materialById = <String, NoteShareMaterial>{};
    final byDigest = <String, NoteShareMaterial>{};
    final missing = <String>[...bundle.missing];
    final recoverableSizes = <String, int>{};
    final recoverable = <String>{};
    final labels = <String>{};
    for (final id in {...links.labels.keys, ...sources.keys}) {
      final source = sources[id];
      final text = links.labels[id] ?? '';
      final label = text.isNotEmpty ? text : source?._title ?? '';
      final displayName = uniqueEntryName(
        label.isEmpty ? '未命名资料' : label,
        labels,
      );
      if (source == null || !withMaterials) {
        missing.add(displayName);
        continue;
      }
      final expected = source.expectedSha256.toLowerCase();
      final bytes = _isDigest(expected) ? recovered[expected] : null;
      final fingerprint = verified[id];
      if (fingerprint == null) {
        if (_isDigest(expected)) {
          recoverable.add(expected);
          recoverableSizes[expected] = source.expectedSize;
        }
        missing.add(displayName);
        continue;
      }

      // 显式指定的配套路径不能合并，否则 HTML 内的相对引用会断开。
      final known = byDigest[fingerprint.hash];
      if (known != null &&
          source.relativePath.isEmpty &&
          !bundle.names.containsKey(id)) {
        materialById[id] = known;
        continue;
      }
      final original = p.windows.basename(source.originalName.trim());
      final name = original.isEmpty
          ? shareSafeFileName(source._title)
          : original;
      final restored = bundle.names[id];
      final pinned = restored ?? source.relativePath;
      final entry = pinned.isNotEmpty
          ? (legacyShare ? pinned.replaceFirst('assets/', '附件/') : pinned)
          : uniqueEntryName('$dir/${shareSafeFileName(name)}', used);
      if (restored != null &&
          source.relativePath.isEmpty &&
          p.posix.basename(restored) != name) {
        restoredNames[displayName] = p.posix.basename(restored);
      }
      final material = NoteShareMaterial(
        id: id,
        title: displayName,
        path: _isDigest(expected)
            ? recoveredPaths[expected] ?? source.path
            : source.path,
        entryName: entry,
        originalName: name,
        mediaType: source.mediaType.isEmpty
            ? _mediaType(name)
            : source.mediaType,
        sha256: fingerprint.hash,
        size: fingerprint.size,
        recoveredBytes: bytes,
      );
      materialById[id] = material;
      byDigest[fingerprint.hash] = material;
    }

    final materials = materialById.values.toSet();
    final inline = {for (final id in links.labels.keys) materialById[id]};
    final skipped = !withMaterials && missing.isNotEmpty;
    final markdown = _renderNote(
      title: title,
      body: links.rewrite(materialById, legacyShare: legacyShare),
      tail: materials.where((m) => !inline.contains(m)),
      missing: missing,
      missingByChoice: skipped,
      legacyShare: legacyShare,
    );
    return NoteSharePlan(
      code: 'ok',
      title: title,
      markdown: markdown,
      materials: List.unmodifiable(materials),
      missing: List.unmodifiable(missing),
      recoverableHashes: Set.unmodifiable(recoverable),
      recoverableSizes: Map.unmodifiable(recoverableSizes),
      restoredNames: Map.unmodifiable(restoredNames),
      sourceFingerprint: sha256
          .convert(
            utf8.encode(
              jsonEncode([
                title,
                body,
                legacyShare,
                for (final item in sources.values)
                  [
                    item.id,
                    item.label,
                    item.originalName,
                    item.expectedSha256,
                    item.expectedSize,
                    item.relativePath,
                  ],
              ]),
            ),
          )
          .toString(),
      materialsSkipped: skipped,
      legacyShare: legacyShare,
    );
  }

  /// 兼容已准备好分享材料的调用方，沿用相同的链接处理和篇末附件规则。
  static String renderShare({
    required String body,
    required List<NoteShareMaterial> materials,
    String? title,
    List<String> missing = const [],
    bool missingByChoice = false,
  }) {
    final byId = {
      for (final m in materials) m.id.isEmpty ? m.entryName : m.id: m,
    };
    final links = _NoteLinks(body, {
      for (final e in byId.entries)
        e.key: PortableNoteAttachment(
          id: e.key,
          path: e.value.path,
          originalName: e.value.originalName,
          relativePath: e.value.entryName,
          label: e.value.title,
        ),
    });
    final rewritten = links.rewrite(byId, legacyShare: true);
    if (title == null) return rewritten;
    return _renderNote(
      title: title,
      body: rewritten,
      tail: byId.entries
          .where((e) => !links.labels.containsKey(e.key))
          .map((e) => e.value),
      missing: missing,
      missingByChoice: missingByChoice,
      legacyShare: true,
    );
  }

  Future<NoteShareExport> export({
    required NoteSharePlan plan,
    required String parentDir,
    bool zip = false,
    bool allowPartial = false,
  }) async {
    NoteShareExport failure(String code) =>
        NoteShareExport(code: code, missing: plan.missing);
    if (!plan.ok) return failure(plan.code);
    if (!allowPartial && !plan.materialsSkipped && plan.missing.isNotEmpty) {
      return failure('missing_materials');
    }
    final folder = plan.legacyShare ? '附件' : 'assets';
    final paths = <String>{};
    for (final m in plan.materials) {
      if (!_validAssetPath(m.entryName, folder) ||
          !paths.add(m.entryName.toLowerCase())) {
        return failure('invalid_asset_path');
      }
    }
    final base = shareSafeFileName(plan.title);
    final asZip = zip && plan.hasMaterials;
    final noteName = '$base.md';
    Directory? own;
    bool done = false;
    try {
      // 不清空已有同名目录。失败时仅清理本次独占的目录。
      final parent = await Directory(parentDir).create(recursive: true);
      own = await parent.createTemp('$base-');
      final dir = asZip
          ? await Directory(p.join(own.path, 'contents')).create()
          : own;
      final md = await File(p.join(dir.path, noteName))
          .writeAsString(plan.markdown, flush: true);
      for (final material in plan.materials) {
        final target = File(
          p.joinAll([dir.path, ...material.entryName.split('/')]),
        );
        await target.parent.create(recursive: true);
        final bytes = material.recoveredBytes;
        if (bytes != null) {
          await target.writeAsBytes(bytes, flush: true);
        } else {
          final input = File(material.path);
          if (await FileSystemEntity.type(input.path, followLinks: false) !=
                  FileSystemEntityType.file ||
              await input.length() != material.size) {
            return failure('material_changed');
          }
          await input.openRead(0, material.size).pipe(target.openWrite());
        }
        final actual = await _fingerprint(target.path, null);
        if (actual?.hash != material.sha256 || actual?.size != material.size) {
          return failure('material_changed');
        }
      }
      if (plan.hasMaterials) {
        final manifest = {
          'version': 1,
          'note': noteName,
          'title': plan.title,
          'attachments': [
            for (final item in plan.materials) item._manifestEntry(),
          ],
          if (plan.missing.isNotEmpty) 'missing': plan.missing,
        };
        await File(p.join(dir.path, 'manifest.json')).writeAsString(
          const JsonEncoder.withIndent('  ').convert(manifest),
          flush: true,
        );
      }
      if (asZip) {
        final path = p.join(own.path, '$base.zip');
        await ZipFileEncoder().zipDirectory(
          dir,
          filename: path,
          followLinks: false,
        );
        await dir.delete(recursive: true);
        done = true;
        return NoteShareExport(
          code: 'ok',
          zipPath: path,
          missing: plan.missing,
        );
      }
      done = true;
      return NoteShareExport(
        code: 'ok',
        directory: dir.path,
        markdownPath: md.path,
        missing: plan.missing,
      );
    } on Exception {
      return failure('write_failed');
    } finally {
      if (!done && own != null) {
        try {
          await own.delete(recursive: true);
        } on FileSystemException {
          // 清理失败不覆盖原始失败原因。
        }
      }
    }
  }
}

bool _isDigest(String s) => RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(s);

Future<({int size, String hash})?> _fingerprint(
  String path,
  Uint8List? bytes, {
  Set<int>? allowedSizes,
}) async {
  if (bytes != null) {
    return bytes.isEmpty
        ? null
        : (size: bytes.length, hash: sha256.convert(bytes).toString());
  }
  if (path.isEmpty) return null;
  try {
    final file = File(path);
    if (await FileSystemEntity.type(path, followLinks: false) !=
        FileSystemEntityType.file) {
      return null;
    }
    final size = await file.length();
    if (size <= 0) return null;
    if (allowedSizes != null &&
        !allowedSizes.contains(size) &&
        !(allowedSizes.contains(0) && size <= 256 * 1024 * 1024)) {
      return null;
    }
    final digest = await sha256.bind(file.openRead(0, size)).single;
    if (await file.length() != size) return null;
    return (size: size, hash: digest.toString());
  } on FileSystemException {
    return null;
  }
}

bool _validAssetPath(String path, String dir) {
  final parts = path.split('/');
  return parts.length > 1 &&
      parts.first == dir &&
      parts
          .skip(1)
          .every(
            (s) =>
                s.isNotEmpty &&
                s == _cleanFileName(s) &&
                utf8.encode(s).length <= 255,
          );
}

/// 保留中文和扩展名，规避路径分隔符、Windows 设备名和目录穿越。
String _cleanFileName(String raw) {
  final cleaned = raw
      .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1F]'), '_')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim()
      .replaceFirst(RegExp(r'[. ]+$'), '');
  if (cleaned.isEmpty) return '未命名';
  final reserved = RegExp(
    r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)',
    caseSensitive: false,
  );
  return reserved.hasMatch(cleaned) ? '_$cleaned' : cleaned;
}

String shareSafeFileName(String raw) {
  final name = _cleanFileName(raw);
  if (name.length <= 80) return name;
  final ext = p.posix.extension(name);
  final suffix = ext.length <= 16 ? ext : '';
  final stem = name.substring(0, 80 - suffix.length);
  return _cleanFileName(
    stem.replaceFirst(RegExp(r'[\uD800-\uDBFF]$'), '') + suffix,
  );
}

/// 调用方传入的集合存储忽略大小写后的键，确保换到 Windows 仍不互相覆盖。
String uniqueEntryName(String name, Set<String> used) {
  if (used.add(name.toLowerCase())) return name;
  final ext = p.posix.extension(name);
  final stem = name.substring(0, name.length - ext.length);
  for (int i = 2; ; i++) {
    final candidate = '$stem ($i)$ext';
    if (used.add(candidate.toLowerCase())) return candidate;
  }
}

String _mediaType(String name) => switch (p.posix
    .extension(name)
    .toLowerCase()) {
  '.png' => 'image/png',
  '.jpg' || '.jpeg' => 'image/jpeg',
  '.webp' => 'image/webp',
  '.gif' => 'image/gif',
  '.bmp' => 'image/bmp',
  '.heic' => 'image/heic',
  '.heif' => 'image/heif',
  '.svg' => 'image/svg+xml',
  '.avif' => 'image/avif',
  '.tif' || '.tiff' => 'image/tiff',
  '.pdf' => 'application/pdf',
  '.doc' => 'application/msword',
  '.docx' =>
    'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
  '.xls' => 'application/vnd.ms-excel',
  '.xlsx' =>
    'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
  '.ppt' => 'application/vnd.ms-powerpoint',
  '.pptx' =>
    'application/vnd.openxmlformats-officedocument.presentationml.presentation',
  '.html' || '.htm' => 'text/html',
  '.md' => 'text/markdown',
  '.txt' => 'text/plain',
  '.csv' => 'text/csv',
  '.json' => 'application/json',
  '.zip' => 'application/zip',
  '.mp3' => 'audio/mpeg',
  '.mp4' => 'video/mp4',
  _ => 'application/octet-stream',
};
