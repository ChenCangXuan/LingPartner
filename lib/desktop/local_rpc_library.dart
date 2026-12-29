part of 'local_rpc_protocol.dart';

void _validateCollectionWrite(RpcValues params) {
  final file = DesktopNoteFile.parse(params['file']);
  final data = params['data'];
  final offset = params['offset'];
  if (params.length != 4 ||
      !validRpcId(params['operationId']) ||
      file == null ||
      file.size > DesktopNoteFile.maxBytes ||
      offset is! int ||
      offset < 0 ||
      offset >= file.size ||
      data is! String ||
      data.isEmpty ||
      data.length > 43692) {
    throw LocalRpcError.invalidParams;
  }
  try {
    final bytes = base64Decode(data);
    if (bytes.isEmpty ||
        bytes.length > DesktopNoteFile.chunkSize ||
        offset + bytes.length > file.size ||
        base64Encode(bytes) != data) {
      throw LocalRpcError.invalidParams;
    }
  } on FormatException {
    throw LocalRpcError.invalidParams;
  }
}

void _validateCollectionResult(
  String method,
  RpcValues params,
  RpcValues result,
) {
  if (method == 'chat.attach') {
    final accepted = result['received'];
    try {
      final data = base64Decode(params['data'] as String);
      if (result.length != 1 ||
          accepted is! int ||
          data.isEmpty ||
          data.length > DesktopNoteFile.chunkSize ||
          accepted != (params['offset'] as int) + data.length) {
        throw LocalRpcError.invalidResult;
      }
    } on FormatException {
      throw LocalRpcError.invalidResult;
    }
    return;
  }
  if (method == 'library.add') {
    final file = DesktopNoteFile.parse(params['file'])!;
    final end =
        (params['offset'] as int) +
        base64Decode(params['data'] as String).length;
    if (result.length != 5 ||
        result['received'] != end ||
        result['saved'] != (end == file.size) ||
        result['version'] != (end == file.size ? 1 : 0)) {
      throw LocalRpcError.invalidResult;
    }
  }
  if (method == 'library.list') {
    final rows = result['items'];
    final next = result['cursor'];
    if (rows is! List ||
        rows.length > ((params['limit'] as int?) ?? 20) ||
        result.keys.any((key) => key != 'items' && key != 'cursor') ||
        (next != null &&
            (next is! int || next <= ((params['cursor'] as int?) ?? 0)))) {
      throw LocalRpcError.invalidResult;
    }
    for (final row in rows) {
      if (row is! RpcValues ||
          row.length != 6 ||
          !validRpcId(row['attachmentId']) ||
          row['fileType'] is! String ||
          !validRpcCount(row['updatedAt']) ||
          DesktopNoteFile.parse({
                'id': row['attachmentId'],
                'name': row['name'],
                'size': row['size'],
                'sha256': row['sha256'],
              }) ==
              null) {
        throw LocalRpcError.invalidResult;
      }
    }
  }
  if (method == 'library.open' || method == 'note.assets.read') {
    final chunk = result['chunkBase64'];
    if (result.length != 3 ||
        result['offset'] != params['offset'] ||
        result['eof'] is! bool ||
        chunk is! String ||
        chunk.length > 43692) {
      throw LocalRpcError.invalidResult;
    }
    try {
      if (base64Decode(chunk).length > (params['length'] as int)) {
        throw LocalRpcError.invalidResult;
      }
    } on FormatException {
      throw LocalRpcError.invalidResult;
    }
  }
}
