import 'dart:async';

import 'package:flutter/material.dart';

import '../core/extensions/context_extension.dart';
import '../core/shell/shell_chrome_signal.dart';
import '../widgets/common/partner_navigation.dart';
export '../widgets/common/partner_navigation.dart' show AppNavItem;
import '../core/theme/app_icon_size.dart';
import '../core/theme/app_icons.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/app_top_bar_geometry.dart';
import 'runtime/app_runtime_container.dart';
import '../present/backup_scheduler.dart';
import '../present/host_launcher.dart';
import '../present/net_diff_startup.dart';
import '../widgets/common/app_toast.dart';

import 'package:dshpartner/widgets/common/partner_directory.dart';

import 'shell_directory.dart';
import 'back_dispatcher.dart';
import 'navigation_bridge.dart';
import 'route_probe.dart';
import 'popup_presence_observer.dart';

/// 内层嵌套 Navigator 遮挡感知混入：挂载到 `AppShell.innerRouteObserver`，
/// 压入二级页时触发 `onInnerRouteCoveredChanged(true)`，弹回时触发 `false`。
mixin InnerRouteVisibilityMixin<T extends StatefulWidget> on State<T>
    implements RouteAware {
  ModalRoute<void>? _subscribedInnerRoute;

  bool get observeInnerRouteVisibility => true;

  void onInnerRouteCoveredChanged(bool covered);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!observeInnerRouteVisibility) return;
    final ModalRoute<void>? route = ModalRoute.of(context);
    if (route != null && !identical(route, _subscribedInnerRoute)) {
      if (_subscribedInnerRoute != null) {
        AppShell.innerRouteObserver.unsubscribe(this);
      }
      _subscribedInnerRoute = route;
      AppShell.innerRouteObserver.subscribe(this, route);
    }
  }

  @override
  void dispose() {
    if (_subscribedInnerRoute != null) {
      AppShell.innerRouteObserver.unsubscribe(this);
      _subscribedInnerRoute = null;
    }
    super.dispose();
  }

  @override
  void didPush() {}

  @override
  void didPop() {}

  @override
  void didPushNext() {
    if (!observeInnerRouteVisibility) return;
    onInnerRouteCoveredChanged(true);
  }

  @override
  void didPopNext() {
    if (!observeInnerRouteVisibility) return;
    onInnerRouteCoveredChanged(false);
  }
}

/// 五页共用一个可移动的前景，导航与正文保留各自的槽位。
/// 目录展开时前景只响应收回。页面和内层导航始终保持挂载。
class AppShell extends StatefulWidget {
  /// 内层嵌套 Navigator 的统一 `RouteObserver`：供 `PartnerConversationPage` 等
  /// 常驻页通过 `RouteAware` 精确感知内层压栈（如 `RemoteWorkbenchPage`、设置二级页），
  /// 彻底消除内层压栈时的 `fullPageVisible` 假阳性。
  static final RouteObserver<ModalRoute<void>> innerRouteObserver =
      RouteObserver<ModalRoute<void>>();

  /// 当前选中的导航 wire（`PartnerRouteTable.persistent` 之一）。
  final String currentWire;

  /// 五个导航项各自的页面（按 wire 索引）。缺项时渲染空态，不崩。
  final Map<String, Widget> pages;

  /// 切换导航项。
  final ValueChanged<String> onSelect;

  const AppShell({
    super.key,
    required this.currentWire,
    required this.pages,
    required this.onSelect,
  });

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  final _directory = GlobalKey<ShellDirectoryState>();
  late final _slots = {
    for (final page in PartnerNavigation.mobile)
      page.wire: DirectorySlot(() {
        if (widget.currentWire == page.wire) _directory.currentState?.open();
      }),
  };

