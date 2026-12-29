import 'codex_execution_view_mapper.dart';
import 'codex_protocol.dart';
import 'codex_readonly_session.dart';
import 'execution_view_codec.dart';
import 'execution_view_contract.dart';

final class CodexExecutionViewAdapter {
  CodexExecutionViewAdapter.bind(this._session);
  CodexExecutionViewAdapter.bindSource(this._session);

  final CodexReadSource _session;
  int _observationOrder = 0;

  bool get isBound => _session.isReady;

  ExecutionSourceRef? sourceFor(String threadId) {
    if (!_session.isReady ||
        !_session.isThreadAuthorized(threadId) ||
        _session.sourceId.trim().isEmpty ||
        _session.accountId.trim().isEmpty ||
        _session.connectionId.trim().isEmpty) {
      return null;
    }
    return ExecutionSourceRef.tryCreate(
      provider: ExecutionProvider.codex,
      service: _session.sourceId,
      identity: _session.accountId,
      thread: threadId,
      epoch: _session.connectionId,
      connectionCurrent: true,
    );
  }

  ThreadView? threadViewFor(String threadId) {
    final source = sourceFor(threadId);
    return source == null ? null : _threadView(source);
  }

  ExecutionHistoryPage mapThreadDetail(CodexThreadDetail detail) {
    final thread = detail.thread;
    final threadId = ExecutionViewCodec.string(thread['id']);
    if (threadId == null) {
      return ExecutionHistoryPage.unavailable('missing-thread-id');
    }
    final source = sourceFor(threadId);
    if (source == null) {
      return ExecutionHistoryPage.unavailable('source-unavailable');
    }
    final items = <TimelineItem>[];
    final summary = _mapThreadSummary(source, thread);
    if (summary != null) items.add(summary);
    final rawTurns = thread['turns'];
    if (rawTurns is List) {
      for (final rawTurn in rawTurns) {
        items.addAll(
          _mapTurn(
            source,
            ExecutionViewCodec.object(rawTurn),
            method: 'thread/read',
          ),
        );
      }
    }
    return ExecutionHistoryPage(
      thread: _threadView(source),
      items: items,
      hasMore: false,
      nextCursor: null,
    );
  }

  ExecutionHistoryPage mapTurns(String threadId, CodexTurnPage page) {
    final source = sourceFor(threadId);
    if (source == null) {
      return ExecutionHistoryPage.unavailable('source-unavailable');
    }
    final items = <TimelineItem>[];
    for (final turn in page.turns.reversed) {
      items.addAll(
        _mapTurn(
          source,
          ExecutionViewCodec.object(turn),
          method: 'thread/turns/list',
        ),
      );
    }
    final cursor = page.nextCursor;
    return ExecutionHistoryPage(
      thread: _threadView(source, cursor: cursor),
      items: items,
      hasMore: cursor != null && cursor.isNotEmpty,
      nextCursor: cursor == null || cursor.isEmpty ? null : cursor,
    );
  }

  Future<ExecutionHistoryPage> readThread(String threadId) async {
    final before = sourceFor(threadId);
    if (before == null) {
      return ExecutionHistoryPage.unavailable('source-unavailable');
    }
    try {
      final detail = await _session.readThread(threadId);
      final after = sourceFor(threadId);
      if (after == null || after.epoch != before.epoch) {
        return ExecutionHistoryPage.unavailable('generation-changed');
      }
      return mapThreadDetail(detail);
    } on CodexReadOnlyFailure catch (error) {
      return ExecutionHistoryPage.unavailable(_safeCode(error.code));
    } on Object {
      return ExecutionHistoryPage.unavailable('unavailable');
    }
  }

  Future<ExecutionHistoryPage> readTurns(
    String threadId, {
    String? cursor,
    int limit = 50,
  }) async {
    final before = sourceFor(threadId);
    if (before == null) {
      return ExecutionHistoryPage.unavailable('source-unavailable');
    }
    try {
      final page = await _session.listTurns(
        threadId,
        cursor: cursor,
        limit: limit,
      );
      final after = sourceFor(threadId);
      if (after == null || after.epoch != before.epoch) {
        return ExecutionHistoryPage.unavailable('generation-changed');
      }
      return mapTurns(threadId, page);
    } on CodexReadOnlyFailure catch (error) {
      return ExecutionHistoryPage.unavailable(_safeCode(error.code));
    } on Object {
      return ExecutionHistoryPage.unavailable('unavailable');
    }
  }

