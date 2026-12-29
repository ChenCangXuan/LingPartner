import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'local_rpc_connection.dart';
import 'local_rpc_fields.dart';
import 'local_rpc_protocol.dart';
import 'local_rpc_types.dart';
import 'local_rpc_work.dart';
import 'storage_root.dart';
import 'windows_named_pipe.dart';

export 'local_rpc_connection.dart' show LocalRpcIdentity;
export 'local_rpc_protocol.dart' show DesktopCheckRpc, partnerLinkOfferActions;
export 'local_rpc_types.dart' show LocalRpcError, RpcValues;
export 'local_rpc_work_pages.dart' show WorkDetailPages, workPageBudget;

part 'local_rpc_client.dart';

typedef LocalRpcHandler = Future<RpcValues> Function(
  LocalRpcIdentity caller,
  String method,
  RpcValues params,
);

/// Long polls should release their subscription when the call is abandoned.
typedef LocalRpcWatchHandler = Future<RpcValues> Function(
  LocalRpcIdentity caller,
  String method,
  RpcValues params,
  Future<void> cancelled,
);

RpcValues _failure(Object? id, LocalRpcError error) => {
  'id': id,
  'typedError': {'code': error.name},
};

/// The handler still owns object permissions, expected-version checks and
/// idempotent receipts. The transport never replays a write on reconnect.
final class LocalRpcServer {
  LocalRpcServer._(
    this.identity,
    this._handler,
    this._pipe,
    this._timeout,
    this._storage,
    this._watch,
  ) {
    _done = _serve();
  }
  final LocalRpcIdentity identity;
  final LocalRpcHandler _handler;
  final DesktopStorage? _storage;
  final LocalRpcWatchHandler? _watch;
  Completer<void>? _writing;
  final WindowsNamedPipe _pipe;
  final Duration _timeout;
  late final Future<void> _done;
  bool _closed = false;
  Future<void> get done => _done;
  Completer<RpcValues>? _pending;

  factory LocalRpcServer.listen({
    required LocalRpcIdentity identity,
    required LocalRpcHandler handler,
    DesktopStorage? storage,
    LocalRpcWatchHandler? watch,
    Duration timeout = const Duration(seconds: 5),
  }) {
    if (identity.serverPid != pid) {
      throw LocalRpcError.identity;
    }
    try {
      return LocalRpcServer._(
        identity,
        handler,
        WindowsNamedPipe.listen(identity.scope),
        timeout,
        storage,
        watch,
      );
    } on PipeFailure catch (error) {
      throw rpcTransportError(error);
    }
  }

  Future<void> _serve() async {
    while (!_closed) {
      try {
        await _pipe.accept(identity.clientPid);
        identity.verify(await readRpcFrame(_pipe, _timeout), 'hello');
        await sendRpcFrame(_pipe, identity.hello('welcome'), _timeout);
        while (!_closed) {
          await _request(await readRpcFrame(_pipe, _timeout));
        }
      } on LocalRpcError catch (error) {
        try {
          await sendRpcFrame(_pipe, _failure(null, error), _timeout);
          // DisconnectNamedPipe discards unread output. Let the peer consume
          // this final rejection without an unbounded flush.
          await _pipe.readExact(1, const Duration(milliseconds: 150));
        } on PipeFailure {
          /* peer left or declined to read */
        }
      } on PipeFailure catch (error) {
        if (error == PipeFailure.unavailable) {
          _closed = true;
          _pipe.close();
        }
      } finally {
        _pipe.disconnect();
      }
    }
  }

  /// Writes are fenced by the storage session until the actual handler has
  /// committed or aborted, even when the client has timed out or disconnected.
  Future<RpcValues> _dispatch(
    String method,
    RpcValues params,
    Future<void> cancelled,
  ) async {
    final watch = _watch;
    if (watch != null && method.endsWith('.watch')) {
      return watch(identity, method, Map.unmodifiable(params), cancelled);
    }
    Future<RpcValues> invoke() =>
        _handler(identity, method, Map.unmodifiable(params));
    if (!requiresRpcWrite(method)) {
      return invoke();
    }
    final storage = _storage;
    if (storage == null || storage.channel != identity.channel) {
      throw LocalRpcError.denied;
    }
    if (_writing != null) {
      throw LocalRpcError.writesPending;
    }
    final writing = _writing = Completer<void>();
    try {
      return await storage.write(invoke);
    } on StorageFailure {
      throw LocalRpcError.unavailable;
    } finally {
      _writing = null;
      writing.complete();
    }
  }

  Future<void> _request(RpcValues frame) async {
    final id = frame['id'];
    final method = frame['method'];
    final params = frame['params'];
    if (frame.length != 3 ||
        !validRpcId(id) ||
        method is! String ||
        params is! RpcValues) {
      throw LocalRpcError.invalidFrame;
    }
    try {
      validateRpcRequest(method, params);
      final pending = _pending = Completer<RpcValues>();
      final cancelled = Completer<void>();
      final timer = Timer(_timeout, () {
        if (!pending.isCompleted) {
          pending.completeError(LocalRpcError.timeout);
        }
      });
      try {
        unawaited(
          _dispatch(method, params, cancelled.future).then<void>(
            (value) {
              if (!pending.isCompleted) {
                pending.complete(value);
              }
            },
            onError: (Object error) {
              if (!pending.isCompleted) {
                pending.completeError(
                  error is LocalRpcError ? error : LocalRpcError.failed,
                );
              }
            },
          ),
        );
        final result = await pending.future;
        validateRpcResult(method, params, result);
        await sendRpcFrame(_pipe, {'id': id, 'result': result}, _timeout);
      } finally {
        timer.cancel();
        cancelled.complete();
        _pending = null;
      }
    } on PipeFailure {
      rethrow;
    } on LocalRpcError catch (error) {
      await sendRpcFrame(_pipe, _failure(id, error), _timeout);
    } on Object {
      await sendRpcFrame(_pipe, _failure(id, LocalRpcError.failed), _timeout);
    }
  }

  /// End only the active connection. A committed operation remains durable.
  void disconnectPeer() => _pipe.disconnect();

  Future<void> drainWrites({
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final pending = _writing;
    if (pending == null) {
      return;
    }
    await pending.future.timeout(
      timeout,
      onTimeout: () {
        throw LocalRpcError.writesPending;
      },
    );
  }

  Future<void> close({Duration timeout = const Duration(seconds: 5)}) async {
    _closed = true;
    final pending = _pending;
    if (pending != null && !pending.isCompleted) {
      pending.completeError(PipeFailure.closed);
    }
    _pipe.close();
    await _done;
    await drainWrites(timeout: timeout);
  }
}
