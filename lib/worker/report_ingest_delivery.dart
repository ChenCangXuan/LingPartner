part of 'report_ingest.dart';

/// 只记通知引用，不复制报告正文。条目从库里既有事实恢复。
Future<IngestResult> _rememberPendingDelivery(
  IngestResult result, {
  required _ReportSource source,
  required String sessionId,
  required int seq,
  required String eventKey,
  required String? storedCallId,
}) async {
  final String persona = (result.reportPersonaKey ?? '').trim();
  if (persona.isEmpty) return result;
  final PendingReportDelivery ref = PendingReportDelivery(
    hostId: source.hostId,
    personaKey: persona,
    sessionId: sessionId,
    seq: seq,
    eventKey: eventKey,
    assignmentId: result.assignmentId,
    ownerSessionId: result.ownerSessionId,
    state: result.reportState ?? '',
    wokeRouter: result.wokeRouter,
    askCreated: result.askCreated,
    reportedAt: result.reportedAt,
    summaryHash: reportSummaryHash(
      result.reportState ?? '',
      result.summary ?? '',
    ),
    storedCallId: storedCallId,
  );
  final String key = await ReportDeliveryLedger(
    db: source.ingest.store.db,
    clock: source.ingest._clock,
  ).recordPending(ref);
  return result.withDeliveryRef(key);
}

/// 从既有库事实恢复一条待投通知。找不到当前仍对应的摘要时返回 null，
/// 由调用方保留待投引用并继续等待，绝不拿别的事件正文顶替。
Future<IngestResult?> resolvePendingReportDelivery(
  PartnerDatabase db,
  PendingReportDelivery ref,
) async {
  const String written = IngestCodes.written;
  IngestResult build({
    required String state,
    required String summary,
    String? ownerSessionId,
    String? assignmentId,
  }) => IngestResult(
    entryId: ref.entryId,
    code: written,
    assignmentId: assignmentId ?? ref.assignmentId,
    ownerSessionId:
        ownerSessionId ??
        PartnerSessionIds.ownerSessionFor(
          personaKey: ref.personaKey,
          recordedOrigin: ref.ownerSessionId,
          fallbackScope: ref.sessionId,
        ),
    reportHostId: ref.hostId,
    reportPersonaKey: ref.personaKey,
    persisted: true,
    wokeRouter: ref.wokeRouter,
    askCreated: ref.askCreated,
    reportedAt: ref.reportedAt,
    reportState: state,
    summary: summary,
    deliveryRef: ref.storageKey,
  );

  final String? assignmentId = ref.assignmentId;
  if (assignmentId != null && assignmentId.trim().isNotEmpty) {
    final WorkerAssignmentRow? row = await (db.select(
      db.workerAssignments,
    )..where((t) => t.id.equals(assignmentId))).getSingleOrNull();
    if (row != null &&
        row.sessionId == ref.sessionId &&
        row.personaKey == ref.personaKey &&
        (ref.hostId == null ||
            row.hostId == null ||
            row.hostId == ref.hostId) &&
        row.latestReportSummary != null &&
        row.latestReportState != null) {
      final String latestState = row.latestReportState!;
      final String latestSummary = row.latestReportSummary!;
      if (latestState == ref.state &&
          reportSummaryHash(latestState, latestSummary) == ref.summaryHash) {
        return build(
          state: latestState,
          summary: latestSummary,
          ownerSessionId: PartnerSessionIds.ownerSessionFor(
            personaKey: row.personaKey,
            recordedOrigin: row.originSessionId,
            fallbackScope: ref.ownerSessionId ?? ref.sessionId,
          ),
          assignmentId: row.id,
        );
      }
    }
  }

  final String storedCallId = ref.storedCallId?.trim() ?? '';
  if (storedCallId.isNotEmpty) {
    final HostSessionReportRow? row = await (db.select(
      db.hostSessionReports,
    )..where((t) => t.callId.equals(storedCallId))).getSingleOrNull();
    if (row != null &&
        row.sessionId == ref.sessionId &&
        row.seq == ref.seq &&
        row.personaKey == ref.personaKey &&
        (row.assignmentId ?? '') == (ref.assignmentId ?? '') &&
        row.state == ref.state &&
        reportSummaryHash(row.state, row.summary) == ref.summaryHash) {
      return build(
        state: row.state,
        summary: row.summary,
        ownerSessionId: row.sessionId,
        assignmentId: row.assignmentId,
      );
    }
  }
  return null;
}