  ExecutionFollowUpdate mapFact(CodexReadOnlyFact fact) {
    final source = sourceFor(fact.threadId);
    if (source == null ||
        fact.sourceId != _session.sourceId ||
        fact.accountId != _session.accountId ||
        fact.connectionId != _session.connectionId) {
      return ExecutionFollowUpdate.unavailable('source-mismatch');
    }
    final params = fact.payload;
    if (!_paramsMatchThread(params, fact.threadId)) {
      return ExecutionFollowUpdate.unavailable('source-mismatch');
    }
    final turn = _readTurnId(params);
    if (!turn.valid) {
      return ExecutionFollowUpdate.unavailable('turn-source-mismatch');
    }
    final turnId = turn.id;
    return switch (fact.method) {
      'item/started' ||
      'item/completed' => _mapItemFact(source, fact, params, turnId),
      'item/agentMessage/delta' => _mapDeltaFact(source, fact, params, turnId),
      'turn/started' ||
      'turn/completed' => _mapTurnFact(source, fact, params, turnId),
      'turn/plan/updated' ||
      'turn/diff/updated' => _mapTurnUpdateFact(source, fact, params, turnId),
      'thread/status/changed' => _mapThreadStatusFact(source, fact, params),
      'error' => _mapErrorFact(source, fact, params, turnId),
      _ => _mapUnknownFact(source, fact, params, turnId),
    };
  }

  ExecutionFollowUpdate _mapItemFact(
    ExecutionSourceRef source,
    CodexReadOnlyFact fact,
    CodexObject params,
    String? turnId,
  ) {
    final item = ExecutionViewCodec.object(params['item']);
    final itemId = _readItemId(params, item);
    if (item == null || itemId == null) {
      return _missing(source, 'missing-item-id');
    }
    if (turnId == null) {
      return _missing(source, 'missing-turn-id');
    }
    final version =
        ExecutionViewCodec.explicitVersion(params['revision']) ??
        ExecutionViewCodec.explicitVersion(item['revision']);
    return _follow(
      source,
      CodexExecutionViewMapper.mapItem(
        source,
        turnId: turnId,
        itemId: itemId,
        item: item,
        method: fact.method,
        completed: fact.method == 'item/completed',
        version: version,
        order: _takeOrder(),
        digest: <String, Object?>{
          'method': fact.method,
          'threadId': fact.threadId,
          'turnId': turnId,
          'itemId': itemId,
          'item': item,
        },
      ),
    );
  }

  ExecutionFollowUpdate _mapDeltaFact(
    ExecutionSourceRef source,
    CodexReadOnlyFact fact,
    CodexObject params,
    String? turnId,
  ) {
    final itemId = ExecutionViewCodec.string(params['itemId']);
    final delta = params['delta'];
    if (turnId == null || itemId == null || delta is! String) {
      return _missing(
        source,
        turnId == null ? 'missing-turn-id' : 'missing-item-id',
      );
    }
    return _followRaw(
      source,
      turnId: turnId,
      itemId: itemId,
      sender: 'assistant',
      kind: TimelineKind.assistantMessage,
      method: 'item/agentMessage/delta',
      status: TimelineStatus.streaming,
      version: ExecutionViewCodec.explicitVersion(params['revision']),
      includeBody: true,
      digest: <String, Object?>{
        'method': fact.method,
        'threadId': fact.threadId,
        'turnId': turnId,
        'itemId': itemId,
        'delta': delta,
      },
    );
  }

