import '../router/tools/session_tools.dart' show HostSessionViewSource;
import 'host_ask_debounce.dart';
import 'host_session_observer.dart';

/// 把「观察器快照 + 待答计数」适配成工具面的只读视图口
/// （契约 `02` §2.8.6 的 running / waitingChildren / pendingAsksCount 三键）。
///
/// 为什么需要这一层适配：
/// - [HostSessionViewSource] 定义在 `lib/router/tools/session_tools.dart`，
///   而 Router 侧**不允许** import `package:dsh_client/`（见 `check_layering.py`
///   与契约 `00` §0.5）。观察器持有 `DshEvent` 订阅，只能待在 `lib/worker/`；
///   两边用这个窄接口在装配层（`lib/main.dart`）对接。
/// - 观察器是**异步**起停的，而 `RouterAssembler.assemble` 是同步工厂：
///   所以这里持有的是「一个可空对象 + 每次读时取快照」的引用，而不是数据副本。
///
/// **只读、零副作用**：三个 getter 都不发起任何 RPC、不写库。
/// 观察器还没跑起来时如实给 `null` / `false` / `0`，不拿 `running=false`
/// 冒充「已知它在空闲」——「没观测到」和「观测到它停了」是两件事
/// （契约 `02` §2.8.6 的 running 列语义）。
class HostSessionViewAdapter implements HostSessionViewSource {
  HostSessionViewAdapter({
    HostSessionObserver? Function()? observer,
    int Function(String sessionId)? pendingAsksCountOf,
  }) :
       // 命名形参不能以下划线开头，只能这样接。
       // ignore: prefer_initializing_formals
       _observer = observer,
       // ignore: prefer_initializing_formals
       _pendingAsksCountOf = pendingAsksCountOf;

  /// 惰性取值：装配时观察器可能还没构造（`main.dart` 先建 Router 再建观察器）。
  final HostSessionObserver? Function()? _observer;

  /// 待答数来源。为空时回落到 [HostAskPendingCounter.shared]（防抖层每次
  /// 收到 `HostAskBridge.changes` 都会刷新它），再取不到就是 0。
  final int Function(String sessionId)? _pendingAsksCountOf;

  HostSessionView get _view => _observer?.call()?.view ?? HostSessionView.empty;

  @override
  bool? runningOf(String sessionId) => _view.runningOf(sessionId);

  @override
  bool waitingChildrenOf(String sessionId) => _view.waitingChildrenOf(sessionId);

  @override
  int pendingAsksCountOf(String sessionId) {
    final int? injected = _pendingAsksCountOf?.call(sessionId);
    if (injected != null && injected >= 0) return injected;
    return HostAskPendingCounter.shared.valueOf(sessionId);
  }
}
