part of 'partner_desktop_source.dart';

/// 电脑主聊最近一页在本机的只读快照。
///
/// 只保存消息原文与时间，不保存草稿、回执、结果、附件和任何可操作入口。命中只用于
/// 先把上次看到的内容显示出来，能否发送、确认或撤销一律等本次连接重新核实授权，快照
/// 不冒充可操作。键由配对、伙伴和会话组成，换账号、换配对或撤销授权时由装配层清除。
class PartnerDesktopCache {
  PartnerDesktopCache(String root, this.pairingKey, DesktopDraftOwner owner)
    : _directory = Directory(p.join(root, '.paired-chat-preview')),
      key = sha256
          .convert(
            utf8.encode(jsonEncode([pairingKey, owner.persona, owner.session])),
          )
          .toString();

  // 旧快照可能包含手机刚补给电脑的历史，只换只读预览格式，保留正文和草稿。
  static const int formatVersion = 2;
  static const int maxBytes = 4 * 1024 * 1024;
  static const String filePrefix = '.desktop-page-';

  final String pairingKey;
  final String key;
  final Directory _directory;

  /// 同一文件的读写排队：旧页面写入先于新页面读取，失败不截断后续写入。
  static final _pending = <String, Future<void>>{};

  File get file => File(p.join(_directory.path, '$filePrefix$key.json'));

  /// 读回本机快照。缺失、过期格式、键不符或文件损坏都返回 null，并清掉坏文件。
  Future<PartnerDesktopPreview?> load() =>
      _serial(() async {
        if (await FileSystemEntity.type(_directory.path, followLinks: false) !=
            FileSystemEntityType.directory) {
          return null;
        }
        final type = await FileSystemEntity.type(file.path, followLinks: false);
        if (type == FileSystemEntityType.notFound) return null;
        if (type != FileSystemEntityType.file) throw const FormatException();
        if (await file.length() > maxBytes) throw const FormatException();
        final preview = PartnerDesktopPreview.parse(
          jsonDecode(await file.readAsString()),
          pairingKey: pairingKey,
          ownerKey: key,
        );
        if (preview == null) throw const FormatException();
        return preview.items.isEmpty ? null : preview;
      }).catchError((Object _) async {
        try {
          await _serial(() async {
            if (await file.exists()) await file.delete();
          });
        } on Object {
          // 坏文件删不掉只影响下次仍然读不到，不向外抛。
        }
        return null;
      });

  Future<void> save(PartnerDesktopPreview preview) => _serial(() async {
    final items = preview.items;
    if (items.isEmpty) {
      if (await file.exists()) await file.delete();
      return;
    }
    await _directory.create(recursive: true);
    var fitted = items;
    Map<String, Object?> encoded() => {
      'v': formatVersion,
      'pair': pairingKey,
      'owner': key,
      'savedAt': preview.savedAtMs,
      'items': [for (final item in fitted) item.toJson()],
    };
    var data = utf8.encode(jsonEncode(encoded()));
    // 超出单文件预算就丢掉较早的几条，宁可少显示也不写半截。
    while (data.length > maxBytes && fitted.length > 1) {
      fitted = fitted.sublist(fitted.length ~/ 2);
      data = utf8.encode(jsonEncode(encoded()));
    }
    if (data.length > maxBytes) return;
    final temp = File('${file.path}.${const Uuid().v4()}.tmp');
    await temp.create(exclusive: true);
    try {
      await temp.writeAsBytes(data, flush: true);
      await temp.rename(file.path);
    } finally {
      if (await temp.exists()) await temp.delete();
    }
  });

