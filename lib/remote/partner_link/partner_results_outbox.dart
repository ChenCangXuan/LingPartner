part of 'partner_results.dart';

final class _OfferedFile {
  _OfferedFile(this.file, this.manifest, this.item);

  final File file;
  BlobManifest? manifest;
  int? modified;
  final PartnerResultItem item;
  String? ticket;

  Map<String, Object?> toJson() => {
    'id': item.id,
    'name': item.name,
    'bytes': item.bytes,
    'sha256': item.sha256,
    'path': file.path,
    'received': item._received,
    if (modified != null) 'modified': modified,
    if (ticket != null) 'ticket': ticket,
  };
}

/// 一批由同一次发送选择产生的成品。同一交办同一原件版本再次发送只替换本批，
/// 其它事项或其它版本各自保留，签收互不影响。
final class _Batch {
  _Batch({
    required this.version,
    required this.title,
    required this.origin,
    required this.localWorkId,
    required this.stillCurrent,
    required this.files,
  });

  final int version;
  final String title;
  final PartnerResultOrigin? origin;
  final String? localWorkId;
  final Future<bool> Function() stillCurrent;
  final Map<String, _OfferedFile> files;
}

typedef RevalidateOffer = Future<bool> Function(
  String workId,
  PartnerResultOrigin origin,
  Map<String, String> namesByPath,
);

const _offerStoreDir = 'partner_results_offers';
const _maxSavedBatches = 32;

/// 与本次工作预览共用配对。每次发送单独成为一批；同一交办同一版本再次发送才替换，
/// 其它批次保留到各自签收或明确停止。批次索引写在本机私有目录，重启后可继续取件。
final class DesktopResultOutbox {
  DesktopResultOutbox(
    PartnerWorkPreview preview, {
    this._privateRoot,
    this._revalidate,
  }) : _actions = PartnerWorkActions(preview);

  final RevalidateOffer? _revalidate;
  Future<void> load() => _ensureLoaded();

  final PartnerWorkActions _actions;
  final Directory? _privateRoot;
  final _batches = <_Batch>[];
  int _generation = 0;
  int _expired = 0;
  final _changed = <({String title, String name})>[];
  int get expired => _expired;
  void _clearNotices() {
    _expired = 0;
    _changed.clear();
  }

  Map<String, Object?> get _noticeFields => {
    if (_expired > 0) 'expired': _expired,
    if (_changed.isNotEmpty)
      'changed': [
        for (final f in _changed.take(3)) {'title': f.title, 'name': f.name},
      ],
    if (_changed.length > 3) 'additional': _changed.length - 3,
  };
  Future<List<({String title, String name, bool received, bool available})>>
  offeredDetails() async {
    await _ensureLoaded();
    await _prune();
    return [
      for (final batch in _batches)
        for (final entry in batch.files.values)
          (
            title: batch.title,
            name: entry.item.name,
            received: entry.item._received,
            available: true,
          ),
      for (final f in _changed)
        (title: f.title, name: f.name, received: false, available: false),
    ];
  }

  bool _loaded = false;
  Future<void>? _loading;
  Future<void> _writes = Future<void>.value();

  /// 与桌面工作板暴露给手机的引用保持一致，只在当前配对内有效。
  PartnerResultOrigin originFor(String localWorkId, int version, int rev) {
    final c = _actions.preview.credential;
    final reference = PartnerResultOrigin.reference(
      c.channel,
      c.sessionId,
      localWorkId,
    );
    return PartnerResultOrigin.parse({
      'workId': reference,
      'version': version,
      'rev': rev,
    });
  }

