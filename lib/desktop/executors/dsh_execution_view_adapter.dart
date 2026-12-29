import 'dart:async';

import 'package:dsh_client/dsh_client.dart' show MuxGeneration;

import 'dsh_execution_models.dart';
import 'dsh_execution_port.dart';
import 'dsh_execution_view_mapper.dart';
import 'execution_view_codec.dart';
import 'execution_view_contract.dart';

final class DshExecutionViewAdapter {
  DshExecutionViewAdapter._(
    this._port,
    this.sessionId,
    this._boundSource,
    this._generationNumber,
    this._clientId,
  );

  factory DshExecutionViewAdapter.bind(
    DshExecutionPort port,
    String sessionId,
  ) {
    final generation = port.source.client.mux.generation;
    final source =
        port.isLive && port.knowsSession(sessionId) && generation != null
        ? ExecutionSourceRef.tryCreate(
            provider: ExecutionProvider.dsh,
            service: port.source.serviceId,
            identity: generation.clientId,
            thread: sessionId,
            epoch: '${generation.number}:${generation.clientId}',
            connectionCurrent: true,
          )
        : null;
    return DshExecutionViewAdapter._(
      port,
      sessionId,
      source,
      generation?.number,
      generation?.clientId,
    );
  }

  final DshExecutionPort _port;
  final String sessionId;
  final ExecutionSourceRef? _boundSource;
  final int? _generationNumber;
  final String? _clientId;
  final Map<String, ActionKind> _requestKinds = <String, ActionKind>{};
  int _observationOrder = 0;

  bool get isBound => _currentBinding() != null;
  ExecutionSourceRef? get source => _currentBinding()?.source;

  ({ExecutionSourceRef source, MuxGeneration generation})? _currentBinding() {
    final bound = _boundSource;
    final number = _generationNumber;
    final clientId = _clientId;
    if (bound == null ||
        number == null ||
        clientId == null ||
        !_port.isLive ||
        !_port.knowsSession(sessionId)) {
      return null;
    }
    final generation = _port.source.client.mux.generation;
    if (generation == null ||
        generation.number != number ||
        generation.clientId != clientId) {
      return null;
    }
    return (source: bound, generation: generation);
  }

  ThreadView? threadView({int? cursor, DshSessionView? summary}) {
    final binding = _currentBinding();
    if (binding == null) return null;
    if (summary != null && summary.sessionId != sessionId) return null;
    return _thread(
      binding.source,
      cursor: cursor?.toString(),
      freshness: ExecutionFreshness.live,
    );
  }

  ExecutionHistoryPage mapHistory(DshHistoryPage page) {
    final binding = _currentBinding();
    if (binding == null) {
      return ExecutionHistoryPage.unavailable('source-unavailable');
    }
    if (!identical(page.source, _port.source)) {
      return ExecutionHistoryPage.unavailable('source-mismatch');
    }
    final items = <TimelineItem>[];
    for (final event in page.events) {
      if (event.seq > _observationOrder) {
        _observationOrder = event.seq;
      }
      final item = DshDurableEventMapper.map(binding.source, event);
      if (item != null) items.add(item);
    }
    final hasCursor = page.oldestSeq != null;
    return ExecutionHistoryPage(
      thread: _thread(
        binding.source,
        cursor: page.newestSeq >= 0 ? '${page.newestSeq}' : null,
        freshness: ExecutionFreshness.live,
      ),
      items: items,
      hasMore: page.hasMore && hasCursor,
      nextCursor: page.hasMore && hasCursor ? '${page.oldestSeq}' : null,
      issue: page.hasMore && !hasCursor ? 'cursor-missing' : null,
    );
  }