  ExecutionFollowUpdate _mapTurnFact(
    ExecutionSourceRef source,
    CodexReadOnlyFact fact,
    CodexObject params,
    String? turnId,
  ) {
    if (turnId == null) return _missing(source, 'missing-turn-id');
    final turn = ExecutionViewCodec.object(params['turn']);
    final status = CodexExecutionViewMapper.turnStatus(
      turn?['status'],
      completed: false,
      hasError: turn?['error'] != null,
    );
    final version =
        ExecutionViewCodec.explicitVersion(params['revision']) ??
        ExecutionViewCodec.explicitVersion(turn?['revision']);
    return _followRaw(
      source,
      turnId: turnId,
      itemId: 'turn:$turnId',
      kind: TimelineKind.turn,
      method: fact.method,
      status: status,
      version: version,
      summary: CodexExecutionViewMapper.turnSummary(status),
      digest: <String, Object?>{
        'method': fact.method,
        'threadId': fact.threadId,
        'turnId': turnId,
        'turn': turn,
      },
    );
  }

  ExecutionFollowUpdate _mapTurnUpdateFact(
    ExecutionSourceRef source,
    CodexReadOnlyFact fact,
    CodexObject params,
    String? turnId,
  ) {
    if (turnId == null) return _missing(source, 'missing-turn-id');
    final isPlan = fact.method == 'turn/plan/updated';
    return _followRaw(
      source,
      turnId: turnId,
      itemId: '${isPlan ? 'plan' : 'diff'}:$turnId',
      sender: 'assistant',
      kind: isPlan ? TimelineKind.plan : TimelineKind.diff,
      method: fact.method,
      status: TimelineStatus.updated,
      version: ExecutionViewCodec.explicitVersion(params['revision']),
      summary: isPlan ? '计划已更新' : '改动已更新',
      includeBody: true,
      digest: <String, Object?>{
        'method': fact.method,
        'threadId': fact.threadId,
        'params': params,
      },
    );
  }

  ExecutionFollowUpdate _mapThreadStatusFact(
    ExecutionSourceRef source,
    CodexReadOnlyFact fact,
    CodexObject params,
  ) {
    final rawStatus =
        params['status'] ??
        ExecutionViewCodec.object(params['thread'])?['status'];
    return _followRaw(
      source,
      itemId: 'thread:${fact.threadId}',
      kind: TimelineKind.status,
      method: 'thread/status/changed',
      status: CodexExecutionViewMapper.turnStatus(
        rawStatus,
        completed: false,
        hasError: false,
        threadStatus: true,
      ),
      version: ExecutionViewCodec.explicitVersion(params['revision']),
      summary: '会话状态已更新',
      digest: <String, Object?>{
        'method': fact.method,
        'threadId': fact.threadId,
        'params': params,
      },
    );
  }

  ExecutionFollowUpdate _mapErrorFact(
    ExecutionSourceRef source,
    CodexReadOnlyFact fact,
    CodexObject params,
    String? turnId,
  ) => _followRaw(
    source,
    turnId: turnId,
    itemId: turnId == null ? 'thread:${fact.threadId}' : 'turn:$turnId',
    kind: TimelineKind.status,
    method: 'error',
    status: TimelineStatus.failed,
    version: ExecutionViewCodec.explicitVersion(params['revision']),
    summary: '执行端报告异常',
    digest: <String, Object?>{
      'method': fact.method,
      'threadId': fact.threadId,
      'turnId': turnId,
      'params': params,
    },
  );

  ExecutionFollowUpdate _mapUnknownFact(
    ExecutionSourceRef source,
    CodexReadOnlyFact fact,
    CodexObject params,
    String? turnId,
  ) {
    final itemId = _readItemId(
      params,
      ExecutionViewCodec.object(params['item']),
    );
    if (itemId == null) return _missing(source, 'missing-item-id');
    return _followRaw(
      source,
      turnId: turnId,
      itemId: itemId,
      sender: 'unknown',
      kind: TimelineKind.unknown,
      method: 'unknown',
      version: ExecutionViewCodec.explicitVersion(params['revision']),
      summary: '其他活动',
      digest: <String, Object?>{
        'method': fact.method,
        'threadId': fact.threadId,
        'turnId': turnId,
        'params': params,
      },
    );
  }

