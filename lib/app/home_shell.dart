import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../business/notes/notes_workbench_controller.dart';
import '../business/record_repository.dart';
import '../business/task_repository.dart';
import '../core/config/app_version.dart';
import '../core/config/keystore_secret_store.dart';
import '../core/config/model_catalog_cache.dart';
import '../core/config/model_catalog_controller.dart';
import '../core/config/router_settings.dart';
import '../data/partner_data_layer.dart';
import 'runtime/app_runtime_container.dart';
import '../writechain/engine_ledger.dart';
import '../writechain/proposal_store.dart';
import '../writechain/write_chain.dart';
import '../services/file_library/file_storage_service.dart';
import '../services/file_library/original_image_cache.dart';
import 'app.dart';
import 'app_shell.dart';
import 'navigation_bridge.dart' show shellPop;
import '../features/task/presentation/calendar/providers/calendar_providers.dart'
    show TaskDisplayMode;
import '../features/task/presentation/task_board_page.dart';
import 'partner_frontend_scope.dart';
import 'records_page.dart';
import 'settings/settings_host.dart';
import 'settings/settings_index.dart' show SettingsPageId;
import 'settings/settings_jump.dart' show SettingsJump;
import '../widgets/common/app_toast.dart';
import '../widgets/common/selection_mode_controller_legacy.dart';
import '../ui/partner/partner_context_anchor.dart';
import '../ui/partner_conversation_page.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 产品主界面：**五按钮底部导航 + 五个并列页面**（契约 `07` §7.15）。
///
/// ## 与开发台的关系
///
/// `DevHomePage`（包 00 开发自检台）**不是产品界面**，它继续存在、由
/// 伙伴页顶栏左按钮或长按席位进入。主界面是这里——用户打开 App 看到的第一屏。
///
/// ## 五个页面各自怎么装配
///
/// | 导航项 | 页面 | 依赖 |
/// |---|---|---|
/// | 清单 | `TaskBoardPage(displayMode: list)` | `TaskRepository`（+ 记录域、伙伴域库） |
/// | 日历 | `TaskBoardPage(displayMode: calendar)` | 同上 |
/// | 伙伴 | `PartnerConversationPage` | 自取 `partnerDataLayer` 与 Router 配置 |
/// | 记录 | `RecordsPage` | 笔记仓储 + 记录仓储 + 资料库服务 |
/// | 设置 | `SettingsHost` | `RouterSettings`（Keystore） |
///
/// 清单与日历是**同一个页面的两个实例**，靠 `displayMode` 构造参数各钉死
/// 自己的形态（2026-11-12）：它们曾经共用全局 `taskDisplayModeProvider`，
/// 谁最后变为可见谁赢，于是「从设置返回，清单变成日历」。
///
/// ## 数据层未就绪怎么办
///
/// **不渲染空白页**：给一块明确的「数据不可用」提示 + 重试位。空白页会让
/// 用户以为软件坏了，而真相是「数据层自检失败，日志里有 tag=DB 的 ERROR」。
class HomeShell extends StatefulWidget {
  const HomeShell({super.key, this.now});

  /// 注入的「现在」（测试用）。
  final DateTime? now;

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  /// 当前导航项（默认「伙伴」——**首屏直接落对话页**）。
  ///
  /// ## 为什么首屏是对话页而不是清单
  ///
  /// 远控入口就在对话页顶栏右侧的胶囊里，冷启第一眼必须是「能直接对话的人」，
  /// 而不是一列待办：用户打开这个 App 的第一件事通常是想跟伙伴说句话，
  /// 远控也恰恰从对话页发起。清单降为二级入口，从底栏一步可达。
  String _wire = 'conversation';
  bool _cockpitFromConversation = false;

  /// 数据层快照（启动期就绪；未就绪时各页显示不可用提示）。
  PartnerDataLayer? _layer;

  /// 资料库服务（首帧异步建一次，两页共用同一实例）。
  FileStorageService? _fileStorage;
  OriginalImageCache? _imageCache;

