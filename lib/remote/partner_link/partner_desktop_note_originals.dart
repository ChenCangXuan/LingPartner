part of 'partner_desktop_chat_protocol.dart';

/// 已确认笔记引用的原件上限。手机和电脑按同一组数值校验清单及分片。
abstract final class PartnerDesktopNoteOriginalLimits {
  static const int maxFileBytes = 32 * 1024 * 1024;
  static const int maxBatchBytes = 64 * 1024 * 1024;
  static const int maxCount = 32;
  static const int chunkBytes = 32 * 1024;
}

/// 一条已绑定笔记的原件。只有不透明身份、显示名、大小和摘要，不含路径。
final class PartnerDesktopNoteOriginal {
  const PartnerDesktopNoteOriginal({
    required this.id,
    required this.name,
    required this.size,
    required this.sha256,
  });

  final String id, name, sha256;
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
  }.contains(_extension);

  String get _extension {
    final dot = name.lastIndexOf('.');
    return dot < 0 ? '' : name.substring(dot).toLowerCase();
  }

  String get kind => image
      ? 'image'
      : switch (_extension) {
          '.pdf' => 'pdf',
          '.html' || '.htm' => 'html',
          _ => 'other',
        };

  Map<String, Object?> get wire => {
    'id': id,
    'name': name,
    'size': size,
    'sha256': sha256,
  };

  static PartnerDesktopNoteOriginal? parse(Object? raw) {
    if (raw is! Map || raw.length != 4) return null;
    final data = <String, Object?>{
      for (final entry in raw.entries) '${entry.key}': entry.value,
    };
    final id = data['id'];
    final name = data['name'];
    final size = data['size'];
    final digest = data['sha256'];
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
        size < 1 ||
        size > PartnerDesktopNoteOriginalLimits.maxFileBytes ||
        digest is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(digest)) {
      return null;
    }
    return PartnerDesktopNoteOriginal(
      id: id,
      name: name,
      size: size,
      sha256: digest,
    );
  }

  static List<PartnerDesktopNoteOriginal>? parseList(Object? raw) {
    if (raw is! List ||
        raw.length > PartnerDesktopNoteOriginalLimits.maxCount) {
      return null;
    }
    final result = <PartnerDesktopNoteOriginal>[];
    final ids = <String>{};
    var total = 0;
    for (final value in raw) {
      final item = parse(value);
      if (item == null || !ids.add(item.id)) return null;
      total += item.size;
      if (total > PartnerDesktopNoteOriginalLimits.maxBatchBytes) return null;
      result.add(item);
    }
    return List<PartnerDesktopNoteOriginal>.unmodifiable(result);
  }

  @override
  bool operator ==(Object other) =>
      other is PartnerDesktopNoteOriginal &&
      id == other.id &&
      name == other.name &&
      size == other.size &&
      sha256 == other.sha256;

  @override
  int get hashCode => Object.hash(id, name, size, sha256);
}

typedef PartnerDesktopNoteOriginalReference = ({
  int start,
  int end,
  String id,
  String label,
  bool image,
});

/// 同一次已核实记录读取得到的笔记正文与可读原件。
final class PartnerDesktopNoteOriginalManifest {
  PartnerDesktopNoteOriginalManifest._({
    required this.messageId,
    required this.key,
    required this.title,
    required this.version,
    required String noteBody,
    required List<PartnerDesktopNoteOriginal> assetList,
  }) : body = noteBody,
       assets = List<PartnerDesktopNoteOriginal>.unmodifiable(assetList),
       assetsById = Map<String, PartnerDesktopNoteOriginal>.unmodifiable({
         for (final item in assetList) item.id: item,
       }),
       references = List<PartnerDesktopNoteOriginalReference>.unmodifiable([
         for (final link in PortableNoteAttachment.inlineReferences(noteBody))
           (
             start: link.start,
             end: link.end,
             id: link.id,
             label: link.label,
             image: link.image,
           ),
       ]);

  final String messageId, key, title, body;
  final int version;
  final List<PartnerDesktopNoteOriginal> assets;
  final Map<String, PartnerDesktopNoteOriginal> assetsById;

  /// 正文中可原位显示的显式链接。缺失原件仍保留位置和显示文字。
  final List<PartnerDesktopNoteOriginalReference> references;
}

/// 专用读取只接受已确认笔记的结果身份。每次分片都重新核对配对和记录版本。
extension PartnerDesktopNoteOriginalsProtocol on PartnerDesktopChatProtocol {
  bool get canReadNoteOriginals =>
      _canRead &&
      sessionId.isNotEmpty &&
      _scopes.containsAll(PartnerLinkScopes.noteOriginalScopes);

