import 'dart:convert';
import 'dart:typed_data';

import 'desktop_note_file.dart';
import 'desktop_note_portable.dart';
import 'local_rpc_types.dart';

/// 只接收由本人从“添加资料”选出的原件。本机完整路径不进后台消息。
Future<String> addDesktopLibraryFile(
  DesktopNoteRequest request,
  DesktopPickedNoteFile picked, {
  required bool Function() current,
}) async {
  final file = picked.file;
  if (!file.matches(picked.bytes) || file.size > DesktopNoteFile.maxBytes) {
    throw LocalRpcError.invalidParams;
  }
  var offset = 0;
  while (offset < file.size) {
    if (!current()) throw LocalRpcError.disconnected;
    final end = (offset + DesktopNoteFile.chunkSize).clamp(0, file.size);
    final op = 'add_${file.id}_$offset';
    final receipt = await request('library.add', {
      'operationId': op,
      'file': file.wire,
      'offset': offset,
      'data': base64Encode(Uint8List.sublistView(picked.bytes, offset, end)),
    });
    if (!current()) throw LocalRpcError.disconnected;
    if (receipt['operationId'] != op ||
        receipt['received'] != end ||
        receipt['saved'] != (end == file.size) ||
        receipt['receiptId'] is! String) {
      throw LocalRpcError.invalidResult;
    }
    if (end == file.size) return receipt['receiptId'] as String;
    offset = end;
  }
  throw LocalRpcError.invalidResult;
}
