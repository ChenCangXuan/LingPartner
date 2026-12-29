/// 远程链路的健康探测常数（契约 07 §7.2.5）。
///
/// 为什么两个值必须同时是 25 秒，而不是只改 `healthTimeout`：
/// 上游 `RemoteTunnelCarrier` 的探测定时器门槛写死的是 `healthInterval`
/// （`sinceInbound >= healthInterval`），而超时用 `healthTimeout`。
/// 契约要求「安静满一个超时窗口才探测」。把两个值取同一个数之后，
/// 两个判据在数值上等价，效果满足契约，且**上游包一行不用改**（§7.2.6）。
///
/// 为什么不能取 30 秒：30 > healthInterval(25)，那么「安静满 30 秒」
/// 永远不会在 25 秒的定时器上被观察到，探测再也不会发生——
/// 真断链永远发现不了，比放宽更糟。
///
/// 四个常数的次序（契约仲裁表）：
/// `callTimeout 65s > healthTimeout 25s = healthInterval 25s > readyTimeout 15s`。
/// 真断链的检出上限是 `healthInterval + healthTimeout` = 50 秒。
library;

import 'package:dsh_remote/dsh_remote.dart';

class RemoteConnectionTuner {
  const RemoteConnectionTuner({
    this.healthTimeout = const Duration(seconds: 25),
    this.healthInterval = const Duration(seconds: 25),
    this.connectTimeout = const Duration(seconds: 30),
  });

  /// 探测请求的等待上限。
  final Duration healthTimeout;

  /// 探测定时器周期。**必须与 [healthTimeout] 同值**，理由见文件头。
  final Duration healthInterval;

  /// 建连总超时（上游默认 30 秒，这里只做显式化，不改值）。
  final Duration connectTimeout;

  /// 把常数交给 `RemoteAccount.connectHost` 的具名参数。
  ///
  /// 不自己 new carrier：上游 `connectHost` 内部自建 carrier，
  /// 其 `open` 回调是私有的 `_openHostSession`，外部无法构造，
  /// 且绕过去会丢掉固定身份与分阶段选路。
  ({Duration healthInterval, Duration healthTimeout, Duration timeout}) get connectHostArguments => (
    healthInterval: healthInterval,
    healthTimeout: healthTimeout,
    timeout: connectTimeout,
  );

  /// 只用于断言「carrier 拿到的就是这两个值」。
  ///
  /// 生产路径不经过它——见 [connectHostArguments] 的说明。
  RemoteTunnelCarrier buildCarrier({
    required String hostId,
    required RemoteSessionOpener open,
    Duration? healthTimeout,
    Duration? healthInterval,
    DshTracer? tracer,
  }) {
    return RemoteTunnelCarrier(
      hostId: hostId,
      open: open,
      healthInterval: healthInterval ?? this.healthInterval,
      healthTimeout: healthTimeout ?? this.healthTimeout,
      tracer: tracer,
    );
  }
}
