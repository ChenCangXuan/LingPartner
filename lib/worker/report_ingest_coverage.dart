part of 'report_ingest.dart';

/// 生产入口用受信连接的电脑标识，不能从事件正文、会话标题或模型参数取来源。
String reportCursorKey(String sessionId, {String? hostId}) => hostId == null
    ? sessionId
    : '@report-v2:cursor:${_sourceId(hostId, sessionId)}';

String _sourceId(String? hostId, String sessionId) =>
    base64Url.encode(utf8.encode(jsonEncode([hostId, sessionId])));

class _ReportSource {
  _ReportSource(this.ingest)
    : hostId = ingest.hostIdOf?.call()?.trim(),
      generation = ingest.generationOf?.call(),
      connection = _clientOf(ingest.lookup);

  final ReportIngest ingest;
  final String? hostId;
  final int? generation;
  final DshClient? connection;

  static DshClient? _clientOf(StartupSessionLookup lookup) =>
      lookup is DshStartupSessionLookup ? lookup.client : null;

  bool get current =>
      (ingest.hostIdOf == null || (hostId?.isNotEmpty ?? false)) &&
      hostId == ingest.hostIdOf?.call()?.trim() &&
      generation == ingest.generationOf?.call() &&
      identical(connection, _clientOf(ingest.lookup));

  bool get _trustedLocal =>
      hostId == null &&
      ingest.hostIdOf == null &&
      connection == null &&
      ingest.lookup is TrustedLocalSessionLookup;

  bool accepts(WorkerAssignmentRow? row) {
    if (!current) return false;
    if (_trustedLocal) {
      return row != null &&
          row.kind == 'local' &&
          row.personaKey == (ingest.personaScope ?? ingest.personaKey);
    }
    if (row == null) return true;
    if (row.kind == 'local') return false;
    return (hostId == null || row.hostId == null || row.hostId == hostId) &&
        (ingest.personaScope == null ||
            row.personaKey == ingest.personaScope);
  }

  String callKey(String sessionId, String key) => hostId == null
      ? '$sessionId@$key'
      : '@report-v2:call:${_sourceId(hostId, sessionId)}:$key';

  /// 旧库的工作线和镜像按会话号唯一。身份矛盾时不能把另台电脑的同号会话当作原工作。
  Future<bool> matches(String sessionId, WorkerAssignmentRow? row) async {
    if (!accepts(row) || sessionId.startsWith('@report-v2:')) return false;
    final db = ingest.store.db;
    final fresh = await ingest.store.findBySessionId(sessionId);
    if (fresh?.id != row?.id ||
        fresh?.originSessionId != row?.originSessionId ||
        !accepts(fresh)) {
      return false;
    }
    if (fresh != null) {
      // 派活关系冲突时连普通页也不能确认，否则重启校正归属后不会再读到报告。
      final dispatcher = ingest._dispatcherOf(sessionId);
      final owner = PartnerSessionIds.ownerSessionFor(
        personaKey: fresh.personaKey,
        recordedOrigin: fresh.originSessionId,
        fallbackScope: sessionId,
      );
      if (dispatcher != null && dispatcher != owner) return false;
    }
    final host = hostId;
    if (host == null) return current;
    final mirrors = HostSessionMirrorStore(db: db);
    final mirror = await mirrors.mirrorOf(sessionId);
    if (mirror != null && mirror.hostId != host) return false;
    if (row != null) {
      return current && (fresh?.hostId ?? mirror?.hostId) == host;
    }
    final latest = await mirrors.latestReportForSession(sessionId);
    if (latest != null) {
      if (latest.callId.startsWith('@report-v2:call:')) {
        if (!latest.callId.startsWith(callKey(sessionId, ''))) return false;
      } else if (mirror?.hostId != host) {
        return false;
      }
    }
    return current;
  }
}

class _ReportSourceChanged implements Exception {
  const _ReportSourceChanged();
}

typedef _Span = ({int start, int end});

/// cursor 以前已逐条核实。spans 只记录断页上方已处理的连续区间。
/// through 是本次倒翻固定的上界。进程重启后仍从最早一个未补区间的右侧接着倒翻。
class _ReportCoverage {
  _ReportCoverage(this.key, this.prefix, this.cursor, this.bootstrap);
  final String key;
  final String prefix;
  int cursor;
  bool bootstrap;
  // An empty response cannot revoke an earlier positive pagination signal.
  bool expectsOlder = false;
  int? through;
  int latestReport = 0;
  final spans = <_Span>[];
  final savedRows = <String, int>{};

  int? get before => spans.firstOrNull?.start;
  bool get incomplete => through != null && through! > cursor;

  bool includes(int seq) =>
      seq <= cursor ||
      spans.any((span) => span.start <= seq && seq <= span.end);

