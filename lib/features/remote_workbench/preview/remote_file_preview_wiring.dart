/// W2-B 五路预览入口与 W2-A 全场景 12 格式直览引擎的默认生产接线。
library;

import 'package:flutter/widgets.dart' show BuildContext;

import '../../../app/runtime/app_runtime_container.dart';
import '../../../remote/remote_file_preview_client.dart';
import '../../../remote/remote_session_port.dart';
import '../../../widgets/common/app_toast.dart';
import '../models/remote_file_preview_request.dart';
import 'remote_file_preview_error.dart';
import 'remote_file_preview_launcher.dart';

export 'remote_file_preview_error.dart' show describeRemotePreviewError;

/// 将聊天气泡/文件树/差异卡的 [RemoteFilePreviewRequest] 无损转为 [PreviewEntryRequest]。
PreviewEntryRequest toPreviewEntryRequest(RemoteFilePreviewRequest request) {
  return PreviewEntryRequest(
    sessionId: request.sessionId,
    path: request.path,
    hostId: request.hostId,
    displayName: request.displayName,
    label: request.label,
    mimeType: request.mimeType,
    turn: request.turn,
    revision: request.revision,
    galleryPaths: request.galleryPaths,
    initialGalleryIndex: request.initialGalleryIndex,
    archivePath: request.archivePath,
    archiveEntryPath: request.archiveEntryPath,
    initialLocalFile: request.initialLocalFile,
    mermaidSource: request.mermaidSource,
  );
}

/// 构建默认的全场景 12 格式直览打开器。
///
/// 优先级：
/// 1. Mermaid 源码直开 [RemoteFilePreviewLauncher.openMermaidPreview]；
/// 2. 经注入的 [client] 或当前在线 [RemoteSessionPort] 构造 [RemoteFilePreviewClient]，
///    直开 [RemoteFilePreviewLauncher.openRemoteFilePreview]（内含 `PageServer`、
///    `PdfPagesClient` (`dshpartner/pdf_pages`)、ZIP 尾 64 KiB 单抽、`SheetTablePane`、
///    暗房图库与 206 音视频流）；
/// 3. 尚未建立电脑连接且无本地预物化文件时，给出温和的中文轻提示。
RemoteOpenFilePreview buildDefaultRemoteFilePreviewOpener({
  RemoteSessionPort? Function()? portProvider,
  RemoteFilePreviewClient? client,
  ImageSnapshots? imageSnapshots,
  PdfPagesClient? pdfClient,
  PreviewFileActionsChannel? actionsChannel,
}) {
  return (BuildContext context, RemoteFilePreviewRequest request) async {
    final String? mermaid = request.mermaidSource?.trim();
    if (mermaid != null && mermaid.isNotEmpty) {
      await RemoteFilePreviewLauncher.openMermaidPreview(
        context,
        source: mermaid,
        title: request.effectiveLabel,
      );
      return;
    }

    RemoteFilePreviewClient? resolvedClient = client;
    if (resolvedClient == null) {
      final RemoteSessionPort? port =
          portProvider?.call() ??
          AppRuntimeContainer.instance.remoteSessionPort;
      if (port != null) {
        resolvedClient = RemoteFilePreviewClient.fromPort(port);
      } else if (request.initialLocalFile != null) {
        resolvedClient = RemoteFilePreviewClient(hostId: request.hostId);
      }
    }

    if (resolvedClient == null) {
      if (context.mounted) {
        AppToast.show(
          context,
          message: '电脑当前未连接，暂时无法预览文件',
          type: ToastType.warning,
        );
      }
      return;
    }

    if (!context.mounted) return;
    try {
      await RemoteFilePreviewLauncher.openRemoteFilePreview(
        context,
        client: resolvedClient,
        request: toPreviewEntryRequest(request),
        imageSnapshots: imageSnapshots,
        pdfClient: pdfClient,
        actionsChannel: actionsChannel,
      );
    } on Object catch (error) {
      if (context.mounted) {
        AppToast.show(
          context,
          message: describeRemotePreviewError(
            error,
            fallback: '暂时无法打开该文件，请稍后重试',
          ),
          type: ToastType.warning,
        );
      }
    }
  };
}