  Future<void> clear() => _serial(() async {
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type == FileSystemEntityType.file) await file.delete();
  });

  /// 撤销配对、换电脑时清掉这一配对写下的全部快照。
  static Future<void> clearPairing(String root, String pairingKey) =>
      _clearWhere(
        Directory(p.join(root, '.paired-chat-preview')),
        (saved) => saved['pair'] == pairingKey,
      );

  /// 换账号时清掉本机全部电脑主聊快照。
  static Future<void> clearRoot(String root) =>
      _clearWhere(Directory(p.join(root, '.paired-chat-preview')), (_) => true);

  static Future<void> _clearWhere(
    Directory directory,
    bool Function(Map<dynamic, dynamic> saved) match,
  ) async {
    await Future.wait(_pending.values.toList());
    if (await FileSystemEntity.type(directory.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return;
    }
    await for (final entry in directory.list(followLinks: false)) {
      if (entry is! File || !p.basename(entry.path).startsWith(filePrefix)) {
        continue;
      }
      try {
        final saved = jsonDecode(await entry.readAsString());
        if (saved is Map && !match(saved)) continue;
        await entry.delete();
      } on Object {
        // 无法解析的旧快照直接删除，避免它拖住后续读取。
        try {
          await entry.delete();
        } on Object {
          // 删不掉就留着，不影响读取路径。
        }
      }
    }
  }

  Future<T> _serial<T>(Future<T> Function() action) {
    final path = file.path;
    final before = _pending[path] ?? Future<void>.value();
    final result = before.then((_) => action());
    final done = result.then<void>((_) {}, onError: (Object _) {});
    _pending[path] = done;
    unawaited(
      done.then((_) {
        if (identical(_pending[path], done)) _pending.remove(path);
      }),
    );
    return result;
  }
}

/// 一段可以直接上屏的只读内容。没有任何可操作入口，也不带本机草稿状态。
class PartnerDesktopPreview {
  const PartnerDesktopPreview({required this.items, required this.savedAtMs});

  final List<PartnerDesktopPreviewItem> items;
  final int savedAtMs;

  bool get isEmpty => items.isEmpty;

  List<PartnerMessage> get messages => [
    for (final item in items)
      _DesktopMessage(
        item.id,
        text: item.text,
        fromPartner: item.fromPartner,
        createdAt: DateTime.fromMillisecondsSinceEpoch(item.atMs),
      ),
  ];

  DateTime get savedAt => DateTime.fromMillisecondsSinceEpoch(savedAtMs);

  /// 只收能独立看懂的纯文本行。待确认的草稿卡离开电脑对话就失去上下文，不进快照。
  factory PartnerDesktopPreview._fromPage(_Page page, {DateTime? at}) =>
      PartnerDesktopPreview(
        items: List.unmodifiable(<PartnerDesktopPreviewItem>[
          for (final item in page.items)
            if (_snapshottable(item))
              PartnerDesktopPreviewItem(
                id: item.id,
                fromPartner: item.fromPartner,
                text: item.text,
                atMs: (item.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0))
                    .millisecondsSinceEpoch,
              ),
        ]),
        savedAtMs: (at ?? DateTime.now()).millisecondsSinceEpoch,
      );

  static bool _snapshottable(_DesktopMessage item) {
    final draft = item.draft;
    return draft == null ||
        draft.status == 'committed' ||
        draft.status == 'undone';
  }

  static PartnerDesktopPreview? parse(
    Object? raw, {
    required String pairingKey,
    required String ownerKey,
  }) {
    if (raw is! Map) return null;
    final savedAt = raw['savedAt'];
    final list = raw['items'];
    if (raw['v'] != PartnerDesktopCache.formatVersion ||
        raw['pair'] != pairingKey ||
        raw['owner'] != ownerKey ||
        savedAt is! int ||
        list is! List ||
        list.length > PartnerDesktopChatProtocol.pageSize) {
      return null;
    }
    final items = <PartnerDesktopPreviewItem>[];
    for (final entry in list) {
      final item = PartnerDesktopPreviewItem.parse(entry);
      if (item == null) return null;
      items.add(item);
    }
    return PartnerDesktopPreview(
      items: List.unmodifiable(items),
      savedAtMs: savedAt,
    );
  }
}

class PartnerDesktopPreviewItem {
  const PartnerDesktopPreviewItem({
    required this.id,
    required this.fromPartner,
    required this.text,
    required this.atMs,
  });

  final String id;
  final bool fromPartner;
  final String text;
  final int atMs;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'partner': fromPartner,
    'text': text,
    'at': atMs,
  };

  static PartnerDesktopPreviewItem? parse(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final partner = raw['partner'];
    final text = raw['text'];
    final at = raw['at'];
    if (id is! String ||
        id.isEmpty ||
        partner is! bool ||
        text is! String ||
        at is! int) {
      return null;
    }
    return PartnerDesktopPreviewItem(
      id: id,
      fromPartner: partner,
      text: text,
      atMs: at,
    );
  }
}
