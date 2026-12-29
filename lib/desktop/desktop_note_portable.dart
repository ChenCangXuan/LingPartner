import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../services/export/portable_note_exporter.dart';
import 'desktop_note_file.dart';
import 'local_rpc_types.dart';

typedef DesktopNoteRequest = Future<RpcValues> Function(String, RpcValues);

/// 单份附在所选文字上，多个原件插在选区末尾。编辑器和阅读页共用稳定引用。
({String text, int caret}) insertDesktopNoteFiles(
  String body,
  int start,
  int end,
  List<DesktopNoteFile> picked, {
  Iterable<DesktopNoteFile> existing = const [],
}) {
  if (start < 0 || end < start || end > body.length) start = end = body.length;
  final used = <String>{};
  for (final file in existing) {
    uniqueEntryName(file.name, used);
  }
  final selected = body.substring(start, end);
  final useSelection =
      picked.length == 1 &&
      selected.trim().isNotEmpty &&
      !selected.contains('\n') &&
      !selected.contains('attachment://');
  final links = <String>[];
  for (final file in picked) {
    final label = useSelection ? selected : uniqueEntryName(file.name, used);
    links.add(file.linkWithLabel(label));
  }
  final offset = useSelection ? start : end;
  final added = links.join('\n\n');
  return (
    text: body.replaceRange(offset, end, added),
    caret: offset + added.length,
  );
}

/// 原件来自用户本次选择。草稿不保留源路径，也不在后台登记资料。
class DesktopPickedNoteFile {
  const DesktopPickedNoteFile(this.file, this.bytes);
  final DesktopNoteFile file;
  final Uint8List bytes;

  static Future<DesktopPickedNoteFile> pick(
    String path, {
    int remaining = DesktopNoteFile.maxBytes,
  }) async {
    if (await FileSystemEntity.type(path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw const FileSystemException('not_file');
    }
    final source = File(path);
    final size = await source.length();
    if (size < 1 || size > remaining) throw LocalRpcError.tooLarge;
    final bytes = await source
        .openRead(0, size)
        .fold<BytesBuilder>(
          BytesBuilder(copy: false),
          (b, part) => b..add(part),
        )
        .then((b) => b.takeBytes());
    if (bytes.length != size || await source.length() != size) {
      throw const FileSystemException('changed');
    }
    final file = DesktopNoteFile(
      const Uuid().v4(),
      p.basename(path),
      size,
      sha256.convert(bytes).toString(),
    );
    if (DesktopNoteFile.parse(file.wire) == null) {
      throw LocalRpcError.invalidParams;
    }
    return DesktopPickedNoteFile(file, bytes);
  }

  static List<DesktopPickedNoteFile> referenced(
    String body,
    List<DesktopPickedNoteFile> draft,
  ) {
    if (draft.isEmpty) return const [];
    final ids = DesktopNoteLinks(
      body,
      draft.map((e) => e.file),
      byIdOnly: true,
    ).inline;
    return draft.where((item) => ids.contains(item.file.id)).toList();
  }

  Future<void> stage(
    DesktopNoteRequest request,
    String noteId,
    String operationId,
  ) async {
    for (
      int start = 0;
      start < bytes.length;
      start += DesktopNoteFile.chunkSize
    ) {
      final end = (start + DesktopNoteFile.chunkSize).clamp(
        start,
        bytes.length,
      );
      final response = await request('note.assets.stage', {
        'noteId': noteId,
        'uploadId': operationId,
        'attachmentId': file.id,
        'offset': start,
        'data': base64Encode(Uint8List.sublistView(bytes, start, end)),
      });
      if (response['received'] != end) throw LocalRpcError.invalidResult;
    }
  }
}

/// 导出只接受重新读取的已保存版本。无路径的原件通过共享导出器的 recovered 校验。
class DesktopNotePortable {
  const DesktopNotePortable(this.request, this.noteId, this.version);
  final DesktopNoteRequest request;
  final String noteId;
  final int version;
  static const _exporter = PortableNoteExporter();

  RpcValues get _scope => {'noteId': noteId, 'expectedVersion': version};

  Future<List<DesktopNoteFile>> list() async {
    final result = await request('note.assets.list', _scope);
    final raw = result['assets'];
    if (result['noteId'] != noteId ||
        result['version'] != version ||
        !DesktopNoteFile.validList(raw, missing: true)) {
      throw LocalRpcError.invalidResult;
    }
    return [
      for (final value in raw as List)
        DesktopNoteFile.parse(value, missing: true)!,
    ];
  }

  Future<Uint8List?> read(DesktopNoteFile file) async {
    if (file.hash.isEmpty || file.size > DesktopNoteFile.maxBytes) return null;
    final bytes = BytesBuilder(copy: false);
    while (bytes.length < file.size) {
      final RpcValues result;
      try {
        result = await request('note.assets.read', {
          ..._scope,
          'attachmentId': file.id,
          'digest': file.hash,
          'offset': bytes.length,
          'length': DesktopNoteFile.chunkSize,
        });
      } on LocalRpcError catch (e) {
        if (e == LocalRpcError.unavailable) return null;
        rethrow;
      }
      final chunk = base64Decode(result['chunkBase64'] as String);
      if (result['offset'] != bytes.length ||
          chunk.isEmpty ||
          chunk.length > DesktopNoteFile.chunkSize ||
          bytes.length + chunk.length > file.size ||
          result['eof'] != (bytes.length + chunk.length == file.size)) {
        throw LocalRpcError.invalidResult;
      }
      bytes.add(chunk);
    }
    final value = bytes.takeBytes();
    return file.matches(value) ? value : null;
  }

  Future<NoteSharePlan> plan({
    Map<String, Uint8List> recovered = const {},
  }) async {
    final note = await request('note.read', {'noteId': noteId});
    if (note['noteId'] != noteId || note['version'] != version) {
      throw LocalRpcError.conflict;
    }
    final files = await list();
    final originals = <String, Uint8List>{};
    int total = 0;
    for (final file in files) {
      if (file.hash.isEmpty || originals.containsKey(file.hash)) continue;
      final replacement = recovered[file.hash];
      final bytes = replacement != null && file.matches(replacement)
          ? replacement
          : await read(file);
      if (bytes == null) continue;
      total += bytes.length;
      if (total > 2 * DesktopNoteFile.maxBytes) throw LocalRpcError.tooLarge;
      originals[file.hash] = bytes;
    }
    return _exporter.plan(
      title: note['title'] as String,
      body: note['text'] as String,
      attachments: files.map((file) => file.attachment),
      recovered: originals,
    );
  }

  Future<NoteShareExport> export({
    required NoteSharePlan confirmed,
    required String parentDir,
    bool zip = true,
    bool allowPartial = false,
    Map<String, Uint8List> recovered = const {},
  }) async {
    final current = await plan(recovered: recovered);
    if (!confirmed.sameDeliveryAs(current)) throw LocalRpcError.conflict;
    return _exporter.export(
      plan: current,
      parentDir: parentDir,
      zip: zip,
      allowPartial: allowPartial,
    );
  }
}
