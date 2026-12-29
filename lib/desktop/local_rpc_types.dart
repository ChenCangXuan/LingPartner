/// 手机和桌面共用的数据与错误类型，传输和窗口各自负责连接。
typedef RpcValues = Map<String, Object?>;

enum LocalRpcError implements Exception {
  unavailable,
  busy,
  disconnected,
  timeout,
  identity,
  version,
  invalidFrame,
  tooLarge,
  forbidden,
  invalidParams,
  denied,
  conflict,
  invalidResult,
  failed,
  writesPending,
}

typedef DesktopWorkCall = Future<RpcValues> Function(
  String method,
  RpcValues params,
);