  ExecutionFollowUpdate mapFollowEvent(DshExecutionEvent event) {
    final binding = _currentBinding();
    if (event is DshExecutionDisconnected) {
      final reason = _safeReason(event.reason);
      final revoked =
          reason == 'authorization-revoked' || reason == 'unauthorized';
      final stale = _boundSource?.withCurrent(false);
      return ExecutionFollowUpdate(
        thread: revoked || stale == null
            ? null
            : _thread(
                stale,
                freshness: ExecutionFreshness.stale,
                unavailableReason: reason,
              ),
        items: const <TimelineItem>[],
        sourceActive: false,
        issue: reason,
      );
    }
    if (binding == null) {
      return ExecutionFollowUpdate.unavailable('source-unavailable');
    }
    switch (event) {
      case DshExecutionSnapshot():
        if (event.sessionId != sessionId ||
            !identical(event.source, _port.source)) {
          return ExecutionFollowUpdate.unavailable('source-mismatch');
        }
        return _mapSnapshot(binding.source, event);
      case DshExecutionMessage():
        if (event.sessionId != sessionId ||
            !identical(event.source, _port.source)) {
          return ExecutionFollowUpdate.unavailable('source-mismatch');
        }
        final record = event.event;
        if (record.seq > _observationOrder) _observationOrder = record.seq;
        final item = DshDurableEventMapper.map(binding.source, record);
        return ExecutionFollowUpdate(
          thread: _thread(
            binding.source,
            cursor: record.seq.toString(),
            freshness: ExecutionFreshness.live,
          ),
          items: <TimelineItem>[?item],
          sourceActive: true,
        );
      case DshExecutionTurnStarted():
        return _followTurn(
          binding.source,
          event.turn,
          event.seq,
          TimelineStatus.active,
          '本轮开始',
        );
      case DshExecutionTurnEnded():
        final reason = event.reason;
        final status = switch (reason) {
          'completed' || 'forked' => TimelineStatus.completed,
          'aborted' => TimelineStatus.cancelled,
          'interrupted' => TimelineStatus.interrupted,
          'blocked' || 'error' || 'max-tokens' => TimelineStatus.failed,
          _ => TimelineStatus.unknown,
        };
        return _followTurn(
          binding.source,
          event.turn,
          event.seq,
          status,
          status == TimelineStatus.completed
              ? '本轮已结束'
              : status == TimelineStatus.cancelled
              ? '本轮已停止'
              : '本轮未完成',
        );
      case DshExecutionStatus():
        return ExecutionFollowUpdate(
          thread: _thread(binding.source, freshness: ExecutionFreshness.live),
          items: const <TimelineItem>[],
          sourceActive: true,
        );
      case DshExecutionApproval():
        return _mapHostApproval(binding.source, event);
      case DshExecutionQuestion():
        return _mapHostQuestion(binding.source, event);
      case DshExecutionRequestClosed():
        return _mapRequestClosed(binding.source, event);
      case DshExecutionFailure():
        return ExecutionFollowUpdate(
          thread: _thread(binding.source, freshness: ExecutionFreshness.live),
          items: const <TimelineItem>[],
          sourceActive: true,
          issue: _safeDshCode(event.code, fallback: 'execution-failed'),
        );
      case DshExecutionDisconnected():
        return ExecutionFollowUpdate.unavailable('source-unavailable');
    }
  }

  Future<ExecutionHistoryPage> readHistory({
    required int throughSeq,
    int? beforeSeq,
    int? limit,
  }) async {
    final before = _currentBinding();
    if (before == null) {
      return ExecutionHistoryPage.unavailable('source-unavailable');
    }
    try {
      final page = await _port.readHistory(
        sessionId,
        throughSeq: throughSeq,
        beforeSeq: beforeSeq,
        limit: limit,
      );
      final after = _currentBinding();
      if (after == null || after.source.epoch != before.source.epoch) {
        return ExecutionHistoryPage.unavailable('generation-changed');
      }
      return mapHistory(page);
    } on DshExecutionException catch (error) {
      return ExecutionHistoryPage.unavailable(_safeDshCode(error.code));
    } on Object {
      return ExecutionHistoryPage.unavailable('unavailable');
    }
  }

  Stream<ExecutionFollowUpdate> followReadOnly() async* {
    final binding = _currentBinding();
    if (binding == null) {
      yield ExecutionFollowUpdate.unavailable('source-unavailable');
      return;
    }
    try {
      await for (final event in _port.follow(
        sessionId,
        capability: DshExecutionCapability.readOnly,
      )) {
        final update = mapFollowEvent(event);
        yield update;
        if (!update.sourceActive && update.thread == null) return;
      }
    } on DshExecutionException catch (error) {
      yield ExecutionFollowUpdate.unavailable(_safeDshCode(error.code));
    } on Object {
      yield ExecutionFollowUpdate.unavailable('unavailable');
    }
  }

