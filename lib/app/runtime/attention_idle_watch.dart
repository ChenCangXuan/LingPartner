part of 'attention_feeds.dart';

/// 空闲预过滤的周期接线（契约 `02` §2.12.1「空闲预过滤与防复读的两个接缝」）。
///
/// 本类只做两件事：**凑事实**（三条前提 + 判据的两个入参）与**调用唯一判据**
/// [hostSessionIdleCheck]。说与不说由那个纯函数定，这里不自造第二份判闲口径。
/// 判真 → 跳过唤醒，一条都不投；判假 → 投一条可静默的空闲核查项。
///
/// **事实来源是观察器，不是宿主历史**：观察器在 turn/end 收口那一刻就把同轮事实
/// （[HostTurnFacts]：起止序号、起止时刻、业务工具数、结束方式）留在有界表里，
/// 本类只读它，不逐条现读历史（轮询既贵又慢，而事实早在收口时就已知）。
class IdleCheckWatch {
  IdleCheckWatch({
    required this.mirrorStore,
    required this.observerOf,
    AttentionInbox? inbox,
    PartnerNotificationCenter? notificationCenter,
    DateTime Function()? clock,
    StewardGate? stewardGate,
    this.turnGate,
  }) : _inbox = inbox ?? AttentionInbox.instance,
       _notificationCenter =
           notificationCenter ?? PartnerNotificationCenter.instance,
       _gate = stewardGate ?? StewardGate.ensure(),
       _clock = clock ?? DateTime.now;

  /// 静默阈值：防抖确认会话已稳定停止（WO-Q2 从 120s 收敛至 30s，避免干完活久等无推送）。
  static const Duration silenceThreshold = Duration(seconds: 30);

  final HostSessionMirrorStore mirrorStore;

  /// 观察器是迟到装配的（先建 Router 再建观察器），所以取引用而不是快照。
  final HostSessionObserver? Function() observerOf;

  /// 电脑自开根会话原生系统通知中心（零 AttentionInbox、零大模型唤醒）。
  final PartnerNotificationCenter _notificationCenter;

  /// 一拍 30 秒：只读本库镜像行与观察器内存表（零网络 IO），确保电脑端会话完成后
  /// 能及时触发主动汇报，不再等 15 分钟。
  static const Duration tickInterval = Duration(seconds: 30);

  final DateTime Function() _clock;

  Timer? _timer;
  bool _running = false;
  bool _busy = false;

  /// 已评估过的「会话 + 该轮结束序号」：同一轮不重复读历史、不重复投递。
  final Set<String> _evaluated = <String>{};

  /// 已刷过掌控看板的「主机 + 会话 + 该轮结束序号」：与「要不要开口」分开记。
  final Set<String> _boardNoted = <String>{};

  /// 非派发会话的出口之一：进收件箱唤醒伙伴（另一条出口是系统通知）。
  final AttentionInbox _inbox;

  /// 在场态与轴二判据的唯一入口（与报告回收链共用同一个进程级实例）。
  final StewardGate _gate;
  /// 投递前闸门（同轮事实 + 真实在场 + 连接代次）；null 时退回既有口径。
  final StewardTurnGate? turnGate;

  /// 装配断言用：这条空闲核查用的是不是与报告回收链同一个进程级判据实例。
  ///
  /// 三处装配各建一份判据会出现「收件箱说人在场、看板说已接管」的自相矛盾，
  /// 所以这一位必须能被告成同一份——修前这条没有断言覆盖。
  StewardGate get stewardGate => _gate;

  bool get isRunning => _running;

  void start() {
    if (_running) return;
    _running = true;
    _timer = Timer.periodic(tickInterval, (Timer _) => unawaited(tick()));
  }

  void stop() {
    _running = false;
    _timer?.cancel();
    _timer = null;
  }

  /// 跑一拍（测试可直接调用）。
  Future<void> tick() async {
    if (!_running || _busy) return;
    final HostSessionObserver? observer = observerOf();
    if (observer == null) return;
    _busy = true;
    try {
      final List<HostSessionMirrorRow> mirrors = await mirrorStore.listMirrors();
      for (final HostSessionMirrorRow row in mirrors) {
        await consider(row, observer);
      }
    } catch (error) {
      AppLogger.instance.w(
        '空闲预过滤：本轮失败 ${AppLogger.summarizeError(error)}',
        tag: LogTag.router,
      );
    } finally {
      _busy = false;
    }
  }

