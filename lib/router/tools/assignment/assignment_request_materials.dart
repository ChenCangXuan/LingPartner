part of 'assignment_request_flow.dart';

/// 在查工作线前固定此次调用的材料。旧会话可以接受本轮新文件，不能借其他会话的缓存。
class _FollowupMaterials {
  _FollowupMaterials(this.flow)
    : submission = currentSubmittedWorkspaceFiles,
      persona = flow.personaKeyOf(),
      client = flow.service.currentClient?.call(),
      host = flow.createFlow.hostResolver.activeHostIdProvider?.call()?.trim();

  final AssignmentRequestFlow flow;
  final SubmittedWorkspaceFiles? submission;
  final String persona;
  final Object? client;
  final String? host;

  List<PendingWorkspaceFile> get files => submission?.files ?? const [];

  bool allows(WorkerAssignmentRow? row) {
    if (flow.personaKeyOf() != persona ||
        (row != null && row.personaKey != persona) ||
        currentAssignmentCommitCancellation?.call() == true) {
      return false;
    }
    if (row?.kind == 'local' && files.isEmpty) return true;
    if (row?.kind != 'local' && !flow.isRemoteAvailableOf()) return false;
    if (files.isEmpty) {
      final now = flow.createFlow.hostResolver.activeHostIdProvider;
      return (flow.service.currentClient == null || client != null) &&
          host == now?.call()?.trim() &&
          (now == null || row?.hostId == null || row?.hostId == host) &&
          identical(client, flow.service.currentClient?.call());
    }
    if (submission?.sessionId != flow.createFlow.trustedDispatcherSessionId ||
        currentAssignmentCommitCancellation?.call() != false ||
        flow.personaKeyOf() != persona ||
        row != null && row.personaKey != persona) {
      return false;
    }
    if (row?.kind == 'local') return true;
    final readHost = flow.createFlow.hostResolver.activeHostIdProvider;
    final readClient = flow.service.currentClient;
    return (readClient == null ||
            client != null && identical(client, readClient())) &&
        host == readHost?.call()?.trim() &&
        (row?.hostId == null || row?.hostId == host);
  }

  /// 已有会话也要等到全部文件被确认才能发指令。失败时保留原来的任务状态。
  Future<List<({String name, String path, int bytes})>?> upload(
    String sessionId,
    WorkerAssignmentRow? row,
  ) async {
    if (files.isEmpty) return const [];
    final uploader =
        flow.service.uploadFirstAttachments ??
        flow.service.uploadSubmittedAttachments;
    if (uploader == null || !allows(row)) return null;
    try {
      final uploaded = await uploader(sessionId, files);
      if (!allows(row) ||
          uploaded.length != files.length ||
          uploaded.map((f) => f.path.trim()).toSet().length !=
              uploaded.length) {
        return null;
      }
      for (final (index, item) in uploaded.indexed) {
        final expected = files[index].sizeBytes;
        if (item.name.trim().isEmpty ||
            item.path.trim().isEmpty ||
            item.bytes <= 0 ||
            expected != null && item.bytes != expected) {
          return null;
        }
      }
      return uploaded;
    } catch (_) {
      return null;
    }
  }

  DomainRecord changed(String rid) => {
    'outcome': 'not-delivered',
    'reason': 'source-changed',
    'requestId': rid,
    'retryable': false,
    'message': '目标或授权已经改变，未发送指令。请重新核对。',
  };

  DomainRecord refused(String requestId) => {
    'outcome': DeliveryOutcome.notDelivered.wire,
    'reason': 'attachment-incomplete',
    'requestId': requestId,
    'retryable': false,
    'message': '无法确认本次附件的来源或完整接收，未发送指令。请核对目标和附件。',
  };
}
