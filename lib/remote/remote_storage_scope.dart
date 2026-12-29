/// 远控本机存储的作用域口径（草稿、模型偏好等「按身份分账」的本地数据共用）。
///
/// 真实链路上 `RemoteSessionPort.storageScope` 由「服务器 + 账号 + 设备 + 主机」
/// 四元组派生，本身就是复合身份；未登录或链路已断开时它退化成一次性随机值，
/// 这类作用域不能写进偏好文件，否则一次临时登录的正文会留在盘上。
library;

/// 临时作用域的键前缀：带此前缀的身份只在内存里有效，不落盘。
const String kRemoteTemporaryHostPrefix = 'temp:';

/// 这个存储作用域是不是临时身份。
bool isTemporaryRemoteScope(String scope) =>
    scope.trim().startsWith(kRemoteTemporaryHostPrefix);

/// 把端口给出的作用域转成本地存储用的身份键。
///
/// 临时作用域带上 [kRemoteTemporaryHostPrefix] 前缀，让下游一眼看出它不该落盘；
/// 真实作用域原样返回。
String remoteStorageHostKey(String scope, {required bool temporary}) {
  final String trimmed = scope.trim();
  if (!temporary) return trimmed;
  return trimmed.startsWith(kRemoteTemporaryHostPrefix)
      ? trimmed
      : '$kRemoteTemporaryHostPrefix$trimmed';
}
