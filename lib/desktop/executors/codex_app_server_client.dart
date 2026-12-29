/// Codex App Server 的标准流 JSON-RPC 客户端。
///
/// 双向关联请求与回执，转发服务端主动请求，按 8 MiB 单行与 16 MiB 队列
/// 预算解析 NDJSON。断流后所有未完成请求按「结果未知」失败。
library;

import 'dart:async';

import '../../core/config/app_version.dart';
import 'codex_app_server_process.dart';
import 'codex_protocol.dart';

enum CodexAppServerClientState { connecting, ready, disconnected, closed }

/// 服务端主动发来的请求（审批、提问、elicitation 等）。
final class CodexServerRequest {
  const CodexServerRequest({
    required this.id,
    required this.method,
    required this.params,
  });

  final Object id;
  final String method;
  final CodexObject params;
}

/// 协议层可查的异常记录。异常不当作完整事件，也不自动重派。
final class CodexAppServerAnomaly {
  const CodexAppServerAnomaly(this.code, this.detail);

  final String code;
  final String detail;
}

final class CodexAppServerClient {
  CodexAppServerClient._(
    this._process, {
    required this.requestTimeout,
    required this.maxLineBytes,
  });

  static const int defaultMaxLineBytes = 8 * 1024 * 1024;
  static const int defaultMaxQueuedBytes = 16 * 1024 * 1024;

  final CodexAppServerProcess _process;
  final Duration requestTimeout;
  final int maxLineBytes;
  final _pending = <int, Completer<CodexObject>>{};
  final _openServerRequests = <Object, CodexServerRequest>{};
  final _anomalies = <CodexAppServerAnomaly>[];
  final _notifications = StreamController<CodexObject>.broadcast(sync: true);
  final _serverRequests = StreamController<CodexServerRequest>.broadcast(
    sync: true,
  );
  CodexFrameReader? _reader;
  StreamSubscription<List<int>>? _subscription;
  CodexAppServerClientState _state = CodexAppServerClientState.connecting;
  Future<void> _writing = Future.value();
  int _nextId = 1;
  String? _version;
  bool _closed = false;

  CodexAppServerClientState get state => _state;
  bool get isReady => _state == CodexAppServerClientState.ready;
  String? get version => _version;
  Stream<CodexObject> get notifications => _notifications.stream;
  Stream<CodexServerRequest> get serverRequests => _serverRequests.stream;
  List<CodexAppServerAnomaly> get anomalies =>
      List<CodexAppServerAnomaly>.unmodifiable(_anomalies);
  bool hasOpenServerRequest(Object id) => _openServerRequests.containsKey(id);

  List<CodexServerRequest> get openServerRequests =>
      List.unmodifiable(_openServerRequests.values);

  void forgetRequests(String threadId, {String? turnId}) {
    _openServerRequests.removeWhere(
      (_, request) =>
          request.params['threadId'] == threadId &&
          (turnId == null || request.params['turnId'] == turnId),
    );
  }

  static Future<CodexAppServerClient> connect(
    CodexAppServerProcess process, {
    Duration requestTimeout = const Duration(seconds: 30),
    int maxLineBytes = defaultMaxLineBytes,
    int maxQueuedBytes = defaultMaxQueuedBytes,
  }) async {
    final client = CodexAppServerClient._(
      process,
      requestTimeout: requestTimeout,
      maxLineBytes: maxLineBytes,
    );
    await client._handshake(maxQueuedBytes: maxQueuedBytes);
    return client;
  }

  Future<void> _handshake({required int maxQueuedBytes}) async {
    final reader = CodexFrameReader(
      onRecord: _onRecord,
      onRejected: _onRejected,
      mergeDeltas: true,
      maxLineBytes: maxLineBytes,
      maxQueuedBytes: maxQueuedBytes,
    );
    _reader = reader;
    _subscription = _process.output.listen(
      _onBytes,
      onError: (Object _) => _markDisconnected('stream-error'),
      onDone: () => _markDisconnected('disconnected'),
      cancelOnError: true,
    );
    try {
      final result = await call('initialize', <String, Object?>{
        'clientInfo': <String, Object?>{
          'name': 'lingpartner_desktop',
          'title': 'LingPartner',
          'version': AppVersion.versionName,
        },
        'capabilities': <String, Object?>{
          'experimentalApi': true,
          'requestAttestation': false,
        },
      });
      final version = _readVersion(result['userAgent']);
      if (version == null) {
        throw const CodexAppServerFailure('unsupported-protocol');
      }
      _version = version;
      await _write(<String, Object?>{
        'method': 'initialized',
        'params': <String, Object?>{},
      });
      if (_state != CodexAppServerClientState.connecting) {
        throw const CodexAppServerFailure('disconnected');
      }
      _state = CodexAppServerClientState.ready;
    } on Object {
      await close();
      rethrow;
    }
  }