  Future<void> consider(
    HostSessionMirrorRow row,
    HostSessionObserver observer,
  ) async {
    final String sessionId = row.sessionId;
    if (sessionId.isEmpty) return;
    // 前提一的前半：会话现在是停着的，且停因不是「等子会话 / 等子代理」。
    // 这两列由观察器自己写（它只写 completed / waiting_* / idle 三种）。
    if (row.activity != 'idle' || row.lastStopReason != 'idle') return;
    // 只对「人类在电脑上开的顶层根会话」：派发出去的子会话/子代理不归这里管。
    if ((row.dispatchedParentId ?? '').trim().isNotEmpty ||
        row.hierarchyDepth > 0) {
      return;
    }
    // 前提二：观察器视图里这条会话名下没有等待中的子会话。
    if (observer.view.runningOf(sessionId) != false) return;
    if (observer.view.waitingChildrenOf(sessionId)) return;
    // 伙伴自己派发的工作线会话不算「人类手开」。
    final WorkerAssignmentRow? assignment = await mirrorStore.rowOf(sessionId);
    if (assignment != null) return;

    final IdleTurnFacts? facts = readTurnFacts(observer, sessionId);
    if (facts == null) return;
    // 幂等键带主机：两台电脑上的同号会话不能互相顶掉。
    final String hostId =
        AppRuntimeContainer.instance.remoteSessionPort?.activeHostId ?? '';
    final String key = '$hostId#$sessionId#${facts.endSeq}';
    if (_evaluated.contains(key)) return;
    // 前提一的后半：这一轮是以「正常停止」结束的（不是中止、不是硬错误）。
    // 非正常结束的这一轮也记账：否则中止/出错过的会话会被每分钟重读一遍历史，
    // 永远等不到「静默满阈值」。
    if (!facts.completed) {
      _noteEvaluated(key);
      return;
    }
    // 前提三：从这一轮结束到现在，静默满阈值。没满就不记账——下一拍再看。
    final Duration silentFor = _clock().difference(facts.stoppedAt);
    if (silentFor < silenceThreshold) return;
    // 本轮已收尾：排进待静默集合（幂等），并问一次「这一刻该走哪个出口」。
    // 判据在 `lib/app/runtime/steward/`，这里不自造第二份口径。
    _gate.noteTurnSettled(sessionId);
    final StewardDecision decision = _gate.decide(
      sessionId: sessionId,
      eventClass: StewardEventClass.terminal,
    );
    // 看板每轮只刷一次：哪怕这一拍还轮不到开口，掌控页也要立刻知道它停了。
    if (_boardNoted.add(key)) {
      if (_boardNoted.length > 512) _boardNoted.clear();
      PartnerDomainEventBus.shared.emit(
        HostSessionStateEvent(
          sessionId: sessionId,
          running: false,
          stopReason: 'unmanaged_idle',
          occurredAt: _clock(),
        ),
      );
    }
    // A/B 态：只刷看板、不开口。**不记账**——静止满窗后还要回来再判一次，
    // 记了账就永远等不到那一次。
    if (decision != StewardDecision.enqueue &&
        decision != StewardDecision.notifyOnly) {
      return;
    }
    final DeliverySnapshot? captured = turnGate?.capture();
    final HostSessionReportRow? latestReport =
        await mirrorStore.latestReportForSession(sessionId);
    // 读库是异步的：送出之前按此刻的连接与在场再判一次，变了就不记账、下一拍再来。
    final StewardTurnGate? guard = turnGate;
    if (guard != null && (captured == null || !guard.stillValid(captured))) {
      return;
    }
    if (guard != null && !guard.decisionStillHolds(decision, _gate, sessionId)) {
      return;
    }
    _noteEvaluated(key);
    // 有正式汇报的会话由报告回收链带进收件箱（同一份判定只走一条出口），
    // 这里不再补一条，否则同一件事会说两遍。
    if (decision == StewardDecision.enqueue) {
      if (latestReport == null) _offerFallbackToInbox(row, facts, sessionId);
      return;
    }
    await _notifyUnmanaged(row, facts, latestReport, sessionId);
  }

  /// C 态但没有正式汇报的会话：用最后一条助手回复兜底入箱。
  ///
  /// 这类会话调过工具、真干完了活，却从不提交汇报；不给兜底就等于「活干完了
  /// 伙伴不知道」，与本次修复的目标相反。
  void _offerFallbackToInbox(
    HostSessionMirrorRow row,
    IdleTurnFacts facts,
    String sessionId,
  ) {
    final String rawTitle = row.title.trim();
    final String title = rawTitle.isEmpty ? '电脑上的会话' : rawTitle;
    final String body = facts.lastReplyText.trim();
    final bool accepted = _inbox.offerText(
      id: 'steward-idle:$sessionId:${facts.endSeq}',
      kind: AttentionKind.workerReportTerminal,
      text: body.isEmpty
          ? '电脑上的《$title》已经跑完了。'
          : '电脑上的《$title》已经跑完，最后说的是：$body',
    );
    AppLogger.instance.d(
      '空闲预过滤：非派发电脑会话 $sessionId 由伙伴接管，兜底入箱 accepted=$accepted',
      tag: LogTag.router,
    );
  }

