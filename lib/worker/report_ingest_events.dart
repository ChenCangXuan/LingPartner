part of 'report_ingest.dart';

/// 以下查询和写入都在回扫事务内。重投同一个原调用只核实新位置，不再通知或复写当前状态。
extension _ReportIngestEvents on ReportIngest {
  /// 普通工具调用使用强类型字段，PTC 只认嵌套调用完成事件。
  _ReportEventShape? _shapeOf(SessionLogEvent event) {
    if (event is ToolCallEvent) {
      return _ReportEventShape(
        name: event.name,
        arguments: event.arguments,
        callId: event.callId,
        subCallId: '',
      );
    }
    if (event.type != ReportIngest.ptcDispatchEventType) return null;
    final Map<String, Object?> data = event.data;
    return _ReportEventShape(
      name: _stringOf(data['name']),
      arguments: data['arguments'],
      callId: _stringOf(data['callId']),
      subCallId: _stringOf(data['subCallId']),
    );
  }

  /// 结果 detail 的统一格式：`seq=… callId=… subCallId=… <备注> key=…`。
  ///
  /// ## 为什么必须带 key
  ///
  /// 解析失败不猜归属也不重试，于是事后能定位到那一条事件的线索**只有**
  /// `seq` 与幂等键（`02` §2.5.5）。少了 key，同一份报告在 PTC 与非 PTC
  /// 宿主上就没法互相排查。
  String _detailOf(int seq, _ReportEventShape shape, String key, String? note) {
    final StringBuffer buffer = StringBuffer('seq=$seq');
    if (shape.callId.isNotEmpty) buffer.write(' callId=${shape.callId}');
    if (shape.subCallId.isNotEmpty) {
      buffer.write(' subCallId=${shape.subCallId}');
    }
    if (note != null) buffer.write(' $note');
    buffer.write(' key=$key');
    return buffer.toString();
  }

  /// 取 map 里的字符串值（非字符串按空串处理，**不猜**）。
  static String _stringOf(Object? value) => value is String ? value : '';

  Future<bool> _alreadyReported(
    WorkerAssignmentRow row,
    String key,
    String legacyKey,
  ) async {
    final deliveries =
        await (store.db.select(store.db.workerDeliveries)..where(
              (t) => t.id.isIn({'dl-report-$key', 'dl-report-$legacyKey'}),
            ))
            .get();
    return deliveries.any((entry) => entry.assignmentId == row.id);
  }

  /// 老版本用未分机的游标记录扫过的最大序号。只能用它限定查找范围；
  /// 有对应会话、工作线和投递凭证的报告才可以作为防止状态倒退的界线。
  Future<void> _restoreReportBoundary(
    String sessionId,
    WorkerAssignmentRow? row,
    List<SessionLogEvent> batch,
    _ReportCoverage coverage,
  ) async {
    if (row == null) {
      final previous = await HostSessionMirrorStore(db: store.db)
          .latestReportForSession(sessionId);
      if (previous != null &&
          previous.seq > coverage.latestReport &&
          !previous.callId.startsWith('presented:$sessionId@') &&
          !previous.callId.startsWith('local:') &&
          !(previous.callId.startsWith('@report-v2:call:') &&
              previous.callId.contains(':present:'))) {
        coverage.latestReport = previous.seq;
      }
      return;
    }
    if (row.latestReportState == null) return;
    final upper = await store.lastProcessedReportSeq(sessionId);
    if (upper == null || upper <= coverage.latestReport) return;
    for (final event in batch.reversed) {
      if (event.seq <= coverage.latestReport) break;
      if (event.seq > upper) continue;
      final shape = _shapeOf(event);
      if (shape == null || !kProgressReportToolNames.contains(shape.name)) {
        continue;
      }
      final key = shape.subCallId.isNotEmpty ? shape.subCallId : shape.callId;
      if (key.trim().isEmpty) continue;
      final receipt = 'dl-report-$sessionId@$key';
      final stored = await (store.db.select(
        store.db.workerDeliveries,
      )..where((t) => t.id.equals(receipt))).getSingleOrNull();
      if (stored?.assignmentId == row.id) {
        coverage.latestReport = event.seq;
        break;
      }
    }
  }

