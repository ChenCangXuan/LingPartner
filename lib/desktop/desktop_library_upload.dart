part of 'desktop_material_store.dart';

extension DesktopMaterialUploads on DesktopMaterialStore {
  void clearUploads() {
    _incoming.clear();
    _download = null;
  }
}

/// 窗口点了添加并选定原件后才可发起。中途取消、换账号和超时只丢弃本次临时缓冲。
final class _LibraryUpload {
  final _bytes = BytesBuilder(copy: false);
  DesktopNoteFile? _pending;
  Timer? _expiry;

  void clear() {
    _expiry?.cancel();
    _expiry = null;
    _pending = null;
    _bytes.clear();
  }

  Future<RpcValues> add(DesktopMaterialStore store, RpcValues params) async {
    final item = DesktopNoteFile.parse(params['file']);
    final offset = params['offset'];
    final data = params['data'];
    final op = params['operationId'];
    if (item == null ||
        item.size > DesktopNoteFile.maxBytes ||
        offset is! int ||
        offset < 0 ||
        data is! String ||
        data.length > 43692 ||
        op is! String ||
        !DesktopMaterialStore._idPattern.hasMatch(op) ||
        params.length != 4) {
      throw LocalRpcError.invalidParams;
    }
    final Uint8List chunk;
    try {
      chunk = base64Decode(data);
    } on FormatException {
      throw LocalRpcError.invalidParams;
    }
    if (chunk.isEmpty ||
        chunk.length > DesktopNoteFile.chunkSize ||
        chunk.length + offset > item.size ||
        base64Encode(chunk) != data) {
      throw LocalRpcError.invalidParams;
    }
    if (offset == 0) {
      clear();
      _pending = item;
    }
    if (_pending?.id != item.id ||
        _pending?.name != item.name ||
        _pending?.hash != item.hash ||
        _pending?.size != item.size ||
        _bytes.length != offset) {
      throw LocalRpcError.conflict;
    }
    _bytes.add(chunk);
    final end = _bytes.length;
    RpcValues reply(String id, bool saved) => {
      'operationId': op,
      'receiptId': id,
      'received': end,
      'saved': saved,
      'version': saved ? 1 : 0,
    };
    if (end != item.size) {
      _expiry?.cancel();
      _expiry = Timer(const Duration(minutes: 2), clear);
      return reply(item.id, false);
    }
    final original = _bytes.takeBytes();
    clear();
    if (!item.matches(original)) throw LocalRpcError.conflict;
    final prepared = await store.prepareForNote([
      DesktopMaterialInput(
        slot: 1,
        name: item.name,
        mime: 'application/octet-stream',
        bytes: original,
        saveToLibrary: true,
        inserted: false,
      ),
    ]);
    final added = <File>[];
    try {
      await store._db.transaction(
        () => store.commit(
          noteId: null,
          materials: prepared.materials,
          added: added,
        ),
      );
      return reply(prepared.materials.single.id, true);
    } catch (_) {
      for (final file in added) {
        try {
          final target = store._storage.managedFile('attachments', [
            p.basename(file.path),
          ]);
          if (await target.exists()) await target.delete();
        } on Object {
          // 保留原错误。
        }
      }
      rethrow;
    } finally {
      await store.discardStages(prepared.materials);
    }
  }
}
