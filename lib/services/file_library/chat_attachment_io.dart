/// 对话附件的文件实现：历史图片回放读取 + 附件落盘（契约 `04` §4.7.9）。
///
/// ## 为什么这两个函数不在 `lib/router/`
///
/// 它们原本在 `lib/router/session_entry_json.dart` 里直接 `File(path)` 读写。
/// Router 是编排层，`test/router/router_loop_test.dart` 的 RW-2 反向断言禁止
/// `lib/router/**` 出现裸 `File(`（同 `lib/router/projection_store.dart` 的说明）：
/// 落点、目录创建与失败处置属基础设施，编排层只调这些口子。
///
/// **行为与本层之前逐字相同**：落点 `$rootFilesDir/partner_chat_attachments`、
/// 文件名 `<微秒戳>_<序号>_<安全名>`、读失败/超限一律降级，都不改。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

import '../../router/model_request.dart' show ModelContentPart;
import '../../router/session_entry_json.dart' show PersistedChatAttachment;
import 'chat_attachment_service.dart'
    show ChatAttachmentService, ChatStagedAttachment, PendingWorkspaceFile;

/// 一张回放图片的字节上限（超过就不再把原图带回上下文）。
const int kMaxReplayImageBytes = 4 * 1024 * 1024;
const String _attachmentChanged = 'attachment-content-changed';
final RegExp _sha256Pattern = RegExp(r'^[0-9a-f]{64}$');

String? _normalizeSha256(String? value) {
  final String normalized = (value ?? '').trim().toLowerCase();
  return _sha256Pattern.hasMatch(normalized) ? normalized : null;
}

/// 读一张历史附件图片的字节，供近轮多模态回放。
///
/// 不存在 / 空文件 / 超过 [maxBytes] / 读失败一律返回 null，**从不向外抛**：
/// 回放是锦上添花，坏一张图不该把整轮历史注入打掉。
List<int>? readReplayImageBytes(
  String path, {
  int maxBytes = kMaxReplayImageBytes,
}) {
  try {
    final File file = File(path);
    if (!file.existsSync()) return null;
    final int len = file.lengthSync();
    if (len <= 0 || len > maxBytes) return null;
    final List<int> bytes = file.readAsBytesSync();
    return bytes.isEmpty ? null : bytes;
  } catch (_) {
    return null;
  }
}

/// 提交前异步核实全部已选原件，并冻结为同源的内存快照。
///
/// 任一件缺失、超界或与选择时冻结的大小/摘要不符都会抛出 [FormatException]，
/// 调用方不得在失败时落盘、写历史或清空草稿。成功后，模型内容、历史附件副本、
/// 气泡与随轮工作区文件都只消费这一份快照，不再按原路径重读。
Future<List<ChatStagedAttachment>> verifySubmittedChatAttachments(
  Iterable<ChatStagedAttachment> staged,
) async {
  final List<ChatStagedAttachment> source = staged.toList(growable: false);
  if (source.isEmpty) return const <ChatStagedAttachment>[];
  final List<ChatStagedAttachment> verified = <ChatStagedAttachment>[];
  for (final ChatStagedAttachment attachment in source) {
    final Uint8List bytes;
    final String digest;
    if (attachment.hasInMemoryBytes) {
      bytes = attachment.bytes;
      if (attachment.sizeBytes != null &&
          attachment.sizeBytes != bytes.length) {
        throw const FormatException(_attachmentChanged);
      }
      final String actual = crypto.sha256.convert(bytes).toString();
      final String? expected = _normalizeSha256(attachment.contentSha256);
      if (attachment.contentSha256 != null && expected != actual) {
        throw const FormatException(_attachmentChanged);
      }
      digest = actual;
    } else if (attachment.hasOriginalPath) {
      final int? declaredSize = attachment.sizeBytes;
      final String? expected = _normalizeSha256(attachment.contentSha256);
      if (declaredSize == null || declaredSize <= 0 || expected == null) {
        throw const FormatException(_attachmentChanged);
      }
      try {
        bytes = await attachment.readBytes();
      } on FileSystemException {
        throw const FormatException(_attachmentChanged);
      }
      if (bytes.isEmpty || bytes.length != declaredSize) {
        throw const FormatException(_attachmentChanged);
      }
      digest = expected;
    } else {
      throw const FormatException(_attachmentChanged);
    }
    verified.add(
      ChatStagedAttachment(
        id: attachment.id,
        kind: attachment.kind,
        name: attachment.name,
        mime: attachment.mime,
        bytes: bytes,
        originalPath: attachment.originalPath,
        sizeBytes: bytes.length,
        isTempCache: attachment.isTempCache,
        extractedText: attachment.extractedText,
        libraryEntryId: attachment.libraryEntryId,
        contentSha256: digest,
      ),
    );
  }
  return List<ChatStagedAttachment>.unmodifiable(verified);
}

