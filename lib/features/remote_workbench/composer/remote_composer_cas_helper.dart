/// 远控输入栏本地文件选取与白话报错助手。
///
/// 职责边界：
/// - 复用原生 `DocumentPickerChannel.pickFile` 选取任意本地文件，重映射超限提示；
/// - 统一将常见远控上传与过期清理错误码映射为清晰白话文案。
library;

import 'dart:math' show Random;

import 'package:dsh_client/dsh_client.dart' show DshRemoteException;

import '../../../core/platform/document_picker_channel.dart';
import '../../../remote/remote_file_preview_client.dart'
    show RemoteFilePreviewException;
import '../preview/remote_file_preview_error.dart' show kColdPurgedAttachmentMessage;
import '../remote_composer_parts.dart'
    show RemoteAttachmentDraft, RemoteAttachmentUploadState;

export '../preview/remote_file_preview_error.dart'
    show isColdPurgedAttachmentError, kColdPurgedAttachmentMessage;

/// 判断路径是否指向电脑端会话专属上传目录（`.dsh-uploads/...`）。
bool isScopedRemoteUploadPath(String? path) =>
    path != null && path.startsWith('.dsh-uploads/');

/// 给一次上传生成归属标识。
///
/// 每次从相册或本地文件里选一项就生成一个，此后这项上传的重传、续传都沿用
/// 同一个标识；重新选一份则算新的一项。撤销时电脑要的正是它，所以不能复用
/// 别的项的值，也不能在重试时换新的。
String newDraftOwnerId() {
  final int now = DateTime.now().microsecondsSinceEpoch;
  final int salt = Random.secure().nextInt(0x7fffffff);
  return 'draft-$now-${salt.toRadixString(36)}';
}

/// 从草稿附件列表移除指定条目，并计算是否需要同步移除电脑端已上传文件。
///
/// [removed] 是点掉的那一项本身：调用方要用它的归属凭证去记待清理，
/// 断网或重启后还能接着删。
({
  List<RemoteAttachmentDraft> remaining,
  bool wasUploading,
  String? remotePathToRemove,
  RemoteAttachmentDraft removed,
})? removeRemoteDraftAttachment(
  List<RemoteAttachmentDraft> current,
  String id,
) {
  RemoteAttachmentDraft? removed;
  for (final RemoteAttachmentDraft a in current) {
    if (a.id == id) {
      removed = a;
      break;
    }
  }
  if (removed == null) return null;
  final String? wsPath = removed.workspacePath;
  final bool ownsRemote =
      removed.state == RemoteAttachmentUploadState.ready &&
      !removed.reusedInSession &&
      isScopedRemoteUploadPath(wsPath);
  bool transferredToSibling = false;
  final List<RemoteAttachmentDraft> remaining = <RemoteAttachmentDraft>[];
  for (final RemoteAttachmentDraft a in current) {
    if (a.id == id) continue;
    if (ownsRemote && !transferredToSibling && a.workspacePath == wsPath) {
      remaining.add(a.copyWith(reusedInSession: false));
      transferredToSibling = true;
    } else {
      remaining.add(a);
    }
  }
  return (
    remaining: remaining,
    wasUploading: removed.state == RemoteAttachmentUploadState.uploading,
    remotePathToRemove: ownsRemote && !transferredToSibling ? wsPath : null,
    removed: removed,
  );
}

/// 磁盘不支持存放附件的白话提示。
const String kVaultDriveUnsupportedMessage = '当前工作区所在磁盘不支持直接存放附件';

/// 电脑端不支持上传的白话提示。
const String kWorkspaceUploadUnsupportedMessage = '当前电脑不支持文件上传';

/// 上传通用失败的白话提示。
const String kWorkspaceUploadFailedMessage = '上传失败，可重试';

/// 调起系统原生文件选择器选取任意本地文件。
Future<PickedDocument> pickRemoteLocalFile({
  DocumentPickerChannel channel = const DocumentPickerChannel(),
}) => channel.pickFile();

/// 将本地文件选择结果转成远控上传场景的白话错误提示；成功或用户取消返回 null。
String? describePickedDocumentFailure(PickedDocument picked) {
  if (picked.ok || picked.isCancelled) return null;
  if (picked.code == 'too_large') {
    return '这个文件超过 32 MB，暂时无法直接上传';
  }
  return picked.message;
}

/// 将远控上传异常映射为清晰白话错误提示（不含原始异常文本与内部黑话）。
String describeRemoteUploadError(Object error) {
  final String code = _extractRemoteErrorCode(error);
  switch (code) {
    case 'WORKSPACE_UPLOAD_UNSUPPORTED':
    case 'METHOD_NOT_ALLOWED':
      return kWorkspaceUploadUnsupportedMessage;
    case 'VAULT_DRIVE_UNSUPPORTED':
      return kVaultDriveUnsupportedMessage;
    case 'UPLOAD_VAULT_UNAVAILABLE':
      return '当前电脑的附件空间暂时不可用，请稍后重试';
    case 'UPLOAD_LIMIT':
    case 'UPLOAD_TOO_LARGE':
    case 'too_large':
      return '文件体积或并发上传超出限制，请稍后或缩小文件后重试';
    case 'UPLOAD_HASH_MISMATCH':
      return '文件校验未通过，请重新上传';
    case 'UPLOAD_BUDGET_EXCEEDED':
      return '当前同时上传的文件较多，请稍后再试';
    case 'ATTACHMENT_COLD_PURGED':
      return kColdPurgedAttachmentMessage;
    default:
      return kWorkspaceUploadFailedMessage;
  }
}

String _extractRemoteErrorCode(Object error) {
  if (error is DshRemoteException) return error.code;
  if (error is RemoteFilePreviewException) return error.code;
  final String raw = error.toString();
  for (final String known in const <String>[
    'VAULT_DRIVE_UNSUPPORTED',
    'WORKSPACE_UPLOAD_UNSUPPORTED',
    'UPLOAD_VAULT_UNAVAILABLE',
    'UPLOAD_LIMIT',
    'UPLOAD_TOO_LARGE',
    'UPLOAD_HASH_MISMATCH',
    'UPLOAD_BUDGET_EXCEEDED',
    'ATTACHMENT_COLD_PURGED',
    'METHOD_NOT_ALLOWED',
  ]) {
    if (raw.contains(known)) return known;
  }
  return '';
}
