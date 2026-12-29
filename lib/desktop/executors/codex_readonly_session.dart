import 'dart:async';
import 'dart:convert';

import '../../core/config/app_version.dart';
import 'codex_protocol.dart';

part 'codex_readonly_protocol.dart';

const _maxIdentityLength = 256;
const _maxThreadIdLength = 256;
const _maxCursorLength = 4096;
const _maxPageItems = 100;
const _maxLineBytes = 8 * 1024 * 1024;
const _maxQueuedBytes = 16 * 1024 * 1024;
const _requestTimeout = Duration(seconds: 15);
const _readMethods = <String>{
  'thread/list',
  'thread/read',
  'thread/turns/list',
};

/// The backend injects one App Server standard stream after it has verified
/// the executable, account and read-only capability. No path or command is
/// accepted here.
final class CodexInjectedTransport {
  const CodexInjectedTransport({
    required this.sourceId,
    required this.accountId,
    required this.connectionId,
    required this.input,
    required this.output,
    required this.closeInput,
    required this.trustedReadOnly,
    required this.trustedProtocolCompatibility,
    required this.readCapabilities,
    required this.authorizedThreadIds,
    this.maxLineBytes = _maxLineBytes,
    this.maxQueuedBytes = _maxQueuedBytes,
    this.requestTimeout = _requestTimeout,
  });

  final String sourceId;
  final String accountId;
  final String connectionId;
  final Future<void> Function(List<int> bytes) input;
  final Stream<List<int>> output;
  final Future<void> Function() closeInput;
  final bool trustedReadOnly;
  final bool trustedProtocolCompatibility;
  final Set<String> readCapabilities;
  final Set<String> authorizedThreadIds;
  final int maxLineBytes;
  final int maxQueuedBytes;
  final Duration requestTimeout;
}

enum CodexReadOnlyConnectionState {
  connecting,
  ready,
  disconnected,
  failed,
  closed,
}

final class CodexThreadPage {
  CodexThreadPage({
    required List<CodexObject> threads,
    required this.nextCursor,
  }) : threads = List<CodexObject>.unmodifiable(threads);

  final List<CodexObject> threads;
  final String? nextCursor;
}

final class CodexThreadDetail {
  const CodexThreadDetail({required this.thread});

  final CodexObject thread;
}

final class CodexTurnPage {
  CodexTurnPage({required List<CodexObject> turns, required this.nextCursor})
    : turns = List<CodexObject>.unmodifiable(turns);

  final List<CodexObject> turns;
  final String? nextCursor;
}

final class CodexReadOnlyFailure implements Exception {
  const CodexReadOnlyFailure(this.code);

  final String code;

  @override
  String toString() => 'CodexReadOnlyFailure($code)';
}

/// 视图适配器需要的最小只读来源。只读会话与可写实时会话都实现它，
/// 于是历史映射不必因为多了写入能力而分裂成两套。
abstract interface class CodexReadSource {
  bool get isReady;
  String get sourceId;
  String get accountId;
  String get connectionId;
  String? get codexVersion;
  Set<String> get readCapabilities;
  bool get hasFactObserver;
  bool isThreadAuthorized(String threadId);
  Future<CodexThreadDetail> readThread(String threadId);
  Future<CodexTurnPage> listTurns(
    String threadId, {
    String? cursor,
    int limit = 50,
  });
}

/// Owns one injected App Server stream. Every request is single-flight and
/// bounded. Only the handshake and three read methods are written to the server.
final class CodexReadOnlySession implements CodexReadSource {
  CodexReadOnlySession._(this._transport, this._observer)
    : _sourceId = _identity(_transport.sourceId) ?? '',
      _accountId = _identity(_transport.accountId) ?? '',
      _connectionId = _identity(_transport.connectionId) ?? '',
      _authorizedThreadIds = Set<String>.unmodifiable(
        _transport.authorizedThreadIds,
      );

