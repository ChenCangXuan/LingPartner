part of 'report_inbox_feed.dart';

/// 回收链的持久待投补读与消费回写。
extension _ReportInboxPersistence on ReportInboxFeed {
  ReportDeliveryLedger? get _deliveryLedger {
    final PartnerDatabase? db = _ReportInboxRegistry.databaseOfScope(dataScope);
    if (db == null) return null;
    return ReportDeliveryLedger(db: db, clock: _clock);
  }

  Future<List<IngestResult>> _collectTickResults(
    List<IngestResult> unowned,
    DeliverySnapshot? snapshot,
  ) async {
    final List<IngestResult> claimed = await _claimOwned(snapshot);
    final List<IngestResult> persisted = await _loadPersistedPending(snapshot);
    final Set<String> seen = <String>{};
    final List<IngestResult> combined = <IngestResult>[];
    for (final IngestResult result in <IngestResult>[
      ...persisted,
      ...unowned,
      ...claimed,
    ]) {
      final String identity =
          result.deliveryRef ??
          '${result.reportHostId?.trim() ?? ''}\u0000'
              '${result.reportPersonaKey?.trim() ?? personaKey}\u0000'
              '${result.entryId}';
      if (seen.add(identity)) combined.add(result);
    }
    return combined;
  }

  /// 被压下的一条按判定记账：不投的每一条都要留痕，否则永久失声。
  Future<void> _accountSuppressed(
    IngestResult result,
    StewardDecision verdict,
    bool terminal,
  ) async {
    final String ownedHost = result.reportHostId?.trim() ?? '';
    final String ownedPersona = _personaForLedger(result);
    if (ownedPersona.isEmpty) {
      _skipped++;
      return;
    }
    final StewardUndeliveredReplay? replay = undelivered;
    if (ownedHost.isNotEmpty && replay != null) {
      String currentHost;
      try {
        currentHost = replay.hostIdOf().trim();
      } catch (_) {
        _skipped++;
        return;
      }
      if (currentHost != ownedHost) {
        _skipped++;
        return;
      }
    }
    final ({String sessionId, int seq})? parsed =
        MissionControlSyncCoordinator.parseSessionAndSeq(result.entryId);
    final String replaySession = parsed?.sessionId ?? result.entryId;
    final IngestResult replayResult = parsed == null
        ? result
        : IngestResult(
            entryId: '$replaySession@${parsed.seq}',
            code: result.code,
            assignmentId: result.assignmentId,
            ownerSessionId: result.ownerSessionId,
            reportHostId: result.reportHostId,
            reportPersonaKey: result.reportPersonaKey,
            persisted: result.persisted,
            wokeRouter: result.wokeRouter,
            askCreated: result.askCreated,
            detail: result.detail,
            reportedAt: result.reportedAt,
            reportState: result.reportState,
            summary: result.summary,
            deliveryRef: result.deliveryRef,
          );
    final bool accounted = await accountUndelivered(
      replay: replay,
      result: replayResult,
      terminal: terminal,
      verdict: verdict,
      onUnaccounted: () => _unaccounted++,
    );
    if (accounted) {
      if (terminal) _accounted++;
      if (verdict == StewardDecision.boardOnly && result.deliveryRef != null) {
        // 只进看板不是已送达：保留持久待投，转 C 态后仍从原事件补回。
        _resolveOwned(result);
      } else {
        await _settleAndResolve(result, state: ReportDeliveryState.suppressed);
      }
    }
    _skipped++;
  }

  /// 生产路径缺人格时保留原文等待可信证据；只有未接归属补全口的旧直连
  /// 调用方可沿用本链人格，避免阻断已验证的合法旧数据。
  String _personaForLedger(IngestResult result) {
    final String reported = result.reportPersonaKey?.trim() ?? '';
    if (reported.isNotEmpty) return reported;
    return ownershipOf == null ? personaKey.trim() : '';
  }