  /// 内容区嵌套 Navigator 的 key。
  ///
  /// ## 为什么要稳定（修前是 `ValueKey('shellNav_$wire')`）
  ///
  /// 修前 key 带 wire，切导航项时整棵子树重建。那条做法的目的是
  /// 「上一个页面 push 出来的子页不残留到新页面下」——但它是**用重建**
  /// 达成这个目的的，代价是：
  ///
  /// - `AppShell` 在返回处理里拿不到内层 Navigator 的 `currentState`
  ///   （每次 build 都是新对象），**系统返回无法退内层路由**；
  /// - 各页的滚动位置与 `AnimationController` 相位一起丢。
  ///
  /// 现在 key 稳定，且**根路由只有一条、内容恒定**（见 build 与 [_buildStack]）：
  ///
  /// ```
  /// Navigator(
  ///   pages: [MaterialPage(key: ValueKey('shellPage_root'), child: IndexedStack(...))],
  ///   onDidRemovePage: ...,   // 根页永不移除
  /// )
  /// ```
  ///
  /// 切导航项只改 `IndexedStack.index`，根路由的 `PageStorage` 桶不换新，
  /// 五个页面的 State 与滚动位置常驻；而 push 出来的子页仍在同一个 Navigator
  /// 里，`canPop` / `maybePop` 都正常可用。切项时由 [_popInnerToRoot] 把
  /// 上一页压着的子页退掉，等价于原来「不留上一页的子页」那条目的。
  final GlobalKey<NavigatorState> _innerNavKey = GlobalKey<NavigatorState>();

  /// 「再按一次返回」的有效窗口。
  ///
  /// 用户裁定（2026-11-11）：一级页根部第一次返回只提示，**窗口内**再按一次
  /// 才退到后台。窗口的意义是让「误触一次」自己过期——不留窗口的话，
  /// 三分钟后再按一次也会被当成「确认退到后台」，那是同一类误触伤害。
  ///
  /// 窗口状态用 [Timer] 自身的存活表示，不另存时间戳：时间戳要再配一个
  /// 可注入的时钟才能在测试里推进，而 `Timer` 在 `tester.pump(3s)` 下真的会到期。
  static const Duration _backgroundWindowDuration = Duration(seconds: 2);

  /// 非 null = 窗口开启中。
  Timer? _backgroundWindow;

  /// 窗口是否还开着（用户刚被提示过一次）。
  bool get _isBackgroundWindowOpen => _backgroundWindow != null;

  /// 关窗：作废未确认的「再按一次」。
  void _closeBackgroundWindow() {
    _backgroundWindow?.cancel();
    _backgroundWindow = null;
  }

  /// 已经打开过的导航项。
  ///
  /// 未打开过的不建子树：`IndexedStack` 会一次性 build 所有 child，而对话页的
  /// `initState` 会发起在场交接（`beginHandoffToFullPage`）——应用刚启动就跑一遍
  /// 等于把悬浮伙伴藏起来。首访即建、之后常驻，让「首次可见」与「子树创建」同步。
  ///
  /// **默认首屏即对话页**，所以冷启首帧必然建出这棵子树——这正是默认首屏
  /// 要「先看见能直接对话的人」所必需的。首帧就建子树带来的交接时序由容器侧
  /// 兜住：`AppRuntimeContainer` 用「三态可见 + 两段式交接」编排，
  /// 保证悬浮伙伴既不会被提前藏掉，也不会与完整对话页同屏。
  final Set<String> _visitedWires = <String>{};

  /// 内层路由探针：把「当前底栏项 + 内层能否退栈」发布到 [routeProbeState]。
  ///
  /// ## 为什么不用 `lib/app/app.dart` 里那个 `_RouteProbeObserver`
  ///
  /// 那个挂在**根** Navigator 上，而根只有一条 home 路由：`canPop` 恒 false、
  /// `currentRoute` 恒 `root`/`nested`。真正装下钻页（任务表单、资料库详情、
  /// 设置二级页）的是本文件的内层 Navigator，`dshpartner.currentRoute` /
  /// `dshpartner.pop` 要取证的正是它。根上那个观测器保留不动（它服务的是
  /// 「App 有没有被压栈」这个另一层语义）。
  final _popups = PopupPresenceObserver();
  late final _InnerRouteProbeObserver _innerRouteProbe =
      _InnerRouteProbeObserver(this);

  /// 交给 `lib/main.dart` 再转给 devtest 的导航能力（契约方向：devtest 读 app）。
  ///
  /// 三个闭包都落在**内层** Navigator 上：根上退栈等于把 App 退到桌面。
  /// `selectWire` 直接复用底栏点击的入口 [_onSelectWire]，所以自动化切换与
  /// 用户手点走的是同一条路径（行为不可能漂移）。
  late final ShellNavigationHandle _navigationHandle = ShellNavigationHandle(
    selectWire: (String wire) async {
      if (!mounted) return false;
      _onSelectWire(wire);
      return true;
    },
    popInner: () async {
      final NavigatorState? inner = _innerNavKey.currentState;
      if (inner == null || !inner.canPop()) return false;
      _popInnerToRoot();
      return true;
    },
    canPopInner: () => _innerNavKey.currentState?.canPop() ?? false,
  );