  final CodexInjectedTransport _transport;
  final void Function(CodexReadOnlyFact)? _observer;
  final String _sourceId;
  final String _accountId;
  final String _connectionId;
  final Set<String> _authorizedThreadIds;
  final _pending = <int, ({Completer<CodexObject> result, String method})>{};
  final _pageCursor = <String, String?>{};
  final _issuedCursors = <String, Set<String>>{};
  final _pageInFlight = <String>{};
  final _closedPages = <String>{};
  final _turnIds = <String, Set<String>>{};
  CodexFrameReader? _reader;
  StreamSubscription<List<int>>? _subscription;
  CodexReadOnlyConnectionState _state = CodexReadOnlyConnectionState.connecting;
  int _nextId = 1;
  bool _requestInFlight = false;
  bool _initializationPending = false;
  bool _notificationDispatch = false;
  final _notificationQueue = <(String, CodexObject)>[];
  bool _initialized = false;
  bool _initializeReplySeen = false;
  bool _closing = false;
  bool _inputClosed = false;
  bool _transportOwned = false;
  bool _cleanupComplete = false;
  bool _initializeSent = false;
  bool _initializedNotificationSent = false;
  bool _pageInvalid = false;
  Future<void>? _closeFuture;
  Future<void>? _transportCloseFuture;
  Future<void>? _opening;

  CodexReadOnlyConnectionState get state => _state;
  @override
  bool get isReady => _state == CodexReadOnlyConnectionState.ready;
  @override
  String get connectionId => _connectionId;
  @override
  String get sourceId => _sourceId;
  @override
  String get accountId => _accountId;
  @override
  Set<String> get readCapabilities =>
      Set<String>.unmodifiable(_transport.readCapabilities);
  Set<String> get authorizedThreadIds => _authorizedThreadIds;
  @override
  bool isThreadAuthorized(String threadId) =>
      _authorizedThreadIds.contains(threadId);
  @override
  bool get hasFactObserver => _observer != null;
  @override
  String? get codexVersion => _codexVersion;
  String? _codexVersion;

  static Future<CodexReadOnlySession> open(
    CodexInjectedTransport transport, {
    void Function(CodexReadOnlyFact)? onFact,
  }) {
    try {
      _validateTransport(transport);
    } catch (error, stackTrace) {
      return Future<CodexReadOnlySession>.error(error, stackTrace);
    }
    final session = CodexReadOnlySession._(transport, onFact);
    session._opening = session._connect();
    return session._opening!.then((_) => session);
  }

  Future<CodexThreadPage> listThreads({String? cursor, int limit = 50}) async {
    _requireCapability('thread/list');
    _checkCursor(cursor);
    _checkLimit(limit);
    _beforePage('thread/list', cursor);
    try {
      final result = await _request('thread/list', <String, Object?>{
        'limit': limit,
        'sortKey': 'updated_at',
        'sortDirection': 'desc',
        'archived': false,
        'cursor': ?cursor,
      });
      final page = _page(result, limit);
      final threads = <CodexObject>[];
      for (final value in page.items) {
        final thread = CodexProtocol.object(value);
        final id = _threadId(thread);
        if (thread == null ||
            id == null ||
            !_authorizedThreadIds.contains(id)) {
          throw const CodexReadOnlyFailure('unauthorized-thread');
        }
        threads.add(thread);
      }
      _afterPage('thread/list', cursor, page.nextCursor);
      return CodexThreadPage(threads: threads, nextCursor: page.nextCursor);
    } finally {
      _pageInFlight.remove('thread/list');
    }
  }

  @override
  Future<CodexThreadDetail> readThread(String threadId) async {
    _authorizeThread(threadId);
    _requireCapability('thread/read');
    final result = await _request('thread/read', <String, Object?>{
      'threadId': threadId,
      'includeTurns': false,
    });
    final thread = CodexProtocol.object(result['thread']);
    if (_threadId(thread) != threadId) {
      throw const CodexReadOnlyFailure('thread-mismatch');
    }
    return CodexThreadDetail(thread: thread!);
  }