  ThreadView _threadView(ExecutionSourceRef source, {String? cursor}) {
    final reads = _session.readCapabilities;
    final readable =
        _session.isReady &&
        (reads.contains('thread/read') || reads.contains('thread/turns/list'));
    return ThreadView(
      source: source,
      workRef: null,
      cursor: cursor,
      freshness: ExecutionFreshness.live,
      capabilities: ThreadCapabilities(
        read: readable
            ? CapabilityState.available
            : CapabilityState.unavailable,
        follow: _session.hasFactObserver
            ? CapabilityState.available
            : CapabilityState.unavailable,
      ),
      readOnly: true,
    );
  }

  ExecutionFollowUpdate _follow(ExecutionSourceRef source, TimelineItem item) =>
      ExecutionFollowUpdate(
        thread: _threadView(source),
        items: <TimelineItem>[item],
        sourceActive: true,
      );

  ExecutionFollowUpdate _missing(ExecutionSourceRef source, String issue) =>
      ExecutionFollowUpdate(
        thread: _threadView(source),
        items: const <TimelineItem>[],
        sourceActive: true,
        issue: issue,
      );

  ExecutionFollowUpdate _followRaw(
    ExecutionSourceRef source, {
    required String itemId,
    required TimelineKind kind,
    required String method,
    required Object? digest,
    String? turnId,
    String sender = 'service',
    TimelineStatus status = TimelineStatus.unknown,
    int? version,
    String? summary,
    ToolCategory category = ToolCategory.none,
    bool includeBody = false,
  }) {
    final bodyRef = includeBody
        ? ExecutionViewCodec.bodyRef(source, turnId, itemId, kind)
        : null;
    return _follow(
      source,
      TimelineItem(
        source: source,
        turn: turnId,
        item: itemId,
        sender: sender,
        kind: kind,
        version: version,
        order: _takeOrder(),
        bodyRef: bodyRef,
        contentDigest: ExecutionViewCodec.digest(digest),
        capabilities: TimelineCapabilities(canOpenBody: bodyRef != null),
        status: status,
        origin: TimelineOrigin(
          provider: ExecutionProvider.codex,
          method: _safeMethod(method),
        ),
        safeSummary: summary,
        toolCategory: category,
      ),
    );
  }

  List<TimelineItem> _mapTurn(
    ExecutionSourceRef source,
    CodexObject? turn, {
    required String method,
  }) {
    if (turn == null) return const <TimelineItem>[];
    final turnId = ExecutionViewCodec.string(turn['id']);
    if (turnId == null) return const <TimelineItem>[];
    final status = CodexExecutionViewMapper.turnStatus(
      turn['status'],
      completed: false,
      hasError: turn['error'] != null,
    );
    final items = <TimelineItem>[
      TimelineItem(
        source: source,
        turn: turnId,
        item: 'turn:$turnId',
        sender: 'service',
        kind: TimelineKind.turn,
        version: ExecutionViewCodec.explicitVersion(turn['revision']),
        order: null,
        bodyRef: null,
        contentDigest: ExecutionViewCodec.digest(<String, Object?>{
          'method': method,
          'turn': turn,
        }),
        capabilities: TimelineCapabilities.none,
        status: status,
        origin: TimelineOrigin(
          provider: ExecutionProvider.codex,
          method: method,
        ),
        safeSummary: CodexExecutionViewMapper.turnSummary(status),
      ),
    ];
    final rawItems = turn['items'];
    if (rawItems is! List) return items;
    final terminal =
        status == TimelineStatus.completed ||
        status == TimelineStatus.failed ||
        status == TimelineStatus.interrupted ||
        status == TimelineStatus.cancelled;
    for (final rawItem in rawItems) {
      final item = ExecutionViewCodec.object(rawItem);
      final itemId = _readItemId(const <String, Object?>{}, item);
      if (item == null || itemId == null) continue;
      items.add(
        CodexExecutionViewMapper.mapItem(
          source,
          turnId: turnId,
          itemId: itemId,
          item: item,
          method: method,
          completed: terminal,
          statusOverride: status == TimelineStatus.unknown
              ? TimelineStatus.unknown
              : null,
          version: ExecutionViewCodec.explicitVersion(item['revision']),
          order: null,
          digest: <String, Object?>{
            'method': method,
            'turnId': turnId,
            'itemId': itemId,
            'item': item,
          },
        ),
      );
    }
    return items;
  }