  @override
  void initState() {
    super.initState();
    _visitedWires.add(widget.currentWire);
    // 登记在发布之前：先让外部拿得到能力，再把当前所在位置播出去。
    attachShellNavigation(_navigationHandle);
    _innerRouteProbe.publish();
    // 仅登记备份单例供设置页展示/手动恢复；定时日界与同日幂等备份统一交由 DayClosePipelineCoordinator。
    unawaited(
      BackupScheduler.ensureStarted(
        layer: AppRuntimeContainer.instance.partnerDataLayer,
        startBoundaryTimer: false,
        runImmediately: false,
      ),
    );
    // 净差观察点③「启动后首次进伙伴域」（契约 04 §4.3.7；G6-3）：进程内只跑一次。
    unawaited(
      ensureNetDiffBaselineOnce(
        layer: AppRuntimeContainer.instance.partnerDataLayer,
      ),
    );
  }

  @override
  void didUpdateWidget(AppShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    _visitedWires.add(widget.currentWire);
    // 切完导航项立刻播一次：内层 Navigator 的 push/pop 不一定会跟着发生，
    // 只靠 observer 会出现「底栏已经切到记录，探针还报上一个 wire」。
    _innerRouteProbe.publish();
    if (oldWidget.currentWire != widget.currentWire) {
      // 切导航项 = 离开当前层级，未确认的「再按一次」随之作废。
      _closeBackgroundWindow();
      // 兜底：[_onSelectWire] 已在内层 Navigator 上退栈；但「从轻量层展开
      // 完整对话」这类**绕过底栏**的切换（HomeShell._onNativeExpandFull）
      // 不经过它，上一页 push 出来的子页会压在新导航项上。这里补一次。
      //
      // 必须排到帧后：didUpdateWidget 在父级 build 期间执行，此时直接
      // popUntil 会在 build 中触发 Navigator 的 setState。
      WidgetsBinding.instance.addPostFrameCallback((_) => _popInnerToRoot());
    }
  }

  @override
  void dispose() {
    _popups.dispose();
    _closeBackgroundWindow();
    // 比对语义注销：重建时新实例先 initState 登记、旧实例后 dispose 注销，
    // 无条件清空会把新登记的那份一起抹掉。
    detachShellNavigation(_navigationHandle);
    super.dispose();
  }

  /// 把内层 Navigator 退到根（**保留根页的状态**）。
  void _popInnerToRoot() {
    final NavigatorState? inner = _innerNavKey.currentState;
    if (inner != null && inner.canPop()) {
      inner.popUntil((Route<dynamic> route) => route.isFirst);
    }
  }

  /// 底栏点击的统一入口：先退内层子页，再切导航项。
  void _onSelectWire(String wire) {
    if (wire != widget.currentWire) {
      _closeBackgroundWindow();
      _popInnerToRoot();
    }
    widget.onSelect(wire);
  }