  Future<PartnerDesktopNoteOriginalManifest?> readNoteOriginals(
    String personaId,
    String messageId,
    PresentResult result,
  ) async {
    _check(personaId, allowed: canReadNoteOriginals);
    if (result.source != PresentSource.pairedDesktop ||
        result.kind != PresentKind.note ||
        PartnerDesktopDraft.sequence(messageId) == null ||
        !PartnerDesktopDraft.validPreview(result.id)) {
      partnerLinkInvalid();
    }
    final reply = await _call(PartnerDesktopChatProtocol.noteOriginalsMethod, {
      'personaId': personaId,
      'messageId': messageId,
      'key': result.id,
    }).timeout(PartnerDesktopChatProtocol._timeout);
    const base = {'messageId', 'key', 'kind', 'found'};
    final data = partnerLinkObject(reply, const {
      ...base,
      'title',
      'body',
      'version',
      'assets',
    });
    if (data['messageId'] != messageId ||
        data['key'] != result.id ||
        data['kind'] != 'note') {
      partnerLinkInvalid();
    }
    final found = data['found'];
    if (found == false) {
      if (data.length != base.length) partnerLinkInvalid();
      return null;
    }
    if (found != true ||
        data.length != base.length + 4 ||
        !PartnerDesktopChatProtocol.validText(data['title'], limit: 256) ||
        !PartnerDesktopChatProtocol.validText(data['body'], limit: 65536) ||
        data['version'] is! int ||
        (data['version'] as int) < 1) {
      partnerLinkInvalid();
    }
    final assets = PartnerDesktopNoteOriginal.parseList(data['assets']);
    if (assets == null) partnerLinkInvalid();
    return PartnerDesktopNoteOriginalManifest._(
      messageId: messageId,
      key: result.id,
      title: data['title'] as String,
      noteBody: data['body'] as String,
      version: data['version'] as int,
      assetList: assets,
    );
  }

  Future<Uint8List> readNoteOriginal(
    String personaId, {
    required String messageId,
    required PartnerDesktopNoteOriginalManifest note,
    required PartnerDesktopNoteOriginal original,
  }) async {
    _check(personaId, allowed: canReadNoteOriginals);
    if (note.messageId != messageId ||
        PartnerDesktopDraft.sequence(messageId) == null ||
        !PartnerDesktopDraft.validPreview(note.key) ||
        note.version < 1 ||
        note.assetsById[original.id] != original) {
      partnerLinkInvalid();
    }
    final bytes = BytesBuilder(copy: false);
    while (bytes.length < original.size) {
      final offset = bytes.length;
      final reply = await _call(
        PartnerDesktopChatProtocol.noteOriginalsMethod,
        {
          'personaId': personaId,
          'messageId': messageId,
          'key': note.key,
          'version': note.version,
          'attachmentId': original.id,
          'digest': original.sha256,
          'offset': offset,
          'length': PartnerDesktopNoteOriginalLimits.chunkBytes,
        },
      ).timeout(PartnerDesktopChatProtocol._timeout);
      final data = partnerLinkObject(reply, const {
        'messageId',
        'key',
        'version',
        'attachmentId',
        'digest',
        'offset',
        'eof',
        'chunkBase64',
      });
      final encoded = data['chunkBase64'];
      if (data['messageId'] != messageId ||
          data['key'] != note.key ||
          data['version'] != note.version ||
          data['attachmentId'] != original.id ||
          data['digest'] != original.sha256 ||
          data['version'] is! int ||
          data['offset'] is! int ||
          data['offset'] != offset ||
          data['eof'] is! bool ||
          encoded is! String ||
          encoded.length > 43692) {
        partnerLinkInvalid();
      }
      final Uint8List chunk;
      try {
        chunk = base64Decode(encoded);
      } on FormatException {
        partnerLinkInvalid();
      }
      if (base64Encode(chunk) != encoded) partnerLinkInvalid();
      final end = offset + chunk.length;
      final remaining = original.size - offset;
      final expected = remaining < PartnerDesktopNoteOriginalLimits.chunkBytes
          ? remaining
          : PartnerDesktopNoteOriginalLimits.chunkBytes;
      if (chunk.length != expected ||
          end > original.size ||
          data['eof'] != (end == original.size)) {
        partnerLinkInvalid();
      }
      bytes.add(chunk);
    }
    final value = bytes.takeBytes();
    if (sha256.convert(value).toString() != original.sha256) {
      partnerLinkInvalid();
    }
    return value;
  }
}