  @override
  Future<CodexTurnPage> listTurns(
    String threadId, {
    String? cursor,
    int limit = 50,
  }) async {
    _authorizeThread(threadId);
    _requireCapability('thread/turns/list');
    _checkCursor(cursor);
    _checkLimit(limit);
    final scope = 'thread/turns/list/$threadId';
    _beforePage(scope, cursor);
    try {
      final result = await _request('thread/turns/list', <String, Object?>{
        'threadId': threadId,
        'limit': limit,
        'sortDirection': 'desc',
        'itemsView': 'summary',
        'cursor': ?cursor,
      });
      final page = _page(result, limit);
      final turns = <CodexObject>[];
      final seen = _turnIds.putIfAbsent(threadId, () => <String>{});
      final pageIds = <String>[];
      for (final value in page.items) {
        final turn = CodexProtocol.object(value);
        final id = _identity(turn?['id']);
        if (turn == null || id == null || seen.contains(id)) {
          throw const CodexReadOnlyFailure('turn-mismatch');
        }
        if (pageIds.contains(id)) {
          throw const CodexReadOnlyFailure('turn-mismatch');
        }
        final status = turn['status'];
        if (status is! String || status.isEmpty) {
          throw const CodexReadOnlyFailure('turn-mismatch');
        }
        turns.add(turn);
        pageIds.add(id);
      }
      _afterPage(scope, cursor, page.nextCursor);
      seen.addAll(pageIds);
      return CodexTurnPage(turns: turns, nextCursor: page.nextCursor);
    } finally {
      _pageInFlight.remove(scope);
    }
  }

  Future<void> close() async {
    final opening = _opening;
    if (opening != null) {
      try {
        await opening;
      } on Object {
        // Opening already closed its failed stream.
      }
    }
    if (_cleanupComplete) return;
    final current = _closeFuture;
    if (current != null) {
      await current;
      return;
    }
    if (_state == CodexReadOnlyConnectionState.closed) return;
    _closeFuture = _finishClose();
    final close = _closeFuture!;
    await close;
    if (identical(_closeFuture, close)) {
      _cleanupComplete = true;
      _closeFuture = null;
    }
  }

  Future<void> _finishClose() async {
    _closing = true;
    _state = CodexReadOnlyConnectionState.closed;
    _failPending('closed');
    try {
      _reader?.finish();
    } on Object {
      // A paused reader is closed by dropping its owned subscription.
    }
    await _closeInput();
  }

  Future<void> _connect() async {
    try {
      final reader = CodexFrameReader(
        onRecord: _onRecord,
        onRejected: (_) => _transportFailure('invalid-frame'),
        mergeDeltas: false,
        maxLineBytes: _transport.maxLineBytes,
        maxQueuedBytes: _transport.maxQueuedBytes,
      );
      _reader = reader;
      _subscription = _transport.output.listen(
        _onBytes,
        onError: (_) => _transportFailure('stream-error'),
        onDone: () => _transportFailure('disconnected'),
        cancelOnError: true,
      );
      _transportOwned = true;
      final initialize = await _request('initialize', <String, Object?>{
        'clientInfo': <String, Object?>{
          'name': 'lingpartner_desktop',
          'title': 'LingPartner',
          'version': AppVersion.versionName,
        },
        'capabilities': <String, Object?>{
          'experimentalApi': false,
          'requestAttestation': false,
        },
      });
      if (initialize.containsKey('capabilities') &&
          CodexProtocol.object(initialize['capabilities']) == null) {
        throw const CodexReadOnlyFailure('unsupported-protocol');
      }
      for (final key in const ['platformFamily', 'platformOs']) {
        if (initialize.containsKey(key) && _identity(initialize[key]) == null) {
          throw const CodexReadOnlyFailure('unsupported-protocol');
        }
      }
      final userAgent = _identity(initialize['userAgent']);
      final version = userAgent == null ? null : _version(userAgent);
      if (version == null) {
        throw const CodexReadOnlyFailure('unsupported-protocol');
      }
      if (_state != CodexReadOnlyConnectionState.connecting) {
        throw const CodexReadOnlyFailure('disconnected');
      }
      _codexVersion = version;
      _initializedNotificationSent = true;
      await _write(<String, Object?>{
        'method': 'initialized',
        'params': <String, Object?>{},
      });
      _initialized = true;
      _state = CodexReadOnlyConnectionState.ready;
      _drainNotifications();
    } on Object {
      await _closeAfterOpenFailure();
      rethrow;
    }
  }

