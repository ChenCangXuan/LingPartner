part of 'partner_results.dart';

/// 手机端。刷新只取清单，单次点击只接收所选的一件。
final class PartnerResultInbox {
  PartnerResultInbox(PartnerWorkPreview preview, {this._privateRoot})
    : _actions = PartnerWorkActions(preview);

  final PartnerWorkActions _actions;
  // 生产默认使用应用私有目录。离线测试可注入独立的临时目录。
  final Directory? _privateRoot;

  List<String> _issues = const [];
  List<String> get issues => _issues;

  List<String> _readIssues(Object? raw) {
    final data = partnerLinkObject(raw, const {
      'expired',
      'changed',
      'additional',
    });
    final changed = data['changed'] ?? const [];
    final count = data['expired'] ?? 0;
    final extra = data['additional'] ?? 0;
    if (changed is! List ||
        changed.length > 3 ||
        count is! int ||
        count < 0 ||
        count > 100000 ||
        extra is! int ||
        extra < 0 ||
        extra > _maxSavedBatches * PartnerWorkPreview.limit) {
      partnerLinkInvalid();
    }
    final items = <String>[];
    for (final entry in changed) {
      final row = _exact(entry, const {'title', 'name'});
      items.add(
        '${_title(row['title'])} · ${_name(row['name'])} 已变化或无法读取，请从电脑重新发送。',
      );
    }
    if (extra > 0) items.add('另有 $extra 份文件无法读取。');
    if (count > 0) items.add('有 $count 批成品已换版或失效，请在电脑上核对。');
    return List.unmodifiable(items);
  }

  Future<List<PartnerResultItem>> list(
    PartnerLinkTransportConnector connector,
  ) => _guard(() async {
    _issues = const [];
    final all = await _exchange<List<PartnerResultItem>?>(
      connector,
      const {'op': _listBatchesOp},
      (channel) async {
        final result = <PartnerResultItem>[];
        final ids = <String>{};
        for (var index = 0; index < _maxSavedBatches; index++) {
          final frame = decodePartnerLinkJson(await channel.receive(_timeout));
          if (index == 0 &&
              frame is Map &&
              frame.length == 1 &&
              frame['error'] == PartnerLinkCode.invalidFrame) {
            return null;
          }
          final page = partnerLinkObject(frame, {
            'title',
            'items',
            'more',
            if (index == 0) 'issues',
          });
          if (!page.containsKey('title') || !page.containsKey('items')) {
            partnerLinkInvalid();
          }
          if (page.containsKey('issues')) _issues = _readIssues(page['issues']);
          final more = page['more'];
          if (more is! bool) partnerLinkInvalid();
          final rows = _parseList({
            'title': page['title'],
            'items': page['items'],
          }, withOrigin: true);
          if ((rows.isEmpty && (more || index > 0)) ||
              rows.any((e) => !ids.add(e.id))) {
            partnerLinkInvalid();
          }
          result.addAll(rows);
          if (!more) return List.unmodifiable(result);
          await _send(channel, {'nextBatch': index + 1});
        }
        partnerLinkInvalid();
      },
    );
    if (all != null) return all;
    final versioned = await _exchange<List<PartnerResultItem>?>(
      connector,
      const {'op': _listOriginOp},
      (channel) async {
        final data = decodePartnerLinkJson(await channel.receive(_timeout));
        if (data is Map && data.length == 1 && data['error'] is String) {
          if (data['error'] == PartnerLinkCode.invalidFrame) {
            return null;
          }
          throw partnerLinkRefusalFromReason(
            data['error'] as String,
            fallbackMessage: '电脑未确认成品列表，请重新核对。',
          );
        }
        return _parseList(data, withOrigin: true);
      },
    );
    if (versioned != null) {
      return versioned;
    }
    return _exchange<List<PartnerResultItem>>(connector, const {'op': 'list'}, (
      channel,
    ) async {
      final response = await _read(channel, const {'title', 'items'});
      return _parseList(response, withOrigin: false);
    });
  });