  Future<List<IngestResult>> _loadPersistedPending(
    DeliverySnapshot? snapshot,
  ) async {
    final ReportDeliveryLedger? ledger = _deliveryLedger;
    final PartnerDatabase? db = _ReportInboxRegistry.databaseOfScope(dataScope);
    if (ledger == null || db == null) return const <IngestResult>[];
    final bool gated = turnGate != null;
    if (gated && (snapshot == null || !snapshot.usable)) {
      return const <IngestResult>[];
    }
    final String? host = gated ? snapshot!.hostId.trim() : null;
    if (gated && (host == null || host.isEmpty)) {
      return const <IngestResult>[];
    }
    List<PendingReportDelivery> refs;
    try {
      refs = await ledger.pendingFor(
        personaKey: personaKey,
        hostId: host,
        requireHost: gated,
      );
    } catch (error) {
      AppLogger.instance.w(
        '读取报告待投台账失败 ${AppLogger.summarizeError(error, code: hostErrorCodeOf(error))}',
        tag: LogTag.router,
      );
      return const <IngestResult>[];
    }
    final List<IngestResult> out = <IngestResult>[];
    for (final PendingReportDelivery ref in refs) {
      if (ref.personaKey != personaKey) continue;
      if (gated && ref.hostId != host) continue;
      try {
        final IngestResult? recovered = await resolvePendingReportDelivery(
          db,
          ref,
        );
        if (recovered != null) out.add(recovered);
      } catch (error) {
        AppLogger.instance.w(
          '恢复报告待投条目失败 ${AppLogger.summarizeError(error, code: hostErrorCodeOf(error))}',
          tag: LogTag.router,
        );
      }
    }
    return out;
  }

  Future<bool> _persistMark(
    IngestResult result, {
    required ReportDeliveryState state,
  }) async {
    final String? ref = result.deliveryRef;
    final ReportDeliveryLedger? ledger = _deliveryLedger;
    if (ref == null || ref.isEmpty) return true;
    if (ledger == null) return false;
    try {
      return await ledger.settle(ref, state);
    } catch (error) {
      AppLogger.instance.w(
        '报告待投状态回写失败 ${AppLogger.summarizeError(error, code: hostErrorCodeOf(error))}',
        tag: LogTag.router,
      );
      return false;
    }
  }

  Future<void> _settleAndResolve(
    IngestResult result, {
    required ReportDeliveryState state,
  }) async {
    if (await _persistMark(result, state: state)) {
      _resolveOwned(result);
    }
  }

  ReportDeliveryState _stateOf(ReportSettlement outcome) => switch (outcome) {
    ReportSettlement.historySaved => ReportDeliveryState.historySaved,
    ReportSettlement.expressed => ReportDeliveryState.expressed,
    ReportSettlement.suppressed => ReportDeliveryState.suppressed,
  };

  Future<void> Function(ReportSettlement)? _settleCallbackFor(
    IngestResult result,
  ) {
    if (result.deliveryRef == null || _deliveryLedger == null) return null;
    return (ReportSettlement outcome) async {
      if (!await _persistMark(result, state: _stateOf(outcome))) {
        throw StateError('report_delivery_not_settled');
      }
    };
  }

  Future<void> Function(ReportSettlement)? _settleCallbackForAll(
    Iterable<IngestResult> results,
  ) {
    final List<String> refs = <String>[];
    for (final IngestResult result in results) {
      final String? ref = result.deliveryRef;
      if (ref != null && ref.isNotEmpty) refs.add(ref);
    }
    if (refs.isEmpty || _deliveryLedger == null) return null;
    return (ReportSettlement outcome) async {
      final ReportDeliveryLedger? ledger = _deliveryLedger;
      if (ledger == null) return;
      final Map<String, ReportDeliveryState> states =
          <String, ReportDeliveryState>{
            for (final String ref in refs) ref: _stateOf(outcome),
          };
      try {
        if (!await ledger.settleAll(states)) {
          throw StateError('report_delivery_not_settled');
        }
      } catch (error) {
        AppLogger.instance.w(
          '报告待投消费回写失败 ${AppLogger.summarizeError(error, code: hostErrorCodeOf(error))}',
          tag: LogTag.router,
        );
        rethrow;
      }
    };
  }
}
