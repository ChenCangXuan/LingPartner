part of 'steward_undelivered_ledger.dart';

/// 账本上「推进游标 / 结条目 / 暂缓」与补读条目成文（拆出主文件只为控行数）。
///
/// 同库所以照旧能读写私有字段；调用方照旧 `ledger.xxx()` / `replay.xxx()`。
extension StewardLedgerCursorOps on StewardUndeliveredLedger {
  /// 只推进游标、不动精确表：给「读到了但这一条本来就不欠」的行用。
  ///
  /// 与 [advance] 分开是必须的：读到一行不代表它是欠账，若顺手把同号条目从精确表
  /// 里删掉，就会把补读期间同拍新记进来的那条账一起吞了。上界不再前推——
  /// 越过上界等于凭推测删账。
  Future<bool> advanceOver({
    required String hostId,
    required String sessionId,
    required int seq,
  }) {
    final String sid = sessionId.trim();
    if (sid.isEmpty) return Future<bool>.value(false);
    return _serialize(() async {
      final SharedPreferences p = await _prefs;
      final List<UndeliveredSpan> spans = StewardUndeliveredLedger._decode(p.getString(StewardUndeliveredLedger.storageKey));
      final String host = hostId.trim();
      final int index = spans.indexWhere(
        (UndeliveredSpan s) => s.hostId == host && s.sessionId == sid,
      );
      if (index < 0) return false;
      final UndeliveredSpan current = spans[index];
      if (current.legacyUnverified) return false;
      int lower = seq > current.sinceSeq ? seq : current.sinceSeq;
      // 游标不许越过还没结的精确条目：越过就等于让它再也读不到。
      final List<int> waiting = current.pending?.seqs ?? const <int>[];
      if (waiting.isNotEmpty && lower >= waiting.first) {
        lower = waiting.first - 1;
      }
      if (lower >= current.uptoSeq) return false;
      if (lower == current.sinceSeq) return false;
      spans[index] = UndeliveredSpan(
        hostId: current.hostId,
        sessionId: current.sessionId,
        sinceSeq: lower,
        uptoSeq: current.uptoSeq,
        pending: current.pending,
      );
      await _write(p, spans);
      return true;
    });
  }

  /// 只结精确表里的一条、**不动上下界**：旧账行与新账行共用。
  ///
  /// 旧账行的区间永远保留（真实旧区间，不造占位、不推测补发）；非旧账行也走
  /// 这里，避免「结一条」顺手把游标推过同拍新记的其它条目。
  Future<bool> settlePending({
    required String hostId,
    required String sessionId,
    required int seq,
  }) {
    final String sid = sessionId.trim();
    if (sid.isEmpty) return Future<bool>.value(false);
    return _serialize(() async {
      final SharedPreferences p = await _prefs;
      final List<UndeliveredSpan> spans = StewardUndeliveredLedger._decode(p.getString(StewardUndeliveredLedger.storageKey));
      final String host = hostId.trim();
      final int index = spans.indexWhere(
        (UndeliveredSpan s) => s.hostId == host && s.sessionId == sid,
      );
      if (index < 0) return false;
      final UndeliveredSpan current = spans[index];
      final StewardPendingRanges? pending = current.pending;
      if (pending == null || !pending.contains(seq)) return false;
      spans[index] = UndeliveredSpan(
        hostId: current.hostId,
        sessionId: current.sessionId,
        sinceSeq: current.sinceSeq,
        uptoSeq: current.uptoSeq,
        pending: pending.withoutSeq(seq),
      );
      await _write(p, spans);
      return true;
    });
  }

  /// 清掉一条会话的区间（补读完成，或会话被删）。
  ///
  /// [expectedUptoSeq] 是调用方**本次真正补读到**的上界。给了它就只在盘上
  /// 那一行的上界仍等于它时才删——补读期间同拍新记的 seq 已经把上界抬高时
  /// 一律不删（返回 false，由调用方改成只推进下界）。这就是「只清本次真正
  /// 补读过的行」，不是按会话整行抹掉。
  ///
  /// 返回是否真的删掉了那一行。
  Future<bool> clear({
    required String hostId,
    required String sessionId,
    int? expectedUptoSeq,
  }) {
    final String sid = sessionId.trim();
    if (sid.isEmpty) return Future<bool>.value(false);
    return _serialize(() async {
      final SharedPreferences p = await _prefs;
      final List<UndeliveredSpan> spans = StewardUndeliveredLedger._decode(p.getString(StewardUndeliveredLedger.storageKey));
      final String host = hostId.trim();
      final int index = spans.indexWhere(
        (UndeliveredSpan s) => s.hostId == host && s.sessionId == sid,
      );
      if (index < 0) return false;
      final UndeliveredSpan current = spans[index];
      if (expectedUptoSeq != null && current.uptoSeq != expectedUptoSeq) {
        final String hostLog = current.hostId;
        final String sessionLog = current.sessionId;
        final int diskUpper = current.uptoSeq;
        final int expectedUpper = expectedUptoSeq;
        AppLogger.instance.i(
          '未投递区间在补读期间被同拍新记抬高，不整行清账 host=$hostLog '
          'session=$sessionLog expectedUpto=$expectedUpper diskUpto=$diskUpper',
          tag: LogTag.router,
        );
        return false;
      }
      spans.removeAt(index);
      await _write(p, spans);
      return true;
    });
  }