/// 将单批聊天图片/文件附件持久化到应用私有目录，返回可落入 `session_history`
/// 元数据的摘要列表。
///
/// 图片和文档都保留真实字节，供历史回放与受控工作原件读取；落盘失败如实留
/// `localPath = null`，不抛、不重试。
Future<List<PersistedChatAttachment>> persistChatAttachmentsToDir(
  Iterable<({String name, String mime, bool isImage, List<int> bytes})> items, {
  required String? rootFilesDir,
}) async {
  final List<({String name, String mime, bool isImage, List<int> bytes})> list =
      items.toList(growable: false);
  if (list.isEmpty) return const <PersistedChatAttachment>[];
  Directory? dir;
  if (rootFilesDir != null && rootFilesDir.trim().isNotEmpty) {
    try {
      dir = Directory('$rootFilesDir/partner_chat_attachments');
      if (!dir.existsSync()) dir.createSync(recursive: true);
    } catch (_) {
      dir = null;
    }
  }
  final int stamp = DateTime.now().microsecondsSinceEpoch;
  final List<PersistedChatAttachment> out = <PersistedChatAttachment>[];
  for (int i = 0; i < list.length; i++) {
    final ({String name, String mime, bool isImage, List<int> bytes}) att =
        list[i];
    String? savedPath;
    if (dir != null && att.bytes.isNotEmpty) {
      final String cleaned = att.name.replaceAll(
        RegExp(r'[^A-Za-z0-9._-]+'),
        '_',
      );
      final String safeName =
          cleaned.isEmpty || cleaned == '.' || cleaned == '..'
          ? 'attachment'
          : cleaned;
      final String path = '${dir.path}/${stamp}_${i}_$safeName';
      try {
        await File(path).writeAsBytes(att.bytes, flush: true);
        savedPath = path;
      } catch (_) {
        savedPath = null;
      }
    }
    out.add(
      PersistedChatAttachment(
        name: att.name,
        mime: att.mime,
        isImage: att.isImage,
        localPath: savedPath,
      ),
    );
  }
  return List<PersistedChatAttachment>.unmodifiable(out);
}

/// 丢弃本轮刚刚落盘、但尚未进入历史或发送的附件副本。
///
/// 只删除 [persistChatAttachmentsToDir] 本轮返回的路径；清理失败不抛错，
/// 调用方仍须保留用户的草稿与待发送附件。
Future<void> discardPersistedChatAttachments(
  Iterable<PersistedChatAttachment> attachments,
) async {
  for (final PersistedChatAttachment attachment in attachments) {
    final String? path = attachment.localPath;
    if (path == null || path.isEmpty) continue;
    try {
      final File file = File(path);
      if (await file.exists()) await file.delete();
    } on FileSystemException {
      // 清理是失败路径的尽力补救，不能覆盖本轮更有意义的未发送结果。
    }
  }
}

/// Builds the existing model content for one explicit submission.
///
/// [staged] 必须是 [verifySubmittedChatAttachments] 返回的内存快照；未核实的
/// 路径项在这里直接拒绝，避免把空字节或路径替换件伪装成有效模型输入。
List<ModelContentPart> buildSubmittedChatParts(
  String text,
  List<ChatStagedAttachment> staged,
) {
  final List<ModelContentPart> parts = <ModelContentPart>[];
  if (text.isNotEmpty) parts.add(ModelContentPart.text(text));
  for (final ChatStagedAttachment att in staged) {
    if (!att.hasInMemoryBytes) {
      throw const FormatException(_attachmentChanged);
    }
    final Uint8List bytes = att.bytes;
    if (bytes.isEmpty) {
      throw const FormatException(_attachmentChanged);
    }
    if (att.isImage) {
      parts.add(ModelContentPart.imageBytes(bytes, mimeType: att.mime));
      continue;
    }
    final String? extracted =
        att.extractedText ??
        ChatAttachmentService.extractReadableText(
          bytes: bytes,
          name: att.name,
          mime: att.mime,
        );
    final String fileName = att.name;
    parts.add(
      ModelContentPart.text(
        extracted != null && extracted.trim().isNotEmpty
            ? '[附件文件: $fileName]\n$extracted'
            : '[附件文件: $fileName (${att.mime}, ${att.effectiveSizeBytes} bytes)，当前仅见文件名，如需读全文请派电脑端解析]',
      ),
    );
  }
  return parts;
}

/// Projects verified memory snapshots into the private history writer's inputs.
Iterable<({String name, String mime, bool isImage, List<int> bytes})>
chatAttachmentPersistenceInputs(List<ChatStagedAttachment> staged) {
  final List<({String name, String mime, bool isImage, List<int> bytes})> inputs =
      <({String name, String mime, bool isImage, List<int> bytes})>[];
  for (final ChatStagedAttachment attachment in staged) {
    if (!attachment.hasInMemoryBytes) {
      throw const FormatException(_attachmentChanged);
    }
    inputs.add((
      name: attachment.name,
      mime: attachment.mime,
      isImage: attachment.isImage,
      bytes: attachment.bytes,
    ));
  }
  return inputs;
}

/// Joins per-turn workspace inputs to the history summaries in selection order.
List<PersistedChatAttachment> bindSubmittedWorkspaceFiles(
  List<PersistedChatAttachment> historyAttachments,
  List<PendingWorkspaceFile> submittedFiles,
) {
  return [
    for (int i = 0; i < historyAttachments.length; i++)
      PersistedChatAttachment(
        name: historyAttachments[i].name,
        mime: historyAttachments[i].mime,
        isImage: historyAttachments[i].isImage,
        localPath: historyAttachments[i].localPath,
        submittedWorkspaceFile: submittedFiles[i],
      ),
  ];
}