  @override
  Widget build(BuildContext context) {
    // 底栏收起（多选态）时由本槽替页面让出系统导航栏高度：批量栏住在 body 里，
    // Scaffold 会把被 bottomNavigationBar 消费的 inset 从 body 的 MediaQuery 里
    // 去掉，栏自己读不到安全区（实测 viewPadding 取到 0，内容被系统三键压住）。
    // 这里在 Scaffold 之上取一次真实 inset，槽里用同色色块占位，与批量栏连成一片。
    final double bottomInset = MediaQuery.paddingOf(context).bottom;
    return PopScope(
      // **根路由永不因系统返回而 finish**（契约 `07` §7.15 第 2 条的返回侧；
      // 用户 2026-11-09 真机实测第 8 条）。
      //
      // `canPop: false` 让 `didPopRoute` 一定把事件交给我们：没有这一层时，
      // Android 的系统返回会走「根 Navigator.maybePop() → false →
      // Activity.finish()」，于是**任何内层页面按返回都直接退出应用**。
      // 完整机制与三层收口见 `lib/app/back_dispatcher.dart` 文件头。
      canPop: false,
      onPopInvokedWithResult: (bool didPop, Object? _) {
        if (didPop) return;
        _handleSystemBack(context);
      },
      child: ShellDirectory(
        key: _directory,
        wire: widget.currentWire,
        slots: _slots,
        canOpen: () => !(_innerNavKey.currentState?.canPop() ?? false),
        body: Navigator(
          key: _innerNavKey,
          observers: <NavigatorObserver>[
            _popups,
            _innerRouteProbe,
            AppShell.innerRouteObserver,
          ],
          pages: <Page<dynamic>>[
            // **根的 key 是常量，不带 wire**：切导航项只换 `IndexedStack` 的
            // index，根路由本身不替换。key 带 wire 时每个导航项各有一条根路由，
            // 路由自带的 `PageStorage` 桶随路由一起换新，滚到一半的位置读不回来
            // ——用户原话「每次退出回来都要重新去找刚才的入口在哪」。
            MaterialPage<void>(
              key: const ValueKey<String>('shellPage_root'),
              child: _buildStack(),
            ),
          ],
          // 根页永不移除（上面的 `PopScope(canPop: false)` 已保证系统返回
          // 不会走到这里；这条回调只是满足声明式 API 的必填要求）。
          onDidRemovePage: (Page<dynamic> _) {},
        ),
        // 多选态整体收起底栏（2026-12-06 裁定）：只改显隐，
        // 形状/尺寸/配色/动效一律不动，批量栏独占屏幕底部。
        bar: ValueListenableBuilder<bool>(
          valueListenable: shellNavHidden,
          builder: (context, hidden, child) => hidden
              ? ColoredBox(
                  color: context.tokenColors.surfaceCard,
                  child: SizedBox(height: bottomInset),
                )
              : child!,
          child: AppBottomNavBar(
            currentWire: widget.currentWire,
            onSelect: _onSelectWire,
          ),
        ),
      ),
    );
  }

  /// 五个导航项保活在同一棵 `IndexedStack` 里。
  ///
  /// ## 为什么不是「换 wire 换根页」
  ///
  /// 修前根页 key 带 wire，切导航项 = 整棵子树销毁重建：清单页滚到一半、
  /// 设置页下钻再返回、日历翻到某个月，全部回零。用户原话「每次退出回来都要
  /// 重新去找刚才的入口在哪」。改成常驻后，页面 State 与滚动位置都留在原地。
  ///
  /// 未访问过的项不建子树（见 [_visitedWires]），未选中项由 `IndexedStack`
  /// 自动 `ExcludeFocus` 且不参与命中测试，不可见也不可点。
  Widget _buildStack() {
    final List<AppNavItem> items = AppBottomNavBar.items;
    final int index = items.indexWhere(
      (AppNavItem item) => item.wire == widget.currentWire,
    );
    if (index < 0) return const SizedBox.shrink();
    return IndexedStack(
      index: index,
      // 五个页面都是「撑满可用高度」的 Column（顶栏 + Expanded），
      // 松约束下 Expanded 会拿不到有界高度，必须 expand。
      sizing: StackFit.expand,
      children: <Widget>[
        for (final AppNavItem item in items)
          _visitedWires.contains(item.wire)
              ? DirectoryScope(
                  slot: _slots[item.wire]!,
                  child: widget.pages[item.wire] ?? const SizedBox.shrink(),
                )
              : const SizedBox.shrink(),
      ],
    );
  }

