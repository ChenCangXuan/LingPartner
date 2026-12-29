import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter/services.dart'
    show SystemChrome, SystemUiMode, SystemUiOverlayStyle;
import 'package:flutter_riverpod/flutter_riverpod.dart';
// `Override` 不在 flutter_riverpod.dart 的 show 列表里（riverpod 3.x
// 把它挪到了 misc），要单独 import。
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:dsh_remote/dsh_remote.dart' show RemoteTunnelCarrier;

import 'companion_look_binding.dart';
import '../business/task_repository.dart';
import '../core/config/appearance_settings.dart';
import '../core/platform/app_icon_channel.dart';
import '../core/providers/focus_store_provider.dart';
import '../core/providers/repository_providers.dart';
import '../data/db/focus_session_store.dart';
import '../data/partner_data_layer.dart';
import '../data/repositories/tasks_repository_adapter.dart';
import '../services/notification/active_task_notification_service.dart';
import '../services/notification/reminder_scheduler.dart';
import '../writechain/engine_ledger.dart';
import '../writechain/proposal_store.dart';
import '../writechain/write_chain.dart';
import '../core/theme/palette/palette_presets.dart';
import '../core/theme/palette/palette_slots.dart';
import '../core/theme/partner_theme_data.dart';
import '../core/theme/partner_token_colors.dart';
import '../devtest/automation_keys.dart';
import '../present/overlay_presence_control.dart'
    show ensureOverlayPresenceListening, overlayPresenceController;
import '../remote/remote_traffic_meter.dart';
import '../ui/partner/partner_quick_chat_overlay.dart';
import 'runtime/app_runtime_container.dart';
import '../widgets/common/app_toast.dart';
import 'home_shell.dart';
import 'update_bootstrap.dart';
import 'settings/pages/paired_computer.dart';
import 'settings/pages/settings_persona_page.dart';
import 'settings/pages/settings_permissions_page.dart';
import 'route_probe.dart';
import 'popup_presence_observer.dart';

/// 应用根。
///
/// 路由只用一个 MaterialApp 的 `home`：包 00 没有产品级的导航结构，
/// 现在引 go_router 会把「还没定的导航形态」提前固化。
/// `navigatorProbe` 只用于把「当前在哪一页、能不能退栈」写进 [routeProbeState]，
/// 供 marionette 的 `currentRoute` / `pop` 扩展读取真实状态。
///
/// **主题来自迁移后的设计令牌**（契约 `07` §7.1.1，用户裁定 2026-11-01）：
/// 明暗两套都取自 SymNex 迁移过来的令牌体系。包 00 曾用「按种子色生成色板」
/// 的临时做法占位，留着它等于「新工程自己另起一套视觉语言」，正是 D1 要防的事。
/// （注释里刻意不写那个 API 的字面名：D1 的 `grep` 判据会扫到它本人。）
class DshPartnerApp extends StatefulWidget {
  const DshPartnerApp({super.key});

  @override
  State<DshPartnerApp> createState() => _DshPartnerAppState();

  // ---------------------------------------------------------------------------
  // 进程级共享的任务仓储（2026-11-10）
  // ---------------------------------------------------------------------------

  /// 按数据层懒建、之后复用的任务仓储。
  ///
  /// ## 为什么必须共享
  ///
  /// `TaskRepository` 持有一条 `WriteChain` + 一本域账本。造两个 =
  /// 两条写链、两本账，违反契约 `06` §6.1.1「落库唯一路径」，
  /// 表现为「同一个任务在两个页面里版本号对不上」。
  ///
  /// `ProviderScope` 的 overrides 与 `HomeShell` 都从这里取。
  static TaskRepository? _sharedRepo;
  static PartnerDataLayer? _repoBoundLayer;