  TaskRepository? _taskRepository;
  NotesWorkbenchRepository? _notesRepository;
  RecordRepository? _recordRepository;

  String? _pendingDraft;
  PartnerContextAnchor? _pendingContextAnchor;

  /// 每次展开只投递一次，即使连续两份草稿的正文相同。
  int _conversationEpoch = 0;

  /// 设置页的可选偏好实例（首帧异步取，取不到就省略，由页面自回落）。
  SharedPreferences? _settingsPrefs;

  /// 跨页跳转要求的落地页（`null` = 设置显示 hub）。
  ///
  /// 只在收到 [SettingsJump] 请求时置位；同时 `_settingsEpoch` 自增，让
  /// [SettingsHost] 换 key 重建——它的 `initialPage` 只在 `initState` 读一次。
  SettingsPageId? _settingsInitialPage;
  int _settingsEpoch = 0;

  /// 全 App 共用的模型目录（后台刷新 + 设置页读同一份）。
  ModelCatalogController? _modelCatalog;

  /// 「去选择」提示是否已经出现过（同一次失效只提醒一次，不反复弹）。
  bool _selectionPromptShown = false;

  @override
  void initState() {
    super.initState();
    _layer = AppRuntimeContainer.instance.partnerDataLayer;
    unawaited(_loadSettingsPrefs());
    _initServices();
    // 原生侧（轻量对话的「展开完整对话」）没有 Flutter context，
    // 只能回调到这里：切页 + 灌草稿，而不是推一张没有 Scaffold 的裸页。
    AppRuntimeContainer.instance.attachHomeShellDraftListener(
      _onNativeExpandFull,
    );
    final PartnerContextAnchor? pendingAnchor =
        AppRuntimeContainer.instance.pendingFullConversationAnchor;
    if (pendingAnchor != null && _pendingContextAnchor == null) {
      AppRuntimeContainer.instance.pendingFullConversationAnchor = null;
      _pendingContextAnchor = pendingAnchor;
      _wire = 'conversation';
    }
    SettingsJump.handler = _onSettingsJump;
    _startModelCatalog();
  }

  /// 首帧之后异步拉一次目录。
  ///
  /// 为什么必须等首帧：目录刷新要走网络，卡在启动路径上会把首屏拖慢；而
  /// 「新装或更新后首次可用时刷新」只需要在界面能画出来之后发生即可。
  /// 已有可用选择先照常服务，刷新只更新目录，绝不改选择。
  void _startModelCatalog() {
    final RouterSettings settings = RouterSettings(
      secrets: KeystoreSecretStore(),
    );
    final ModelCatalogController controller = ModelCatalogController(
      settings: settings,
      cache: ModelCatalogCache(prefs: _settingsPrefs),
      versionCodeProvider: () => AppVersion.versionCode,
    );
    controller.onSelectionUnavailable = _promptSelection;
    _modelCatalog = controller;
    ModelCatalogController.installForTest(controller);
    unawaited(() async {
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
      await controller.hydrateFromCache();
      await controller.ensureBootRefresh();
    }());
  }

  /// 只有「完整目录里确实没有这条模型」才会走到这里（见控制器）。
  ///
  /// 提示是轻的：一条带「去选择」动作的 toast，不抢焦点、不自动跳页、不换模型。
  void _promptSelection() {
    if (!mounted || _selectionPromptShown) return;
    _selectionPromptShown = true;
    AppToast.show(
      context,
      message: '现在用的模型不在渠道目录里了',
      type: ToastType.warning,
      actionLabel: '去选择',
      onAction: () => SettingsJump.to(SettingsPageId.models),
    );
  }

  Future<void> _loadSettingsPrefs() async {
    try {
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      setState(() => _settingsPrefs = prefs);
    } catch (_) {
      // 取不到就不用可选依赖，页面侧自回落。
    }
  }