/// 供回收链与运行时使用的补投入口。普通 `drain` 的既有契约保持不变。
extension ReportIngestDeliveryOps on ReportIngest {
  Future<List<IngestResult>> drainForDelivery({
    Set<String>? targetSessionIds,
  }) async {
    final List<IngestResult> results = await drain(
      targetSessionIds: targetSessionIds,
    );
    final _ReportSource source = _ReportSource(this);
    if (!source.current) return results;
    final String persona = (personaScope ?? personaKey).trim();
    if (persona.isEmpty) return results;
    final ReportDeliveryLedger ledger = ReportDeliveryLedger(
      db: store.db,
      clock: _clock,
    );
    List<PendingReportDelivery> pending;
    try {
      pending =
          (await ledger.pendingFor(
                personaKey: persona,
                hostId: source.hostId,
                requireHost: false,
              ))
              .where((PendingReportDelivery ref) => ref.hostId == source.hostId)
              .toList();
    } catch (_) {
      return results;
    }
    if (pending.isEmpty) return results;
    final Set<String> seen = <String>{
      for (final IngestResult result in results)
        if (result.deliveryRef?.isNotEmpty ?? false) result.deliveryRef!,
    };
    for (final PendingReportDelivery ref in pending) {
      if (seen.contains(ref.storageKey)) continue;
      IngestResult? recovered;
      try {
        recovered = await resolvePendingReportDelivery(store.db, ref);
        recovered ??= await _recoverPendingFromEventStream(ref, source);
      } catch (_) {
        recovered = null;
      }
      if (recovered == null) continue;
      results.add(recovered);
      seen.add(ref.storageKey);
    }
    return results;
  }

  Future<IngestResult?> _recoverPendingFromEventStream(
    PendingReportDelivery ref,
    _ReportSource source,
  ) async {
    if (!source.current || source.hostId != ref.hostId) return null;
    final String persona = (personaScope ?? personaKey).trim();
    if (persona != ref.personaKey) return null;
    final WorkerAssignmentRow? row = await store.findBySessionId(ref.sessionId);
    if (ref.assignmentId == null) {
      if (row != null) return null;
    } else if (row == null ||
        row.id != ref.assignmentId ||
        row.personaKey != ref.personaKey) {
      return null;
    }
    if (!await source.matches(ref.sessionId, row)) return null;
    HistoryPage page;
    try {
      page = await lookup.page(
        ref.sessionId,
        throughSeq: ref.seq,
        beforeSeq: null,
        maxMessages: 1,
      );
    } catch (_) {
      return null;
    }
    SessionLogEvent? event;
    for (final SessionLogEvent candidate in page.events) {
      if (candidate.seq == ref.seq) {
        event = candidate;
        break;
      }
    }
    if (event == null) return null;
    final _ReportEventShape? shape = _shapeOf(event);
    if (shape == null || !kProgressReportToolNames.contains(shape.name)) {
      return null;
    }
    final bool isPtc = event.type == ReportIngest.ptcDispatchEventType;
    final String eventKey = isPtc
        ? (shape.subCallId.isNotEmpty ? shape.subCallId : shape.callId)
        : shape.callId;
    if (eventKey != ref.eventKey) return null;
    Object? decoded;
    final Object? rawArguments = shape.arguments;
    if (rawArguments is String) {
      try {
        decoded = jsonDecode(rawArguments);
      } catch (_) {
        return null;
      }
    } else if (rawArguments is Map) {
      decoded = rawArguments;
    }
    if (decoded is! Map) return null;
    final Map<String, Object?> arguments = <String, Object?>{
      for (final MapEntry<Object?, Object?> entry in decoded.entries)
        '${entry.key}': entry.value,
    };
    final ReportValidation validation = WorkerReportCodec.parse(arguments);
    if (!validation.ok) return null;
    WorkerReport report = validation.report!;
    if (WorkerReportCodec.needsSpill(report.summary)) {
      report = report.copyWith(
        summary: WorkerReportCodec.truncate(report.summary),
      );
    }
    final String summaryText = report.summary.trim().isEmpty
        ? ''
        : report.summary;
    if (report.state.wire != ref.state ||
        reportSummaryHash(report.state.wire, summaryText) != ref.summaryHash) {
      return null;
    }
    return IngestResult(
      entryId: ref.entryId,
      code: IngestCodes.written,
      assignmentId: ref.assignmentId,
      ownerSessionId: PartnerSessionIds.ownerSessionFor(
        personaKey: ref.personaKey,
        recordedOrigin: ref.ownerSessionId ?? row?.originSessionId,
        fallbackScope: ref.assignmentId == null
            ? ref.sessionId
            : row?.sessionId ?? ref.sessionId,
      ),
      reportHostId: ref.hostId,
      reportPersonaKey: ref.personaKey,
      persisted: true,
      wokeRouter: ref.wokeRouter,
      askCreated: ref.askCreated,
      reportedAt: ref.reportedAt ?? event.time,
      reportState: report.state.wire,
      summary: summaryText,
      deliveryRef: ref.storageKey,
    );
  }
}
