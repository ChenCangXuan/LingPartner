part of 'local_rpc_protocol.dart';

bool _validTodoItems(Object? value) {
  try {
    TodoBatch.parse(value);
    return true;
  } on FormatException {
    return false;
  }
}

void _validateTodoRpc(String method, RpcValues params) {
  if (method == 'companion.reviseTodo' && params['expectedVersion'] != 1) {
    throw LocalRpcError.invalidParams;
  }
}

void _validateTodoRpcResult(String method, RpcValues params, RpcValues result) {
  if (method != 'companion.reviseTodo') return;
  if (result.length != 6 ||
      !validRpcId(result['planId']) ||
      result['planId'] == params['planId'] ||
      result['previousPlanId'] != params['planId'] ||
      result['status'] != 'pending' ||
      result['version'] != 1 ||
      result['operationId'] != params['operationId'] ||
      result['receiptId'] != params['operationId']) {
    throw LocalRpcError.invalidResult;
  }
}
