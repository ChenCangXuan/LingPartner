/// 输入区已选附件的**最小只读托盘协议**。
///
/// 伙伴对话页与远控输入栏各自持有自己的附件模型（ChatStagedAttachment /
/// RemoteAttachmentDraft），两边不合并、也不互相 import；这一层只规定
/// 「一枚已选附件在托盘里必须能说清什么」，让缩略条、上限提示、预览与
/// 删除角标的读法在两端一致。
///
/// 只读：这里不放回调、不落库、不碰上传。谁把附件挂上来，谁负责删和重试。
library;

import 'dart:typed_data';

/// 托盘里这枚附件的类别：图片按方形缩略图显示，文件按胶囊显示。
enum ComposerAttachmentTrayKind { image, file }

/// 托盘里这枚附件的状态：只有失败态才给「重试」，其余只给删除。
enum ComposerAttachmentTrayState { ready, uploading, failed }

/// 托盘里的一枚附件（只读快照）。
///
/// [previewBytes] 是**已经解好码的原始字节**：调用方在把附件挂进草稿时解一次
/// 并缓存在草稿上，渲染时直接读，不要在 build 里重复 base64 解码——
/// 击键期间输入区每次重建都会重新 build 缩略条，重复解码会按击键次数放大开销。
class ComposerAttachmentTrayItem {
  const ComposerAttachmentTrayItem({
    required this.id,
    required this.name,
    required this.kind,
    this.previewBytes,
    this.previewable = false,
    this.state = ComposerAttachmentTrayState.ready,
    this.errorText,
    this.instant = false,
  });

  /// 稳定标识：缩略图的 ValueKey 用它拼，重建时同一枚附件不换 key。
  final String id;

  /// 展示名（文件名，已截断由展示端负责）。
  final String name;

  final ComposerAttachmentTrayKind kind;

  /// 图片的原始字节；文件为 null（文件的像素在电脑上，按需取）。
  final Uint8List? previewBytes;

  /// 现在点一下能不能直览：图片要有字节，工作区文件要有路径。
  final bool previewable;

  final ComposerAttachmentTrayState state;

  /// 失败原因（成功态为 null）。
  final String? errorText;

  /// 是否命中秒传（已就绪且无需重复传输内容）。
  final bool instant;

  bool get isImage => kind == ComposerAttachmentTrayKind.image;

  bool get failed => state == ComposerAttachmentTrayState.failed;

  bool get uploading => state == ComposerAttachmentTrayState.uploading;
}
