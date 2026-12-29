part of 'desktop_material_store.dart';

/// 单件收藏的实际结果。只有 [saved] 与 [reused] 表示资料库中已有这件资料。
enum DesktopCollectionOutcome { saved, reused }

/// 收藏回执与当前读取原件分开判断；回执存在不代表原件此刻可读。
enum DesktopCollectionAccess { readable, missing, unreadable, denied }

/// 一件资料的持久回执事实。始终使用稳定原件编号定位，不按标题或名称查找。
final class DesktopCollectionReceiptItem {
  const DesktopCollectionReceiptItem({
    required this.id,
    required this.name,
    required this.mime,
    required this.sha256,
    required this.size,
    required this.source,
    required this.reused,
  });

  final String id;
  final String name;
  final String mime;
  final String sha256;
  final int size;
  final String source;
  final bool reused;

  DesktopCollectionOutcome get outcome =>
      reused ? DesktopCollectionOutcome.reused : DesktopCollectionOutcome.saved;

  Map<String, Object?> get wire => <String, Object?>{
    'id': id,
    'name': name,
    'mime': mime,
    'sha256': sha256,
    'size': size,
    'source': source,
    'reused': reused,
  };

  static DesktopCollectionReceiptItem? parse(Object? raw) {
    if (raw is! Map<String, Object?>) return null;
    const keys = <String>{
      'id',
      'name',
      'mime',
      'sha256',
      'size',
      'source',
      'reused',
    };
    if (raw.length != keys.length || !keys.every(raw.containsKey)) return null;
    final file = DesktopNoteFile.parse(<String, Object?>{
      'id': raw['id'],
      'name': raw['name'],
      'size': raw['size'],
      'sha256': raw['sha256'],
    });
    final mime = raw['mime'];
    final source = raw['source'];
    final reused = raw['reused'];
    if (file == null ||
        file.size > DesktopNoteFile.maxBytes ||
        mime is! String ||
        mime.length > 128 ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(mime) ||
        source is! String ||
        !FileLibrarySource.visible.contains(source) ||
        reused is! bool) {
      return null;
    }
    return DesktopCollectionReceiptItem(
      id: file.id,
      name: file.name,
      mime: mime,
      sha256: file.hash,
      size: file.size,
      source: source,
      reused: reused,
    );
  }
}

/// 一件已收藏资料的回执与当前原件可读性。
final class DesktopCollectionItemState {
  const DesktopCollectionItemState({
    required this.receipt,
    required this.access,
  });

  final DesktopCollectionReceiptItem receipt;
  final DesktopCollectionAccess access;

  bool get readable => access == DesktopCollectionAccess.readable;
}

/// 一次收藏操作的回查结果。顺序与原始输入一致。
final class DesktopCollectionState {
  const DesktopCollectionState({
    required this.operationId,
    required this.items,
  });

  final String operationId;
  final List<DesktopCollectionItemState> items;

  List<String> get ids => List<String>.unmodifiable(<String>[
    for (final item in items) item.receipt.id,
  ]);

  bool get readable => items.isNotEmpty && items.every((item) => item.readable);
}