  @override
  void dispose() {
    SettingsJump.handler = null;
    if (identical(ModelCatalogController.instance, _modelCatalog)) {
      ModelCatalogController.installForTest(null);
    }
    _modelCatalog?.dispose();
    _modelCatalog = null;
    AppRuntimeContainer.instance.detachHomeShellDraftListener();
    // 壳没了，完整对话页也不在了：三态归零，悬浮伙伴的期望态交回协调器。
    // **不用 context**：dispose 阶段不得再依赖元素树。
    unawaited(AppRuntimeContainer.instance.resetFullConversationVisibility());
    super.dispose();
  }

  /// 「她的记忆档案」等页请求直达某个设置页（契约 `08` §8.8.2 的快捷入口）。
  void _onSettingsJump(SettingsPageId page) {
    if (!mounted) return;
    _leaveConversationIfNeeded('settings');
    setState(() {
      _settingsInitialPage = page;
      _settingsEpoch += 1;
      _cockpitFromConversation = false;
      _wire = 'settings';
    });
  }

  /// 原生请求「展开完整对话」：切到伙伴页并带上草稿。
  ///
  /// 修前这条请求走 `rootNavigatorKey.push`，落点在没有 Scaffold 的根
  /// Navigator 上——整屏纯黑、无底栏（用户 2026-11-11 报的界面 bug）。
  void _onNativeExpandFull(String draft) {
    if (!mounted) return;
    final PartnerContextAnchor? anchor =
        AppRuntimeContainer.instance.pendingFullConversationAnchor;
    AppRuntimeContainer.instance.pendingFullConversationAnchor = null;
    // 无条件清空内层压栈页（如当前已在 conversation 项但上面压着远控工作台时，
    // didUpdateWidget 不会因 wire 变化触发退栈，这里必须主动清栈）。
    unawaited(shellPop());
    setState(() {
      _pendingDraft = draft.isEmpty ? null : draft;
      _pendingContextAnchor = anchor;
      _conversationEpoch += 1;
      _cockpitFromConversation = false;
      _wire = 'conversation';
    });
  }

  void _initServices() {
    final PartnerDataLayer? layer = _layer;
    if (layer == null) return;
    // **产品主路径的写链注入**（契约 `06:97`、裁定 D-1）。
    //
    // 为什么必须在这里注入：任务板、日历、记录页的仓储都是本方法造的。
    // 用户在这些界面上的「新建 / 编辑 / 移动 / 重命名 / 删除」是该动作的
    // 显式确认（不弹总确认卡），但**仍必须经过写链执行器、域账本、
    // 版本/冲突检查与完整回执**。不注入就等于在产品主路径上留了第二条写入路径。
    //
    // 为什么两个仓储共用一个 `WriteChain`：它只持有跨会话的 `ProposalStore`，
    // 本身无每会话状态（与 `router_assembler.dart` 的同款说明一致）；
    // 各建一个会让「谁在写」在日志里分成两个对象，崩溃对账时无法确认
    // 是同一条写链。
    final WriteChain writeChain = WriteChain(
      store: ProposalStore(db: layer.partnerDatabase),
      // **账本必须注入**（2026-11-08 修 A7-06，P0）：不传 `engineLedger` 时
      // `_commitEngineSteps` 返回 `engineLedgerNotWired`，`flush()` 随即
      // `failStep(retryable: true)` 并停链——engine 步落 `failed` 而非契约
      // §6.11.1 要求的 `pending`。也就是说「未装配」不是边角情况，
      // 是**所有 engine 步恒失败**。
      engineLedger: EngineActionLedger(db: layer.partnerDatabase),
    );
    // **任务仓储与 `ProviderScope` 用同一份**（2026-11-10）。
    //
    // 修前这里自建一个 `TaskRepository`，而 `app.dart` 的 overrides 里
    // 也造一个 → 两条写链、两本账（契约 `06` §6.1.1「落库唯一路径」）。
    // 表现是「同一个任务在两个页面里版本号对不上」。
    //
    // 现在统一从 `DshPartnerApp.sharedTaskRepository` 取（它内部按 layer 懒建）。
    _taskRepository = DshPartnerApp.sharedTaskRepository(layer);
    _recordRepository = RecordRepository(
      database: layer.recordsDatabase,
      writeChain: writeChain,
    );
    _notesRepository = NotesWorkbenchRepository(layer.recordsDatabase);
    // 资料库两个服务都要 `filesDir`，异步建一次；未建好前资料库页显示骨架。
    () async {
      final FileStorageService storage = await FileStorageService.create();
      final OriginalImageCache cache = await OriginalImageCache.create();
      if (!mounted) return;
      setState(() {
        _fileStorage = storage;
        _imageCache = cache;
      });
    }();
  }

