import 'package:dsh_client/dsh_client.dart' show DshRemoteException;

import '../../../remote/remote_file_preview_client.dart'
    show RemoteFilePreviewException;

/// 过期清理附件的白话提示。
const String kColdPurgedAttachmentMessage = '这份附件已超过保留期并清理，无法再打开';

/// 判断异常是否为已过期清理的附件错误（`ATTACHMENT_COLD_PURGED`）。
bool isColdPurgedAttachmentError(Object error) {
  if (error is RemoteFilePreviewException) {
    return error.code == 'ATTACHMENT_COLD_PURGED';
  }
  if (error is DshRemoteException) {
    return error.code == 'ATTACHMENT_COLD_PURGED';
  }
  return error.toString().contains('ATTACHMENT_COLD_PURGED');
}

/// 将远控预览失败异常映射为面向用户的清晰白话文案。
String describeRemotePreviewError(Object error, {required String fallback}) {
  if (isColdPurgedAttachmentError(error)) {
    return kColdPurgedAttachmentMessage;
  }
  return fallback;
}
