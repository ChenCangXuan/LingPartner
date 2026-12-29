part of 'local_rpc.dart';

final class LocalRpcClient {
  LocalRpcClient._(this._pipe, this._timeout);
  final WindowsNamedPipe _pipe;
  final Duration _timeout;
  bool _busy = false;

  static Future<LocalRpcClient> connect(
    LocalRpcIdentity identity, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    if (identity.clientPid != pid) {
      throw LocalRpcError.identity;
    }
    WindowsNamedPipe? pipe;
    try {
      pipe = await WindowsNamedPipe.connect(
        identity.scope,
        identity.serverPid,
        timeout,
      );
      await sendRpcFrame(pipe, identity.hello('hello'), timeout);
      final response = await readRpcFrame(pipe, timeout);
      _typedError(response);
      identity.verify(response, 'welcome');
      return LocalRpcClient._(pipe, timeout);
    } on PipeFailure catch (error) {
      pipe?.close();
      throw rpcTransportError(error);
    } catch (_) {
      pipe?.close();
      rethrow;
    }
  }

  Future<RpcValues> call(String id, String method, RpcValues params) async {
    if (_busy) {
      throw LocalRpcError.busy;
    }
    if (!validRpcId(id)) {
      throw LocalRpcError.invalidFrame;
    }
    validateRpcRequest(method, params);
    _busy = true;
    late final RpcValues message;
    try {
      await sendRpcFrame(_pipe, {
        'id': id,
        'method': method,
        'params': params,
      }, _timeout);
      message = await readRpcFrame(_pipe, _timeout);
      if (message['id'] != id || message.length != 2) {
        throw LocalRpcError.invalidFrame;
      }
    } on PipeFailure catch (error) {
      close();
      throw rpcTransportError(error);
    } catch (_) {
      close();
      rethrow;
    } finally {
      _busy = false;
    }
    _typedError(message);
    final result = message['result'];
    if (result is! RpcValues) {
      throw LocalRpcError.invalidResult;
    }
    validateRpcResult(method, params, result);
    return result;
  }

  void close() => _pipe.close();
}

void _typedError(RpcValues message) {
  if (!message.containsKey('typedError')) {
    return;
  }
  final error = message['typedError'];
  if (error is RpcValues && error.length == 1 && message.length == 2) {
    for (final code in LocalRpcError.values) {
      if (code.name == error['code']) {
        throw code;
      }
    }
  }
  throw LocalRpcError.invalidFrame;
}

/// 一次窗口读取仍按调用者的条数返回，只有管道内部需要拆帧。
extension LocalWorkReads on LocalRpcClient {
  Future<RpcValues> readWork(String id, String method, RpcValues params) async {
    if (method != 'work.read' && method != 'work.watch') {
      throw LocalRpcError.forbidden;
    }
    final watch = method == 'work.watch';
    final workId = params['workId'];
    if (workId != null && (params['cursor'] ?? 0) != 0) {
      throw LocalRpcError.invalidParams;
    }
    final first = await call(
      id,
      method,
      workId is String ? {'cursor': 0, ...params} : params,
    );
    if (workId is String) return _detail(id, workId, first);
    final limit = params['limit'] as int? ?? 30;
    final nextKey = watch ? 'next' : 'cursor';
    final revision = first[watch ? 'cursor' : 'revision'];
    final items = (first['items'] as List).cast<RpcValues>().toList();
    var next = first[nextKey] as int?;
    while (next != null && items.length < limit) {
      final page = await call(id, 'work.read', {
        'cursor': next,
        'limit': limit - items.length,
      });
      if (page['revision'] != revision || page['total'] != first['total']) {
        throw LocalRpcError.conflict;
      }
      items.addAll((page['items'] as List).cast<RpcValues>());
      next = page['cursor'] as int?;
    }
    if (items.map((row) => row['workId']).toSet().length != items.length) {
      throw LocalRpcError.conflict;
    }
    first['items'] = items;
    if (next == null) {
      first.remove(nextKey);
    } else {
      first[nextKey] = next;
    }
    return first;
  }

  Future<RpcValues> _detail(String id, String workId, RpcValues first) async {
    var detail = first;
    if (first.containsKey('chunkBase64')) {
      final bytes = BytesBuilder(copy: false);
      var page = first;
      while (true) {
        if (page['offset'] != bytes.length ||
            page['version'] != first['version']) {
          throw LocalRpcError.invalidResult;
        }
        bytes.add(base64Decode(page['chunkBase64'] as String));
        final next = page['cursor'];
        if (next == null) break;
        page = await call(id, 'work.read', {'workId': workId, 'cursor': next});
      }
      try {
        final data = jsonDecode(utf8.decode(bytes.takeBytes()));
        if (data is! RpcValues ||
            data['workId'] != workId ||
            data['version'] != first['version']) {
          throw LocalRpcError.invalidResult;
        }
        validateWorkDetail(data, complete: true);
        detail = data;
      } on FormatException {
        throw LocalRpcError.invalidResult;
      }
    }
    if (detail['found'] == true) {
      for (final item
          in (detail['requirementItems'] as List).cast<RpcValues>()) {
        if (item.remove('sameText') == true) item['text'] = detail['text'];
      }
    }
    return detail;
  }
}
