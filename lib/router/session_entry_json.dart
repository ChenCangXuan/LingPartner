/// SessionEntry 的可持久化 JSON 形态（契约 04 §4.7.9）。
///
/// 基础编码与解码只碰六个字段；读侧遇到坏形状一律返回 null 而不抛，
/// 这样 session_history 里一条损坏的旧行不会影响其余历史条目回读。
///
/// `worklineIds` 是可选第七键，只挂在带工作线回执的 assistant 行上。
/// 它**不改变**既有六个键的语义：旧库里没有这个键的行照常解码。
///
/// **本文件不碰 `dart:io`**：附件落盘与历史图片回放的文件读写都在
/// `lib/services/file_library/chat_attachment_io.dart`，本层只编排消息形状并
/// 通过注入的读口子取值（RW-2 反向断言禁止 `lib/router/**` 出现裸 `File(`）。
library;

import '../services/file_library/chat_attachment_service.dart'
    show PendingWorkspaceFile;
import 'model_request.dart' show ModelContentPart, ModelMessage;
import 'session_window.dart';

/// 持久化在 `session_history` 扩展元数据中的用户附件轻量摘要。
class PersistedChatAttachment {
  const PersistedChatAttachment({
    required this.name,
    required this.mime,
    required this.isImage,
    this.localPath,
    this.submittedWorkspaceFile,
  });

  final String name;
  final String mime;
  final bool isImage;
  final String? localPath;

  /// 本次点击发送选择的文件，只在内存传递，不进入历史 JSON。
  final PendingWorkspaceFile? submittedWorkspaceFile;

  /// 丢弃本轮的文件引用；交给跨轮窗口与落库代码的只能是摘要。
  PersistedChatAttachment withoutSubmission() => submittedWorkspaceFile == null
      ? this
      : PersistedChatAttachment(
          name: name,
          mime: mime,
          isImage: isImage,
          localPath: localPath,
        );

  Map<String, Object?> toJson() => <String, Object?>{
    'name': name,
    'mime': mime,
    'isImage': isImage,
    if (localPath != null && localPath!.trim().isNotEmpty)
      'localPath': localPath!.trim(),
  };

  static PersistedChatAttachment? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final Object? name = raw['name'];
    if (name is! String || name.trim().isEmpty) return null;
    final Object? mime = raw['mime'];
    final Object? isImage = raw['isImage'];
    final Object? localPath = raw['localPath'];
    return PersistedChatAttachment(
      name: name.trim(),
      mime: mime is String && mime.trim().isNotEmpty
          ? mime.trim()
          : (isImage == true ? 'image/jpeg' : 'application/octet-stream'),
      isImage: isImage == true,
      localPath: localPath is String && localPath.trim().isNotEmpty
          ? localPath.trim()
          : null,
    );
  }
}

/// 从 partner 载荷里读可选的用户附件持久化清单（`metadata['attachments']`）。
List<PersistedChatAttachment> attachmentsOfPayload(Object? raw) {
  final Map<String, Object?>? meta = metadataOfPayload(raw);
  final Object? list = meta?['attachments'];
  if (list is! List) return const <PersistedChatAttachment>[];
  final List<PersistedChatAttachment> out = <PersistedChatAttachment>[];
  for (final Object? item in list) {
    final PersistedChatAttachment? parsed = PersistedChatAttachment.tryFromJson(
      item,
    );
    if (parsed != null) out.add(parsed);
  }
  return List<PersistedChatAttachment>.unmodifiable(out);
}

const int _kMaxReplayImagesPerMessage = 4;

/// 读一张历史附件图片字节的口子（Router 不做裸文件读写）。
///
/// 实现由 `lib/services/file_library/chat_attachment_io.dart` 提供、在调用点注入；
/// 约定**不许抛**，读不到就返回 null（那一张图降级为空缺，不影响整轮历史注入）。
typedef AttachmentImageBytesReader = List<int>? Function(String path);

/// 构建历史用户消息：近 2 轮内自动把已落盘图片以多模态块带回上下文，更早轮次降级为轻量标注。
///
/// [readImageBytes] 是外部注入的读文件口子：本层只编排消息形状，不碰 `dart:io`
/// （`test/router/router_loop_test.dart` 的 RW-2 反向断言）。
ModelMessage buildHistoricalUserMessageWithAttachments({
  required String body,
  required List<PersistedChatAttachment>? attachments,
  required bool includeInlineImages,
  required AttachmentImageBytesReader readImageBytes,
}) {
  if (attachments == null || attachments.isEmpty) return ModelMessage.user(body);
  final List<PersistedChatAttachment> images = attachments
      .where((PersistedChatAttachment a) => a.isImage)
      .toList(growable: false);
  if (images.isEmpty) {
    final String names = attachments.map((PersistedChatAttachment a) => a.name).join('、');
    return ModelMessage.user(body.trim().isEmpty ? '[附带文件: $names]' : '$body\n[附带文件: $names]');
  }
  final String imageNames = images.map((PersistedChatAttachment a) => a.name).join('、');
  if (includeInlineImages) {
    final List<ModelContentPart> imageParts = <ModelContentPart>[];
    for (final PersistedChatAttachment img in images) {
      if (imageParts.length >= _kMaxReplayImagesPerMessage) break;
      final String? path = img.localPath;
      if (path == null || path.isEmpty) continue;
      try {
        final List<int>? bytes = readImageBytes(path);
        if (bytes == null || bytes.isEmpty) continue;
        imageParts.add(ModelContentPart.imageBytes(bytes, mimeType: img.mime));
      } catch (_) {}
    }
    if (imageParts.isNotEmpty) {
      final String annotated = body.trim().isEmpty ? '[附带图片: $imageNames]' : '$body\n[附带图片: $imageNames]';
      return ModelMessage.user(annotated, parts: <ModelContentPart>[ModelContentPart.text(annotated), ...imageParts]);
    }
  }
  return ModelMessage.user(body.trim().isEmpty ? '[历史曾发送图片: $imageNames]' : '$body\n[历史曾发送图片: $imageNames]');
}

