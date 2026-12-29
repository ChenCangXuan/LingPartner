part of 'report_inbox_feed.dart';

/// 投递链的准备与兜底（拆出主文件只为控行数；private 成员同库可见）。
///
/// 这里放三件事：重连批那一段（先过滤、再造摘要、送出前复核）、前提失效时
/// 把条目记成待补而不是丢掉、以及送出前重判出口。主文件的逐条循环只调用它们。
extension _ReportInboxDeliveryOps on ReportInboxFeed {
  /// 重连批：能造摘要就造，造完前提变了就整批暂缓记账。
  ///
  /// 返回 null 表示「这一拍没有重连批可发」，调用方接着走逐条循环；
  /// 返回条数表示本拍已经结账（含 0）。
  Future<int?> _deliverReconnectBatchIfAny(List<_Pending> batch) async {
    final StewardTurnGate? guard = turnGate;
    final ({Set<String> suppressed, DeliverySnapshot? captured, bool valid})
    prepared = guard == null
        ? (suppressed: <String>{}, captured: null, valid: true)
        : await guard.prepareBatch(
            stewardGate: stewardGate,
            results: <IngestResult>[for (final _Pending p in batch) p.result],
            onSuppressed: _accountSuppressed,
          );
    final List<_Pending> deliverable = <_Pending>[
      for (final _Pending p in batch)
        if (!prepared.suppressed.contains(p.result.entryId)) p,
    ];
    if (!prepared.valid) {
      // 批内前提已经变了（换主机、掉线、换代）：这批条目不能丢——回收游标
      // 已经越过它们，丢了就再也不会回来。逐条记精确待补，等前提成立再投。
      await _deferBatch(
        deliverable,
        'batch_premise_lost',
        hostId: prepared.captured?.hostId,
      );
      return await replayUndelivered(undelivered);
    }
    if (deliverable.isEmpty) return await replayUndelivered(undelivered);

    final bool connected = (linkConnected ?? ReportInboxFeed._defaultLinkConnected)();
    final DateTime? discAt = (disconnectedAt ?? ReportInboxFeed._defaultDisconnectedAt)();
    final ReconnectBatchWindow? window = ReconnectBatchWindow.tryOpen(
      linkReconnected: connected,
      disconnectedAt: discAt,
      pendingReports: batch.length,
      now: _clock(),
    );
    if (window == null) return null;

    (clearDisconnectedAt ?? ReportInboxFeed._defaultClearDisconnectedAt)();
    onReconnectWindow?.call();
    final Future<void> Function()? asyncHook = onReconnectWindowAsync;
    if (asyncHook != null) unawaited(asyncHook());
    final List<IngestResult> written = <IngestResult>[
      for (final _Pending p in deliverable) p.result,
    ];
    final ReconnectDigest digest = await buildReconnectDigest(
      results: written,
      window: window,
      modelClientOf: modelClientOf ?? ReportInboxFeed._nullModelClient,
      clock: _clock,
    );
    final bool urgent =
        groupReconnectBatch(written).any((ReconnectBatch b) => b.isTerminal);
    // 送出前拿**批开始时捕获的那份快照**比：摘要已经造好，前提却在造的
    // 过程中变了（换主机 / 掉线 / 换代）——不发过期摘要，条目全部暂缓记账。
    final DeliverySnapshot? captured = prepared.captured;
    if (guard != null && (captured == null || !guard.stillValid(captured))) {
      await _deferBatch(
        deliverable,
        'digest_premise_lost',
        hostId: captured?.hostId,
      );
      return await replayUndelivered(undelivered);
    }
    final bool accepted = inbox.offer(
      AttentionItem(
        id: 'reconnect-digest-${window.openedAt.microsecondsSinceEpoch}',
        kind: AttentionKind.reconnectDigest,
        text: digest.text,
        arrivedAt: _clock(),
        urgent: urgent,
        personaKey: personaKey,
        onSettled: _settleCallbackForAll(written),
      ),
    );
    for (final _Pending pending in deliverable) {
      _resolveOwned(pending.result);
    }
    if (accepted) {
      _offered++;
      if (urgent) _urgent++;
    } else {
      _suppressed++;
    }
    AppLogger.instance.i(
      '重连简报 layer=${digest.layer.name} modelCalled=${digest.modelCalled} '
      'degrade=${digest.degradeCode ?? 'none'} urgent=$urgent '
      'count=${written.length}',
      tag: LogTag.router,
    );
    final int replayed = await replayUndelivered(undelivered);
    return (accepted ? 1 : 0) + replayed;
  }

  /// 前提失效时暂缓的一条：记精确待补，等下次前提成立再投（每条至多一次）。
  ///
  /// 与「被判为不投」分开：这条本来该投，只是这一拍送不出去。因此不写
  /// board_only 的债，也不把永久静默翻成待补——静默条目在过滤那一步就被
  /// 压下了，走不到这里。[hostId] 是这条报告原本属于的那台电脑。
  Future<void> _deferForLater(
    IngestResult result,
    bool terminal,
    String reason, {
    String? hostId,
  }) async {
    final StewardUndeliveredReplay? replay = undelivered;
    final ({String sessionId, int seq})? parsed =
        MissionControlSyncCoordinator.parseSessionAndSeq(result.entryId);
    if (replay == null || parsed == null) {
      _unaccounted++;
      AppLogger.instance.w(
        '前提失效的报告记不进待补（回收游标已越过） '
        'entry=${result.entryId} reason=$reason',
        tag: LogTag.router,
      );
      return;
    }
    final String ownedHost = result.reportHostId?.trim() ?? '';
    final String ownedPersona = _personaForLedger(result);
    if (ownedPersona.isEmpty) {
      _unaccounted++;
      AppLogger.instance.w(
        '前提失效的报告缺少可信人格，保留原文等待后续证据 '
        'entry=${result.entryId} reason=$reason',
        tag: LogTag.router,
      );
      return;
    }
    final bool ok = await replay.defer(
      sessionId: parsed.sessionId,
      seq: parsed.seq,
      reason: reason,
      hostId: ownedHost.isNotEmpty ? ownedHost : hostId,
    );
    if (ok) {
      _deferred++;
      _resolveOwned(result);
    } else {
      _unaccounted++;
    }
  }

  /// 整批暂缓（重连批前提失效时用）：逐条记，不允许整批静默消失。
  Future<void> _deferBatch(
    List<_Pending> batch,
    String reason, {
    String? hostId,
  }) async {
    for (final _Pending pending in batch) {
      await _deferForLater(
        pending.result,
        StewardTurnGate.terminalOf(pending.result),
        reason,
        hostId: hostId,
      );
    }
  }

  /// 送出前的出口复核：与刚才相比是否仍然该进收件箱。
  bool _exitStillDelivers(IngestResult result, bool terminal) {
    try {
      final StewardDecision? again = StewardTurnGate.resolve(
        guard: turnGate,
        gate: stewardGate,
        result: result,
        terminal: terminal,
      );
      return again == null || again.deliversToInbox;
    } catch (error) {
      AppLogger.instance.w(
        '出口复核抛异常，按送不出去处理（fail-closed） '
        '${AppLogger.summarizeError(error, code: hostErrorCodeOf(error))}',
        tag: LogTag.router,
      );
      return false;
    }
  }
}