  /// 仅由桌面「发送到手机」调用。传入 DesktopDelivery.results 中已勾选的原行。
  /// stillCurrent 必须复核同一工作、版本以及这些行仍属于当前已验证成品。
  Future<void> offer({
    required String title,
    required List<({String name, File file})> files,
    required Future<bool> Function() stillCurrent,
    PartnerResultOrigin? origin,
    String? localWorkId,
  }) => _guard(() async {
    await _ensureLoaded();
    if (files.isEmpty || files.length > PartnerWorkPreview.limit) {
      partnerLinkInvalid('请选择一到八份成品。');
    }
    final generation = ++_generation;
    final selectedOrigin = origin == null
        ? null
        : PartnerResultOrigin.parse(origin.toJson());
    final label = _title(title);
    final selected = List.of(files, growable: false);
    final names = <String>{};
    final grant = <String, _OfferedFile>{};
    await _actions.checkCurrent();
    if (!await stillCurrent().timeout(_timeout)) throw _stale;
    for (final row in selected) {
      if (_generation != generation) throw _stale;
      final name = _name(row.name);
      final file = row.file;
      if (!names.add(name.toLowerCase()) || p.basename(file.path) != name) {
        partnerLinkInvalid('所选文件名重复或不匹配。');
      }
      await _regular(file);
      final size = await file.length();
      if (size < 1 || size > _limit) {
        partnerLinkInvalid('请选择非空且不超过 8 MiB 的文件。');
      }
      final id = const Uuid().v4();
      final manifest = await buildBlobManifestFromFile(
        blobId: id,
        mediaType: 'application/octet-stream', // endpoint-exempt: 标准 MIME 类型
        file: file,
        fileName: name,
        scope: BlobScopes.private,
        chunkSize: _chunk,
      );
      if (manifest.length != size) throw _mismatch;
      final item = PartnerResultItem._(
        _actions.pair,
        id,
        label,
        name,
        size,
        manifest.digest,
        selectedOrigin,
      );
      await _verify(file, item);
      grant[id] = _OfferedFile(file, manifest, item)
        ..modified = (await file.lastModified()).microsecondsSinceEpoch;
    }
    if (!await stillCurrent().timeout(_timeout)) throw _stale;
    await _actions.checkCurrent();
    if (_generation != generation) throw _stale;
    if (selectedOrigin == null) {
      // 旧调用没有原件版本，沿用原行为，只保留最近一次无来源发送。
      _batches.removeWhere((batch) => batch.origin == null);
    } else {
      _batches.removeWhere((batch) => batch.origin == selectedOrigin);
    }
    if (_batches.length >= _maxSavedBatches) {
      _batches.removeWhere(
        (batch) => batch.files.values.every((f) => f.item._received),
      );
      if (_batches.length >= _maxSavedBatches) {
        partnerLinkInvalid('待接收批次已满，请在手机接收后再发送。');
      }
    }
    _changed.removeWhere(
      (f) => f.title == label && names.contains(f.name.toLowerCase()),
    );
    _batches.add(
      _Batch(
        version: generation,
        title: label,
        origin: selectedOrigin,
        localWorkId: localWorkId,
        stillCurrent: stillCurrent,
        files: grant,
      ),
    );
    await _persist();
  });

  int get generation => _generation;

  /// 仅供本机回看所有仍保留的批次，手机列表依然只提供待接收文件。
  Future<List<({String name, bool received})>> offered() async {
    await _ensureLoaded();
    await _prune();
    return [
      for (final batch in _batches)
        for (final f in batch.files.values)
          (name: f.item.name, received: f.item._received),
    ];
  }

  /// 只读核对仍保留的同一工作同一版，是否还有待收成品。
  /// 授权已失效或文件已签收时返回 false，不启动传输或改变签收状态。
  Future<bool> hasPendingFor(PartnerResultOrigin origin) async {
    await _ensureLoaded();
    for (final batch in List<_Batch>.of(_batches)) {
      if (batch.origin != origin) continue;
      try {
        await _check(batch);
      } on PartnerLinkRefusal {
        continue;
      }
      if (!_batches.contains(batch)) continue;
      for (final entry in batch.files.values) {
        if (!entry.item._received) return true;
      }
    }
    return false;
  }