  /// 当前全部区间（按记账顺序）。
}

extension StewardReplayDeferOps on StewardUndeliveredReplay {
  /// 前提失效时把一条**本该投递**的报告暂缓：只记精确序号，等下次前提成立再投。
  ///
  /// 与 [account] 的区别是语义而不是实现：这里不判「该不该说」，只记「这一拍
  /// 没送出去」。因此它不占 board_only 的债语义，也不把永久静默翻成待补——
  /// 静默的条目在回收链里就被压下了，根本走不到这里。
  ///
  /// 返回是否真的记上了（拿不到主机、会话或序号时返回 false，由调用方留痕）。
  /// [hostId] 是**这条报告原本属于**的那台电脑（一般传捕获快照里的主机）：
  /// 前提失效时不能按「现在连上的这台」记账，否则换个主机重连后，补读会立刻
  /// 把它当成本机报告投出去，等于跨主机漏报。传空则退回当前主机。
  Future<bool> _verifiedMirror(
    UndeliveredSpan span,
    DeliverySnapshot? captured,
  ) async {
    final Future<bool> Function(String, String)? validate = isMirrorHost;
    if (validate == null) return _sameReplayConnection(span, captured);
    try {
      if (await validate(span.sessionId, span.hostId) &&
          _sameReplayConnection(span, captured)) {
        return true;
      }
    } catch (_) {
      _hold(span, 'mirror_host_unavailable', null);
      return false;
    }
    _hold(span, 'mirror_host_unconfirmed', null);
    return false;
  }

  bool _sameReplayConnection(UndeliveredSpan span, DeliverySnapshot? captured) {
    final StewardTurnGate? guard = turnGate;
    if (guard == null) return true;
    return captured != null &&
        captured.hostId == span.hostId &&
        guard.stillValid(captured);
  }

  Future<int> _runSerialized() async {
    if (_running) {
      _rerunRequested = true;
      _queuedRuns++;
      return 0;
    }
    _running = true;
    int delivered = 0;
    try {
      do {
        _rerunRequested = false;
        delivered += await _runOnce();
      } while (_rerunRequested);
    } finally {
      _running = false;
      _rerunRequested = false;
    }
    return delivered;
  }

  Future<int> _runOnce() async {
    final DeliverySnapshot? captured = turnGate?.capture();
    await _retryLedgerWrites();
    final List<UndeliveredSpan> spans = await ledger.spans();
    if (spans.isEmpty) return 0;
    final String? expectedPersona = personaKey;
    int delivered = 0;
    for (final UndeliveredSpan span in spans) {
      if (expectedPersona != null) {
        final HostSessionReportRow? row = await _reportFor(span);
        if (row == null || row.personaKey != expectedPersona) continue;
      }
      delivered += await _replayOne(span, captured);
    }
    return delivered;
  }

  Future<HostSessionReportRow?> _reportFor(UndeliveredSpan span) async {
    final List<HostSessionReportRow> rows;
    try {
      rows = await reader(span.sessionId, span.uptoSeq - 1);
    } catch (_) {
      return null;
    }
    for (final HostSessionReportRow row in rows) {
      if (row.seq == span.uptoSeq) return row;
    }
    return null;
  }

  Future<bool> _persistLocator(({String host, String sid, int seq}) key) async {
    try {
      return await ledger.record(
        hostId: key.host, sessionId: key.sid, seq: key.seq,
      );
    } catch (error) {
      // Never print the report, IDs, or a storage exception that might contain
      // serialized preference contents.
      AppLogger.instance.w(
        '未投递报告：本次未写入待补记录（${error.runtimeType}）',
        tag: LogTag.router,
      );
      return false;
    }
  }

  Future<bool> _writeOrRetry(String host, String sid, int seq) async {
    final key = (host: host.trim(), sid: sid.trim(), seq: seq);
    if (key.host.isEmpty || key.sid.isEmpty || seq <= 0) return false;
    if (await _persistLocator(key)) {
      _pendingLedgerWrites.remove(key);
      return true;
    }
    if (_pendingLedgerWrites.contains(key)) return false;
    if (_pendingLedgerWrites.length < 128) {
      _pendingLedgerWrites.add(key);
    } else {
      _rejectedLedgerWrites++;
      AppLogger.instance.w(
        '未投递报告：待补和重试均已达上限；原报告仍在，拒收次数=$_rejectedLedgerWrites',
        tag: LogTag.router,
      );
    }
    return false;
  }

  Future<void> _retryLedgerWrites() async {
    final batch = _pendingLedgerWrites.take(20).toList();
    for (final key in batch) {
      if (await _persistLocator(key)) _pendingLedgerWrites.remove(key);
    }
  }

