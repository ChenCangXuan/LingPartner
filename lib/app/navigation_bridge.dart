library;

import 'route_probe.dart';
import 'route_table.dart';

/// 底栏导航的注入点：app 层交出闭包，devtest 层（marionette 扩展）调用。
///
/// ## 为什么是注入点而不是让 devtest 自己找 Navigator
///
/// 依赖方向固定为 **devtest 读 app**（`lib/app/route_probe.dart` 文件头同一口径）：
/// `lib/app/**` 不得 import `lib/devtest/**`，否则 marionette_flutter 会被拖进
/// release 依赖图。反过来，devtest 也拿不到「底栏语义」——它只认得路由表，
/// 不知道 `AppShell` 的内层 Navigator 在哪、切换要走哪个回调。注入是唯一
/// 不破坏依赖方向、又不复制语义的写法。
///
/// 同一套范式在 `lib/main.dart` 已有先例（`attachHomeShellDraftListener` /
/// `detachHomeShellDraftListener`：app 层持闭包，main 层转交 devtest）。
///
/// ## 分层
///
/// - 本文件：`ShellNavigationHandle` 的数据形状 + 进程级单例 + 三个对外入口；
/// - `lib/app/app_shell.dart`：构造 handle 并登记 / 注销（唯一的登记方）；
/// - `lib/main.dart`：`kDebugMode` 分支把三个入口交给 marionette 扩展。
///
/// 本文件**只依赖路由表与路由探针**，不依赖 Flutter widget，因此可以被纯 Dart
/// 单测直接驱动。

/// 「切到某个底栏项」：返回是否真的切了。
typedef ShellWireSelector = Future<bool> Function(String wire);

/// 「退掉内层一层」：返回是否真的退了。
typedef ShellInnerPop = Future<bool> Function();

/// `AppShell` 交给外部的导航能力。
///
/// 三个闭包都是「内层 Navigator 上的动作」，不是根 Navigator：根只有一条
/// home 路由，在它上面 pop 等于把 App 退到桌面。
class ShellNavigationHandle {
  const ShellNavigationHandle({
    required this.selectWire,
    required this.popInner,
    required this.canPopInner,
  });

  /// 切到底栏某一项（等价于用户点底栏）。
  final ShellWireSelector selectWire;

  /// 退掉内层一层。
  final ShellInnerPop popInner;

  /// 内层当前是否有页可退。
  final bool Function() canPopInner;
}

/// 进程级唯一登记位。
ShellNavigationHandle? _handle;

/// 登记导航能力。后登记者覆盖先登记者（重建 `AppShell` 时旧的那份已失效）。
void attachShellNavigation(ShellNavigationHandle handle) {
  _handle = handle;
}

/// 注销导航能力。
///
/// **必须比对自己的那一份再清**：`AppShell` 重建时新实例先 `initState`
/// 登记、旧实例后 `dispose` 注销；若这里无条件置空，就会把新登记的那份
/// 一起清掉，之后 `navigate` / `pop` 全部退化成未登记。
void detachShellNavigation(ShellNavigationHandle handle) {
  if (identical(_handle, handle)) {
    _handle = null;
  }
}

/// 清空登记位（仅测试用：单测之间不能互相污染）。
void resetShellNavigationForTesting() {
  _handle = null;
}

/// 当前登记的导航能力（仅测试用）。
ShellNavigationHandle? get debugShellNavigationHandle => _handle;

/// 路由规范化：`trim` → 去**一个**前导斜杠 → `toLowerCase`。
///
/// 只去一个：`//settings` 规范化成 `/settings`，它不是底栏项，必须落到
/// 「不支持的路径」而不是被宽松地当成 `settings`——自动化脚本写错一层斜杠
/// 时应该立刻看到失败，而不是静默跳到别处。
String normalizeShellRoute(String route) {
  String wire = route.trim();
  if (wire.startsWith('/')) {
    wire = wire.substring(1);
  }
  return wire.toLowerCase();
}

/// `dshpartner.navigate` 的实现。
///
/// 口径（任务书 §二 定死）：
///
/// - 规范化后为空 → `false`；
/// - 未登记导航能力 → `false`；
/// - 命中底栏五 wire → 调 [ShellNavigationHandle.selectWire] 并**返回其结果**；
/// - 三条下钻面（`execution_detail` / `proposal_detail` / `observation_settings`）
///   以及其它任何路径（`/bundle`、`/task`、页面内部路由……）→ `false`；
/// - 闭包抛异常 → 吞掉，返回 `false`（异常文本可能带用户正文，不外泄）。
///
/// [push] 对底栏项无意义：底栏是「换一个常驻页」，不是压栈。保留这个参数是为了
/// 与 `DshNavigator` 签名一致，push 与 go 在这里**同义**。
Future<bool> shellNavigate(String route, {required bool push}) async {
  final String wire = normalizeShellRoute(route);
  if (wire.isEmpty) return false;
  final ShellNavigationHandle? handle = _handle;
  if (handle == null) return false;
  // 下钻面先判：它们不是底栏项，绝不能借底栏回调切过去。
  if (PartnerRouteTable.isDrilldownWire(wire)) return false;
  if (!PartnerRouteTable.isPersistentWire(wire)) return false;
  try {
    return await handle.selectWire(wire);
  } catch (_) {
    return false;
  }
}

/// `dshpartner.pop` 的实现。
///
/// 口径（任务书 §二 定死）：
///
/// - 未登记导航能力 → `false`；
/// - 内层没有可退的页 → `false`（**不许退到底**：根上退栈会把 App 退到桌面）；
/// - 否则退一层并返回其结果；抛异常吞掉返回 `false`。
Future<bool> shellPop() async {
  final ShellNavigationHandle? handle = _handle;
  if (handle == null) return false;
  bool canPop;
  try {
    canPop = handle.canPopInner();
  } catch (_) {
    return false;
  }
  if (!canPop) return false;
  try {
    return await handle.popInner();
  } catch (_) {
    return false;
  }
}

/// `dshpartner.currentRoute` 读的路由：由 `AppShell` 的内层路由探针发布。
String? get shellCurrentRoute => routeProbeState.currentRoute;