  /// 应用关闭或窗口收起时停止本进程内的传输。批次索引留在本机，重启后继续待取。
  Future<void> close() async {
    if (!_loaded && _loading != null) {
      try {
        await _loading;
      } on Object {
        // 索引读取失败不影响停止提供。
      }
    }
    ++_generation;
    _batches.clear();
    _clearNotices();
    _loaded = true;
    if (_privateRoot != null) await _writes;
  }

  /// 用户明确停止提供时作废全部批次，并清除本机续取记录。
  Future<void> revoke() async {
    if (!_loaded && _loading != null) {
      try {
        await _loading;
      } on Object {
        // 索引读取失败不影响停止提供。
      }
    }
    ++_generation;
    _batches.clear();
    _clearNotices();
    _loaded = true;
    await _forgetSaved();
  }

  Future<void> _ensureLoaded() async {
    if (_loaded) return;
    await (_loading ??= _load());
  }

  Future<void> _load() async {
    try {
      final dir = await _storeDir();
      if (dir == null) return;
      final file = File(p.join(dir.path, '${_actions.pair}.json'));
      if (await FileSystemEntity.type(file.path, followLinks: false) ==
          FileSystemEntityType.notFound) {
        return;
      }
      await _regular(file);
      final map = partnerLinkObject(
        jsonDecode(await file.readAsString()),
        const {'version', 'batches'},
      );
      final version = map['version'];
      final rows = map['batches'];
      if (version is! int ||
          version < 0 ||
          version > 0x7fffffff ||
          rows is! List ||
          rows.length > _maxSavedBatches) {
        return;
      }
      _generation = version;
      final ids = <String>{};
      for (final row in rows) {
        final count = _changed.length;
        final batch = await _parseBatch(row, ids);
        if (batch != null) {
          _batches.add(batch);
        } else if (count == _changed.length) {
          final items = row is Map ? row['items'] : null;
          final completed =
              items is List &&
              items.isNotEmpty &&
              items.every(
                (entry) =>
                    entry is Map &&
                    entry['received'] == true &&
                    partnerLinkSessionId(entry['ticket']) != null,
              );
          if (!completed) _expired++;
        }
      }
    } on Object {
      _expired++;
    } finally {
      _loaded = true;
    }
  }

  Future<_Batch?> _parseBatch(Object? raw, Set<String> ids) async {
    try {
      final row = partnerLinkObject(raw, const {
        'version',
        'title',
        'origin',
        'localWorkId',
        'items',
      });
      final version = row['version'];
      final items = row['items'];
      if (!row.containsKey('title') ||
          !row.containsKey('items') ||
          version is! int ||
          version < 1 ||
          version > 0x7fffffff ||
          items is! List ||
          items.isEmpty ||
          items.length > PartnerWorkPreview.limit) {
        return null;
      }
      final title = _title(row['title']);
      final origin = row['origin'] == null
          ? null
          : PartnerResultOrigin.parse(row['origin']);
      final localWorkId = row['localWorkId'];
      final revalidate = _revalidate;
      if (revalidate == null ||
          localWorkId is! String ||
          origin == null ||
          originFor(localWorkId, origin.version, origin.rev) != origin) {
        return null;
      }
      // Never open local paths from the saved index before matching the current
      // grant and the original delivery manifest.
      final names = <String, String>{
        for (final item in items)
          (item as Map)['path'] as String: item['name'] as String,
      };
      if (names.length != items.length) return null;
      Future<bool> authorized() =>
          revalidate(localWorkId, origin, Map.unmodifiable(names));
      if (!await authorized()) return null;
      final files = <String, _OfferedFile>{};
      for (final itemRow in items) {
        final entry = await _parseSavedFile(itemRow, title, origin, ids);
        if (entry != null) {
          files[entry.item.id] = entry;
        } else {
          _changed.add((title: title, name: _name((itemRow as Map)['name'])));
        }
      }
      if (files.isEmpty) return null;
      return _Batch(
        version: version,
        title: title,
        origin: origin,
        stillCurrent: authorized,
        localWorkId: localWorkId,
        files: files,
      );
    } on Object {
      return null;
    }
  }