  /// 系统返回的处理顺序（**从近到远**）：
  ///
  /// 1. 页面级 [BackHandler]（抽屉、多选、页内切换、设置 hub↔二级页…）——
  ///    后进先出，且只问**当前可达**的页面（`isBackReachable`：所在 tab
  ///    被选中、且没有被压栈页盖住）；
  /// 2. 嵌套 Navigator 能退栈 → 退栈（任务表单、资料库详情、设置页内部
  ///    push 出来的页面）；
  /// 3. 都消费不了 = 已经在一级页根部（没有页可退）。**第一次只提示，
  ///    窗口内第二次退到后台**。
  ///
  /// ## 为什么页面级申报排在路由栈前面（2026-11-12）
  ///
  /// 用户在多选态、抽屉或二级页里按返回，语义是「收起这层」，不是「离开
  /// 这一页」。修前靠 `SelectionModePopScope` 用 `PopScope(canPop: false)`
  /// 硬挡路由 pop 来表达这个优先级——那是个全局开关，一旦某个页面的
  /// `PopScope` 没及时撤掉，整条路由就再也 pop 不了。
  ///
  /// 注册表本来就有优先级（后进先出），把它放到路由栈前面，优先级就由
  /// 注册顺序表达，不再需要 `canPop: false` 这种全局开关。反过来（先退
  /// 路由栈）会把「用户只想退出多选」变成「用户被退出了整页」。
  ///
  /// ## 第 3 步的口径（用户裁定，2026-11-11）
  ///
  /// 用户原话：「第一次返回不让退出，就应该提示说，再次返回回到桌面，或者
  /// 再次返回退出软件之类的东西，转到后台运行之类的」「1. 后台」。
  ///
  /// 所以落点是**退到后台**（`moveTaskToBack`），不是 finish：
  ///
  /// - 伙伴与远程连接都挂在常驻引擎上（`07` §7.3.1），finish 会把它们一起带走，
  ///   用户只是「先不用了」，不该付这个代价；
  /// - 退到后台后仍在最近任务里，回来是原样，符合「再次返回 = 离开这个应用」
  ///   的直觉；真要结束进程有系统手势与最近任务里划掉。
  ///
  /// 修前这里只弹一句「已在一级页面。用底部导航切换，或从系统手势退出应用。」
  /// 然后什么也不做——用户按十次返回都出不去，这是被投诉的第二个极端。
  ///
  /// 窗口（[_backgroundWindowDuration]）让「误触一次」自己过期：两秒后再按
  /// 会被重新当成第一次提示，不会把三分钟前的那次算成确认。
  void _handleSystemBack(BuildContext context) {
    if (_directory.currentState?.close() ?? false) return;
    // 先问页面自己：多选态、抽屉、设置二级页这些「页内一层」必须先收。
    if (BackDispatcher.instance.dispatch()) return;

    // 页面没有可收的东西，才退内层路由栈（表单 / 详情 / 内部 push 的页）。
    final NavigatorState? inner = _innerNavKey.currentState;
    if (inner != null && inner.canPop()) {
      inner.maybePop();
      return;
    }

    // 已经在一级页根部：没有可退的东西。
    if (_isBackgroundWindowOpen) {
      // 窗口内的第二次返回 = 确认离开。先关窗并撤掉提示，再退后台：
      // 应用已经不在前台，留一张浮卡在屏幕上没有意义。
      _closeBackgroundWindow();
      AppToast.dismiss();
      unawaited(PartnerHostLauncher.moveToBackground());
      return;
    }

    // 第一次返回：开窗 + 提示。用 `hint` 类型而不是 `warning`：
    // `warning`/`error` 不参与同文案去重，连按会叠出多张卡。
    _backgroundWindow = Timer(
      _backgroundWindowDuration,
      _closeBackgroundWindow,
    );
    AppToast.show(
      context,
      message: '再按一次返回，退到后台运行',
      type: ToastType.hint,
      autoDismissDuration: const Duration(milliseconds: 1600),
    );
  }
}

/// 内层 Navigator 的路由探针：把「当前底栏项 + 内层能否退栈」发布出去。
///
/// ## 与 `lib/app/app.dart` 的 `_RouteProbeObserver` 分工
///
/// 那个挂在根 Navigator 上（根只有一条 home），回答的是「App 整体有没有被
/// 压栈」，`currentRoute` 只能是 `root`/`nested`。本类挂在**内层**，回答的是
/// 「现在停在哪一个底栏项、内层有没有下钻页可退」——`dshpartner.currentRoute`
/// 与 `dshpartner.pop` 取证要的就是这一层。
///
/// 只在本文件内使用，故为私有类。
class _InnerRouteProbeObserver extends NavigatorObserver {
  _InnerRouteProbeObserver(this._shell);

  final _AppShellState _shell;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      publish();

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) => publish();

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) =>
      publish();

  /// 写一次探针。
  ///
  /// `currentRoute` 取底栏 wire 名（`checklist` / `calendar` / `conversation` /
  /// `records` / `settings`），不是 `root`/`nested`：自动化要能判断「现在在
  /// 哪一页」，而 `root` 这种答案对五个页面一视同仁，等于没回答。
  ///
  /// Navigator 还没挂上（`initState` 里第一次发布）时 `navigator` 为 null，
  /// `canPop` 记 false：那一刻确实没有可退的页。
  void publish() {
    final NavigatorState? nav = navigator;
    routeProbeState
      ..currentRoute = _shell.widget.currentWire
      ..canPop = nav?.canPop() ?? false;
  }
}

