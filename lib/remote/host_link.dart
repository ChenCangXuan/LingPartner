/// 远程链路的状态与错误闭集（契约 07 §7.1.4、§7.8.2）。
///
/// 上游同名类型在 dsh-go 的 App 层（`app/lib/remote/link_status.dart`），
/// 不在任何可 vendored 的包里，故本工程自建。**状态集与上游
/// `RemoteConnectionPhase` 不同集**：上游多一个 `closed`（App 主动关闭），
/// 本工程把它映射到 [HostLinkState.idle]，因为界面上「关掉」与「没连」
/// 是同一个可操作状态（契约缺口见施工目录的清单）。
library;

/// 链路状态闭集（契约 07 接口表 `RemoteSessionPort.state`）。
enum HostLinkState {
  /// 没连过，或已主动关闭。
  idle,

  /// 首次连接中。
  connecting,

  /// 链路活着（判据是真实往返，不是 Host 的 online 字段）。
  connected,

  /// 掉线后正在重试。
  reconnecting,

  /// 停了，需要用户动作（重新登录、重新配对、放弃该 Host）。
  failed,
}

/// 失败原因闭集。只放「界面要区别对待」的几类，不做上游 27 个诊断码的镜像。
enum HostLinkErrorKind {
  /// 未配置远程服务器（读不到配置，不是网络问题）。
  notConfigured,

  /// 连不上（DNS、超时、拒绝、中继不可达）。
  unreachable,

  /// 需要重新登录（token 过期且 refresh 失败、设备被撤销）。
  authRequired,

  /// 宿主不在线。
  hostOffline,

  /// 宿主身份密钥变了（钉住的指纹对不上）。
  identityMismatch,

  /// 版本不兼容（Host 插件或 DSH 太旧/太新）。
  incompatible,

  /// 其它。
  other,
}

/// 链路错误。
///
/// [message] 是给日志与开发看的英文诊断，**不进界面**（契约 07 §7.8.2：
/// 界面只出现路径名、时间、IP/协议枚举，原始错误一律不进）。
class HostLinkError implements Exception {
  const HostLinkError(
    this.kind,
    this.message, {
    this.detail,
    this.retryable = false,
    this.code,
  });

  final HostLinkErrorKind kind;
  final String message;

  /// 上游的结构化诊断码（`RemoteFailure.code`），仅日志用。
  final String? code;
  final String? detail;

  /// 是否值得让用户点「重试」。
  final bool retryable;

  @override
  String toString() =>
      'HostLinkError(${kind.name}${code == null ? '' : ' / $code'}): $message';
}

/// 把上游 `RemoteFailure.code` 映射到本工程的闭集。
///
/// 只做一次映射，界面与调用方都按闭集分支，不散落字符串比较。
HostLinkErrorKind hostLinkErrorKindOf(String code) => switch (code) {
  'HOST_OFFLINE' => HostLinkErrorKind.hostOffline,
  'PEER_IDENTITY_MISMATCH' || 'HOST_NOT_TRUSTED' =>
    HostLinkErrorKind.identityMismatch,
  'ACCOUNT_AUTH_REQUIRED' ||
  'TOKEN_EXPIRED' ||
  'DEVICE_REVOKED' ||
  'DEVICE_NOT_FOUND' => HostLinkErrorKind.authRequired,
  'HARNESS_VERSION_INCOMPATIBLE' => HostLinkErrorKind.incompatible,
  'CONNECTION_FAILED' ||
  'SECURE_CHANNEL_FAILED' ||
  'RPC_TIMEOUT' ||
  'RATE_LIMITED' ||
  'CONNECTION_REPLACED' ||
  'CONNECTION_REJECTED' ||
  'MEMBERSHIP_REQUIRED' => HostLinkErrorKind.unreachable,
  _ => HostLinkErrorKind.other,
};

/// 取一个异常里的**宿主侧结构化错误码**，取不到给 null。
///
/// 为什么要有这一处：投递失败落库时只记异常类型名（`DshRemoteException`），
/// 那条记录对排障毫无用处——类型名说明不了「宿主为什么拒」。2026-11-30 的四次
/// 派活投递失败就卡在这里：app 日志只有类型名，宿主 desktop.log 对
/// `session/create` 只记成功行，两边都查不出真因。
///
/// 两条来源都是上游给的稳定码，不是异常正文：
/// - [HostLinkError.code]：上游 `RemoteFailure.code`（`HOST_OFFLINE`、
///   `RPC_TIMEOUT` 这类链路诊断码）；
/// - `DshRemoteException.code`：宿主回 `ok:false` 时的错误码
///   （`gateway/*`、`session/not-found`、`session/agent-busy` 这类）。
///
/// **不返回异常 message**：那里面可能有路径与用户正文（`09` 证据纪律）。
///
/// 这里刻意用 `Object?` 收参、不 import `dsh_client`：本文件是链路状态与
/// 错误闭集的真源，被界面、观察器、工具面广泛引用，不该为了取一个字符串
/// 把 vendored 协议包拖进每一个引用点（也避开工具面的依赖纪律争议）。
/// 判据是「有没有一个叫 `code` 的 String 属性」，两条来源都满足。
String? hostErrorCodeOf(Object? error) {
  if (error is HostLinkError) return error.code;
  if (error == null) return null;
  try {
    final Object? code = (error as dynamic).code;
    return code is String && code.isNotEmpty ? code : null;
  } catch (_) {
    // 没有 code 属性的异常（`StateError` / `TimeoutException`）走这里。
    return null;
  }
}