  Future<_OfferedFile?> _parseSavedFile(
    Object? raw,
    String title,
    PartnerResultOrigin? origin,
    Set<String> ids,
  ) async {
    try {
      final row = partnerLinkObject(raw, const {
        'id',
        'name',
        'bytes',
        'sha256',
        'path',
        'received',
        'modified',
        'ticket',
      });
      if (!const {
        'id',
        'name',
        'bytes',
        'sha256',
        'path',
        'received',
      }.every(row.containsKey)) {
        return null;
      }
      final id = partnerLinkSessionId(row['id']);
      final bytes = row['bytes'];
      final digest = row['sha256'];
      final path = row['path'];
      final received = row['received'];
      if (id == null ||
          ids.contains(id) ||
          bytes is! int ||
          bytes < 1 ||
          bytes > _limit ||
          digest is! String ||
          !RegExp(r'^[a-f0-9]{64}$').hasMatch(digest) ||
          path is! String ||
          path.trim().isEmpty ||
          received is! bool ||
          (row['ticket'] != null &&
              (row['ticket'] is! String ||
                  partnerLinkSessionId(row['ticket']) == null))) {
        return null;
      }
      final name = _name(row['name']);
      final file = File(path);
      await _regular(file);
      final stat = await file.stat();
      if (stat.size != bytes || p.basename(path) != name) return null;
      // Unchanged items cost one stat at startup. The entire selected file is
      // checked against its saved digest before the first byte is transmitted.
      final stamp = stat.modified.microsecondsSinceEpoch;
      if (row['modified'] != stamp &&
          (await sha256.bind(file.openRead(0, bytes)).first).toString() !=
              digest) {
        return null;
      }
      ids.add(id);
      final entry = _OfferedFile(
        file,
        null,
        PartnerResultItem._(
          _actions.pair,
          id,
          title,
          name,
          bytes,
          digest,
          origin,
        ).._received = received,
      );
      entry.modified = stamp;
      entry.ticket = row['ticket'] as String?;
      return entry;
    } on Object {
      return null;
    }
  }

  Future<Directory?> _storeDir({bool create = false}) async {
    try {
      final root = _privateRoot;
      if (root == null) return null;
      await _regular(root);
      final dir = Directory(p.join(root.path, _offerStoreDir));
      if (await FileSystemEntity.type(dir.path, followLinks: false) ==
          FileSystemEntityType.notFound) {
        if (!create) return null;
        await dir.create(recursive: true);
      }
      await _regular(dir);
      return dir;
    } on Object {
      return null;
    }
  }

  Map<String, Object?> _savedState() => {
    'version': _generation,
    'batches': [
      for (final batch in _batches)
        {
          'version': batch.version,
          'title': batch.title,
          'origin': batch.origin?.toJson(),
          'localWorkId': batch.localWorkId,
          'items': [for (final entry in batch.files.values) entry.toJson()],
        },
    ],
  };

  Future<void> _persist() {
    // In-memory offers have no writer to serialize or wait for on close.
    if (_privateRoot == null) return Future<void>.value();
    final state = _savedState();
    final next = _writes.then((_) => _writeSaved(state));
    _writes = next.catchError((Object _) {});
    return next;
  }

  Future<void> _writeSaved(Map<String, Object?> state) async {
    if (_privateRoot == null) return;
    final dir = await _storeDir(create: true);
    if (dir == null) throw _unavailable;
    final target = File(p.join(dir.path, '${_actions.pair}.json'));
    final temp = File(p.join(dir.path, '${const Uuid().v4()}.tmp'));
    await temp.create(exclusive: true);
    try {
      await temp.writeAsString(jsonEncode(state), flush: true);
      await temp.rename(target.path);
    } finally {
      if (await temp.exists()) await temp.delete();
    }
  }

  Future<void> _forgetSaved() => _persist();