  Future<void> _closeAfterOpenFailure() async {
    if (_cleanupComplete) return;
    final existing = _closeFuture;
    if (existing != null) {
      await existing;
      return;
    }
    _closeFuture = () async {
      _closing = true;
      _state = CodexReadOnlyConnectionState.failed;
      try {
        _reader?.finish();
      } on Object {
        // The injected stream may already be closed.
      }
      await _closeInput();
    }();
    final close = _closeFuture!;
    await close;
    if (identical(_closeFuture, close)) {
      _cleanupComplete = true;
      _closeFuture = null;
    }
  }

  Future<void> _closeInput() async {
    if (!_transportOwned || _inputClosed) return;
    final existing = _transportCloseFuture;
    if (existing != null) {
      await existing;
      return;
    }
    _transportCloseFuture = () async {
      await _subscription?.cancel();
      _subscription = null;
      try {
        await _transport.closeInput().timeout(_transport.requestTimeout);
      } on Object {
        // The stream has already failed closed.
      } finally {
        _inputClosed = true;
      }
    }();
    final close = _transportCloseFuture!;
    await close;
    _transportCloseFuture = null;
  }

  Future<CodexObject> _request(String method, CodexObject params) async {
    if (method != 'initialize' && !_readMethods.contains(method)) {
      throw const CodexReadOnlyFailure('method-not-allowed');
    }
    if (!_initialized && method != 'initialize') {
      throw const CodexReadOnlyFailure('not-initialized');
    }
    if (_state != CodexReadOnlyConnectionState.ready &&
        method != 'initialize') {
      throw const CodexReadOnlyFailure('not-ready');
    }
    if (method == 'initialize' &&
        (_initialized ||
            _initializedNotificationSent ||
            _initializeSent ||
            _state != CodexReadOnlyConnectionState.connecting)) {
      throw const CodexReadOnlyFailure('already-initialized');
    }
    if (method == 'initialize' ? _initializationPending : _requestInFlight) {
      throw const CodexReadOnlyFailure('busy');
    }
    if (_nextId > 9007199254740991) {
      throw const CodexReadOnlyFailure('request-id-exhausted');
    }
    final timeout = _transport.requestTimeout;
    final id = _nextId++;
    final completer = Completer<CodexObject>();
    _pending[id] = (result: completer, method: method);
    if (method == 'initialize') {
      _initializationPending = true;
      _initializeSent = true;
    } else {
      _requestInFlight = true;
    }
    try {
      await _write(<String, Object?>{
        'id': id,
        'method': method,
        'params': params,
      }).timeout(timeout);
      return await completer.future.timeout(
        timeout,
        onTimeout: () {
          _pending.remove(id);
          _transportFailure('request-timeout');
          throw const CodexReadOnlyFailure('request-timeout');
        },
      );
    } on TimeoutException {
      _pending.remove(id);
      _transportFailure('request-timeout');
      throw const CodexReadOnlyFailure('request-timeout');
    } on CodexReadOnlyFailure {
      _pending.remove(id);
      rethrow;
    } on Object {
      _pending.remove(id);
      _transportFailure('write-failed');
      throw const CodexReadOnlyFailure('write-failed');
    } finally {
      if (method == 'initialize') {
        _initializationPending = false;
      } else {
        _requestInFlight = false;
      }
    }
  }

  Future<void> _write(CodexObject value) {
    final bytes = utf8.encode('${jsonEncode(value)}\n');
    if (bytes.length > _transport.maxLineBytes) {
      throw const CodexReadOnlyFailure('line-too-long');
    }
    return _transport.input(bytes);
  }