  Future<CodexObject> call(String method, CodexObject params) async {
    _requireReady(method);
    final id = _nextId++;
    final completer = Completer<CodexObject>();
    // 对端可能在 stdin.flush 返回前就报告错误或断流。
    completer.future.ignore();
    _pending[id] = completer;
    try {
      await _write(<String, Object?>{
        'id': id,
        'method': method,
        'params': params,
      }).timeout(requestTimeout);
      return await completer.future.timeout(
        requestTimeout,
        onTimeout: () {
          _pending.remove(id);
          throw CodexAppServerFailure(
            'request-timeout',
            detail: method,
            indeterminate: true,
          );
        },
      );
    } on TimeoutException {
      _pending.remove(id);
      _markDisconnected('write-timeout');
      throw CodexAppServerFailure(
        'request-timeout',
        detail: method,
        indeterminate: true,
      );
    } on CodexAppServerFailure {
      _pending.remove(id);
      rethrow;
    } on Object {
      _pending.remove(id);
      throw const CodexAppServerFailure('write-failed', indeterminate: true);
    }
  }

  Future<void> respond(Object requestId, CodexObject result) async {
    _requireReady('respond');
    final request = _openServerRequests[requestId];
    if (request == null) {
      throw const CodexAppServerFailure('request-not-pending');
    }
    final bytes = codexLine({
      'id': requestId,
      'result': result,
    }, maxBytes: maxLineBytes);
    try {
      await _writeBytes(bytes, answering: request).timeout(requestTimeout);
    } on TimeoutException {
      _markDisconnected('write-timeout');
      throw const CodexAppServerFailure('request-timeout', indeterminate: true);
    }
  }

