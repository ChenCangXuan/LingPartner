/// 内部页面的返回拦截（契约 `07` §7.15 第 2 条「五个按钮随时可达」的
/// 返回侧对应物；用户 2026-11-09 真机实测反馈第 8 条）。
///
/// ## 用户原话
///
/// > 「一个二级菜单，用了手机端最常见的返回按键、返回手势，一返回直接退出
/// > 软件了。我的天啊，你连内置的返回拦截都不做吗？这种基础的操作也要我
/// > 一个一个教吗？」
///
/// 随后明确范围：**软件内部任何进入的页面，返回都不应该退出应用**。
///
/// ## 为什么修前一定复现（机制，不是猜测）
///
/// 本工程的主界面是 `AppShell` 里的**嵌套 `Navigator`**（`app_shell.dart`，
/// 为的是让全屏页止于底部导航栏上缘，契约 §7.17 第 1 条）。
///
/// 而 Android 的系统返回键路径是：
///
/// ```
/// 系统返回 → PlatformChannel 'popRoute' → WidgetsApp.didPopRoute()
///          → **根 Navigator**.maybePop()
/// ```
///
/// 它**只问根 Navigator**（`WidgetsBindingObserver.didPopRoute` 的默认实现）。
/// 嵌套 Navigator 的当前路由、以及挂在那些路由上的 `PopScope`，**都不在这条
/// 路径上**：
///
/// - `AppShell` 的嵌套 Navigator 里只有一条根路由（页面自身），`maybePop()`
///   返回 false；
/// - 根 Navigator 同样只有一条路由（`MaterialApp.home` = `HomeShell`），
///   它的 popEntries 里没有任何东西说自己能消费返回；
/// - 于是 `didPopRoute` 返回 false → **Android 侧 finish 掉 Activity**。
///
/// 这就是「二级页按返回直接退出应用」的完整成因。修前 `SettingsHost`
/// 确实写了一个 `PopScope(canPop: false)`——但它挂在**嵌套 Navigator 的路由**
/// 上，系统返回根本不会问到它。**写了等于没写。**
///
/// ## 修法：三层收口
///
/// 1. **根路由不再可退**：`AppShell` 用 `canPop: false` 的 `PopScope` 兜住，
///    系统返回一律先交给我们，Activity 永远不会因为返回而 finish。
/// 2. **页面自己申报**：有些「页面」不是路由——设置 hub↔二级页是
///    `IndexedStack` 式状态切换、清单抽屉是自绘面板、记录页「笔记/资料库」
///    是页内切换、资料库多选是页内临时态。它们实现 [BackHandler] 并注册到
///    本文件，按**后进先出**顺序被询问，谁先消费谁生效。
/// 3. **嵌套 Navigator 最后**：注册表里没人消费，`AppShell` 才退内层路由栈
///    （任务表单、资料库详情、设置页内部 push 出来的页面）。
///
/// 顺序是「页面级临时态 → 路由栈」，不是反过来。用户在多选态、抽屉或二级页里
/// 按返回，语义是「收起这层」，不是「离开这一页」。修前 `SelectionModePopScope`
/// 用 `PopScope(canPop: false)` 硬挡路由 pop 想达到的就是这个效果——现在不需要
/// 挡了：注册表排在路由栈前面，自然先被问到。
///
/// 只有全都没人消费（即：停在某个一级页的根部、且没有张开的面板）时，
/// 才走「再按一次退到后台」——那是 Android 上唯一不会让用户误退的形态。
///
/// ## 为什么同一条路由只能有一个 PopScope（2026-11-12）
///
/// `ModalRoute` 的 `_popEntries` 是个 Set，`onPopInvokedWithResult` 会
/// **广播给每一个**注册者（`routes.dart`）。`AppShell` 的根 `PopScope` 挂在
/// `shellPage_root` 这条路由上，而设置二级页、资料库多选曾经也各自挂了
/// `PopScope(canPop: false)` 在**同一条路由**上——一次返回，两个消费者都跑：
/// 二级页退回 hub，同时根 `PopScope` 继续往下走到「再按一次」的提示。
/// 用户看到的是「返回既回了上一层，又弹出一张莫名其妙的提示卡」。
///
/// 所以纪律是：**同一条路由上只留 `AppShell` 那一个 `PopScope`**，
/// 其余一律改成注册 [BackHandler]。
///
/// ## 为什么必须过滤「不可见的页面」（2026-11-12）
///
/// `AppShell` 的五个一级页进同一个 `IndexedStack` 保活，切走不销毁——
/// 于是**五个页面同时注册在本文件里**，而注册表不区分谁在屏幕上。
/// `dispatch()` 会问到当前根本看不见的页面，它的 `handleBack()`
/// 又会去改**进程级全局态**（`SwipeActionCard.anyExpanded` 是 static、
/// `selectionModeProvider('task_board')` 是 family 单例），
/// 结果是：用户在 A 页按返回，B 页的临时态被静默清掉，A 页毫无反应。
///
/// 实测形态：在设置里进到二级页，切回清单 tab，按返回——
/// 返回被「不可见的设置页」吃掉（它把 `_page` 置空），清单页什么都不发生。
///
/// 所以 [BackHandler] 带一个 [BackHandler.isBackReachable]，由
/// [BackHandlerMixin] 在每次依赖变化时刷新，取两个信号的交集：
///
/// - `Visibility.of(context)`：`IndexedStack` 给每个孩子插 `_VisibilityScope`，
///   未选中的 tab 里所有页面的该值为 false；
/// - `ModalRoute.of(context)?.isCurrent`：被 push 出来的页面盖住的一级页
///   在路由层已经不是「当前页」，它上面的临时态（抽屉、多选）不该被问到。
///
/// `dispatch()` 跳过不可达的注册者。
library;