  /// C 态 + 汇总开关关闭：只发原生系统通知，不进主对话。
  Future<void> _notifyUnmanaged(
    HostSessionMirrorRow row,
    IdleTurnFacts facts,
    HostSessionReportRow? latestReport,
    String sessionId,
  ) async {
    final bool mutedOnBoard = latestReport?.mutedOnBoard == 1;
    final bool hasMeaningfulWorkpad = latestReport != null &&
        HostSessionMirrorStore.decodeWorkpadJson(latestReport.planJson)
            .hasMeaningfulObjective;
    final String noticeSummary =
        (latestReport?.summary ?? '').trim().isNotEmpty
            ? latestReport!.summary.trim()
            : facts.lastReplyText;
    await _notificationCenter.notifyUserStartedHostSession(
      sessionId: sessionId,
      hostId: AppRuntimeContainer.instance.remoteSessionPort?.activeHostId ?? '',
      generation: AppRuntimeContainer.instance.remoteSessionPort?.generation ?? -1,
      eventSeq: facts.endSeq,
      eventKey: '${facts.endSeq}',
      title: row.title,
      summary: noticeSummary,
      isHostAsk: false,
      isSubSession: false,
      hasPartnerAssignment: false,
      mutedOnBoard: mutedOnBoard,
      toolCallCount: facts.toolCalls,
      lastReplyText: facts.lastReplyText,
      hasMeaningfulWorkpad: hasMeaningfulWorkpad,
    );
    AppLogger.instance.d(
      '空闲预过滤：非派发电脑会话 $sessionId 汇总开关关闭，只发系统通知',
      tag: LogTag.router,
    );
  }

  /// 记下「会话 + 该轮结束序号」已经判过，顺带压一下表长。
  void _noteEvaluated(String key) {
    // 幂等键只做去重，不能无限长（长时间运行的进程里每轮加一条）。
    if (_evaluated.length > 512) _evaluated.clear();
    _evaluated.add(key);
  }

  /// 取最后一轮的同轮事实：是否正常停止、何时结束、真实结束序号、工具调用数。
  ///
  /// 全部来自观察器在 turn/end 收口时留存的 [HostTurnFacts]，**不读宿主历史**，
  /// 也不再拿停止时刻的微秒值冒充结束序号。没留存或还没收口就不判。
  IdleTurnFacts? readTurnFacts(
    HostSessionObserver observer,
    String sessionId,
  ) {
    final facts = observer.turnFactsOf(sessionId);
    if (facts == null || !facts.settled || facts.endedAt == null) return null;
    return IdleTurnFacts(
      completed: facts.endedNormally,
      stoppedAt: facts.endedAt!,
      endSeq: facts.endSeq,
      toolCalls: facts.businessToolCalls,
      lastReplyText: facts.lastReplyText ?? '',
    );
  }
}

/// 空闲预过滤从观察器留存里取出来的四项事实。
class IdleTurnFacts {
  const IdleTurnFacts({
    required this.completed,
    required this.stoppedAt,
    required this.endSeq,
    required this.toolCalls,
    required this.lastReplyText,
  });

  /// 最后一轮以 `completed` 结束（不是中止、不是硬错误）。
  final bool completed;

  /// 这一轮结束的时刻（宿主事件时间）。
  final DateTime stoppedAt;

  /// 这一轮的结束事件序号（同一轮只评估一次的幂等键）。
  final int endSeq;

  final int toolCalls;
  final String lastReplyText;
}

/// 按生产口径装一份空闲预过滤：句柄与停止回调成对登记，旧的一份先停。
void startIdleCheckWatch({
  required HostSessionMirrorStore mirrorStore,
  required HostSessionObserver? Function() observerOf,
  StewardGate? stewardGate,
  StewardTurnGate? turnGate,
}) {
  stopIdleCheckWatch();
  final IdleCheckWatch watch = IdleCheckWatch(
    mirrorStore: mirrorStore,
    observerOf: observerOf,
    stewardGate: stewardGate,
    turnGate: turnGate,
  );
  _idleCheckWatch = watch;
  _idleCheckStopper = watch.stop;
  watch.start();
}