  /// 切到非清单页时退出多选（2026-11-11 修）。
  ///
  /// 多选状态在 `selectionModeProvider('task_board')` 里，而清单 tab 与日历
  /// tab 各是一个 `TaskBoardPage` 实例，**共用这同一份状态**。修前在清单里
  /// 进多选、再点日历 tab：日历顶栏标题变成「已选 0 项」，底部挂上
  /// 完成/移到/分享/删除那条批量操作栏——这些是清单的语义，日历没有对应
  /// 对象，属于跨 tab 串态。切页即退出最直接，也符合直觉。
  ///
  /// 用 `ProviderScope.containerOf` 而不是把本壳改成 `ConsumerStatefulWidget`：
  /// 本壳只需要这一次写入，没有订阅需求，改消费方会牵动整棵 build。
  void _onSelectWire(String wire, {bool openCockpit = false}) {
    if (wire != 'checklist') {
      ProviderScope.containerOf(
        context,
        listen: false,
      ).read(selectionModeProvider('task_board').notifier).exitSelectionMode();
    }
    _leaveConversationIfNeeded(wire);
    setState(() {
      if (wire == 'settings' && _wire == 'settings') {
        _settingsInitialPage = null;
        _settingsEpoch += 1;
      }
      _cockpitFromConversation = openCockpit && wire == 'checklist';
      _wire = wire;
    });
  }

  /// 离开伙伴对话页时把「完整对话页可见」的三态归零。
  ///
  /// ## 为什么离开就要归零
  ///
  /// 对话页被 `IndexedStack` 保活，切走并不销毁它，于是「完整页还开着」
  /// 这个事实会一直挂着——悬浮伙伴被收走后，在清单/日历/记录/设置四页上
  /// 再也不出现。归零让悬浮伙伴回到该在的地方。
  ///
  /// **顺带掐掉异步补做**：三态归零之后，即使协调器此时才装配到位，
  /// 补做交接也会因为「没有可见事实」而什么都不做（容器侧判据）。
  /// 否则会出现「用户已经离开对话页，悬浮伙伴却被异步藏掉」。
  void _leaveConversationIfNeeded(String targetWire) {
    if (targetWire == 'conversation') return;
    if (_wire != 'conversation') return;
    unawaited(AppRuntimeContainer.instance.resetFullConversationVisibility());
  }

  @override
  Widget build(BuildContext context) {
    return AppShell(
      currentWire: _wire,
      onSelect: _onSelectWire,
      pages: <String, Widget>{
        'checklist': _buildChecklist(),
        'calendar': _buildCalendar(),
        // 保留完整对话和未发内容，由页面切换输入框里的草稿。
        'conversation': PartnerConversationPage(
          handoffRevision: _conversationEpoch,
          initialDraft: _pendingDraft,
          initialContextAnchor: _pendingContextAnchor,
          onOpenCockpit: _layer == null || _taskRepository == null
              ? null
              : () => _onSelectWire('checklist', openCockpit: true),
          onTapContextAnchor: (_) => _onSelectWire('checklist'),
        ),
        'records': _buildRecords(),
        'settings': _buildSettings(),
      },
    );
  }