import 'package:flutter/material.dart';

/// 一个能消费「返回」的内部页面。
///
/// 实现方只在**自己能吃掉这次返回**时返回 true。返回 false 表示「我这里
/// 没有可退的东西」，调度会继续问下一个。
abstract class BackHandler {
  /// 消费一次返回。true = 已处理，不要再上抛。
  bool handleBack();

  /// 当前是否「能被返回键问到」。
  ///
  /// 默认 true（裸泵、无路由、无 IndexedStack 的测试环境都按可达处理）。
  /// 保活的页面必须覆写成真实可见性，见 [BackHandlerMixin]。
  bool get isBackReachable => true;
}

/// 返回调度器（进程级单例）。
///
/// **为什么是单例而不是 `InheritedWidget`**：返回事件从平台侧进来，
/// 起点是 `AppShell`（根路由），而需要申报的页面分散在嵌套 Navigator 的
/// 子树里。用祖先链下发会把「谁能消费返回」变成一次跨 5 层的构造参数传递，
/// 而它本质上是**栈式**的（最近的页面先答），用注册表正好。
class BackDispatcher {
  BackDispatcher._();

  static final BackDispatcher instance = BackDispatcher._();

  /// 已注册的页面，**后注册的排在后面**（更近，先被询问）。
  final List<BackHandler> _handlers = <BackHandler>[];

  /// 当前注册数（供测试与诊断断言，不参与业务判断）。
  int get handlerCount => _handlers.length;

  void attach(BackHandler handler) {
    if (_handlers.contains(handler)) return;
    _handlers.add(handler);
  }

  void detach(BackHandler handler) => _handlers.remove(handler);

  /// 从最近的页面往回问。返回 true 表示有人消费了。
  ///
  /// 不可达（所在 tab 未选中 / 被压栈页盖住）的注册者直接跳过：
  /// 它的临时态属于另一个页面，不该被这一次返回清掉。
  bool dispatch() {
    // 复制一份再遍历：`handleBack` 里可能触发页面重建 / 注销。
    for (final BackHandler handler in _handlers.reversed.toList()) {
      if (!handler.isBackReachable) continue;
      if (handler.handleBack()) return true;
    }
    return false;
  }

  /// 仅测试用：清空注册表（widget 测试之间不残留上一个用例的页面）。
  @visibleForTesting
  void resetForTest() => _handlers.clear();
}

/// 给 `State` 用的便捷混入：自动在 `initState`/`dispose` 注册与注销，
/// 并在依赖变化时刷新 [isBackReachable]。
///
/// 用法：
/// ```dart
/// class _FooState extends State<Foo> with BackHandlerMixin {
///   @override
///   bool handleBack() { ... }
/// }
/// ```
mixin BackHandlerMixin<T extends StatefulWidget> on State<T>
    implements BackHandler {
  bool _backReachable = true;

  @override
  bool get isBackReachable => _backReachable;

  @override
  void initState() {
    super.initState();
    BackDispatcher.instance.attach(this);
  }

  /// 刷新可达性。`Visibility.of` 与 `ModalRoute.of` 都会注册依赖，
  /// 切 tab（`IndexedStack` 换 index）与压栈/退栈都会把这里重新跑一遍。
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final bool visible = Visibility.of(context);
    final bool onTopRoute = ModalRoute.of(context)?.isCurrent ?? true;
    _backReachable = visible && onTopRoute;
  }

  @override
  void dispose() {
    BackDispatcher.instance.detach(this);
    super.dispose();
  }
}