extension DesktopCollectionStore on DesktopMaterialStore {
  /// 按用户确认把已准备的原件独立存入资料库。
  ///
  /// 不创建笔记或待办；一次可传一件或按输入顺序传多件。相同 `operationId`
  /// 重放只核对原回执与真实原件，不重复写入。失败时不清理阶段文件，便于重试。
  Future<List<String>> saveCollection({
    required LocalRpcIdentity caller,
    required String operationId,
    required String title,
    required String body,
    required List<DesktopNoteMaterial> materials,
    required DateTime Function() clock,
  }) async {
    if (caller.channel != _storage.channel || caller.user != _storage.userId) {
      throw LocalRpcError.denied;
    }
    final payload = _collectionPayload(
      operationId: operationId,
      title: title,
      body: body,
      materials: materials,
    );
    if (payload == null ||
        materials.any(
          (material) => !material.saveToLibrary || material.inserted,
        )) {
      throw LocalRpcError.invalidParams;
    }
    final key = _collectionLedgerKey(operationId);
    final recordIds = List<String>.unmodifiable(<String>[
      for (final material in materials) material.id,
    ]);
    final recordIdsJson = jsonEncode(recordIds);
    final added = <File>[];
    try {
      return await _db.transaction(() async {
        final prior = await (_db.select(
          _db.writeLedgerRecords,
        )..where((row) => row.operationId.equals(key))).getSingleOrNull();
        if (prior != null) {
          final evidence = _matchCollectionLedger(
            ledger: prior,
            operationId: operationId,
            title: title,
            body: body,
            materials: materials,
            recordIds: recordIds,
            payload: payload,
          );
          if (evidence == null) throw LocalRpcError.conflict;
          final state = await _verifyCollectionEvidence(
            this,
            evidence.items,
            operationId: operationId,
          );
          if (state == null) throw LocalRpcError.conflict;
          if (state.items.any((item) => !item.readable)) {
            final denied = state.items.any(
              (item) => item.access == DesktopCollectionAccess.denied,
            );
            throw denied ? LocalRpcError.conflict : LocalRpcError.unavailable;
          }
          return recordIds;
        }

        final now = clock().toUtc();
        await commit(
          noteId: null,
          materials: materials,
          added: added,
          clock: () => now,
          chatCollection: true,
        );
        final evidence = await _readBackCollectionEvidence(this, materials);
        if (evidence == null) throw LocalRpcError.conflict;
        final state = await _verifyCollectionEvidence(this, evidence);
        if (state == null || state.items.any((item) => !item.readable)) {
          throw LocalRpcError.conflict;
        }
        final payloadHash = sha256.convert(utf8.encode(payload)).toString();
        await _db
            .into(_db.writeLedgerRecords)
            .insert(
              WriteLedgerRecordsCompanion.insert(
                operationId: key,
                status: 'committed',
                recordIdsJson: recordIdsJson,
                placeholderMapJson: Value<String?>(
                  _encodeCollectionEvidence(
                    payloadHash: payloadHash,
                    items: evidence,
                  ),
                ),
                readBackHash: Value<String?>(payloadHash),
                at: now.toIso8601String(),
              ),
            );
        return recordIds;
      });
    } catch (_) {
      for (final file in added) {
        try {
          final target = _storage.managedFile('attachments', [
            p.basename(file.path),
          ]);
          if (await target.exists()) await target.delete();
        } on Object {
          continue;
        }
      }
      rethrow;
    }
  }

  /// 只读核对原收藏操作。只有账本、回执、资料库行与真实原件全部一致且可读，
  /// 才按输入顺序返回稳定编号；任何缺件、替换或摘要不符都返回 null。
  Future<List<String>?> collectionReceipt({
    required String operationId,
    required String title,
    required String body,
    required List<DesktopNoteMaterial> materials,
  }) async {
    final state = await verifiedCollection(
      operationId: operationId,
      title: title,
      body: body,
      materials: materials,
    );
    return state != null && state.readable ? state.ids : null;
  }

  /// 只读回查完整操作，返回每件的回执与当前原件可读性。
  ///
  /// 账本、计划摘要或回执自相矛盾时返回 null；已经写入但原件缺失、损坏或
  /// 来源不可见时保留回执并如实给出对应 [DesktopCollectionAccess]。
  Future<DesktopCollectionState?> collectionState({
    required LocalRpcIdentity caller,
    required String operationId,
    required String title,
    required String body,
    required List<DesktopNoteMaterial> materials,
  }) async {
    if (caller.channel != _storage.channel || caller.user != _storage.userId) {
      throw LocalRpcError.denied;
    }
    return await verifiedCollection(
      operationId: operationId,
      title: title,
      body: body,
      materials: materials,
    );
  }