/// 把一条会话窗口条目编码成 session_history 的 partner 载荷。
Map<String, Object?> encodeSessionEntry(SessionEntry entry) =>
    <String, Object?>{
      'seq': entry.seq,
      'role': entry.role,
      'text': entry.text,
      'kind': entry.kind,
      'lineage': entry.lineage,
      'shadowedTokenCount': entry.shadowedTokenCount,
    };

/// 编码一条会话条目，可选附加工作线 id、提案 id 与扩展元数据（如 `contextAnchor`、`uiActionReceipt`）。
///
/// 空列表与空元数据不写入冗余键，保持旧库格式 100% 兼容。
Map<String, Object?> encodeSessionEntryWithMetadata(
  SessionEntry entry, {
  List<String> worklineIds = const <String>[],
  List<String> proposalIds = const <String>[],
  Map<String, Object?>? metadata,
}) {
  final Map<String, Object?> base = encodeSessionEntry(entry);
  List<String> normalize(List<String> source) {
    final List<String> out = <String>[];
    for (final String raw in source) {
      final String id = raw.trim();
      if (id.isEmpty || out.contains(id)) continue;
      out.add(id);
    }
    return out;
  }

  final List<String> worklines = normalize(worklineIds);
  final List<String> proposals = normalize(proposalIds);
  final bool hasMeta = metadata != null && metadata.isNotEmpty;
  if (worklines.isEmpty && proposals.isEmpty && !hasMeta) return base;
  return <String, Object?>{
    ...base,
    if (worklines.isNotEmpty) 'worklineIds': worklines,
    if (proposals.isNotEmpty) 'proposalIds': proposals,
    if (hasMeta) 'metadata': Map<String, Object?>.unmodifiable(metadata),
  };
}

/// 编码一条 assistant 回执，并额外带上该气泡要挂的工作线 id 与提案 id。
///
/// 空列表等同普通编码（不写空数组）；id 去空白、去重、保序。
Map<String, Object?> encodeSessionEntryWithWorklines(
  SessionEntry entry,
  List<String> worklineIds, {
  List<String> proposalIds = const <String>[],
}) => encodeSessionEntryWithMetadata(
  entry,
  worklineIds: worklineIds,
  proposalIds: proposalIds,
);

/// 从 partner 载荷里读可选扩展元数据表（如 `contextAnchor`、`uiActionReceipt`）。
Map<String, Object?>? metadataOfPayload(Object? raw) {
  if (raw is! Map) return null;
  final Object? meta = raw['metadata'];
  if (meta is! Map) return null;
  return <String, Object?>{
    for (final MapEntry<Object?, Object?> e in meta.entries)
      e.key.toString(): e.value,
  };
}

/// 从 partner 载荷里读回执气泡挂的工作线 id。
///
/// 只接受字符串列表，坏项直接跳过；没有这个键就是空列表。
List<String> worklineIdsOfPayload(Object? raw) =>
    _stringIdsOfPayload(raw, 'worklineIds');

/// 从 partner 载荷里读回执气泡挂的业务提案 id。
List<String> proposalIdsOfPayload(Object? raw) =>
    _stringIdsOfPayload(raw, 'proposalIds');

List<String> _stringIdsOfPayload(Object? raw, String key) {
  if (raw is! Map) return const <String>[];
  final Object? ids = raw[key];
  if (ids is! List) return const <String>[];
  final List<String> out = <String>[];
  for (final Object? item in ids) {
    if (item is String && item.trim().isNotEmpty) out.add(item.trim());
  }
  return List<String>.unmodifiable(out);
}

/// 把 partner 载荷解码回条目；形状不合法时返回 null。
SessionEntry? decodeSessionEntry(Object? raw) {
  if (raw is! Map) return null;
  final Object? seq = raw['seq'];
  final Object? kind = raw['kind'];
  if (seq is! int ||
      kind is! String ||
      !SessionEntryKind.all.contains(kind)) {
    return null;
  }
  final Object? role = raw['role'];
  final Object? text = raw['text'];
  final Object? lineage = raw['lineage'];
  final Object? shadowedTokenCount = raw['shadowedTokenCount'];
  return SessionEntry(
    seq: seq,
    role: role is String ? role : '',
    text: text is String ? text : '',
    kind: kind,
    lineage: lineage is List
        ? <int>[for (final Object? item in lineage) if (item is int) item]
        : null,
    shadowedTokenCount: shadowedTokenCount is int
        ? shadowedTokenCount
        : null,
  );
}