  bool _knownQuietOnReplay(HostSessionReportRow row) {
    if (row.assignmentId != null ||
        row.parentSessionId != null ||
        row.hierarchyDepth > 0 ||
        row.needsReview != 0 ||
        row.expectsReply != 0 ||
        (row.blocker?.trim().isNotEmpty ?? false)) {
      return false;
    }
    return turnGate?.isKnownQuiet(
          sessionId: row.sessionId,
          seq: row.seq,
          reportState: row.state,
          checkViewing: true,
        ) ??
        false;
  }

  Future<bool> defer({
    required String sessionId,
    required int seq,
    required String reason,
    String? hostId,
  }) async {
    final String sid = sessionId.trim();
    final String given = (hostId ?? '').trim();
    final String host = given.isNotEmpty ? given : hostIdOf().trim();
    if (sid.isEmpty || seq <= 0 || host.isEmpty) return false;
    if (!await _writeOrRetry(host, sid, seq)) {
      return false;
    }
    _deferredForRetry++;
    final String note = 'session=$sid seq=$seq';
    AppLogger.instance.w(
      '报告这一拍送不出去，已记精确待补等下次前提成立 $note reason=$reason',
      tag: LogTag.router,
    );
    return true;
  }

  /// 组装一条补读出来的报告条目（与实时投递同一套摘要与同一个 id 口径）。
  Future<AttentionItem> _item(
    UndeliveredSpan span,
    HostSessionReportRow row,
    ReportState state,
  ) async {
    final String? assignmentId = row.assignmentId;
    final bool terminal = state.wakesRouter;
    final String label = terminal ? '终态' : '进度';
    final String head = assignmentId == null || assignmentId.trim().isEmpty
        ? '工作线报告已到'
        : '工作线 $assignmentId 报告已到（$label）';
    final DateTime? reportedAt = DateTime.tryParse(row.reportedAt);
    final String? sourceLabel = await _sourceLabel(row.sessionId);
    final String session = row.sessionId;
    final int seq = row.seq;
    final Future<void> Function(ReportSettlement)? onSettled =
        await _deliverySettlementFor(span, row);
    return AttentionItem(
      // 与实时回收链同一个 id 口径（`<sessionId>@<seq>`）：补读撞上已经投过的
      // 那一条时由收件箱的幂等键挡住，不会说两遍。
      id: '$session@$seq',
      kind: terminal
          ? AttentionKind.workerReportTerminal
          : AttentionKind.workerReportProgress,
      // 补读出来的条目与实时投递走**同一个富摘要生成器**：只换身份键，
      // 三分类判定与预算顺序一字不改。补读不给它另开一条旧截断的路。
      text: ReportInboxDigest.build(
        head: head,
        stateLabel: ReportInboxDigest.stateLabel(row.state),
        body: row.summary,
        sourceLabel: sourceLabel,
        reportedAt: reportedAt,
        fact: DigestFact(
          summary: row.summary,
          state: row.state,
          originKey: '$session@$seq',
          blocker: row.blocker,
          nextText: row.nextText,
          planJson: row.planJson,
          needsReview: row.needsReview != 0,
          expectsReply: row.expectsReply != 0,
        ),
      ),
      reportState: row.state,
      arrivedAt: reportedAt ?? _clock(),
      reportHostId: span.hostId,
      personaKey: personaKey ?? row.personaKey,
      sourceSessionId: row.sessionId,
      reportSummary: row.summary,
      onSettled: onSettled,
    );
  }

  Future<Future<void> Function(ReportSettlement)?> _deliverySettlementFor(
    UndeliveredSpan span,
    HostSessionReportRow row,
  ) async {
    final ReportDeliveryLedger? ledger = deliveryLedger;
    if (ledger == null) return null;
    final String owner = (personaKey ?? row.personaKey).trim();
    if (owner.isEmpty) return null;
    final List<PendingReportDelivery> pending = await ledger.pendingFor(
      personaKey: owner,
      hostId: span.hostId,
      requireHost: true,
    );
    final List<String> refs = <String>[
      for (final PendingReportDelivery ref in pending)
        if (ref.sessionId == row.sessionId &&
            ref.seq == row.seq &&
            ref.state == row.state &&
            ref.summaryHash == row.summaryHash &&
            (ref.assignmentId ?? '') == (row.assignmentId ?? ''))
          ref.storageKey,
    ];
    if (refs.isEmpty) return null;
    return (ReportSettlement outcome) async {
      final ReportDeliveryState state = switch (outcome) {
        ReportSettlement.historySaved => ReportDeliveryState.historySaved,
        ReportSettlement.expressed => ReportDeliveryState.expressed,
        ReportSettlement.suppressed => ReportDeliveryState.suppressed,
      };
      final bool settled = await ledger.settleAll(
        <String, ReportDeliveryState>{
          for (final String ref in refs) ref: state,
        },
      );
      if (!settled) throw StateError('report_delivery_not_settled');
    };
  }
}
