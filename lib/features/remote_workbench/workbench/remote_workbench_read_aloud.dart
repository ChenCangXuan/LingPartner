/// 远控轮末自动朗读：只从活动流的终态事件驱动，缓存回填与翻页不调用。
part of 'remote_workbench_controller.dart';

extension RemoteWorkbenchReadAloudOps on RemoteWorkbenchController {
  /// 只播当前会话这一轮新到达的助手终态消息；首屏/翻页回填不进这里。
  Future<void> autoReadAloudAfterLiveEvent(
    SessionLogEvent event, {
    TtsReadAloudController? ttsController,
  }) async {
    final String? sid = activeSidForTts;
    if (sid == null || sid.isEmpty) return;

    if (event is AssistantMessageEvent) {
      if (event.isSurfaceReplacement || event.interrupted) return;
      if (event.message.id.startsWith('screen:')) return;
      // 冷启尚未水合朗读设置前也要先记下本轮锚点，避免首轮完成时丢失朗读目标。
      setTtsAnchor(event.seq, event.turn);
      return;
    }

    if (event is! TurnEndedEvent) return;
    final bool failed = event.reason.isError || event.reason.isAborted;
    final int? assistantSeq = ttsSeq;
    final int? assistantTurn = ttsTurn;
    setTtsAnchor(null, null);
    if (!failed &&
        (assistantSeq == null ||
            assistantTurn == null ||
            assistantTurn != event.turn)) {
      return;
    }
    AssistantChatItem? target;
    for (final ChatItem item in transcriptForTts.items) {
      if (item is AssistantChatItem &&
          item.seq == assistantSeq &&
          !item.streaming) {
        target = item;
      }
    }
    if (target == null && !failed) return;
    final String sourceKey = target?.key ?? 'turn${event.seq}';
    final String rawConclusion = target?.text.trim() ?? '';
    final String displayedError = bannerError?.trim() ?? '';

    final TtsReadAloudController tts =
        ttsController ?? TtsReadAloudController.shared;
    try {
      await tts.initialize();
    } on Object {
      return;
    }
    if (_disposed || activeSidForTts != sid) return;
    if (!tts.settings.value.enabled) return;

    final String rawError = switch (event.reason.kind) {
      'error' => displayedError.isEmpty
          ? '这一轮运行出错，请查看会话里的错误提示'
          : displayedError,
      'blocked' => '这一轮被拦住了，请查看会话里的提示',
      'aborted' => '这一轮已停止',
      'max-tokens' => '这一轮内容太长，已到输出上限',
      'interrupted' => '这一轮意外中断了',
      _ => event.reason.error == null
          ? ''
          : displayedError.isEmpty
              ? '这一轮运行出错，请查看会话里的错误提示'
              : displayedError,
    };
    final bool conclusionMode =
        tts.settings.value.remoteMode == TtsRemoteBroadcastMode.conclusionOnly;
    final String conclusion = readAloudConclusionOf(rawConclusion);
    final String text = failed
        ? (rawError.isEmpty ? '这一轮没有完成，请查看会话里的提示' : rawError)
        : conclusionMode
            ? (conclusion.isEmpty ? '' : conclusion)
            : rawConclusion;
    if (text.trim().isEmpty) return;
    final String messageKey = sourceKey;
    // 与 remoteReadAloudSourceId(sid, messageKey) 逐字一致，长按菜单点同一条能对上。
    final String sourceId = 'remote:$sid:$messageKey';
    if (!markTtsSpoken(sourceId)) return;
    unawaited(tts.speak(
      TtsPlayRequest(
        text: text,
        sourceId: sourceId,
        sessionId: sid,
        kind: TtsPlayKind.auto,
        origin: TtsPlayOrigin.remote,
      ),
    ).catchError((Object _, StackTrace _) {}));
  }
}