  TimelineItem? _mapThreadSummary(
    ExecutionSourceRef source,
    CodexObject thread,
  ) {
    final threadId = ExecutionViewCodec.string(thread['id']);
    if (threadId == null) return null;
    return TimelineItem(
      source: source,
      turn: null,
      item: 'thread:$threadId',
      sender: 'service',
      kind: TimelineKind.status,
      version: ExecutionViewCodec.explicitVersion(thread['revision']),
      order: null,
      bodyRef: null,
      contentDigest: ExecutionViewCodec.digest(<String, Object?>{
        'method': 'thread/read',
        'thread': thread,
      }),
      capabilities: TimelineCapabilities.none,
      status: CodexExecutionViewMapper.turnStatus(
        thread['status'],
        completed: false,
        hasError: false,
        threadStatus: true,
      ),
      origin: const TimelineOrigin(
        provider: ExecutionProvider.codex,
        method: 'thread/read',
      ),
      safeSummary: '会话状态已更新',
    );
  }

  bool _paramsMatchThread(CodexObject params, String threadId) {
    var matched = false;
    if (params.containsKey('threadId')) {
      final direct = ExecutionViewCodec.string(params['threadId']);
      if (direct == null || direct != threadId) return false;
      matched = true;
    }
    if (params.containsKey('thread')) {
      final thread = ExecutionViewCodec.object(params['thread']);
      final nested = ExecutionViewCodec.string(thread?['id']);
      if (nested == null || nested != threadId) return false;
      matched = true;
    }
    return matched;
  }

  ({bool valid, String? id}) _readTurnId(CodexObject params) {
    String? direct;
    String? nested;
    if (params.containsKey('turnId')) {
      direct = ExecutionViewCodec.string(params['turnId']);
      if (direct == null) return (valid: false, id: null);
    }
    if (params.containsKey('turn')) {
      final turn = ExecutionViewCodec.object(params['turn']);
      nested = ExecutionViewCodec.string(turn?['id']);
      if (nested == null) return (valid: false, id: null);
    }
    if (direct != null && nested != null && direct != nested) {
      return (valid: false, id: null);
    }
    return (valid: true, id: direct ?? nested);
  }

  String? _readItemId(CodexObject params, CodexObject? item) {
    String? nested;
    String? direct;
    if (item != null && item.containsKey('id')) {
      nested = ExecutionViewCodec.string(item['id']);
      if (nested == null) return null;
    }
    if (params.containsKey('itemId')) {
      direct = ExecutionViewCodec.string(params['itemId']);
      if (direct == null) return null;
    }
    if (direct != null && nested != null && direct != nested) return null;
    return direct ?? nested;
  }

  int _takeOrder() => ++_observationOrder;

  static String _safeMethod(String method) => ExecutionViewCodec.safeCode(
    method,
    allowed: const <String>{
      'item/started',
      'item/completed',
      'item/agentMessage/delta',
      'turn/started',
      'turn/completed',
      'turn/plan/updated',
      'turn/diff/updated',
      'thread/status/changed',
      'thread/read',
      'thread/turns/list',
      'error',
      'unknown',
    },
    fallback: 'unknown',
  );

  static String _safeCode(String code) => ExecutionViewCodec.safeCode(
    code,
    allowed: const <String>{
      'invalid-source',
      'unsupported-protocol',
      'capability-required',
      'invalid-limit',
      'invalid-cursor',
      'capability-unavailable',
      'unauthorized-thread',
      'thread-mismatch',
      'turn-mismatch',
      'invalid-page',
      'page-in-flight',
      'page-complete',
      'busy',
      'closed',
      'disconnected',
      'request-timeout',
      'write-failed',
      'not-ready',
      'not-initialized',
      'line-too-long',
      'stream-error',
      'invalid-frame',
      'duplicate-cursor',
      'notification-source-missing',
      'notification-source-mismatch',
      'turn-source-mismatch',
      'invalid-response',
      'unexpected-response',
    },
    fallback: 'unavailable',
  );
}