/// 底部五按钮导航栏（自绘；只用图标）。
class AppBottomNavBar extends StatelessWidget {
  /// 当前选中的导航 wire。
  final String currentWire;

  /// 切换回调。
  final ValueChanged<String> onSelect;

  /// 导航栏本体高度（不含系统安全区）。
  ///
  /// 56 是「图标 24 + 上下各 16」的整数档：低于 48 会让命中区不足，
  /// 高于 64 会把内容区压得太狠。
  /// 底部导航栏高度。**与顶栏同源**（`AppTopBarGeometry.barHeight`）：
  /// 修前是裸字面量 56，与顶栏的 56 同值不同源，改一处另一处会漂移。
  static const double barHeight = AppTopBarGeometry.barHeight;

  const AppBottomNavBar({
    super.key,
    required this.currentWire,
    required this.onSelect,
  });

  static const List<AppNavItem> items = PartnerNavigation.mobile;

  @override
  Widget build(BuildContext context) {
    // The foreground Scaffold paints the entire page, including the bottom inset.
    return SafeArea(
      top: false,
      child: SizedBox(
        height: barHeight,
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 316),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
              child: Row(
                children: <Widget>[
                  for (final AppNavItem item in items)
                    Expanded(
                      child: PartnerNavButton(
                        item: item,
                        selected: item.wire == currentWire,
                        onTap: () => onSelect(item.wire),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 内容区内的全屏页骨架：**上起顶栏下缘、下至导航栏上缘**（§7.17 第 1 条）。
///
/// 为什么单独一个类而不是让每个页面自己摆：版面边界是一条**统一约束**，
/// 散在 10 个页面里各写一遍，只有一处写错就整片越界，而越界的表现是
/// 「挡住导航栏」——用户第一眼就能看见。
///
/// 它不含顶栏本身：顶栏由 `AppTopBar` 提供，本类只负责把 body 夹在它下面。
class AppFullPage extends StatelessWidget {
  /// 顶栏（`AppTopBar`）。
  final Widget topBar;

  /// 页面内容。
  final Widget child;

  /// 右下角悬浮按钮（可选）。它落在内容区坐标系里，不越到导航栏上。
  final Widget? floatingActionButton;

  /// 键盘弹出时是否收缩内容区。默认 true。
  final bool resizeToAvoidBottomInset;

  const AppFullPage({
    super.key,
    required this.topBar,
    required this.child,
    this.floatingActionButton,
    this.resizeToAvoidBottomInset = true,
  });

  @override
  Widget build(BuildContext context) {
    // **不用 Scaffold**：外层 `AppShell` 已经是 Scaffold，再包一层会让
    // 内层 Scaffold 在底部再留一次导航栏高度的 inset，内容区被压两遍。
    return Column(
      children: <Widget>[
        topBar,
        Expanded(
          child: Stack(
            children: <Widget>[
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onTap: () => FocusScope.of(context).unfocus(),
                  child: child,
                ),
              ),
              if (floatingActionButton != null)
                Positioned(
                  right: AppSpacing.lg,
                  bottom: AppSpacing.lg,
                  child: floatingActionButton!,
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// 供页面读取导航栏高度（需要手动避让时用）。
///
/// 正常路径不需要它：`AppShell` 的 `bottomNavigationBar` 已经让内容区自动
/// 收束。只有自绘 `Stack` 且 `Positioned.bottom` 写死数字的地方才需要。
double bottomNavBarTotalHeight(BuildContext context) {
  final double safeBottom = MediaQuery.of(context).padding.bottom;
  return AppBottomNavBar.barHeight + safeBottom;
}

/// 顶栏圆形按钮的图标尺寸（统一出口，避免各页面各取一档）。
const double topBarButtonIconSize = AppIconSize.lg;

/// 让「顶栏 + 内容」两件在同一条竖轴上对齐的间距（顶栏下缘到内容首行）。
const double topBarToContentGap = AppSpacing.sm;

/// 顶栏「更多」按钮图标（三点横排）。
const IconData moreButtonIcon = AppIcons.more;

/// 供测试读取：导航项顺序必须与 `PartnerRouteTable.persistent` 一致。
List<String> debugNavWires() => <String>[
  for (final AppNavItem i in AppBottomNavBar.items) i.wire,
];