  void _onBytes(List<int> bytes) {
    if (_closing ||
        _state == CodexReadOnlyConnectionState.closed ||
        _state == CodexReadOnlyConnectionState.failed ||
        _state == CodexReadOnlyConnectionState.disconnected) {
      return;
    }
    final reader = _reader;
    if (reader == null) {
      _transportFailure('reader-unavailable');
      return;
    }
    try {
      reader.add(bytes);
    } on Object {
      _transportFailure('reader-unavailable');
    }
  }

  void _onRecord(CodexFrame frame) {
    if (_closing ||
        _state == CodexReadOnlyConnectionState.closed ||
        _state == CodexReadOnlyConnectionState.failed) {
      return;
    }
    final envelope = CodexRpcEnvelope.read(frame.record);
    switch (envelope.kind) {
      case CodexRpcKind.response:
        final pending = _pending.remove(envelope.id);
        if (pending == null || pending.result.isCompleted) {
          _transportFailure('unexpected-response');
          return;
        }
        if (pending.method == 'initialize') {
          if (_initializeReplySeen) {
            _transportFailure('duplicate-initialize');
            return;
          }
          _initializeReplySeen = true;
        }
        final error = CodexProtocol.object(frame.record['error']);
        if (error != null) {
          pending.result.completeError(const CodexReadOnlyFailure('rpc-error'));
          return;
        }
        final result = CodexProtocol.object(frame.record['result']);
        if (result == null) {
          _transportFailure('invalid-response');
          return;
        }
        pending.result.complete(result);
      case CodexRpcKind.notification:
        _enqueueNotification(envelope.method!, frame.record);
      case CodexRpcKind.serverRequest:
        _transportFailure('server-request-not-supported');
      case CodexRpcKind.unknownResponse:
      case CodexRpcKind.unknown:
        _transportFailure('invalid-rpc');
    }
  }

  void _enqueueNotification(String method, CodexObject record) {
    if (_closing) return;
    if (_state == CodexReadOnlyConnectionState.connecting ||
        _state == CodexReadOnlyConnectionState.failed ||
        _state == CodexReadOnlyConnectionState.disconnected ||
        _state == CodexReadOnlyConnectionState.closed) {
      _transportFailure('notification-before-ready');
      return;
    }
    if (_notificationQueue.length >= 256) {
      _notificationQueue.clear();
      _transportFailure('notification-queue-overflow');
      return;
    }
    _notificationQueue.add((method, record));
    _drainNotifications();
  }

  void _drainNotifications() {
    if (_state != CodexReadOnlyConnectionState.ready) return;
    if (_notificationDispatch) return;
    _notificationDispatch = true;
    try {
      while (_notificationQueue.isNotEmpty &&
          _state == CodexReadOnlyConnectionState.ready) {
        final (nextMethod, nextRecord) = _notificationQueue.removeAt(0);
        _onNotification(nextMethod, nextRecord);
      }
    } catch (_) {
      _transportFailure('notification-observer-failed');
    } finally {
      _notificationDispatch = false;
    }
  }

  void _onNotification(String method, CodexObject record) {
    if (_state != CodexReadOnlyConnectionState.ready) {
      _transportFailure('notification-before-ready');
      return;
    }
    final params = CodexProtocol.object(record['params']);
    if (params == null) {
      _transportFailure('notification-source-missing');
      return;
    }
    final nestedThreadId = _identity(
      CodexProtocol.object(params['thread'])?['id'],
    );
    final directThreadId = _identity(params['threadId']);
    if ((params.containsKey('thread') && nestedThreadId == null) ||
        (params.containsKey('threadId') && directThreadId == null) ||
        (nestedThreadId != null &&
            directThreadId != null &&
            nestedThreadId != directThreadId)) {
      _transportFailure('notification-source-mismatch');
      return;
    }
    final threadId = nestedThreadId ?? directThreadId;
    if (threadId == null) {
      _transportFailure('notification-source-missing');
      return;
    }
    if (!_authorizedThreadIds.contains(threadId)) {
      _transportFailure('unauthorized-thread');
      return;
    }
    final turn = CodexTurnFacts.read(params);
    if (const {'turn/started', 'turn/completed'}.contains(method)) {
      final nestedTurnId = _identity(
        CodexProtocol.object(params['turn'])?['id'],
      );
      final directTurnId = _identity(params['turnId']);
      if ((params.containsKey('turn') && nestedTurnId == null) ||
          (params.containsKey('turnId') && directTurnId == null) ||
          (nestedTurnId != null &&
              directTurnId != null &&
              nestedTurnId != directTurnId) ||
          turn.turnId == null) {
        _transportFailure('turn-source-mismatch');
        return;
      }
    }
    final fact = CodexReadOnlyFact(
      sourceId: _sourceId,
      accountId: _accountId,
      connectionId: _connectionId,
      threadId: threadId,
      turnId: turn.turnId,
      method: method,
      terminal: method == 'turn/completed' && turn.terminal,
      payload: params,
    );
    _observer?.call(fact);
  }