  ThreadView _thread(
    ExecutionSourceRef source, {
    String? cursor,
    required ExecutionFreshness freshness,
    List<ActionOption> requests = const <ActionOption>[],
    String? unavailableReason,
  }) {
    final live =
        freshness == ExecutionFreshness.live &&
        source.connectionCurrent &&
        _currentBinding() != null;
    final staleReadable =
        freshness == ExecutionFreshness.stale &&
        !source.connectionCurrent &&
        _boundSource != null &&
        !_port.source.isRevoked;
    final capabilities = live
        ? ThreadCapabilities(
            read: _capability(_port.canReadSession(sessionId)),
            follow: _capability(_port.canFollow),
            answerApproval: _capability(_port.canAnswerSession(sessionId)),
            answerQuestion: _capability(_port.canAnswerSession(sessionId)),
            sendPrompt: _capability(_port.canContinueSession(sessionId)),
            queuePrompt: _capability(_port.canContinueSession(sessionId)),
            editQueue: _capability(_port.canContinueSession(sessionId)),
            steerCurrentTurn: _capability(_port.canSteerCurrentTurn),
            cancelWholeSession: _capability(_port.canCancelSession(sessionId)),
            stopCurrentTurn: _capability(_port.canStopSessionTurn(sessionId)),
          )
        : ThreadCapabilities(
            read: _capability(staleReadable),
            follow: CapabilityState.unavailable,
            answerApproval: CapabilityState.unavailable,
            answerQuestion: CapabilityState.unavailable,
            sendPrompt: CapabilityState.unavailable,
            queuePrompt: CapabilityState.unavailable,
            editQueue: CapabilityState.unavailable,
            steerCurrentTurn: CapabilityState.unavailable,
            cancelWholeSession: CapabilityState.unavailable,
            stopCurrentTurn: CapabilityState.unavailable,
          );
    return ThreadView(
      source: source,
      workRef: null,
      cursor: cursor,
      freshness: freshness,
      capabilities: capabilities,
      readOnly: true,
      currentRequests: live ? requests : const <ActionOption>[],
      unavailableReason: unavailableReason,
    );
  }

  ExecutionFollowUpdate _followTurn(
    ExecutionSourceRef source,
    int turn,
    int seq,
    TimelineStatus status,
    String summary,
  ) {
    if (seq < 0 || turn <= 0) {
      return ExecutionFollowUpdate(
        thread: _thread(source, freshness: ExecutionFreshness.live),
        items: const <TimelineItem>[],
        sourceActive: true,
        issue: 'missing-turn',
      );
    }
    if (seq > _observationOrder) {
      _observationOrder = seq;
    }
    final itemId = 'turn:$turn';
    return ExecutionFollowUpdate(
      thread: _thread(
        source,
        cursor: '$seq',
        freshness: ExecutionFreshness.live,
      ),
      items: <TimelineItem>[
        TimelineItem(
          source: source,
          turn: '$turn',
          item: itemId,
          sender: 'service',
          kind: TimelineKind.turn,
          version: seq,
          order: seq,
          bodyRef: null,
          contentDigest: ExecutionViewCodec.digest(<String, Object?>{
            'turn': turn,
            'seq': seq,
            'status': status.name,
            'summary': summary,
          }),
          capabilities: TimelineCapabilities.none,
          status: status,
          origin: TimelineOrigin(
            provider: ExecutionProvider.dsh,
            method: status == TimelineStatus.active ? 'turn/start' : 'turn/end',
          ),
          safeSummary: summary,
        ),
      ],
      sourceActive: true,
    );
  }