  /// 清单页（**迁入的 `TaskBoardPage`**，2026-11-10）。
  ///
  /// 取代自研的 `ChecklistPage`（用户裁定：task UI 层整体从 SymNex 原样搬）。
  ///
  /// `TaskBoardPage` 的构造只有 `initialView` / `initialDate`——所有数据依赖
  /// 走 riverpod provider，由 `DshPartnerApp` 的 `ProviderScope.overrides`
  /// 注入（`tasksRepositoryProvider` / `taskDatabaseProvider` …）。
  /// **不传 repository**：那是旧页面的形态，传了等于又造一条旁路。
  Widget _buildChecklist() {
    final PartnerDataLayer? layer = _layer;
    final TaskRepository? repo = _taskRepository;
    if (layer == null || repo == null) return const _DataUnavailable();
    // **必须显式指定 `displayMode`**（2026-11-12 解耦）。
    //
    // `taskDisplayMode` 是**全局** riverpod provider，而清单 tab 与日历 tab
    // 各是一个 `TaskBoardPage` 实例。修前两个实例共用它：谁最后「变为可见」
    // 谁就把模式掰成自己那一套，于是出现「在设置里按返回，清单变成日历」
    // （D10）。2026-11-10 的修法是「每次进 tab 重放 initialView」，治的是
    // 症状——两个实例仍然在抢同一个全局量，只是抢完立刻纠正。
    //
    // 现在模式由构造参数钉死：本实例只认 `list`，不读也不写全局 provider，
    // 不会把日历 tab 的偏好覆盖掉，也不需要「变为可见时重放」这种补丁。
    //
    // `initialView` 仍传：它决定**清单内部**用哪个视图（organized/kanban/
    // schedule），那是本 tab 自己的事，与另一个 tab 无关。
    return TaskBoardPage(
      controlCockpitBuilder: PartnerFrontendScope.read(context)?.cockpit,
      conversationCockpit: _cockpitFromConversation
          ? (
              back: () => _onSelectWire('conversation'),
              showChecklist: () => _onSelectWire('checklist'),
            )
          : null,
      initialView: 'organized',
      displayMode: TaskDisplayMode.list,
    );
  }

  Widget _buildCalendar() {
    final PartnerDataLayer? layer = _layer;
    if (layer == null) return const _DataUnavailable();
    // 只固定日历模式。首次默认月视图，之后尊重已保存的尺度和深链焦点。
    return const TaskBoardPage(displayMode: TaskDisplayMode.calendar);
  }

  Widget _buildRecords() {
    final PartnerDataLayer? layer = _layer;
    final NotesWorkbenchRepository? notes = _notesRepository;
    final RecordRepository? records = _recordRepository;
    if (layer == null || notes == null || records == null) {
      return const _DataUnavailable();
    }
    return RecordsPage(
      notesRepository: notes,
      recordRepository: records,
      recordsDatabase: layer.recordsDatabase,
      fileStorage: _fileStorage,
      imageCache: _imageCache,
    );
  }

  Widget _buildSettings() {
    final SharedPreferences? prefs = _settingsPrefs;
    // **2026-11-08 换成 13 页 hub**：用户当面说「设置页就是纯粹毛坯房，
    // 把一堆东西堆在一张页面上。也不分组，也没有层级，也没有内置页面，
    // 也没有图标」。当年那张设置页是 914 行单文件，现在拆成 hub + 二级页。
    //
    // 「数据与存储」的导出与重置入口在
    // `settings/pages/settings_storage_page.dart` 里自足承载。
    return SettingsHost(
      key: ValueKey<String>('settingsHost_$_settingsEpoch'),
      settings: RouterSettings(secrets: KeystoreSecretStore()),
      modelCatalog: _modelCatalog,
      initialPage: _settingsInitialPage,
      layer: _layer,
      prefs: prefs,
      portProvider: () => AppRuntimeContainer.instance.remoteSessionPort,
    );
  }
}

/// 数据层未就绪时的占位（**不渲染空白页**）。
class _DataUnavailable extends StatelessWidget {
  const _DataUnavailable();

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          const Icon(AppIcons.storage, size: 40),
          const SizedBox(height: 12),
          const Text('数据不可用'),
          const SizedBox(height: 4),
          Text(
            '本地数据初始化失败，请重启应用或导出日志排查',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
    );
  }
}