  /// 仅用于本机冻结计划的回读。调用方须来自同一资料域且提供完整原始计划。
  Future<DesktopCollectionState?> verifiedCollection({
    required String operationId,
    required String title,
    required String body,
    required List<DesktopNoteMaterial> materials,
  }) async {
    final payload = _collectionPayload(
      operationId: operationId,
      title: title,
      body: body,
      materials: materials,
    );
    if (payload == null ||
        materials.any(
          (material) => !material.saveToLibrary || material.inserted,
        )) {
      return null;
    }
    final recordIds = List<String>.unmodifiable(<String>[
      for (final material in materials) material.id,
    ]);
    final ledger =
        await (_db.select(_db.writeLedgerRecords)..where(
              (row) =>
                  row.operationId.equals(_collectionLedgerKey(operationId)),
            ))
            .getSingleOrNull();
    if (ledger == null) return null;
    final evidence = _matchCollectionLedger(
      ledger: ledger,
      operationId: operationId,
      title: title,
      body: body,
      materials: materials,
      recordIds: recordIds,
      payload: payload,
    );
    if (evidence == null) return null;
    return _verifyCollectionEvidence(
      this,
      evidence.items,
      operationId: operationId,
    );
  }

  /// 重开后只凭操作编号回查已提交回执和真实原件。
  ///
  /// 不重算计划摘要绑定；需要同时核对标题、正文和材料时使用 [collectionState]。
  Future<DesktopCollectionState?> collectionStateForOperation({
    required LocalRpcIdentity caller,
    required String operationId,
  }) async {
    if (caller.channel != _storage.channel || caller.user != _storage.userId) {
      throw LocalRpcError.denied;
    }
    if (!DesktopMaterialStore._idPattern.hasMatch(operationId)) return null;
    final ledger =
        await (_db.select(_db.writeLedgerRecords)..where(
              (row) =>
                  row.operationId.equals(_collectionLedgerKey(operationId)),
            ))
            .getSingleOrNull();
    if (ledger == null ||
        ledger.status != 'committed' ||
        ledger.readBackHash == null ||
        !DesktopMaterialStore._hashPattern.hasMatch(ledger.readBackHash!)) {
      return null;
    }
    final recordIds = _parseCollectionRecordIds(ledger.recordIdsJson);
    if (recordIds == null || ledger.recordIdsJson != jsonEncode(recordIds)) {
      return null;
    }
    final decoded = _decodeCollectionEvidence(
      ledger.placeholderMapJson,
      recordIds: recordIds,
    );
    if (decoded == null || decoded.payloadHash != ledger.readBackHash) {
      return null;
    }
    return _verifyCollectionEvidence(
      this,
      decoded.items,
      operationId: operationId,
    );
  }
}

String _collectionLedgerKey(String operationId) =>
    'plan:desktop-collection-$operationId:0';

String? _collectionPayload({
  required String operationId,
  required String title,
  required String body,
  required List<DesktopNoteMaterial> materials,
}) => _collectionPayloadForWires(
  operationId: operationId,
  title: title,
  body: body,
  wires: <Map<String, Object?>>[
    for (final material in materials) material.publicWire,
  ],
);

String? _collectionPayloadForWires({
  required String operationId,
  required String title,
  required String body,
  required List<Map<String, Object?>> wires,
}) {
  if (!DesktopMaterialStore._idPattern.hasMatch(operationId) ||
      title.trim().isEmpty ||
      title.length > 256 ||
      RegExp(r'[\r\n\x00]').hasMatch(title) ||
      body.trim().isEmpty ||
      body.length > 32768 ||
      body.contains('\x00') ||
      wires.isEmpty ||
      wires.length > DesktopNoteFile.maxCount ||
      !DesktopNoteMaterial.validList(wires)) {
    return null;
  }
  return jsonEncode(<Object?>['collection', operationId, title, body, wires]);
}

String _encodeCollectionEvidence({
  required String payloadHash,
  required List<DesktopCollectionReceiptItem> items,
}) => jsonEncode(<String, Object?>{
  'version': 1,
  'payloadHash': payloadHash,
  'items': <Map<String, Object?>>[for (final item in items) item.wire],
});

