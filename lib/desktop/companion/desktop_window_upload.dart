part of 'desktop_live_session.dart';

List<MaterialCollectionCandidate> _windowCandidates(
  DesktopPartnerDraft draft,
) => [
  for (final file in draft.attachments)
    (
      name: file.name,
      isImage:
          file.bytes != null ||
          RegExp(r'\.(?:png|jpe?g)$', caseSensitive: false).hasMatch(file.name),
    ),
];

extension DesktopCollectionIntent on DesktopLiveSession {
  bool onlyCollects(DesktopPartnerDraft draft) =>
      draft.reference == null &&
      draft.workId == null &&
      onlyMaterialCollection(draft.text, _windowCandidates(draft));
}

typedef _WindowMaterials = ({String source, Uint8List? bytes, String? digest});

Future<_WindowMaterials> _windowMaterials(DesktopPartnerDraft draft) async {
  final candidates = _windowCandidates(draft);
  final request = explicitlyRequestedMaterialSlots(draft.text, candidates);
  final image = candidates.any((item) => item.isImage);
  final insert = explicitlyInsertedSlots(draft.text, candidates);
  if (request.isNotEmpty || image || insert.isNotEmpty) {
    if (draft.reference != null || draft.workId != null) {
      throw const DesktopSendNotice('请将这些附件单独发送，当前引用和附件已保留。');
    }
    try {
      if (draft.attachments.length > PartnerChatAttachment.maxCount) {
        throw const DesktopSendNotice(PartnerChatAttachment.limits);
      }
      final files = <PartnerChatAttachment>[];
      for (final file in draft.attachments) {
        files.add(await file.asChatOriginal());
        PartnerChatAttachment.checkBatch(files);
      }
      // 文件名和引用不拼进本人发出的收藏指令。摘要也参与失败重试的判重。
      final bytes = utf8.encode(
        jsonEncode([for (final f in files) f.toWire()]),
      );
      return (
        source: '',
        bytes: bytes,
        digest: sha256.convert(bytes).toString(),
      );
    } on DesktopSendNotice {
      rethrow;
    } on PartnerLinkRefusal {
      throw const DesktopSendNotice(
        '请核对文件类型和大小。${PartnerChatAttachment.limits}。',
      );
    } catch (_) {
      throw const DesktopSendNotice('附件已变更或无法读取，请移除后重新选择。');
    }
  }
  // 保留已有文字与表格速读的范围和大小上限。
  final attachments = StringBuffer();
  for (final file in draft.attachments) {
    try {
      final Uint8List bytes;
      try {
        bytes = await file.readVerifiedBytes();
      } catch (_) {
        throw const DesktopSendNotice('附件已变更或无法读取，请移除后重新选择。');
      }
      final contents = await DesktopDocuments.readVerifiedLocal(
        bytes,
        path: file.path!,
      );
      attachments.writeln(jsonEncode({'name': file.name, 'content': contents}));
    } on DesktopSendNotice {
      rethrow;
    } catch (_) {
      throw const DesktopSendNotice('有附件无法读取，请选择文本、Markdown、CSV 或 Excel 表格。');
    }
  }
  return (source: attachments.toString(), bytes: null, digest: null);
}

Future<void> _sendWindowMaterials(
  DesktopNotesConnection source,
  String persona,
  String id,
  Uint8List bytes,
  bool Function() current,
) async {
  var offset = 0;
  while (offset < bytes.length && current()) {
    final end = (offset + 32768).clamp(0, bytes.length);
    final result = await source.request('chat.attach', {
      'personaId': persona,
      'uploadId': id,
      'offset': offset,
      'data': base64Encode(Uint8List.sublistView(bytes, offset, end)),
    });
    if (result.length != 1 || result['received'] != end) {
      throw LocalRpcError.invalidResult;
    }
    offset = end;
  }
}