  void _authorizeThread(String threadId) {
    if (!_authorizedThreadIds.contains(threadId)) {
      throw const CodexReadOnlyFailure('unauthorized-thread');
    }
  }

  void _requireCapability(String method) {
    if (!_transport.readCapabilities.contains(method)) {
      throw const CodexReadOnlyFailure('capability-unavailable');
    }
  }

  void _beforePage(String scope, String? cursor) {
    if (_closedPages.contains(scope)) {
      throw const CodexReadOnlyFailure('page-complete');
    }
    if (!_pageInFlight.add(scope)) {
      throw const CodexReadOnlyFailure('page-in-flight');
    }
    if (!_pageCursor.containsKey(scope)) {
      if (cursor != null) {
        _pageInFlight.remove(scope);
        throw const CodexReadOnlyFailure('invalid-cursor');
      }
      _issuedCursors.putIfAbsent(scope, () => <String>{});
      return;
    }
    if (cursor != _pageCursor[scope]) {
      _pageInFlight.remove(scope);
      throw const CodexReadOnlyFailure('invalid-cursor');
    }
    if (cursor != null &&
        !_issuedCursors.putIfAbsent(scope, () => {}).add(cursor)) {
      _pageInFlight.remove(scope);
      throw const CodexReadOnlyFailure('invalid-cursor');
    }
  }

  void _afterPage(String scope, String? cursor, String? next) {
    final issued = _issuedCursors.putIfAbsent(scope, () => <String>{});
    if (next != null) {
      try {
        _checkCursor(next);
      } on CodexReadOnlyFailure {
        _pageInvalid = true;
        _transportFailure('invalid-cursor');
        rethrow;
      }
    }
    if (next != null && (next == cursor || issued.contains(next))) {
      _pageInvalid = true;
      _transportFailure('duplicate-cursor');
      throw const CodexReadOnlyFailure('invalid-cursor');
    }
    _pageCursor[scope] = next;
    if (next == null) _closedPages.add(scope);
  }

  void _transportFailure(String code) {
    if (_closing || _state == CodexReadOnlyConnectionState.closed) return;
    if (_state == CodexReadOnlyConnectionState.failed ||
        _state == CodexReadOnlyConnectionState.disconnected) {
      return;
    }
    _state = _pageInvalid || _state == CodexReadOnlyConnectionState.connecting
        ? CodexReadOnlyConnectionState.failed
        : CodexReadOnlyConnectionState.disconnected;
    _failPending(code);
    try {
      _reader?.pause();
    } on StateError {
      // The reader already failed closed.
    }
    unawaited(_closeInput());
  }

  void _failPending(String code) {
    final pending = _pending.values.map((entry) => entry.result).toList();
    _pending.clear();
    for (final completer in pending) {
      if (!completer.isCompleted) {
        completer.completeError(CodexReadOnlyFailure(code));
      }
    }
  }
}

final class CodexReadOnlyFact {
  const CodexReadOnlyFact({
    required this.sourceId,
    required this.accountId,
    required this.connectionId,
    required this.threadId,
    required this.turnId,
    required this.method,
    required this.terminal,
    required this.payload,
  });

  final String sourceId;
  final String accountId;
  final String connectionId;
  final String threadId;
  final String? turnId;
  final String method;
  final bool terminal;
  final CodexObject payload;
}