  /// 倒翻时较新的报告已应用。旧凭证仍需保存，但不能倒退状态、重新提问或重复唤醒。
  Future<void> _acceptHistoricalReport(
    WorkerAssignmentRow row,
    WorkerReport report,
    String key,
  ) async {
    if (report.proof?.isNotEmpty ?? false) {
      await store.updateWorkpadAndProof(
        assignmentId: row.id,
        incomingProof: report.proof,
      );
    }
    await store.recordDelivery(
      id: 'dl-report-$key',
      assignmentId: row.id,
      requestId: 'rep-$key',
      intent: 'next-step',
      deliveryMode: 'queue',
      degraded: false,
      outcome: 'accepted',
    );
  }

  Future<String?> _unusedCallId(
    String sessionId,
    _ReportSource source,
    String key,
  ) async {
    final scoped =
        '@report-v2:call:${_sourceId(source.hostId, sessionId)}:report:$key';
    final db = store.db;
    final previous = await (db.select(
      db.hostSessionReports,
    )..where((t) => t.callId.isIn({key, scoped}))).get();
    if (previous.any((r) => r.sessionId == sessionId)) return null;
    if (source.hostId == null &&
        previous.isEmpty &&
        !key.startsWith('@report-v2:') &&
        !key.startsWith('local:')) {
      return key;
    }
    return scoped;
  }

  Future<void> _acceptMaterials(
    String sessionId,
    WorkerAssignmentRow? row,
    SessionLogEvent event,
    _ReportSource source,
    List<Future<void> Function()> afterCommit,
    bool historical,
  ) async {
    if (row != null) {
      final registered = _dispatcherOf(sessionId);
      final owner = PartnerSessionIds.ownerSessionFor(
        personaKey: row.personaKey,
        recordedOrigin: row.originSessionId,
        fallbackScope: row.sessionId,
      );
      if (registered != null && registered != owner) return;
    }
    final raw = event is ToolCallEvent ? event.callId : event.data['callId'];
    final callId = raw is String && raw.trim().isNotEmpty ? raw : null;
    final scope = _sourceId(source.hostId, sessionId);
    final receipt = '@report-v2:material:$scope:$callId';
    if (event is ToolCallEvent && callId == null) return;
    if (callId != null && await store.lastProcessedReportSeq(receipt) != null) {
      return;
    }
    final observed = await observeWorkPresentation(
      database: store.db,
      hostId: source.hostId,
      sessionId: sessionId,
      row: row,
      event: event,
      clock: _clock,
      historical: historical,
    );
    final count = await persistPresentedDeliverables(
      store: store,
      sessionId: sessionId,
      personaKey: personaKey,
      row: row,
      event: event,
      clock: _clock,
      presentationId: source.hostId == null
          ? null
          : '@report-v2:call:$scope:present:${event.seq}',
      afterCommit: afterCommit,
    );
    if (observed > 0) {
      afterCommit.add(() => processPendingWorkDelivery(store.db));
    }
    if (count > 0 && callId != null) await _advanceCursor(receipt, event.seq);
  }
}

/// 一条候选报告事件的取值形状（**值空间闭集**：四个槽位各自要么有值、要么
/// 空串）。
///
/// ## 为什么要有这一层
///
/// `tool/call` 与 `tool/ptc-dispatch` 的字段来源不同（强类型 vs `data` map），
/// 但下游（解析 arguments、算幂等键、写 detail）只该认「形状」，不该各自
/// 判一遍事件类型。这个类把两处差异收在一处。
class _ReportEventShape {
  const _ReportEventShape({
    required this.name,
    required this.arguments,
    required this.callId,
    required this.subCallId,
  });

  /// 工具名（空串表示宿主没给这个字段）。
  final String name;

  /// 工具参数（`tool/call` 是原始 JSON 串，`tool/ptc-dispatch` 是已解析对象）。
  final Object? arguments;

  /// 外层调用标识（`tool/call` 的幂等键）。
  final String callId;

  /// 嵌套调用标识（`tool/ptc-dispatch` 的幂等键）。
  final String subCallId;
}