  List<PartnerResultItem> _parseList(Object? raw, {required bool withOrigin}) {
    final response = _exact(raw, const {'title', 'items'});
    final rows = response['items'];
    if (rows is! List || rows.length > PartnerWorkPreview.limit) {
      partnerLinkInvalid();
    }
    if (rows.isEmpty) {
      if (response['title'] != null) {
        partnerLinkInvalid();
      }
      return const <PartnerResultItem>[];
    }
    final title = _title(response['title']);
    final items = [
      for (final row in rows)
        PartnerResultItem._parse(
          _actions.pair,
          title,
          row,
          allowOrigin: withOrigin,
        ),
    ];
    if (items.map((item) => item.id).toSet().length != items.length ||
        items.map((item) => item.name.toLowerCase()).toSet().length !=
            items.length) {
      partnerLinkInvalid();
    }
    return List<PartnerResultItem>.unmodifiable(items);
  }

  bool accepts(PartnerResultItem item, String pair) =>
      item._pair == pair && pair == _actions.pair;

  /// 只补发原选择的签收。重建的行始终附带原票据，不能退回 get 或改用新配对。
  Future<File> retryReceipt(
    PartnerLinkTransportConnector connector, {
    required String pair,
    required String title,
    required Map<String, Object> row,
    required File file,
    required String ticket,
    PartnerResultItem? selection,
  }) => _guard(() async {
    if (pair != _actions.pair || partnerLinkSessionId(ticket) == null) {
      throw _stale;
    }
    final stored = PartnerResultItem._parse(
      pair,
      _title(title),
      row,
      allowOrigin: true,
    );
    final item = selection ?? stored;
    if (item._busy) throw _unavailable;
    if (item._received || item._version != stored._version) throw _stale;
    final previous = item._pending;
    if (previous != null &&
        (previous.ticket != ticket ||
            !p.equals(previous.file.path, file.path))) {
      throw _stale;
    }
    item._pending = (file: file, ticket: ticket);
    return receive(connector, item);
  });

  /// 仅在手机明确选择此行后调用。中断后可用同一行重试，包括最终回执丢失。
  /// 已回读的私有副本须先交给本机记录。记录失败时不能通知电脑撤下文件。
  Future<File> receive(
    PartnerLinkTransportConnector connector,
    PartnerResultItem item, {
    Future<void> Function(File file, String ticket)? beforeAck,
  }) => _guard(() async {
    if (item._pair != _actions.pair || item._received) throw _stale;
    if (item._busy) throw _unavailable;
    item._busy = true;
    try {
      await _actions.checkCurrent();
      final root = await _directory();
      final pending = item._pending;
      if (pending != null) {
        if (!p.equals(root.path, pending.file.parent.parent.path)) throw _stale;
        await _verify(pending.file, item);
        if (beforeAck != null) {
          await beforeAck(pending.file, pending.ticket);
          await _actions.checkCurrent();
        }
      }
      final file = await _exchange(
        connector,
        {
          'op': pending == null
              ? (item.origin == null ? 'get' : _getOriginOp)
              : (item.origin == null ? 'ack' : _ackOriginOp),
          'id': item.id,
          'version': item._version,
          'ticket': ?pending?.ticket,
        },
        (channel) async {
          if (pending == null) {
            final downloaded = await _download(channel, root, item);
            item._pending = downloaded;
            await _actions.checkCurrent();
            if (beforeAck != null) {
              await beforeAck(downloaded.file, downloaded.ticket);
              await _actions.checkCurrent();
            }
            await _send(channel, {
              'ack': downloaded.ticket,
              'sha256': item.sha256,
            });
          }
          final saved = item._pending!;
          final receipt = await _read(channel, const {'received', 'ticket'});
          if (receipt['received'] != item.id ||
              receipt['ticket'] != saved.ticket) {
            partnerLinkInvalid();
          }
          await _verify(saved.file, item);
          return saved.file;
        },
      );
      item._received = true;
      item._pending = null;
      return file;
    } finally {
      item._busy = false;
    }
  });