  ExecutionFollowUpdate _mapSnapshot(
    ExecutionSourceRef source,
    DshExecutionSnapshot snapshot,
  ) {
    if (snapshot.cursor > _observationOrder) {
      _observationOrder = snapshot.cursor;
    }
    final items = <TimelineItem>[];
    for (final event in snapshot.events) {
      final item = DshDurableEventMapper.map(source, event);
      if (item != null) items.add(item);
    }
    final requests = <ActionOption>[];
    final revision = snapshot.cursor >= 0 ? snapshot.cursor : null;
    for (final request in snapshot.pendingApprovals) {
      if (request.sessionId != sessionId || request.eventId.trim().isEmpty) {
        continue;
      }
      final item = _hostRequestItem(
        source,
        eventId: request.eventId,
        kind: TimelineKind.approval,
        actionKind: ActionKind.answerApproval,
        status: TimelineStatus.awaitingApproval,
        canAnswer: _port.canAnswerSession(sessionId),
        summary: '等待确认操作',
        digest: <String, Object?>{
          'eventId': request.eventId,
          'sessionId': request.sessionId,
          'toolName': request.toolName,
          'callId': request.callId,
          'reason': request.reason,
          'displayReason': request.displayReason,
          'raw': request.raw,
        },
        expectedRevision: revision,
      );
      items.add(item);
      requests.addAll(item.actions);
    }
    for (final request in snapshot.pendingQuestions) {
      if (request.sessionId != sessionId || request.eventId.trim().isEmpty) {
        continue;
      }
      final item = _hostRequestItem(
        source,
        eventId: request.eventId,
        kind: TimelineKind.question,
        actionKind: ActionKind.answerQuestion,
        status: TimelineStatus.awaitingInput,
        canAnswer: _port.canAnswerSession(sessionId),
        summary: '等待补充信息',
        digest: <String, Object?>{
          'eventId': request.eventId,
          'sessionId': request.sessionId,
          'questionIds': <String>[
            for (final question in request.questions) question.id,
          ],
          'raw': request.raw,
        },
        expectedRevision: revision,
      );
      items.add(item);
      requests.addAll(item.actions);
    }
    return ExecutionFollowUpdate(
      thread: _thread(
        source,
        cursor: revision == null ? null : '$revision',
        freshness: ExecutionFreshness.live,
        requests: requests,
      ),
      items: items,
      sourceActive: true,
    );
  }

  ExecutionFollowUpdate _mapHostApproval(
    ExecutionSourceRef source,
    DshExecutionApproval event,
  ) {
    final request = event.request;
    if (request.sessionId != sessionId || request.eventId.trim().isEmpty) {
      return ExecutionFollowUpdate.unavailable('source-mismatch');
    }
    final item = _hostRequestItem(
      source,
      eventId: request.eventId,
      kind: TimelineKind.approval,
      actionKind: ActionKind.answerApproval,
      status: TimelineStatus.awaitingApproval,
      canAnswer: event.canAnswer && _port.canAnswerSession(sessionId),
      summary: '等待确认操作',
      digest: <String, Object?>{
        'eventId': request.eventId,
        'sessionId': request.sessionId,
        'toolName': request.toolName,
        'callId': request.callId,
        'reason': request.reason,
        'displayReason': request.displayReason,
        'raw': request.raw,
      },
    );
    return ExecutionFollowUpdate(
      thread: _thread(
        source,
        freshness: ExecutionFreshness.live,
        requests: item.actions,
      ),
      items: <TimelineItem>[item],
      sourceActive: true,
    );
  }

  ExecutionFollowUpdate _mapHostQuestion(
    ExecutionSourceRef source,
    DshExecutionQuestion event,
  ) {
    final request = event.request;
    if (request.sessionId != sessionId || request.eventId.trim().isEmpty) {
      return ExecutionFollowUpdate.unavailable('source-mismatch');
    }
    final item = _hostRequestItem(
      source,
      eventId: request.eventId,
      kind: TimelineKind.question,
      actionKind: ActionKind.answerQuestion,
      status: TimelineStatus.awaitingInput,
      canAnswer: event.canAnswer && _port.canAnswerSession(sessionId),
      summary: '等待补充信息',
      digest: <String, Object?>{
        'eventId': request.eventId,
        'sessionId': request.sessionId,
        'questionIds': <String>[
          for (final question in request.questions) question.id,
        ],
        'raw': request.raw,
      },
    );
    return ExecutionFollowUpdate(
      thread: _thread(
        source,
        freshness: ExecutionFreshness.live,
        requests: item.actions,
      ),
      items: <TimelineItem>[item],
      sourceActive: true,
    );
  }