  Future<void> declineUnsupported(CodexServerRequest request) async {
    if (!identical(_openServerRequests[request.id], request)) return;
    _anomaly('unsupported-server-request', request.method);
    final CodexObject result = switch (request.method) {
      'item/permissions/requestApproval' => {
        'permissions': <String, Object?>{},
        'scope': 'turn',
      },
      'mcpServer/elicitation/request' => {'action': 'decline'},
      'item/tool/call' => {'success': false, 'contentItems': <Object?>[]},
      'item/tool/requestUserInput' => {'answers': <String, Object?>{}},
      _ => {'decision': 'decline'},
    };
    try {
      await respond(request.id, result);
    } on CodexAppServerFailure catch (error) {
      if (error.code != 'request-not-pending') {
        _markDisconnected('decline-unconfirmed');
      }
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _openServerRequests.clear();
    if (_state != CodexAppServerClientState.disconnected) {
      _state = CodexAppServerClientState.closed;
    }
    _failPending(const CodexAppServerFailure('closed', indeterminate: true));
    await _subscription?.cancel();
    _subscription = null;
    if (!_notifications.isClosed) await _notifications.close();
    if (!_serverRequests.isClosed) await _serverRequests.close();
    await _process.close();
  }

  Future<void> _write(CodexObject value) =>
      _writeBytes(codexLine(value, maxBytes: maxLineBytes));

  // 多个待答可随同一帧到达。前一次 flush 完成后才能再次写入同一 stdin。
  Future<void> _writeBytes(List<int> bytes, {CodexServerRequest? answering}) {
    final next = _writing.then((_) {
      if (_closed || _state == CodexAppServerClientState.disconnected) {
        throw const CodexAppServerFailure('disconnected', indeterminate: true);
      }
      // 到达队首再核对一次。等待 flush 期间原请求可能被抢答、撤销或换题。
      if (answering != null) {
        if (!identical(_openServerRequests[answering.id], answering)) {
          throw const CodexAppServerFailure('request-not-pending');
        }
        _openServerRequests.remove(answering.id);
      }
      return _process.write(bytes);
    });
    _writing = next.catchError((Object _) {});
    return next;
  }

  void _requireReady(String method) {
    if (method == 'initialize') return;
    if (_state != CodexAppServerClientState.ready) {
      throw CodexAppServerFailure(
        _state == CodexAppServerClientState.closed ? 'closed' : 'not-ready',
      );
    }
  }

  void _onBytes(List<int> bytes) {
    if (_state == CodexAppServerClientState.closed ||
        _state == CodexAppServerClientState.disconnected) {
      return;
    }
    try {
      _reader?.add(bytes);
      // Merge adjacent deltas within this read. A quiet tool or a long
      // pause must not hold the final visible words until another record.
      _reader?.flush();
    } on Object {
      _markDisconnected('reader-unavailable');
    }
  }

  void _onRecord(CodexFrame frame) {
    if (_state == CodexAppServerClientState.closed ||
        _state == CodexAppServerClientState.disconnected) {
      return;
    }
    final envelope = CodexRpcEnvelope.read(frame.record);
    switch (envelope.kind) {
      case CodexRpcKind.response:
        _onResponse(envelope.id, frame.record);
      case CodexRpcKind.notification:
        if (envelope.method == 'serverRequest/resolved') {
          final params = CodexProtocol.object(frame.record['params']);
          final requestId = params?['requestId'];
          final request = _openServerRequests[requestId];
          if (request != null &&
              request.params['threadId'] == params?['threadId']) {
            _openServerRequests.remove(requestId);
          }
        }
        _notifications.add(frame.record);
      case CodexRpcKind.serverRequest:
        _onServerRequest(envelope.id!, envelope.method!, frame.record);
      case CodexRpcKind.unknownResponse:
        _anomaly('unexpected-response', 'unknown id');
      case CodexRpcKind.unknown:
        _anomaly('invalid-rpc', 'unreadable frame');
    }
  }

  void _onResponse(Object? id, CodexObject record) {
    final completer = _pending.remove(id);
    if (completer == null) {
      _anomaly('unexpected-response', 'unknown id');
      return;
    }
    final error = CodexProtocol.object(record['error']);
    if (error != null) {
      completer.completeError(const CodexAppServerFailure('rpc-error'));
      return;
    }
    final result = CodexProtocol.object(record['result']);
    if (result == null) {
      completer.completeError(
        const CodexAppServerFailure('invalid-response', indeterminate: true),
      );
      return;
    }
    completer.complete(result);
  }

  void _onServerRequest(Object id, String method, CodexObject record) {
    if (_openServerRequests.containsKey(id)) {
      _anomaly('duplicate-server-request', method);
      return;
    }
    final params = CodexProtocol.object(record['params']);
    if (params == null) {
      _anomaly('invalid-server-request', method);
      return;
    }
    final request = CodexServerRequest(
      id: id,
      method: method,
      params: _freeze(params) as CodexObject,
    );
    _openServerRequests[id] = request;
    _serverRequests.add(request);
  }

  // 同一待答对象会交给多个观察者，题号、选项和目标回合都不得被改写。
  static Object? _freeze(Object? value) => switch (value) {
    CodexObject map => Map<String, Object?>.unmodifiable(
      map.map((key, item) => MapEntry(key, _freeze(item))),
    ),
    List list => List<Object?>.unmodifiable(list.map(_freeze)),
    _ => value,
  };

  void _onRejected(String code) {
    _anomaly('frame-rejected', code);
    if (const {'line-too-long', 'queue-overflow'}.contains(code)) {
      _markDisconnected('frame-budget-exceeded');
    }
  }

  void _markDisconnected(String reason) {
    if (_state == CodexAppServerClientState.closed ||
        _state == CodexAppServerClientState.disconnected) {
      return;
    }
    _state = CodexAppServerClientState.disconnected;
    _anomaly('disconnected', reason);
    _failPending(
      CodexAppServerFailure(
        'disconnected',
        detail: reason,
        indeterminate: true,
      ),
    );
    _openServerRequests.clear();
    unawaited(_subscription?.cancel());
    _subscription = null;
    unawaited(_process.close());
    unawaited(_notifications.close());
    unawaited(_serverRequests.close());
  }

  void _failPending(CodexAppServerFailure failure) {
    final pending = _pending.values.toList(growable: false);
    _pending.clear();
    for (final completer in pending) {
      if (!completer.isCompleted) completer.completeError(failure);
    }
  }

  void _anomaly(String code, String detail) {
    if (_anomalies.length >= 64) _anomalies.removeAt(0);
    _anomalies.add(CodexAppServerAnomaly(code, detail));
  }

  static String? _readVersion(Object? userAgent) {
    if (userAgent is! String) return null;
    final match = RegExp(
      r'^(?:codex-cli|lingpartner_desktop)/(\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.-]+)?)(?:\s|$)',
    ).firstMatch(userAgent);
    return match?.group(1);
  }
}
