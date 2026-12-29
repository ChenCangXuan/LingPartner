part of 'remote_composer.dart';

/// 附件从选取到落地、再到撤销的一段流程。
///
/// 单独放在这里是因为它和输入栏排版无关：上传回包要按会话 id 判归属，
/// 点掉时要先记账再删，传的过程中被点掉还要补删。这些细节留在主文件里
/// 会把排版逻辑淹掉。

extension _RemoteComposerAttachments on _RemoteComposerState {
  Future<void> _triggerRemoteAttachmentRemoval(String sid, String path) async {
    final remover = widget.onRemoveWorkspaceAttachment;
    if (remover == null || !isScopedRemoteUploadPath(path)) return;
    try { await remover(sid, path); } on Object { /* 远端清理失败静默兜底 */ }
  }

  Future<void> _uploadAttachment(String id, {String? originSessionId, RemoteAttachmentDraft? initialAttachment}) async {
    final String targetSessionId = originSessionId ?? widget.sessionId;
    final int index = widget.sessionId == targetSessionId
        ? _attachments.indexWhere((RemoteAttachmentDraft a) => a.id == id)
        : -1;
    final RemoteAttachmentDraft? resolved = index >= 0 ? _attachments[index] : initialAttachment;
    if (resolved == null) return;
    final RemoteAttachmentDraft att = resolved;
    final Uint8List? bytes = att.bytes;
    if (bytes == null) {
      if (mounted) AppToast.show(context, message: '这个附件需要重新选一次才能上传', type: ToastType.hint);
      return;
    }
    _applyAttachmentUpdate(targetSessionId, att.copyWith(state: RemoteAttachmentUploadState.uploading, clearError: true));
    try {
      final WorkspaceUploadedFile uploaded = await widget.onUploadWorkspaceFile(
        bytes,
        att.name,
        ownerId: newDraftOwnerId(),
      );
      if (_removedAttachmentIds.remove(id)) {
        final bool stillRef = mounted && widget.sessionId == targetSessionId && _attachments.any((a) => a.workspacePath == uploaded.path);
        if (!uploaded.reused && !stillRef) {
          // 传的过程中用户已经点掉了：这一份从没出现在草稿里，直接按凭证回收。
          final RemoteAttachmentDraft discarded = att.copyWith(
            state: RemoteAttachmentUploadState.ready,
            workspacePath: uploaded.path,
            name: uploaded.name,
            instant: uploaded.instant,
            reusedInSession: uploaded.reused,
            ownerId: uploaded.ownerId,
            sha256: uploaded.sha256,
            clearBytes: true,
            clearError: true,
          );
          widget.onDiscardAttachment?.call(discarded);
          unawaited(_triggerRemoteAttachmentRemoval(targetSessionId, uploaded.path));
        }
        return;
      }
      _applyAttachmentUpdate(targetSessionId, att.copyWith(
        state: RemoteAttachmentUploadState.ready,
        workspacePath: uploaded.path,
        name: uploaded.name,
        instant: uploaded.instant,
        reusedInSession: uploaded.reused,
        ownerId: uploaded.ownerId,
        sha256: uploaded.sha256,
        clearBytes: true,
        clearError: true,
      ));
    } on Object catch (error) {
      if (_removedAttachmentIds.remove(id)) return;
      _applyAttachmentUpdate(targetSessionId, att.copyWith(state: RemoteAttachmentUploadState.failed, errorText: describeRemoteUploadError(error)));
    }
  }

  void _applyAttachmentUpdate(String targetSessionId, RemoteAttachmentDraft next) {
    if (mounted &&
        widget.sessionId == targetSessionId &&
        _attachments.any((RemoteAttachmentDraft a) => a.id == next.id)) {
      _attachmentSetState(() => _replaceAttachment(next));
      return;
    }
    final void Function(String sessionId, RemoteAttachmentDraft attachment)?
        updater = widget.onUpdateSessionAttachment;
    if (updater != null) {
      updater(targetSessionId, next);
    } else if (mounted && _attachments.any((RemoteAttachmentDraft a) => a.id == next.id)) {
      _attachmentSetState(() => _replaceAttachment(next));
    }
  }

  void _replaceAttachment(RemoteAttachmentDraft next) {
    _patchDraft(
      attachments: <RemoteAttachmentDraft>[
        for (final RemoteAttachmentDraft a in _attachments)
          if (a.id == next.id) next else a,
      ],
    );
  }

  void _removeAttachment(String id) {
    final outcome = removeRemoteDraftAttachment(_attachments, id);
    if (outcome == null) return;
    if (outcome.wasUploading) _removedAttachmentIds.add(id);
    _attachmentSetState(() {
      _previewCache.retainOnly(outcome.remaining.map((RemoteAttachmentDraft a) => a.id));
      _patchDraft(attachments: outcome.remaining);
    });
    // 先把「这一项不要了」记在上层，再尽力去删。顺序反过来就会出现
    // 「删到一半断线，手机上什么也没留下」的情况。
    widget.onDiscardAttachment?.call(outcome.removed);
    final String? toRemove = outcome.remotePathToRemove;
    if (toRemove != null) {
      unawaited(_triggerRemoteAttachmentRemoval(widget.sessionId, toRemove));
    }
  }
}
