/// 路由探针状态：当前页与能否退栈。
///
/// 为什么单独一个文件、且不依赖 marionette：`lib/app/**` 在 release 里也要编译，
/// 若这里 import `lib/devtest/**`，marionette_flutter 会被拖进 release 依赖图。
/// 因此方向固定为 **devtest 读 app**，app 不知道 devtest 存在。
class RouteProbeState {
  String? currentRoute;
  bool canPop = false;
}

/// 进程内唯一实例。由 NavigatorObserver 写，由 devtest 的扩展读。
final RouteProbeState routeProbeState = RouteProbeState();