  void _require(_Batch batch) {
    if (!_batches.contains(batch)) throw _stale;
  }

  Future<void> _check(_Batch batch) async {
    _require(batch);
    if (!await batch.stillCurrent().timeout(_timeout)) {
      // A completed revision may be superseded normally. Only a pending
      // delivery can expire; consumed tickets are not outstanding files.
      if (_batches.remove(batch) &&
          batch.files.values.any((entry) => !entry.item._received)) {
        _expired++;
      }
      await _persist();
      throw _stale;
    }
    await _actions.checkCurrent();
    _require(batch);
  }

  Future<void> _prune() async {
    for (final batch in List<_Batch>.of(_batches)) {
      if (!_batches.contains(batch)) continue;
      try {
        await _check(batch);
      } on PartnerLinkRefusal catch (error) {
        if (error.code != PartnerLinkCode.staleSession) rethrow;
      }
    }
  }

  ({_Batch batch, _OfferedFile entry})? _find(String id) {
    for (final batch in _batches) {
      final entry = batch.files[id];
      if (entry != null) return (batch: batch, entry: entry);
    }
    return null;
  }

  /// 只在 PartnerWorkPreview.serve 的 onRequest 中调用。错误不回退到查看工作。
  Future<bool> handleFrame(PartnerLinkChannel channel, String raw) async {
    if (!raw.startsWith(_prefix)) return false;
    final key = channel.peerStatic;
    if (!channel.isReady ||
        channel.isClosed ||
        key == null ||
        partnerLinkEncodeKey(key) !=
            _actions.preview.credential.peerPublicKey) {
      throw const PartnerLinkRefusal(PartnerLinkCode.peerMismatch, '无法确认接收手机。');
    }
    try {
      await _guard(() => _respond(channel, raw.substring(_prefix.length)));
      return true;
    } on PartnerLinkRefusal catch (error) {
      try {
        await _send(channel, {'error': error.code});
      } on Object {
        // 连接已断开，保留原拒绝原因。
      }
      rethrow;
    }
  }

  Future<void> _respond(PartnerLinkChannel channel, String text) async {
    await _ensureLoaded();
    final raw = decodePartnerLinkJson(text);
    final request = partnerLinkObject(raw, const {
      'op',
      'pair',
      'id',
      'version',
      'ticket',
    });
    if (request['pair'] != _actions.pair) {
      throw _stale;
    }
    final op = request['op'];
    await _actions.checkCurrent();
    if (op == 'list' || op == _listOriginOp || op == _listBatchesOp) {
      _exact(raw, const {'op', 'pair'});
      await _prune();
      final multi = op == _listBatchesOp;
      final pages = [
        for (final batch in _batches)
          if (batch.files.values.any((e) => !e.item._received)) batch,
      ];
      if (pages.isEmpty) {
        await _send(channel, {
          'title': null,
          'items': const [],
          if (multi) 'more': false,
          if (multi && _noticeFields.isNotEmpty) 'issues': _noticeFields,
        });
        return;
      }
      for (var i = multi ? 0 : pages.length - 1; i < pages.length; i++) {
        final batch = pages[i];
        await _check(batch);
        final more = i + 1 < pages.length;
        await _send(channel, {
          'title': batch.title,
          'items': [
            for (final e in batch.files.values)
              if (!e.item._received) e.item._row(withOrigin: op != 'list'),
          ],
          if (multi) 'more': more,
          if (multi && i == 0 && _noticeFields.isNotEmpty)
            'issues': _noticeFields,
        });
        if (more) {
          final ack = await _read(channel, const {'nextBatch'});
          if (ack['nextBatch'] != i + 1) partnerLinkInvalid();
        }
      }
      return;
    }
    final preview = op == _previewOriginOp;
    final getOrigin = op == _getOriginOp || preview;
    final ackOrigin = op == _ackOriginOp;
    final withOrigin = getOrigin || ackOrigin;
    if (!withOrigin && op != 'get' && op != 'ack') {
      partnerLinkInvalid();
    }
    final ack = op == 'ack' || ackOrigin;
    _exact(raw, {'op', 'pair', 'id', 'version', if (ack) 'ticket'});
    final id = partnerLinkSessionId(request['id']);
    if (id == null) {
      partnerLinkInvalid();
    }
    final found = _find(id);
    if (found == null ||
        request['version'] !=
            found.entry.item._versionFor(withOrigin: withOrigin)) {
      throw _stale;
    }
    final batch = found.batch;
    final entry = found.entry;
    final item = entry.item;
    if (preview && item.origin == null) throw _stale;
    if (item._busy) {
      throw _unavailable;
    }
    item._busy = true;
    try {
      await _check(batch);
      if (!ack) {
        if (item._received) {
          throw _stale;
        }
        await _stream(
          channel,
          batch,
          entry,
          version: entry.item._versionFor(withOrigin: withOrigin),
          preview: preview,
        );
        if (preview) return;
      } else if (entry.ticket == null || request['ticket'] != entry.ticket) {
        throw _stale;
      }
      // 已发送完不代表已收到。仅在手机回读确认且版本仍有效后撤销读取权。
      // 最后一帧丢失时只允许以同一票据补确认，绝不重开已签收的文件。
      await _verify(entry.file, item);
      await _check(batch);
      _require(batch);
      item._received = true;
      await _persist();
      await _send(channel, {'received': item.id, 'ticket': entry.ticket});
    } finally {
      item._busy = false;
    }
  }

