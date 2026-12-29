part of 'acp_execution_service.dart';

typedef _Json = Map<String, Object?>;

/// 字节流由服务独占。close 必须能中断阻塞中的写入。
abstract interface class AcpTransport {
  Stream<List<int>> get output;
  Future<void> write(List<int> bytes);
  Future<void> close();
}

/// 只传受控原因。断流、写超时等不能证明对端是否已执行。
final class AcpFailure implements Exception {
  const AcpFailure(this.code, {this.indeterminate = false, this.rpcCode});

  final String code;
  final bool indeterminate;
  final int? rpcCode;

  @override
  String toString() => 'AcpFailure($code)';
}

String? _id(Object? value) =>
    value is String &&
        value.length <= 512 &&
        value.trim().isNotEmpty &&
        !value.contains(RegExp(r'[\x00-\x1f\x7f]'))
    ? value
    : null;

const _invalid = AcpFailure('invalid-frame', indeterminate: true);
const _lost = AcpFailure('connection-lost', indeterminate: true);

/// 一条连接只允许一个前台调用。反向请求走独立 ID 空间，不等待 prompt。
final class _AcpRpc {
  _AcpRpc(this.transport, this.receive, this.onClosed);

  final AcpTransport transport;
  final void Function(String method, _Json params, Object? id) receive;
  final void Function(AcpFailure) onClosed;
  StreamSubscription<List<int>>? _input;
  Future<void> _writes = Future.value();
  final _disposed = Completer<void>();
  int _queued = 0;
  int _sequence = 0;
  bool dispatched = false;
  Completer<void>? _waiting;
  void Function(_Json)? _accept;
  Timer? _timer;
  AcpFailure? failure;

  void start() {
    final reader = CodexFrameReader(
      mergeDeltas: false,
      maxLineBytes: 1024 * 1024,
      onRecord: (frame) => _read(frame.record),
      onRejected: (_) => stop(_invalid),
    );
    try {
      _input = transport.output.listen(
        (bytes) {
          if (failure != null) return;
          try {
            reader.add(bytes);
          } on AcpFailure catch (e) {
            stop(e);
          } on Object {
            stop(_invalid);
          }
        },
        onError: (Object _) => stop(_lost),
        onDone: () => stop(_lost),
      );
    } on Object {
      stop(_lost);
    }
  }

  Future<void> call(
    String method,
    _Json params,
    Duration timeout,
    void Function(_Json) accept,
  ) {
    if (failure != null) throw failure!;
    if (_waiting != null) throw const AcpFailure('busy');
    final pending = _waiting = Completer<void>();
    _accept = accept;
    _sequence++;
    deadline(timeout);
    dispatched = false;
    unawaited(
      send(
        {'id': _sequence, 'method': method, 'params': params},
        stillValid: () {
          if (_waiting != pending) return false;
          dispatched = true;
          return true;
        },
      ).catchError((Object _) {}),
    );
    return pending.future;
  }

  void deadline(Duration duration) {
    _timer?.cancel();
    _timer = Timer(
      duration,
      () => stop(const AcpFailure('timeout', indeterminate: true)),
    );
  }

  void _read(_Json row) {
    if (failure != null) return;
    if (row['jsonrpc'] != '2.0') throw _invalid;
    final id = row['id'];
    if (row.containsKey('method')) {
      final method = _id(row['method']);
      final params = row['params'] ?? <String, Object?>{};
      if (method == null ||
          row.containsKey('result') ||
          row.containsKey('error') ||
          (row.containsKey('id') &&
              _id(id) == null &&
              !(id is int &&
                  id >= -9007199254740991 &&
                  id <= 9007199254740991))) {
        throw _invalid;
      }
      if (params is! _Json) {
        if (id == null) throw _invalid;
        background({
          'id': id,
          'error': {'code': -32602, 'message': 'Invalid params'},
        });
        return;
      }
      receive(method, params, id);
      return;
    }
    final pending = _waiting;
    if (!dispatched ||
        pending == null ||
        id is! int ||
        id != _sequence ||
        row.containsKey('result') == row.containsKey('error') ||
        row.containsKey('params')) {
      throw _invalid;
    }
    if (row.containsKey('error')) {
      final error = row['error'];
      if (error is! _Json ||
          error['code'] is! int ||
          error['message'] is! String) {
        throw _invalid;
      }
      final code = error['code'] as int;
      throw AcpFailure(
        code == -32000 ? 'auth-required' : 'rpc-error',
        rpcCode: code,
        indeterminate: code != -32000,
      );
    }
    final result = row['result'];
    if (result is! _Json) throw _invalid;
    // 在同一批字节的下一条反向请求到来之前撤销旧回合的应答权。
    _accept!(result);
    if (failure != null) return;
    _timer?.cancel();
    _accept = null;
    _waiting = null;
    dispatched = false;
    pending.complete();
  }

  void background(_Json frame) {
    unawaited(send(frame).catchError((Object _) {}));
  }

  Future<void> send(_Json frame, {bool Function()? stillValid}) async {
    if (failure != null) throw failure!;
    if (_queued >= 64) {
      stop(const AcpFailure('output-backlog', indeterminate: true));
      throw failure!;
    }
    _queued++;
    final previous = _writes;
    final finished = Completer<void>();
    _writes = finished.future;
    try {
      await previous;
      if (failure != null) throw failure!;
      if (stillValid != null && !stillValid()) {
        throw const AcpFailure('expired');
      }
      final bytes = codexLine({
        'jsonrpc': '2.0',
        ...frame,
      }, maxBytes: 1024 * 1024);
      await transport.write(bytes).timeout(const Duration(seconds: 5));
    } on AcpFailure catch (e) {
      if (e.code != 'expired') stop(_lost);
      rethrow;
    } on Object {
      stop(_lost);
      throw _lost;
    } finally {
      _queued--;
      finished.complete();
    }
  }

  void stop(AcpFailure error) {
    if (failure != null) return;
    failure = error;
    _timer?.cancel();
    _waiting?.completeError(error);
    _waiting = null;
    _accept = null;
    onClosed(error);
    unawaited(_dispose());
  }

  Future<void> _dispose() async {
    try {
      await Future.wait<void>([
        if (_input != null) _input!.cancel(),
        transport.close(),
      ]).timeout(const Duration(seconds: 6));
    } on Object {
      // 关闭异常不能把路径或原始系统错误传给界面。
      _cleanupFailed = true;
    } finally {
      _disposed.complete();
    }
  }

  bool _cleanupFailed = false;
  Future<void> close() async {
    stop(AcpFailure('closed', indeterminate: _waiting != null));
    await _disposed.future;
    if (_cleanupFailed) throw const AcpFailure('cleanup-failed');
  }
}
