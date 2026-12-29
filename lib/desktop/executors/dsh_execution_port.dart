import 'dart:async';
import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';

import 'dsh_execution_dispatch.dart';
import 'dsh_execution_models.dart';
import 'dsh_execution_request.dart';

part 'dsh_execution_first_prompt.dart';
part 'dsh_execution_port_internals.dart';
part 'dsh_execution_port_requests.dart';
part 'dsh_execution_port_subscription.dart';
part 'dsh_execution_sessions.dart';

/// The only desktop-side DSH Web execution boundary.
///
/// Background code first binds a verified client generation to an
/// [DshExecutionSource]. This port never accepts a second client or a caller
/// asserted verification flag, and every result is checked against the same
/// live generation before it is returned.
final class DshExecutionPort {
  DshExecutionPort({
    required this.source,
    this.pageSize = 20,
    this.maximumPageSize = 100,
    this.allowMutation = true,
  }) : _client = source.client {
    if (pageSize <= 0) {
      throw ArgumentError.value(pageSize, 'pageSize', 'must be positive');
    }
    if (maximumPageSize < pageSize || maximumPageSize > 500) {
      throw ArgumentError.value(
        maximumPageSize,
        'maximumPageSize',
        'must be between pageSize and 500',
      );
    }
  }

  final DshClient _client;
  final DshExecutionSource source;
  final int pageSize;
  final int maximumPageSize;
  final bool allowMutation;
  // 由 DshExecutionSessions 签发的单会话端口每次写入前还要核实目录归属。
  DshWorkspaceChoice? _workspace;

  DshConnectionState get connectionState => _client.mux.state;

  bool get isLive => source.isCurrent;
  bool get canRead => isLive;
  bool get canFollow => source.canFollow;
  bool get canContinue => allowMutation && source.canContinue;
  bool get canSteerCurrentTurn => false;
  bool get canAnswer => false;
  bool get canCancelWholeSession =>
      allowMutation && source.canCancelWholeSession;
  bool get canStopCurrentTurn => false;
  bool get canNameCancelledTurn => false;

  bool get ownsService =>
      source.kind == DshExecutionSourceKind.separatelyLaunchedWebService;

  bool knowsSession(String sessionId) =>
      source.connectedSessionIds.contains(sessionId);

  bool canReadSession(String sessionId) => canRead && knowsSession(sessionId);

  bool canContinueSession(String sessionId) =>
      canContinue && knowsSession(sessionId);

  bool canAnswerSession(String sessionId) => false;

  bool canCancelSession(String sessionId) =>
      canCancelWholeSession && knowsSession(sessionId);

  bool canStopSessionTurn(String sessionId) => false;

  void _requireWritable(String operation) {
    _requireReadable();
    if (!allowMutation || !source.canContinue) {
      throw DshExecutionException(
        'read-only',
        'The desktop read surface cannot $operation.',
      );
    }
  }

  /// Rechecks that this bound generation still lists [sessionId] with a writer.
  Future<bool> verifySession(String sessionId) async {
    _requireReadable();
    _requireSessionId(sessionId);
    if (!knowsSession(sessionId)) return false;
    final sessions = await _visibleSessions(requireWriter: true);
    _requireReadable();
    return sessions.any((session) => session.sessionId == sessionId);
  }

  /// Lists only authorized, live, top-level sessions before applying a page.
  Future<DshSessionPage> listSessions({String? cursor}) async {
    _requireReadable();
    final offset = _readCursor(cursor);
    if (source.connectedSessionIds.isEmpty) {
      return DshSessionPage(
        sessions: const [],
        nextCursor: null,
        source: source,
      );
    }
    final all = await _visibleSessions(requireWriter: true);
    _requireReadable();
    if (offset >= all.length) {
      return DshSessionPage(
        sessions: const [],
        nextCursor: null,
        source: source,
      );
    }
    final end = offset + pageSize < all.length ? offset + pageSize : all.length;
    return DshSessionPage(
      sessions: List<DshSessionView>.unmodifiable(
        all
            .sublist(offset, end)
            .map(
              (session) => DshSessionView(
                session,
                canReadOverride: true,
                canContinueOverride: canContinueSession(session.sessionId),
              ),
            ),
      ),
      nextCursor: end < all.length ? '$end' : null,
      source: source,
    );
  }

  /// Reads one bounded page of durable history within the bound source.
  Future<DshHistoryPage> readHistory(
    String sessionId, {
    required int throughSeq,
    int? beforeSeq,
    int? limit,
  }) async {
    _requireReadable();
    _requireSession(sessionId);
    if (throughSeq < -1 ||
        (beforeSeq != null && (beforeSeq < 0 || beforeSeq > throughSeq))) {
      throw const DshExecutionException(
        'invalid-cursor',
        'The history cursor is invalid.',
      );
    }
    final requested = limit ?? pageSize;
    if (requested <= 0 || requested > maximumPageSize) {
      throw const DshExecutionException(
        'invalid-page-size',
        'The history page size is outside the allowed range.',
      );
    }
    if (!await verifySession(sessionId)) {
      throw _outOfScope();
    }
    final HistoryPage page;
    try {
      page = await _client.history(
        sessionId,
        throughSeq: throughSeq,
        beforeSeq: beforeSeq,
        maxMessages: requested,
      );
    } on Object catch (error) {
      throw _mapError(error);
    }
    _requireReadable();
    return DshHistoryPage(
      events: page.events
          .where((event) => event.seq <= throughSeq)
          .toList(growable: false),
      hasMore: page.hasMore,
      newestSeq: throughSeq,
      source: source,
    );
  }

  /// Closes only a separately launched service.
  Future<void> close() async {
    if (!ownsService) {
      throw const DshExecutionException(
        'shared-service-retained',
        'This port does not own the shared DSH Web service.',
      );
    }
    await _client.close();
  }

  /// Revokes this source immediately and terminates its live subscriptions.
  void revoke() => source.revoke();

  /// Executes a bounded foreground request.
  Future<Object?> execute(DshForegroundRequest request) =>
      executeDshRequest(this, request);

  Map<String, Object?> capabilityReport() => {
    'source': source.toWire(),
    'connected': isLive,
    'canRead': canRead,
    'canFollow': canFollow,
    'canContinue': canContinue,
    'canSteerCurrentTurn': canSteerCurrentTurn,
    'canAnswer': canAnswer,
    'canCancelWholeSession': canCancelWholeSession,
    'canStopCurrentTurn': canStopCurrentTurn,
    'canNameCancelledTurn': canNameCancelledTurn,
    'supportsOrchestratorReportTool': false,
    'scope': 'same-verified-web-service-only',
  };
}