({String payloadHash, List<DesktopCollectionReceiptItem> items})?
_decodeCollectionEvidence(String? raw, {required List<String> recordIds}) {
  if (raw == null) return null;
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, Object?> ||
        decoded.length != 3 ||
        decoded['version'] != 1) {
      return null;
    }
    final payloadHash = decoded['payloadHash'];
    final rawItems = decoded['items'];
    if (payloadHash is! String ||
        !DesktopMaterialStore._hashPattern.hasMatch(payloadHash) ||
        rawItems is! List ||
        rawItems.length != recordIds.length) {
      return null;
    }
    final items = <DesktopCollectionReceiptItem>[];
    var total = 0;
    for (var index = 0; index < rawItems.length; index++) {
      final item = DesktopCollectionReceiptItem.parse(rawItems[index]);
      if (item == null || item.id != recordIds[index]) return null;
      total += item.size;
      if (total > DesktopNoteFile.maxBytes) return null;
      items.add(item);
    }
    return (
      payloadHash: payloadHash,
      items: List<DesktopCollectionReceiptItem>.unmodifiable(items),
    );
  } on FormatException {
    return null;
  }
}

List<String>? _parseCollectionRecordIds(String raw) {
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! List ||
        decoded.isEmpty ||
        decoded.length > DesktopNoteFile.maxCount) {
      return null;
    }
    final ids = <String>{};
    for (final value in decoded) {
      if (value is! String ||
          !DesktopMaterialStore._idPattern.hasMatch(value) ||
          !ids.add(value)) {
        return null;
      }
    }
    return ids.toList(growable: false);
  } on FormatException {
    return null;
  }
}

bool _evidenceMatchesMaterials(
  List<DesktopCollectionReceiptItem> evidence,
  List<DesktopNoteMaterial> materials, {
  bool ignoreReused = false,
}) {
  if (evidence.length != materials.length) return false;
  for (var index = 0; index < materials.length; index++) {
    final item = evidence[index];
    final material = materials[index];
    if (item.id != material.id ||
        item.name != material.name ||
        item.mime != material.mime ||
        item.sha256 != material.hash ||
        item.size != material.size ||
        (item.reused != material.reused &&
            (!ignoreReused || !material.reused))) {
      return false;
    }
  }
  return true;
}

({List<DesktopCollectionReceiptItem> items})? _matchCollectionLedger({
  required WriteLedgerRecordsRow ledger,
  required String operationId,
  required String title,
  required String body,
  required List<DesktopNoteMaterial> materials,
  required List<String> recordIds,
  required String payload,
}) {
  if (ledger.status != 'committed' ||
      ledger.recordIdsJson != jsonEncode(recordIds) ||
      ledger.readBackHash == null ||
      !DesktopMaterialStore._hashPattern.hasMatch(ledger.readBackHash!)) {
    return null;
  }
  final decoded = _decodeCollectionEvidence(
    ledger.placeholderMapJson,
    recordIds: recordIds,
  );
  if (decoded == null || decoded.payloadHash != ledger.readBackHash) {
    return null;
  }
  final currentHash = sha256.convert(utf8.encode(payload)).toString();
  if (ledger.readBackHash == currentHash &&
      _evidenceMatchesMaterials(decoded.items, materials)) {
    return (items: decoded.items);
  }
  // 写入已落地后重新准备同一原件时，沿用状态会从“新存”变为“沿用”。
  // 只有其余输入与回执完全一致且原摘要仍能由回执重建时才接受重放。
  if (!_evidenceMatchesMaterials(
    decoded.items,
    materials,
    ignoreReused: true,
  )) {
    return null;
  }
  final original = _collectionPayloadForWires(
    operationId: operationId,
    title: title,
    body: body,
    wires: [
      for (final (index, material) in materials.indexed)
        {...material.publicWire, 'reused': decoded.items[index].reused},
    ],
  );
  if (original == null ||
      ledger.readBackHash != sha256.convert(utf8.encode(original)).toString()) {
    return null;
  }
  return (items: decoded.items);
}

