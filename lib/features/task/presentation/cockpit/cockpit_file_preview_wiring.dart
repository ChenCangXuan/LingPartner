/// 掌控驾驶舱与任务详情页交付物到 W2-A 全场景 12 格式直览引擎的默认生产接线。
library;

import 'dart:async';

import 'package:flutter/widgets.dart' show BuildContext;

import '../../../../remote/remote_file_preview_client.dart';
import '../../../../remote/remote_session_port.dart';
import '../../../../worker/mission_board_aggregator.dart';
import '../../../../worker/models/workpad_proof_models.dart';
import '../../../remote_workbench/models/remote_file_preview_request.dart';
import '../../../remote_workbench/preview/remote_file_preview_launcher.dart';
import '../../../remote_workbench/preview/remote_file_preview_wiring.dart';
import 'cockpit_status_and_fast_track.dart';

/// 判断凭证路径是否为外部 HTTP(S) 链接（非工作区文件或截图）。
bool isExternalHttpProofUrl(String rawPath) {
  final String lower = rawPath.trim().toLowerCase();
  return lower.startsWith('http://') || lower.startsWith('https://');
}

/// 将掌控驾驶舱/任务详情页的 [CockpitFilePreviewRequest] 无损转为
/// [RemoteFilePreviewRequest]，直连 12 格式应用内直览引擎。
RemoteFilePreviewRequest toRemoteFilePreviewRequest(
  CockpitFilePreviewRequest request,
) {
  return RemoteFilePreviewRequest(
    sessionId: request.sessionId,
    path: request.path,
    hostId: request.hostId ?? '',
    displayName: request.displayName,
    label: request.label,
    mimeType: request.mimeType,
    turn: request.turn ?? 0,
    revision: request.revision ?? 0,
    galleryPaths: request.galleryPaths,
    initialGalleryIndex: request.initialGalleryIndex,
  );
}

/// 构建掌控驾驶舱与任务详情页默认的文件/截图交付物直览打开器。
///
/// 优先使用全局可插拔 [RemoteFilePreviewBridge.defaultOpener]（无自定义依赖注入时），
/// 否则经 [buildDefaultRemoteFilePreviewOpener] 直开 `RemoteFilePreviewLauncher`
/// 全场景 12 格式应用内直览引擎。
CockpitOpenFilePreviewCallback buildDefaultCockpitFilePreviewOpener(
  BuildContext context, {
  RemoteSessionPort? Function()? portProvider,
  RemoteFilePreviewClient? client,
  ImageSnapshots? imageSnapshots,
  PdfPagesClient? pdfClient,
  PreviewFileActionsChannel? actionsChannel,
}) {
  final bool useGlobalBridge =
      portProvider == null &&
      client == null &&
      imageSnapshots == null &&
      pdfClient == null &&
      actionsChannel == null &&
      RemoteFilePreviewBridge.defaultOpener != null;
  final RemoteOpenFilePreview opener = useGlobalBridge
      ? RemoteFilePreviewBridge.defaultOpener!
      : buildDefaultRemoteFilePreviewOpener(
          portProvider: portProvider,
          client: client,
          imageSnapshots: imageSnapshots,
          pdfClient: pdfClient,
          actionsChannel: actionsChannel,
        );
  return (CockpitFilePreviewRequest request) async {
    if (!context.mounted) return;
    await opener(context, toRemoteFilePreviewRequest(request));
  };
}

/// 供 `WorkerDetailPage` 等成果卡片一键直达 12 格式直览引擎的便捷入口。
void openMissionProofPreview(
  BuildContext context,
  RootMissionItem mission,
  ProofItem proof, {
  List<ProofItem> siblings = const <ProofItem>[],
  CockpitOpenFilePreviewCallback? override,
}) {
  final CockpitFilePreviewRequest request = CockpitFilePreviewRequest.fromProof(
    mission,
    proof,
    siblings: siblings,
  );
  final CockpitOpenFilePreviewCallback opener =
      override ?? buildDefaultCockpitFilePreviewOpener(context);
  unawaited(opener(request));
}