  Future<void> _stream(
    PartnerLinkChannel channel,
    _Batch batch,
    _OfferedFile entry, {
    required String version,
    required bool preview,
  }) async {
    final item = entry.item;
    await _regular(entry.file);
    final manifest =
        entry.manifest ??
        await buildBlobManifestFromFile(
          blobId: item.id,
          mediaType: 'application/octet-stream', // endpoint-exempt: 标准 MIME 类型
          file: entry.file,
          fileName: item.name,
          scope: BlobScopes.private,
          chunkSize: _chunk,
        );
    if (manifest.length != item.bytes || manifest.digest != item.sha256) {
      throw _mismatch;
    }
    entry.manifest = manifest;
    await _check(batch);
    final handle = await entry.file.open();
    try {
      for (var index = 0; index < manifest.chunkCount; index++) {
        final length = manifest.chunkLength(index);
        final chunk = await handle.read(length);
        if (chunk.length != length ||
            await handle.length() != item.bytes ||
            blobSha256Hex(chunk) != manifest.chunkDigestFor(index)) {
          throw _mismatch;
        }
        await _check(batch);
        for (var start = 0; start < length; start += _slice) {
          _require(batch);
          final offset = manifest.chunkStart(index) + start;
          final end = min(start + _slice, length);
          await _send(channel, {
            'offset': offset,
            'data': base64Encode(Uint8List.sublistView(chunk, start, end)),
          });
          final next = manifest.chunkStart(index) + end;
          if (next < item.bytes && next % (_window * _slice) == 0) {
            final ack = await _read(channel, const {'next'});
            if (ack['next'] is! int || ack['next'] != next) {
              partnerLinkInvalid();
            }
          }
        }
      }
    } finally {
      await handle.close();
    }
    await _check(batch);
    _require(batch);
    if (preview) {
      // A read-only preview must not rotate a pending receipt or mark the
      // original received, even when the last frame is lost.
      await _send(channel, {
        'end': item.id,
        'version': version,
        'preview': true,
      });
      return;
    }
    final ticket = const Uuid().v4();
    entry.ticket = ticket;
    // 先记住票据，重启后手机仍能补确认，不必重发文件。
    await _persist();
    await _send(channel, {
      'end': item.id,
      'version': version,
      'ticket': ticket,
    });
    final ack = await _read(channel, const {'ack', 'sha256'});
    if (ack['ack'] != ticket || ack['sha256'] != item.sha256) {
      partnerLinkInvalid();
    }
  }
}