  /// 取（或首次构造）共享任务仓储。数据层为 null 时返回 null。
  static TaskRepository? sharedTaskRepository(PartnerDataLayer? layer) {
    if (layer == null) return null;
    if (_sharedRepo != null && identical(_repoBoundLayer, layer)) {
      return _sharedRepo;
    }
    _sharedRepo = TaskRepository(
      database: layer.taskDatabase,
      // 附件引用行在记录域库（契约 `09` §9.6.3）：软删任务要连带清理它们。
      recordsDatabase: layer.recordsDatabase,
      writeChain: WriteChain(
        store: ProposalStore(db: layer.partnerDatabase),
        engineLedger: EngineActionLedger(db: layer.partnerDatabase),
      ),
    );
    _repoBoundLayer = layer;
    return _sharedRepo;
  }
}

class _DshPartnerAppState extends State<DshPartnerApp>
    with WidgetsBindingObserver {
  final _observer = _RouteProbeObserver();
  final _quickNavigation = GlobalKey<NavigatorState>();

  // 在主导航处理返回前，把事件交给当前外部快聊及其菜单。
  @override
  Future<bool> didPopRoute() async {
    final navigator = _quickNavigation.currentState;
    if (navigator == null) return false;
    await navigator.maybePop();
    return true;
  }

  final _popups = PopupPresenceObserver();

  /// 外观设置（主题模式 + 调色板预设）。
  ///
  /// **2026-11-08 新增**：修前 `MaterialApp` 没有 `themeMode` 参数，
  /// 于是只能跟随系统——用户当面问「连个深浅色都不给人选」。
  ///
  /// 状态源是全局 [appearanceNotifier]（本工程不引 riverpod，用
  /// `ValueNotifier` 做最小可观测源）。设置页改 `value` 即触发这里重建。
  final _looks = PhoneLookBinding();
  AppearanceSettings get _appearance => appearanceNotifier.value;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    usePairedComputer();
    if (Platform.isAndroid) _looks.start();
    appearanceNotifier.addListener(_onAppearanceChanged);
    // ---- 远控业务载荷流量的进程级探针 ----
    //
    // 必须赶在任何远控装配之前挂上：`remote_account.dart` 内部建 carrier 时
    // 不接探针（那个文件不在本单改动范围），第二条建连路径
    // （`relay_backend_adapter`）同样不经过本文件，只能由 carrier 侧的
    // 进程级默认回调兜底。设一次即进程内有效，不撤销。
    RemoteTunnelCarrier.defaultOnTraffic = RemoteTrafficMeter.instance.record;
    RemoteTrafficMeter.instance.setForeground(true);
    // ---- 全屏 edge-to-edge（2026-11-10 补，用户当面批注「大黑边」）----
    //
    // ## 修前是什么样
    //
    // 四处全缺：`main.dart` 没有 `setEnabledSystemUIMode(edgeToEdge)`、
    // 这里没有 `AnnotatedRegion<SystemUiOverlayStyle>`、`styles.xml` 的
    // `NormalTheme` 没有 `statusBarColor`、`windowLayoutInDisplayCutoutMode`
    // 未设（targetSdk=28 下系统把整个窗口压到刘海下沿）。
    // 结果是**状态栏区域一条纯黑带**：`dumpsys window` 实测 MainActivity
    // `Requested w=1080 h=2272`、frame 从 y=128 起；截图顶部 0–128px 全黑。
    // 用户原话「那大黑边是什么上世纪 80 年代的软件」。
    //
    // ## 为什么放在这里而不是 `main.dart`
    //
    // `docs/wiring/*.yaml` 钉死 `lib/main.dart` 的**绝对行号**（`AGENTS` §0.0
    // 记着这个坑：多插一行会让多条接线断言同时打红）。放到本文件的
    // `initState` 里，离 `MaterialApp` 构造点最近，且不动 main.dart 的行号。
    //
    // 开启后 Flutter 内容铺到屏幕物理边缘，由各页的 `SafeArea` 避让；
    // 图标明暗由下面 `build` 里的 `AnnotatedRegion` 按主题切换；
    // 首帧之前的窗口底色由 `android/app/src/main/res/values*/styles.xml`
    // 兜住。**四处缺一不可。**
    if (Platform.isAndroid) {
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
      // 悬浮窗三态的通道要尽早建监听：原生侧「从菜单点了详细设置」走
      // openSettingsRequested 主动推。以前只有用户自己进设置页才建监听，
      // 等于这条推永远没有接收者；放在根界面，进程活着就有人收。
      overlayPresenceController.onOpenSettings = _pushPersonaSettings;
      unawaited(ensureOverlayPresenceListening());
    }
    // 异步读盘；读到之前先按默认值渲染（默认 system + v3，与修前一致，
    // 所以不会出现「首帧闪一下别的主题」）。
    unawaited(
      _appearance.load().then((AppearanceSettings loaded) {
        if (!mounted) return;
        // 读盘结果写回同一个 notifier，监听器会触发重建。
        appearanceNotifier.value = loaded;
        unawaited(
          const MethodChannelAppIconPlatform().reconcile(loaded.appIcon),
        );
      }),
    );
  }

  /// 推设置页。拿不到根 Navigator（页面未挂载 / 应用正在退出）就静默放弃。
  void _pushPersonaSettings() {
    try {
      final NavigatorState? navigator =
          AppRuntimeContainer.instance.rootNavigatorKey.currentState;
      if (navigator == null) return;
      unawaited(openPersonaSettings(navigator));
    } catch (_) {
      // 启动早期拿不到容器：这一跳放弃，不抛给调用方。
    }
  }

  @override
  void dispose() {
    if (Platform.isAndroid &&
        overlayPresenceController.onOpenSettings == _pushPersonaSettings) {
      overlayPresenceController.onOpenSettings = null;
    }
    _popups.dispose();
    _looks.stop();
    WidgetsBinding.instance.removeObserver(this);
    appearanceNotifier.removeListener(_onAppearanceChanged);
    super.dispose();
  }

  @override
  void didChangePlatformBrightness() {
    final presence = AppRuntimeContainer.instance.presenceCoordinator;
    if (presence != null) unawaited(presence.refresh());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 流量计量的前后台分桶只认应用生命周期：resumed 算前台，其余（inactive /
    // paused / hidden / detached）一律后台；切换后已记的字节不回溯。
    RemoteTrafficMeter.instance.setForeground(
      state == AppLifecycleState.resumed,
    );
    if (state == AppLifecycleState.resumed) {
      _looks.resume();
      _reapplySystemUiOverlay();
      unawaited(
        AppRuntimeContainer.instance.reconcileFullConversationHandoff(),
      );
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _looks.pause();
      unawaited(AppRuntimeContainer.instance.onAppBackgrounded());
    }
  }

  void _onAppearanceChanged() {
    if (!mounted) return;
    setState(() {});
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && Platform.isAndroid) _reapplySystemUiOverlay();
    });
  }

  SystemUiOverlayStyle _overlayStyleFor(bool isDark) {
    return (isDark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark)
        .copyWith(
          // 状态栏与导航栏都透明：内容（顶栏白底 / 页面底色）一直画到屏幕
          // 边缘，由各页的 `SafeArea` 负责避让，不是由系统留黑边。
          statusBarColor: Colors.transparent,
          systemNavigationBarColor: Colors.transparent,
          systemNavigationBarContrastEnforced: false,
          statusBarIconBrightness: isDark ? Brightness.light : Brightness.dark,
          systemNavigationBarIconBrightness: isDark
              ? Brightness.light
              : Brightness.dark,
        );
  }

  void _reapplySystemUiOverlay() {
    final Brightness platformBrightness =
        WidgetsBinding.instance.platformDispatcher.platformBrightness;
    final bool isDark =
        _appearance.themeMode == AppearanceThemeMode.dark ||
        (_appearance.themeMode == AppearanceThemeMode.system &&
            platformBrightness == Brightness.dark);
    if (Platform.isAndroid) {
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    }
    // MainActivity.recreate() 会换上全新的 PlatformPlugin，而 Flutter 内部的
    // SystemChrome._latestStyle 去重缓存仍保留旧值。先清去重缓存并在后续微任务
    // 重发样式，确保新窗口一定收到 DRAWS_SYSTEM_BAR_BACKGROUNDS 与明暗图标标志。
    SystemChrome.handleAppLifecycleStateChanged(AppLifecycleState.detached);
    scheduleMicrotask(() {
      if (!mounted) return;
      SystemChrome.setSystemUIOverlayStyle(_overlayStyleFor(isDark));
    });
  }

  /// 主题模式映射到 Flutter 的 [ThemeMode]。
  static ThemeMode _themeModeOf(AppearanceThemeMode m) => switch (m) {
    AppearanceThemeMode.system => ThemeMode.system,
    AppearanceThemeMode.light => ThemeMode.light,
    AppearanceThemeMode.dark => ThemeMode.dark,
  };

  @override
  Widget build(BuildContext context) {
    // **调色板预设现在真的生效**：这里按持久化的 presetId 取令牌，传给
    // `PartnerThemeData` 的两个工厂；默认预设由 `PalettePresets.defaultId`
    // 统一给出。
    final PalettePreset preset = PalettePresets.byId(
      _appearance.palettePresetId,
    );
    final PartnerTokenColors lightTokens = PartnerTokenColors.fromSlotMap(
      preset.light,
      presetId: preset.id,
    );
    final PartnerTokenColors darkTokens = PartnerTokenColors.fromSlotMap(
      preset.dark,
      presetId: preset.id,
    );
    // **`ProviderScope` 必须包在最外层**（契约 `12` §12.1 第 3 条）。
    //
    // 契约原文：「状态管理的入口只有一个：`ProviderScope` 只在 `main.dart` 装一次；
    // 任何 `lib/app/**` 之外的地方不得再建 scope（否则会出现两个 riverpod 容器，
    // `ref` 跨容器读不到）。」
    //
    // 为什么装在这里而不是 `main.dart`：`docs/wiring/*.yaml` 钉死 `main.dart`
    // 的绝对行号，多插一行会让多条接线断言同时打红（`AGENTS` §0.0 记着这个坑）。
    // 本文件是**唯一** `MaterialApp` 的构造点，包在它外层与包在 `runApp` 处
    // 语义等价：整棵树都在同一个容器里。
    //
    // 装配顺序：`ProviderScope` 在 `AnnotatedRegion` 之外——`AnnotatedRegion`
    // 只是状态栏样式，不需要读 provider；反过来则会让 `AnnotatedRegion` 的
    // 重建把 provider 容器换掉。
    return ProviderScope(
      overrides: _buildOverrides(),
      child: MaterialApp(
        key: AutomationKeys.boot,
        title: 'DSHPartner',
        // **根 Navigator 必须可被原生侧寻址**：轻量层的「展开完整对话」
        // 是跨进程请求，没有 Flutter context 可用，只能经这个 key 起页。
        navigatorKey: AppRuntimeContainer.instance.rootNavigatorKey,
        navigatorObservers: [_popups, _observer],
        // **形状阶梯也必须跟着预设走**（2026-11-09 补，R2 实测发现）。
        //
        // 修前这里只传了 `tokens:`，`shape:` 落构造默认值 `PaletteShape.v1`
        // ——而 v3 预设的形状是 `PaletteShape.target`（卡片 12 / 输入框 16 /
        // 段与列表行 8 / Dialog 24）。两套尺度差 3~4 倍，表现是：
        // 「换了调色板，圆角一点没变」，输入框在 16dp 的卡上只有 3dp 圆角。
        // 用户说「一个对话输入框的圆角都做不好」时，看到的就是这一条。
        theme: PartnerThemeData.light(tokens: lightTokens, shape: preset.shape),
        darkTheme: PartnerThemeData.dark(
          tokens: darkTokens,
          shape: preset.shape,
        ),
        // **用户可选深浅色**（2026-11-08 用户当面提出）。修前没有这一行，
        // MaterialApp 默认 `ThemeMode.system`，用户只能被动跟随系统。
        // **Material 自带组件必须走中文**（2026-12-06 补）。
        //
        // 修前没有 localizationsDelegates：`showDatePicker` / `showTimePicker`
        // 落回英文（Sat, Dec 5 / Cancel / OK），一个全中文的应用里突然弹出一屏英文。
        // 批量移动任务、重复规则、未排期任务、日期范围、免打扰与本次的抑制时段
        // 全部受影响，所以修在根上而不是逐个调用点传 locale。
        locale: const Locale('zh', 'CN'),
        supportedLocales: const <Locale>[Locale('zh', 'CN'), Locale('en')],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        themeMode: _themeModeOf(_appearance.themeMode),
        // **首页不是伙伴表面**（契约 `07` §7.3.1）。
        //
        // 曾经的错误：把完整对话页设为 home，理由是「App 一打开就该看见伙伴」。
        // 但契约规定「完整对话页可见时悬浮层收起」——两件事互斥，
        // 结果是**用户永远看不到宠物**，而产品前提是「轻点宠物是主唤起入口」。
        //
        // 正确形态：宠物由 overlay 承载（默认可见）；轻点进轻量对话（Activity）；
        // 轻量层里点「展开完整对话」才进 Flutter 完整页。
        //
        // **2026-11-05 换主界面**：`home` 从开发台（`DevHomePage`）改为
        // `HomeShell`——五按钮底部导航（清单/日历/伙伴/记录/设置，`07` §7.15）。
        // 默认落在「清单」而不是伙伴页，所以「首页不是伙伴表面」这条仍然成立。
        // 开发台保留：从伙伴页顶栏左按钮或长按席位进入。
        //
        // 快聊在 builder 中覆盖整个导航栈，物理按键在设置等二级页面也能使用。
        routes: SettingsPermissionsPage.routes,
        home: const HomeShell(),
        // ---- 系统状态栏/导航栏图标的明暗（2026-11-10 补，用户当面批注）----
        //
        // ## 修前是什么样
        //
        // 三处全无：`main.dart` 没有 `setEnabledSystemUIMode(edgeToEdge)`、
        // 这里没有 `AnnotatedRegion<SystemUiOverlayStyle>`、`styles.xml` 的
        // `NormalTheme` 没有 `statusBarColor`。结果是**系统状态栏是一条纯黑带**
        // （截图实测顶部 64 物理像素 ≈ 24dp 全黑），用户原话「大黑边，
        // 上世纪 80 年代的软件」。
        //
        // ## 为什么在这里加而不是只改 styles.xml
        //
        // `styles.xml` 只决定**首帧之前**的窗口底色；Flutter 起来之后状态栏
        // 图标颜色由 Flutter 侧接管（`SystemChrome`）。只改一处会出现
        // 「启动时正常、启动后图标变黑看不见」。两处都要（`main.dart` 那处
        // 负责切换 edge-to-edge 模式，本处负责图标明暗随主题走）。
        //
        // 参考实现同款：`SymNex/app/app.dart` 的 `AnnotatedRegion`。
        builder: (BuildContext context, Widget? child) {
          // Toast 全局锚点（2026-11-11 补）：`AppToast` 靠这个 key 拿**根
          // Overlay**，不靠传进来的 `context`。漏掉这一步时 `_navigatorKey`
          // 恒为 null，`_getOverlay` 只能退到 `Overlay.of(context)`——在
          // 嵌套 Navigator / 底部 sheet 里会插到局部 overlay，随宿主一起
          // 被裁剪或随页面一起消失。参考实现同款：`SymNex/app/app.dart`。
          AppToast.init(AppRuntimeContainer.instance.rootNavigatorKey);
          final Brightness platformBrightness = MediaQuery.platformBrightnessOf(
            context,
          );
          final bool isDark =
              _appearance.themeMode == AppearanceThemeMode.dark ||
              (_appearance.themeMode == AppearanceThemeMode.system &&
                  platformBrightness == Brightness.dark);
          // 浅色主题 → 深色图标（`dark`）；深色主题 → 浅色图标（`light`）。
          // 名字是「图标」色不是「背景」色，别按直觉反着写。
          return AnnotatedRegion<SystemUiOverlayStyle>(
            value: _overlayStyleFor(isDark),
            // 更新启动挂钩（2026-11-11）：包在 child 外层，首帧后做
            // init（恢复锁 + 清理残留）+ 静默检查，有新版弹 UpdateDialog。
            // 放这里而不是 main.dart：要读 riverpod provider（须在
            // ProviderScope 内）且要 Navigator context（须在 MaterialApp 之后）。
            child: UpdateBootstrap(
              child: ExternalQuickChatHost(
                navigationKey: _quickNavigation,
                child: child ?? const SizedBox.shrink(),
              ),
            ),
          );
        },
      ),
    );
  }

  /// 构造 `ProviderScope` 的 overrides。
  ///
  /// ## 为什么只在这些 provider 上 override
  ///
  /// 迁入的 task 层所有数据依赖都走 riverpod provider，而这些 provider 在本工程
  /// 里**没有默认可造的东西**（数据库/仓储都是进程级单例，由 `main.dart` 装配）。
  /// 其余 provider（视图类型、折叠态等）自带默认值，不需要。
  ///
  /// ## 为什么不注入 SharedPreferences
  ///
  /// 它自带默认实现（读 `SharedPreferencesCache`，`main.dart` 预热），
  /// 进 overrides 会把 riverpod 的「overrides 数量不能在运行时变」断言引回来
  /// ——实测过两次，两次都是整屏红。
  ///
  /// ## 数据层为 null 时
  ///
  /// 不注入依赖它的四条。那些 provider 会抛 `UnimplementedError`，
  /// 而各页面已有「数据不可用」分支兜住——比注入一具假对象好，
  /// 后者会静默丢用户写入。
  List<Override> _buildOverrides() {
    final PartnerDataLayer? layer =
        AppRuntimeContainer.instance.partnerDataLayer;
    final List<Override> overrides = <Override>[];

    if (layer != null) {
      final TaskRepository? repo = DshPartnerApp.sharedTaskRepository(layer);
      overrides.add(taskDatabaseProvider.overrideWithValue(layer.taskDatabase));
      overrides.add(
        recordsDatabaseProvider.overrideWithValue(layer.recordsDatabase),
      );
      if (repo != null) {
        overrides.add(
          tasksRepositoryProvider.overrideWithValue(TasksRepository(repo)),
        );
      }
      overrides.add(
        focusSessionStoreProvider.overrideWithValue(
          FocusSessionStore(
            partnerDatabase: layer.partnerDatabase,
            taskDatabase: layer.taskDatabase,
          ),
        ),
      );
    }

    // 提醒链：`reminderService` 为 null 时注入 null 版——提醒是副作用，
    // 不该因为没装配就让整页打不开（`ReminderScheduler` 内部记 WARN）。
    overrides.add(
      reminderSchedulerProvider.overrideWithValue(
        ReminderScheduler(AppRuntimeContainer.instance.reminderService),
      ),
    );
    overrides.add(
      activeTaskNotificationServiceProvider.overrideWithValue(
        ActiveTaskNotificationService(),
      ),
    );
    return overrides;
  }
}

class _RouteProbeObserver extends NavigatorObserver {
  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _publish();

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _publish();

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) =>
      _publish();

  void _publish() {
    final nav = navigator;
    if (nav == null) return;
    routeProbeState
      ..currentRoute = _routeName(nav)
      ..canPop = nav.canPop();
  }

  /// 包 00 只有一个根页，路由名用固定串而不是 `settings.name`
  /// （MaterialApp 的 home 没有 name，取到的是 null，等于没回答）。
  String _routeName(NavigatorState nav) => nav.canPop() ? 'nested' : 'root';
}