  ExecutionFollowUpdate _mapRequestClosed(
    ExecutionSourceRef source,
    DshExecutionRequestClosed event,
  ) {
    if (event.eventId.trim().isEmpty) {
      return ExecutionFollowUpdate.unavailable('missing-request-id');
    }
    final actionKind = _requestKinds.remove(event.eventId);
    final kind = actionKind == ActionKind.answerQuestion
        ? TimelineKind.question
        : actionKind == ActionKind.answerApproval
        ? TimelineKind.approval
        : TimelineKind.status;
    final actions = actionKind == null
        ? const <ActionOption>[]
        : <ActionOption>[
            ActionOption(
              target: source,
              kind: actionKind,
              requiredCapability: actionKind == ActionKind.answerQuestion
                  ? ExecutionCapability.answerQuestion
                  : ExecutionCapability.answerApproval,
              state: ActionState.closedUnknown,
              requestRef: event.eventId,
              reason: '无法确定答复者或结果',
              canExecute: false,
            ),
          ];
    final item = TimelineItem(
      source: source,
      turn: null,
      item: 'req:${event.eventId}',
      sender: 'service',
      kind: kind,
      version: null,
      order: _takeOrder(),
      bodyRef: null,
      contentDigest: ExecutionViewCodec.digest(<String, Object?>{
        'eventId': event.eventId,
        'closed': true,
      }),
      capabilities: TimelineCapabilities.none,
      status: TimelineStatus.interrupted,
      origin: const TimelineOrigin(
        provider: ExecutionProvider.dsh,
        method: 'request-closed',
      ),
      safeSummary: '请求已处理或撤回',
      actions: actions,
    );
    return _followItem(source, item);
  }

  TimelineItem _hostRequestItem(
    ExecutionSourceRef source, {
    required String eventId,
    required TimelineKind kind,
    required ActionKind actionKind,
    required TimelineStatus status,
    required bool canAnswer,
    required String summary,
    required Object? digest,
    int? expectedRevision,
  }) {
    final order = _takeOrder(floor: expectedRevision);
    _requestKinds[eventId] = actionKind;
    final itemId = 'req:$eventId';
    final bodyRef = ExecutionViewCodec.bodyRef(source, null, itemId, kind);
    final capability = actionKind == ActionKind.answerQuestion
        ? ExecutionCapability.answerQuestion
        : ExecutionCapability.answerApproval;
    return TimelineItem(
      source: source,
      turn: null,
      item: itemId,
      sender: 'service',
      kind: kind,
      version: null,
      order: order,
      bodyRef: bodyRef,
      contentDigest: ExecutionViewCodec.digest(digest),
      capabilities: const TimelineCapabilities(canOpenBody: true),
      status: status,
      origin: TimelineOrigin(
        provider: ExecutionProvider.dsh,
        method: kind == TimelineKind.question ? 'question' : 'approval',
      ),
      safeSummary: summary,
      actions: <ActionOption>[
        ActionOption(
          target: source,
          kind: actionKind,
          requiredCapability: capability,
          state: canAnswer ? ActionState.available : ActionState.observed,
          expectedRevision: expectedRevision,
          requestRef: eventId,
          reason: summary,
          canExecute: false,
        ),
      ],
    );
  }

  ExecutionFollowUpdate _followItem(
    ExecutionSourceRef source,
    TimelineItem item,
  ) => ExecutionFollowUpdate(
    thread: _thread(source, freshness: ExecutionFreshness.live),
    items: <TimelineItem>[item],
    sourceActive: true,
  );

  int _takeOrder({int? floor}) {
    if (floor != null && floor >= _observationOrder) {
      _observationOrder = floor;
    }
    return ++_observationOrder;
  }

  static CapabilityState _capability(bool allowed) =>
      allowed ? CapabilityState.available : CapabilityState.unavailable;

  static String _safeReason(String value) => ExecutionViewCodec.safeCode(
    value,
    allowed: const <String>{
      'unauthorized',
      'closed',
      'reconnecting',
      'disconnected',
      'snapshot-required',
      'authorization-revoked',
    },
    fallback: 'disconnected',
  );

  static String _safeDshCode(String code, {String fallback = 'unavailable'}) =>
      ExecutionViewCodec.safeCode(
        code,
        allowed: const <String>{
          'invalid-session',
          'session-out-of-scope',
          'authorization-expired',
          'authorization-revoked',
          'service-unavailable',
          'invalid-cursor',
          'invalid-page-size',
          'capability-denied',
          'not-ready',
          'closed',
          'transport',
          'unexpected',
          'session-error',
          'pending-request-stale',
          'pending-request-conflict',
          'request-not-pending',
          'turn-cancel-unsupported',
          'answer-confirmation-unsupported',
          'invalid-request',
          'missing-request-id',
        },
        fallback: fallback,
      );
}
