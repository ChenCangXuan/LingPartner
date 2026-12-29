part of 'remote_workbench_controller.dart';

extension RemoteMessageActions on RemoteWorkbenchController {
  /// 按需通过 `partner.session.readRawEvent` 拉取单帧完整原始事件并回填当前会话流。
  Future<bool> expandTruncatedToolEvent(int seq) async {
    final String? sid = _activeSessionId;
    final RemoteWorkbenchGateway? gw = _gateway;
    if (sid == null || gw == null || gw is! RemoteRawEventGateway) return false;
    final RemoteRawEventGateway rawGateway = gw as RemoteRawEventGateway;
    final SessionLogEvent? raw = await rawGateway.readRawEvent(sid, seq);
    if (raw == null || _disposed || _activeSessionId != sid) return false;
    _transcript.apply(raw);
    transcriptRevision.value++;
    _notify();
    return true;
  }

  /// 查询助手消息对应的多版本回复切换信息（无多版本返回 null）。
  RemoteReplyVersionSelection? versionSelectionForAssistant(int assistantSeq) {
    final String? sid = _activeSessionId;
    if (sid == null || !replyVersions.hasVersionsForSession(sid)) return null;
    int? promptSeq;
    for (final ChatItem item in _transcript.items) {
      if (item is UserChatItem && item.seq < assistantSeq) {
        promptSeq = item.seq;
      }
    }
    if (promptSeq == null) return null;
    return replyVersions.selectionFor(sid, promptSeq);
  }

  /// 校验助手正文里裸 `name.ext` 路径在电脑端工作区是否真实存在。
  Future<bool> verifyWorkspaceFileExists(String path) async {
    final String? sid = _activeSessionId;
    final RemoteWorkbenchGateway? gw = _gateway;
    if (sid == null || gw == null) return false;
    try {
      final DshFileStat stat = await gw.statWorkspaceFile(sid, path);
      return stat.absolutePath.isNotEmpty;
    } on Object {
      return false;
    }
  }
}
