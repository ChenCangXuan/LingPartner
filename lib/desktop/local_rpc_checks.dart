part of 'local_rpc_protocol.dart';

/// 仅供本机窗口。目录只能用于预览，写入时只接受后台发出的代号。
abstract final class DesktopCheckRpc {
  static const methods = {'checks.folders', 'checks.grant', 'checks.revoke'};
  static const limit = 32;
  static final _uuid = RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
  );

  static bool validId(Object? id) => id is String && _uuid.hasMatch(id);

  static bool validPath(Object? path) {
    // 32 条最长路径在 UTF-8 下也要能用本机管道一次列完，保留撤销入口。
    if (path is! String ||
        path.length > 512 ||
        !RegExp(r'^[A-Za-z]:[\\/]').hasMatch(path) ||
        path
            .substring(2)
            .contains(
              RegExp(r'[:*?"<>|\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]'),
            )) {
      return false;
    }
    return path
        .substring(3)
        .split(RegExp(r'[\\/]'))
        .every((s) => s.isNotEmpty && !s.endsWith('.') && !s.endsWith(' '));
  }

  static void validate(String method, RpcValues params) {
    if (!methods.contains(method)) throw LocalRpcError.forbidden;
    validateRpcRequest(method, params);
  }
}

void _validateCheckResult(String method, RpcValues params, RpcValues result) {
  if (method != 'checks.folders') {
    if (result.length != 4 ||
        result['receiptId'] != params['operationId'] ||
        result['version'] != (params['expectedVersion'] as int) + 1 ||
        !DesktopCheckRpc.validId(result['grantId']) ||
        (method == 'checks.revoke' && result['grantId'] != params['grantId'])) {
      throw LocalRpcError.invalidResult;
    }
    return;
  }
  if (!validRpcCount(result['version'])) throw LocalRpcError.invalidResult;
  if (params.containsKey('path')) {
    final path = result['path'];
    if (result.length != 3 ||
        !DesktopCheckRpc.validId(result['previewId']) ||
        !DesktopCheckRpc.validPath(path) ||
        (path as String).toLowerCase() !=
            (params['path'] as String).replaceAll('/', r'\').toLowerCase()) {
      throw LocalRpcError.invalidResult;
    }
    return;
  }
  final items = result['items'];
  if (result.length != 2 ||
      items is! List ||
      items.length > DesktopCheckRpc.limit) {
    throw LocalRpcError.invalidResult;
  }
  final ids = <String>{};
  for (final item in items) {
    if (item is! RpcValues ||
        item.length != 3 ||
        !DesktopCheckRpc.validId(item['grantId']) ||
        !ids.add(item['grantId'] as String) ||
        !DesktopCheckRpc.validPath(item['path']) ||
        item['available'] is! bool) {
      throw LocalRpcError.invalidResult;
    }
  }
}