  Future<Directory> _directory() async {
    var dir = _privateRoot ?? await getApplicationSupportDirectory();
    await _regular(dir);
    for (final name in [PartnerPaths.inboxDir, _actions.pair]) {
      dir = Directory(p.join(dir.path, name));
      if (await FileSystemEntity.type(dir.path, followLinks: false) ==
          FileSystemEntityType.notFound) {
        await dir.create();
      }
      await _regular(dir);
    }
    return dir;
  }

  Future<Uint8List> _readBytes(
    PartnerLinkChannel channel,
    PartnerResultItem item,
  ) async {
    final bytes = Uint8List(item.bytes);
    for (var offset = 0; offset < item.bytes;) {
      final frame = await _read(channel, const {'offset', 'data'});
      final data = frame['data'];
      if (frame['offset'] is! int ||
          frame['offset'] != offset ||
          data is! String) {
        partnerLinkInvalid();
      }
      final part = base64Decode(data);
      if (part.length != min(_slice, item.bytes - offset) ||
          base64Encode(part) != data) {
        partnerLinkInvalid();
      }
      bytes.setRange(offset, offset + part.length, part);
      offset += part.length;
      if (offset < item.bytes && offset % (_window * _slice) == 0) {
        if (offset % _chunk == 0) await _actions.checkCurrent();
        await _send(channel, {'next': offset});
      }
    }
    if (blobSha256Hex(bytes) != item.sha256) throw _mismatch;
    return bytes;
  }

  Future<Uint8List> preview(
    PartnerLinkTransportConnector connector,
    PartnerResultItem item,
  ) => _guard(() async {
    if (item._pair != _actions.pair || item._received || item.origin == null) {
      throw _stale;
    }
    if (item._busy) throw _unavailable;
    item._busy = true;
    try {
      return await _exchange(
        connector,
        {'op': _previewOriginOp, 'id': item.id, 'version': item._version},
        (channel) async {
          final bytes = await _readBytes(channel, item);
          final end = await _read(channel, const {'end', 'version', 'preview'});
          if (end['preview'] != true ||
              end['end'] != item.id ||
              end['version'] != item._version) {
            throw _mismatch;
          }
          return bytes;
        },
      );
    } finally {
      item._busy = false;
    }
  });

  Future<({File file, String ticket})> _download(
    PartnerLinkChannel channel,
    Directory root,
    PartnerResultItem item,
  ) async {
    final bytes = await _readBytes(channel, item);
    final end = await _read(channel, const {'end', 'version', 'ticket'});
    final ticket = partnerLinkSessionId(end['ticket']);
    if (ticket == null ||
        end['end'] != item.id ||
        end['version'] != item._version) {
      throw _mismatch;
    }
    await _actions.checkCurrent();
    // 目录名由手机生成。只在整件通过校验后创建文件，不覆盖此前接收的同名文件。
    await _regular(root);
    final dir = await root.createTemp('result-');
    final file = File(p.join(dir.path, item.name));
    var created = false;
    try {
      await _regular(dir);
      await file.create(exclusive: true);
      created = true;
      await _regular(file);
      await file.writeAsBytes(bytes, flush: true);
      await _verify(file, item);
      return (file: file, ticket: ticket);
    } on Object {
      // 只清除此调用创建的文件及空目录，不递归删除。
      await _regular(dir);
      if (created && await file.exists()) await file.delete();
      await dir.delete();
      rethrow;
    }
  }

  Future<T> _exchange<T>(
    PartnerLinkTransportConnector connector,
    Map<String, Object?> request,
    Future<T> Function(PartnerLinkChannel) read,
  ) => _guard(() async {
    await _actions.checkCurrent();
    return _actions.preview.withChannel(connector, (channel) async {
      await _actions.checkCurrent();
      await channel
          .send(_prefix + jsonEncode({'pair': _actions.pair, ...request}))
          .timeout(_timeout);
      final result = await read(channel);
      await _actions.checkCurrent();
      return result;
    });
  });
}