Future<List<DesktopCollectionReceiptItem>?> _readBackCollectionEvidence(
  DesktopMaterialStore store,
  List<DesktopNoteMaterial> materials,
) async {
  final items = <DesktopCollectionReceiptItem>[];
  for (final material in materials) {
    final row = await store._row(material.id);
    if (row == null ||
        row.deletedAt != null ||
        !FileLibrarySource.visible.contains(row.source) ||
        (!material.reused &&
            row.source != DesktopMaterialStore.librarySource) ||
        row.contentSha256 != material.hash ||
        row.originalFileSize != material.size ||
        store._displayName(row) != material.name) {
      return null;
    }
    items.add(
      DesktopCollectionReceiptItem(
        id: row.id,
        name: store._displayName(row),
        mime: material.mime,
        sha256: row.contentSha256,
        size: row.originalFileSize,
        source: row.source,
        reused: material.reused,
      ),
    );
  }
  return List<DesktopCollectionReceiptItem>.unmodifiable(items);
}

Future<DesktopCollectionState?> _verifyCollectionEvidence(
  DesktopMaterialStore store,
  List<DesktopCollectionReceiptItem> evidence, {
  String? operationId,
}) async {
  final items = <DesktopCollectionItemState>[];
  for (final item in evidence) {
    final row = await store._row(item.id);
    if (row == null || row.deletedAt != null) {
      items.add(
        DesktopCollectionItemState(
          receipt: item,
          access: DesktopCollectionAccess.missing,
        ),
      );
      continue;
    }
    if (!FileLibrarySource.visible.contains(row.source)) {
      items.add(
        DesktopCollectionItemState(
          receipt: item,
          access: DesktopCollectionAccess.denied,
        ),
      );
      continue;
    }
    if (row.source != item.source ||
        row.contentSha256 != item.sha256 ||
        row.originalFileSize != item.size ||
        store._displayName(row) != item.name) {
      return null;
    }
    if (row.archiveStatus != 'hot') {
      items.add(
        DesktopCollectionItemState(
          receipt: item,
          access: DesktopCollectionAccess.unreadable,
        ),
      );
      continue;
    }
    final file = store._managedFile(row);
    if (file == null) {
      items.add(
        DesktopCollectionItemState(
          receipt: item,
          access: DesktopCollectionAccess.unreadable,
        ),
      );
      continue;
    }
    FileSystemEntityType? type;
    try {
      type = await FileSystemEntity.type(file.path, followLinks: false);
    } on FileSystemException {
      type = null;
    } on StorageFailure {
      type = null;
    }
    if (type == null) {
      items.add(
        DesktopCollectionItemState(
          receipt: item,
          access: DesktopCollectionAccess.unreadable,
        ),
      );
      continue;
    }
    if (type == FileSystemEntityType.notFound) {
      items.add(
        DesktopCollectionItemState(
          receipt: item,
          access: DesktopCollectionAccess.missing,
        ),
      );
      continue;
    }
    if (type != FileSystemEntityType.file) {
      items.add(
        DesktopCollectionItemState(
          receipt: item,
          access: DesktopCollectionAccess.unreadable,
        ),
      );
      continue;
    }
    if (await store._readVerified(row) == null) {
      FileSystemEntityType? after;
      try {
        after = await FileSystemEntity.type(file.path, followLinks: false);
      } on Object {
        after = null;
      }
      items.add(
        DesktopCollectionItemState(
          receipt: item,
          access: after == FileSystemEntityType.notFound
              ? DesktopCollectionAccess.missing
              : DesktopCollectionAccess.unreadable,
        ),
      );
      continue;
    }
    items.add(
      DesktopCollectionItemState(
        receipt: item,
        access: DesktopCollectionAccess.readable,
      ),
    );
  }
  return DesktopCollectionState(
    operationId: operationId ?? '',
    items: List<DesktopCollectionItemState>.unmodifiable(items),
  );
}