  void add(Iterable<int> seqs, {required bool reachedStart}) {
    final ranges = <_Span>[
      ...spans,
      for (final seq in seqs)
        if (seq > cursor) (start: seq, end: seq),
    ]..sort((a, b) => a.start.compareTo(b.start));
    if (ranges.isEmpty) return;
    if (bootstrap && (reachedStart || ranges.first.start == 1)) {
      cursor = ranges.first.start - 1;
      bootstrap = false;
    }
    spans.clear();
    for (final range in ranges) {
      if (range.end <= cursor) continue;
      if (range.start <= cursor + 1) {
        cursor = range.end;
      } else if (spans.isEmpty || range.start > spans.last.end + 1) {
        spans.add(range);
      } else if (range.end > spans.last.end) {
        spans.last = (start: spans.last.start, end: range.end);
      }
    }
  }

  /// 重启后终态会话可能不在近期活动清单，仍要回补以前已经发现的缺页。
  static Future<Set<String>> pending(
    WorkerAssignmentStore store,
    String? hostId,
  ) async {
    const prefix = '@report-v2:gap:';
    const suffix = ':through';
    final rows = await store.db
        .customSelect(
          'SELECT session_id FROM report_cursor WHERE session_id >= ? AND session_id < ? '
          "AND session_id LIKE '%:through'",
          variables: [
            Variable.withString(prefix),
            Variable.withString('$prefix~'),
          ],
        )
        .get();
    final pending = <String>{};
    for (final row in rows) {
      final id = row.read<String>('session_id');
      if (!id.endsWith(suffix) || id.length <= prefix.length + suffix.length) {
        continue;
      }
      try {
        final encoded = id.substring(prefix.length, id.length - suffix.length);
        final pair = jsonDecode(utf8.decode(base64Url.decode(encoded)));
        if (pair is List &&
            pair.length == 2 &&
            pair.first == hostId &&
            pair.last is String) {
          pending.add(pair.last as String);
        }
      } on FormatException {
        // 外来或损坏的旧记录不能作为会话归属。
      }
    }
    return pending;
  }

  /// 只存序号，不存报告正文。沿用同库的游标表，为每个未补齐的区间存一行。
  static Future<_ReportCoverage> load(
    WorkerAssignmentStore store,
    _ReportSource source,
    String sessionId,
  ) async {
    final key = reportCursorKey(sessionId, hostId: source.hostId);
    final prefix = '@report-v2:gap:${_sourceId(source.hostId, sessionId)}:';
    final cursor = await store.lastProcessedReportSeq(key);
    final state = _ReportCoverage(key, prefix, cursor ?? 0, cursor == null);
    final rows = await store.db
        .customSelect(
          'SELECT session_id, last_processed_seq FROM report_cursor '
          'WHERE session_id >= ? AND session_id < ?',
          variables: [
            Variable.withString(prefix),
            Variable.withString('$prefix~'),
          ],
        )
        .get();
    for (final row in rows) {
      final id = row.read<String>('session_id');
      final n = row.read<int>('last_processed_seq');
      state.savedRows[id] = n;
      final kind = id.substring(prefix.length);
      switch (kind) {
        case 'through':
          state.through = n;
        case 'cursor':
          state.cursor = n;
        case 'bootstrap':
          state.bootstrap = n == 1;
        case 'report':
          state.latestReport = n;
        case 'older':
          state.expectsOlder = n == 1;
        default:
          state.spans.add((start: int.parse(kind), end: n));
      }
    }
    state.spans.sort((a, b) => a.start.compareTo(b.start));
    return state;
  }

  Future<void> save(
    ReportIngest ingest, {
    required bool legacyWindow,
    bool legacyPreview = false,
    bool legacyShort = false,
  }) async {
    final db = ingest.store.db;
    final next = <String, int>{
      if (incomplete) ...{
        '${prefix}through': through!,
        '${prefix}cursor': cursor,
        '${prefix}bootstrap': bootstrap ? 1 : 0,
        '${prefix}report': latestReport,
        if (bootstrap && expectsOlder) '${prefix}older': 1,
        for (final span in spans) '$prefix${span.start}': span.end,
      },
    };
    for (final id in savedRows.keys) {
      if (!next.containsKey(id)) {
        await db.customStatement(
          'DELETE FROM report_cursor WHERE session_id = ?',
          [id],
        );
      }
    }
    for (final e in next.entries) {
      if (savedRows[e.key] == e.value) continue;
      await db.customStatement(
        'INSERT INTO report_cursor(session_id,last_processed_seq,updated_at) '
        'VALUES(?,?,?) ON CONFLICT(session_id) DO UPDATE SET '
        'last_processed_seq=excluded.last_processed_seq, updated_at=excluded.updated_at',
        [e.key, e.value, ingest._clock().toIso8601String()],
      );
    }
    if (cursor > 0) {
      await ingest._advanceCursor(key, cursor);
    } else if (legacyPreview && bootstrap && through != null) {
      // 无主机标识的旧调用方仍显示首屏尾号。上面的连续游标和断页才是续扫依据。
      await ingest._advanceCursor(key, through!);
    } else if (legacyShort && bootstrap && through != null) {
      // 旧端口把短页视作已到当时尾号；断页行仍负责重启补读。
      await ingest._advanceCursor(key, through!);
    } else if (legacyWindow && bootstrap && before != null) {
      // 无来源的旧端口首次整窗只报下沿；恢复始终以独立保存的连续位置为准。
      await ingest._advanceCursor(key, before!);
    }
  }
}
