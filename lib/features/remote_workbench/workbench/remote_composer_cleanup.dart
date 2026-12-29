/// 远控输入栏的待清理账本：从草稿点掉、但电脑上还没删掉的材料。
///
/// 拆成独立类有两个原因：一是这里管的是另一件事（未发出材料的回收），
/// 与草稿和发送分开更好读；二是它能单独测，不必拉起整条输入栏。
library;

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';

import '../composer/remote_attachment_cleanup_queue.dart';
import '../composer/remote_composer_cas_helper.dart' show isScopedRemoteUploadPath;
import '../remote_composer_parts.dart';
import '../remote_workbench_models.dart';

/// 草稿态暂存文件的占位路径前缀（不指向电脑端任何真实文件）。
const String kDraftStagedPathPrefixForCleanup = 'dshpartner-draft-staged/';

/// 待清理账本的执行者。
class RemoteComposerCleanup {
  RemoteComposerCleanup({
    required this.gatewayProvider,
    required this.hostIdProvider,
    required this.sessionIdProvider,
    required this.onChanged,
    RemoteAttachmentCleanupQueue? queue,
  }) : _queue = queue ?? RemoteAttachmentCleanupQueue();

  final RemoteWorkbenchGateway? Function() gatewayProvider;

  /// 当前电脑标识：换电脑不能拿旧账去删别人的东西。
  final String Function() hostIdProvider;
  final String? Function() sessionIdProvider;
  final void Function() onChanged;
  final RemoteAttachmentCleanupQueue _queue;

  /// 当前待清理项，供界面与测试观察。
  List<RemoteAttachmentCleanupTask> get pending =>
      _queue.pendingFor(hostIdProvider());

  /// 输入栏点掉一项时调用：先记账，再尽力删。
  ///
  /// 不归这次草稿的（已发出、复用、不是本会话上传桶里的、还没上传的占位件）
  /// 只从草稿移除，不记账也不去碰电脑上的文件。
  Future<void> discardDraftAttachment(
    RemoteAttachmentDraft removed, {
    required String hostId,
  }) async {
    final String? path = removed.workspacePath;
    if (path == null || path.isEmpty) return;
    if (path.startsWith(kDraftStagedPathPrefixForCleanup)) {
      // 还没上传过的暂存件：只在内存里，丢掉即可，电脑上本来就没有。
      return;
    }
    if (!removed.canRevokeRemote) return;
    if (hostId.isEmpty) return;
    await _queue.load();
    await _queue.enqueue(
      RemoteAttachmentCleanupTask(
        hostId: hostId,
        sessionId: sessionIdProvider() ?? '',
        path: path,
        ownerId: removed.ownerId!,
        sha256: removed.sha256!,
        name: removed.name,
        createdAtMs: DateTime.now().millisecondsSinceEpoch,
      ),
    );
    onChanged();
    unawaited(retryPending());
  }

  /// 把当前电脑上还欠着的清理再跑一遍。
  ///
  /// 只在确实连上、且电脑具备撤销能力时动手；每一项独立判定，
  /// 一项失败不影响其它项。
  Future<void> retryPending() async {
    final RemoteWorkbenchGateway? gw = gatewayProvider();
    if (gw == null || !gw.supportsDraftAttachmentRevoke) return;
    final String hostId = hostIdProvider();
    if (hostId.isEmpty) return;
    await _queue.load();
    final List<RemoteAttachmentCleanupTask> pending = _queue.pendingFor(hostId);
    if (pending.isEmpty) return;
    bool changed = false;
    for (final RemoteAttachmentCleanupTask task in pending) {
      if (task.sessionId.isEmpty) continue;
      AttachmentRevokeOutcome outcome;
      try {
        outcome = await gw.revokeDraftAttachment(
          sessionId: task.sessionId,
          path: task.path,
          ownerId: task.ownerId,
          sha256: task.sha256,
        );
      } on Object {
        await _queue.noteAttempt(
          hostId: hostId,
          sessionId: task.sessionId,
          path: task.path,
        );
        changed = true;
        continue;
      }
      if (outcome.isSettled) {
        await _queue.settle(
          hostId: hostId,
          sessionId: task.sessionId,
          path: task.path,
        );
      } else {
        await _queue.noteAttempt(
          hostId: hostId,
          sessionId: task.sessionId,
          path: task.path,
        );
      }
      changed = true;
    }
    if (changed) onChanged();
  }

  /// 告诉电脑这些上传已经随消息发出，之后任何迟到的撤销都不得删它们。
  Future<void> markAttachmentsSent(
    Iterable<RemoteAttachmentDraft> attachments, {
    String? sentText,
  }) async {
    final RemoteWorkbenchGateway? gw = gatewayProvider();
    if (gw == null || !gw.supportsDraftAttachmentRevoke) return;
    final String? sid = sessionIdProvider();
    if (sid == null || sid.isEmpty) return;
    final List<String> paths = <String>[
      for (final RemoteAttachmentDraft a in attachments)
        if (a.workspacePath != null &&
            isScopedRemoteUploadPath(a.workspacePath) &&
            (a.ownerId ?? '').isNotEmpty &&
            // 正文里没引用到的附件其实没发出去，别替它挂上「已发出」的免死牌。
            (sentText == null || mentionAppearsIn(sentText, a.workspacePath!)))
          a.workspacePath!,
    ];
    if (paths.isEmpty) return;
    try {
      await gw.markAttachmentsSent(sessionId: sid, paths: paths);
    } on Object {
      // 标不上不影响发送本身：最坏情况是电脑仍把这几项当草稿，撤销时
      // 还会再核一次内容摘要，误删风险由电脑侧兜底。
    }
  }
}

/// 正文里是否真的引用了这个路径（@路径 或带空格的引号形式）。
bool mentionAppearsIn(String text, String path) {
  final String? mention = formatFileMention(path, directory: false);
  return text.contains(mention ?? '@$path');
}
