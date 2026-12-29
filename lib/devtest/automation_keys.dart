import 'package:flutter/foundation.dart';

/// 自动化定位用的稳定 key 集合（契约 13.7.4，K1–K4）。
///
/// - K1：每个可交互元素有唯一 key，格式 `<页面>.<用途>`，例如
///   `chat.main.sendButton`（页面路径可多段，用途为最后一段）。
/// - K2：key 常量集中在本文件，widget 里只引用常量、不写字面量；
///   检查手段是 `grep` 断言 `lib/**` 里 `Key('` 字面量只出现在本文件与测试中。
/// - K3：**已发布的 key 不重命名**。自动化脚本依赖 key 的字面值，改名等于
///   静默打断已存在的脚本；要改就新增一个 key（老 key 保留）。
/// - K4：启动、主界面导航、发送消息、打开任务、确认卡五个关键流程必须有 key。
///
/// 本文件只 import flutter 的基础库，不引 marionette：`lib/app/**` 在 release
/// 里也要编译，key 文件被 app 引用，若这里拖进 marionette 依赖，release 包
/// 就会带上调试期依赖。
abstract final class AutomationKeys {
  /// 启动根（App 根节点）。
  static const ValueKey<String> boot = ValueKey<String>('boot.root');

  /// 主界面根（首页 Scaffold）。
  static const ValueKey<String> home = ValueKey<String>('home.root');

  /// 聊天页主发送按钮。
  static const ValueKey<String> chatSend = ValueKey<String>(
    'chat.main.sendButton',
  );

  /// 任务列表的打开按钮。
  static const ValueKey<String> taskOpen = ValueKey<String>(
    'task.list.openButton',
  );

  /// 任务板的新建按钮（打开迁入的完整任务表单）。
  static const ValueKey<String> taskNewButton = ValueKey<String>(
    'task.list.newButton',
  );

  /// 确认卡根节点（业务确认提案卡）。
  static const ValueKey<String> confirmCard = ValueKey<String>(
    'confirm.card.root',
  );

  /// 「上报日志」标记按钮。
  static const ValueKey<String> logMarker = ValueKey<String>(
    'dev.logMarker.button',
  );

  /// 「检查更新」按钮。
  static const ValueKey<String> updateCheck = ValueKey<String>(
    'dev.updateCheck.button',
  );

  /// 「开启存储权限」按钮（日志落公共目录的前提）。
  static const ValueKey<String> storageGrant = ValueKey<String>(
    'dev.storageGrant.button',
  );

  /// 「发一条测试对话」按钮（包 03：Router 直连模型的最小可点入口）。
  ///
  /// 它存在的理由是 RW-1 的可验证面：这条路径**不经过 DSH**，所以引擎停机时
  /// 它应当给出「连不上模型」，而不是「引擎未启动」。
  static const ValueKey<String> routerProbe = ValueKey<String>(
    'dev.routerProbe.button',
  );

  /// 观察总开关（包 07；契约 `08` §8.1.1 的 V1 可验证面）。
  static const ValueKey<String> observationToggle = ValueKey<String>(
    'observe.settings.toggle',
  );

  /// 采样周期滑块（§8.2.5；V10）。
  static const ValueKey<String> observationPeriod = ValueKey<String>(
    'observe.settings.periodSlider',
  );

  /// 观察设置页入口（开发台的入口按钮）。
  static const ValueKey<String> observationOpen = ValueKey<String>(
    'observe.settings.openButton',
  );

  /// 人格面板根节点（包 06；契约 `03` §3.7.1、§7.6 的「轻点席位查看人格信息」）。
  static const ValueKey<String> personaPanel = ValueKey<String>(
    'persona.panel.root',
  );

  /// 工作区登记面板（契约 05 §5.1.6）。D2 裁定要求「用户能看到关系」，
  /// 这条键是该页唯一的自动化入口标识。
  static const ValueKey<String> workspacePanel = ValueKey<String>(
    'workspace.panel.root',
  );

  /// 任务拖拽浮层（包 09；迁入的拖拽实现用这个稳定键）。
  ///
  /// **值是纯字符串**（不是 `ValueKey`）：迁入的 widget 用它做
  /// `Semantics` 的稳定标识与自动化定位，与 `ValueKey` 是两种用途。
  static const String taskDragOverlay = 'task_drag_overlay';

  /// 拖拽残影（拖动过程中跟手的那一份）。
  static const String taskDragGhost = 'task_drag_ghost';

  // ---------------------------------------------------------------------------
  // 笔记工作台（包 09；契约 `12` §12.6.2；源码级迁移自 SymNex）
  // ---------------------------------------------------------------------------

  /// 工作台根节点。
  static const ValueKey<String> notesWorkbench = ValueKey<String>(
    'notes.workbench.root',
  );

  /// 文件夹树入口（AppBar 上的图标按钮）。
  static const ValueKey<String> notesFolderTree = ValueKey<String>(
    'notes.workbench.folderTree',
  );

  /// 类型管理入口。
  static const ValueKey<String> notesTypeManager = ValueKey<String>(
    'notes.workbench.typeManager',
  );

  // ---------------------------------------------------------------------------
  // 按需视图容器（契约 `09` §9.6.2 第 3 条；验收 E8 的「容器三件套」）
  // ---------------------------------------------------------------------------
  //
  // **字面量必须与 `lib/skills/on_demand_view_lifecycle.dart` 的
  // `InteractiveWidgetType` 枚举逐字一致**。
  //
  // 那套枚举先存在（`viewContainer('onDemandView.container')` 等五个），
  // 本文件这四个常量是后补的。第一版我把字面量写成 `onDemand.view`——
  // 虽然它也过 K1 正则，但与既存枚举**成了两套**：同一个容器会有两个
  // 自动化键，`find.byKey` 用哪套取决于调用点，而那正是「同一判据两份
  // 实现」的缺陷形态（`STATE.md` §0.15 记过同族的 personaKey 两套并存）。
  //
  // 已核对：既存的 `onDemandView.container` 本身就符合 K1 正则
  // `^[a-z][A-Za-z0-9]*(\.[a-z][A-Za-z0-9]*)+$`（小驼峰 + 点号），
  // **不需要**为了过 K1 而另造一套。所以这里与枚举对齐。
  //
  // 四个常量与枚举的对应：
  // - `onDemandView`       ↔ `viewContainer`       （`onDemandView.container`）
  // - `onDemandViewExpand` ↔ `expandToggle`        （`onDemandView.expand`）
  // - `onDemandViewSave`   ↔ `saveToLibraryButton` （`onDemandView.saveToLibrary`）
  // - `onDemandViewClose`  ↔ `closeButton`         （`onDemandView.close`）
  //
  // **为什么是 `ValueKey<String>` 而不是裸 String**：本工程的
  // `AutomationKeys` 一律用 `ValueKey<String>`，这样 `key:` 参数直接可用，
  // 不必在每个调用点再包一层 `ValueKey<String>(...)`——包一层会编译错
  // （`ValueKey<ValueKey<String>>`）。源工程的四个常量是裸 String，
  // 迁移时按本工程口径改了类型，字面量值保持不变。

  /// 按需视图容器根（对应 `InteractiveWidgetType.viewContainer`）。
  static const ValueKey<String> onDemandView = ValueKey<String>(
    'onDemandView.container',
  );

  /// 展开到全屏。
  static const ValueKey<String> onDemandViewExpand = ValueKey<String>(
    'onDemandView.expand',
  );

  /// 显式存入资料库。
  static const ValueKey<String> onDemandViewSave = ValueKey<String>(
    'onDemandView.saveToLibrary',
  );

  /// 关闭该视图块。
  static const ValueKey<String> onDemandViewClose = ValueKey<String>(
    'onDemandView.close',
  );

  /// 搜索框。
  static const ValueKey<String> notesSearch = ValueKey<String>(
    'notes.workbench.search',
  );

  /// 记录列表。
  static const ValueKey<String> notesList = ValueKey<String>(
    'notes.workbench.list',
  );

  /// 空态。
  static const ValueKey<String> notesEmptyState = ValueKey<String>(
    'notes.workbench.emptyState',
  );

  /// 页面内创建行。
  static const ValueKey<String> notesCreate = ValueKey<String>(
    'notes.workbench.create',
  );

  /// 类型过滤芯片的 key 前缀（后缀是 typeKey）。
  static const String notesTypeFilterPrefix = 'notes.workbench.typeFilter.';

  /// kind 过滤芯片的 key 前缀（后缀是 kind）。
  static const String notesKindFilterPrefix = 'notes.workbench.kindFilter.';

  /// 笔记行的 key 前缀（后缀是 recordId）。
  static const String notesRowPrefix = 'notes.workbench.row.';

  /// 文件夹节点的 key 前缀（后缀是 path）。
  static const String notesFolderNodePrefix = 'notes.workbench.folderNode.';

  /// 编辑器：标题输入。
  static const ValueKey<String> notesEditorTitle = ValueKey<String>(
    'notes.editor.title',
  );

  /// 编辑器：正文输入。
  static const ValueKey<String> notesEditorContent = ValueKey<String>(
    'notes.editor.content',
  );

  /// 编辑器：文件夹输入（移动）。
  static const ValueKey<String> notesEditorMove = ValueKey<String>(
    'notes.editor.move',
  );

  /// 编辑器：保存。
  static const ValueKey<String> notesEditorSave = ValueKey<String>(
    'notes.editor.save',
  );

  /// 编辑器：删除。
  static const ValueKey<String> notesEditorDelete = ValueKey<String>(
    'notes.editor.delete',
  );

  /// 编辑器：预览区。
  static const ValueKey<String> notesEditorPreview = ValueKey<String>(
    'notes.editor.preview',
  );

  // ---------------------------------------------------------------------------
  // 资料库（包 09；契约 `12` §12.6.3）
  // ---------------------------------------------------------------------------

  /// 资料库详情页根节点。
  ///
  /// **不能复用 `notesWorkbench`**：两者都是「记录类详情页」，但自动化脚本按
  /// key 定位导航位置，共用一个 key 会让「当前在笔记还是在资料库」无法判别。
  static const ValueKey<String> libraryDetail = ValueKey<String>(
    'library.detail.root',
  );

  /// 详情页右上角的「打开原件」。
  static const ValueKey<String> libraryDetailOpen = ValueKey<String>(
    'library.detail.openButton',
  );

  // ---------------------------------------------------------------------------
  // 任务表单（包 09；契约 `12` §12.8.1；源码级迁移自 SymNex `task_sheet`）
  // ---------------------------------------------------------------------------

  /// 表单根节点。
  static const ValueKey<String> taskSheet = ValueKey<String>('task.sheet.root');

  /// 新建态的主按钮（「创建」）。
  static const ValueKey<String> taskSheetConfirm = ValueKey<String>(
    'task.sheet.confirm',
  );

  /// 完成圈（点它切换完成态）。
  static const ValueKey<String> taskSheetDoneToggle = ValueKey<String>(
    'task.sheet.doneButton',
  );

  /// 专注入口。
  static const ValueKey<String> taskSheetFocusEntry = ValueKey<String>(
    'task.sheet.focusButton',
  );

  /// 底部工具图标（附件 / 更多 / 撤销 / 重做）的 key 前缀。
  static const String taskSheetIconPrefix = 'task.sheet.icon.';

  /// 更多菜单项的 key 前缀。
  static const String taskSheetMorePrefix = 'task.sheet.more.';

  /// 组织操作（加子任务等）的 key 前缀。
  static const String taskSheetOrgOptionPrefix = 'task.sheet.org.';

  /// 「加子任务」按钮。
  static const ValueKey<String> taskSheetOrgAddChild = ValueKey<String>(
    'task.sheet.org.addChild',
  );

  /// 元信息胶囊（日期 / 优先级 / 清单）的 key 前缀。
  static const String taskSheetPillPrefix = 'task.sheet.pill.';

  /// 表单分段（标题 / 正文 / 日期 / 提醒 …）的 key 前缀。
  static const String taskSheetSectionPrefix = 'task.sheet.section.';

  /// 专注复盘面板的打开按钮。
  static const ValueKey<String> focusReviewOpen = ValueKey<String>(
    'focus.review.openButton',
  );

  // ---------------------------------------------------------------------------
  // 日历页（包 09；契约 `12` §12.11；验收 T16）
  // ---------------------------------------------------------------------------

  /// 开发台的日历入口（2026-11-11 改：原本挂在自研 `CalendarPage` 的页面根上，
  /// 那页随 PLAN-004 W5 退役；现在开发台与产品主界面同源，都走
  /// `TaskBoardPage(initialView: 'month')`，key 只剩入口这一处）。
  ///
  /// **不能复用 `taskOpen`**：两者都是任务域入口，但自动化脚本按 key 定位
  /// 导航位置，共用一个 key 会让「当前在任务板还是在日历」无法判别。
  static const ValueKey<String> calendarOpen = ValueKey<String>(
    'calendar.page.root',
  );

  /// 标题（点它回到今天）。
  static const ValueKey<String> calendarTitle = ValueKey<String>(
    'calendar.page.title',
  );

  /// 「回到今天」按钮。
  static const ValueKey<String> calendarToday = ValueKey<String>(
    'calendar.page.todayButton',
  );

  /// 待排期入口（有未排期任务时才出现）。
  static const ValueKey<String> calendarUnscheduled = ValueKey<String>(
    'calendar.page.unscheduledButton',
  );

  /// 溢出菜单（显示设置 / 今天 / 新建）。
  static const ValueKey<String> calendarOverflow = ValueKey<String>(
    'calendar.page.overflowMenu',
  );

  /// 新建任务 FAB。
  static const ValueKey<String> calendarNewTask = ValueKey<String>(
    'calendar.page.newTaskButton',
  );

  /// 设置与我的：供应商显示名。
  static const ValueKey<String> settingsProviderName = ValueKey<String>(
    'settings.providerName',
  );

  /// 设置与我的：baseURL。
  static const ValueKey<String> settingsBaseUrl = ValueKey<String>(
    'settings.baseUrl',
  );

  /// 设置与我的：默认模型 id。
  static const ValueKey<String> settingsModelId = ValueKey<String>(
    'settings.modelId',
  );

  /// 设置与我的：apiKey（输入不回显）。
  static const ValueKey<String> settingsApiKey = ValueKey<String>(
    'settings.apiKey',
  );

  /// 设置与我的：多模态标记。
  static const ValueKey<String> settingsMultimodal = ValueKey<String>(
    'settings.multimodal',
  );

  /// 设置与我的：保存。
  static const ValueKey<String> settingsSave = ValueKey<String>(
    'settings.save',
  );

  /// 设置与我的：连接自检（真发一次请求）。
  static const ValueKey<String> settingsProbe = ValueKey<String>(
    'settings.probe',
  );

  /// 设置与我的：当前配置状态徽标。
  static const ValueKey<String> settingsStatus = ValueKey<String>(
    'settings.status',
  );

  /// 设置与我的：个人通道整块（清单来自本机加密配置）。
  static const ValueKey<String> settingsBuiltinChannels = ValueKey<String>(
    'settings.builtinChannels',
  );

  /// 个人通道：当前用的是个人通道还是自己填的。
  static const ValueKey<String> settingsBuiltinChannelSource =
      ValueKey<String>('settings.builtinChannels.source');

  /// 个人通道：尚未领取配置时的提示。
  static const ValueKey<String> settingsBuiltinEmpty = ValueKey<String>(
    'settings.builtinChannels.empty',
  );

  /// 某条个人通道块的 key 值（route 带点与斜杠，做不成常量）。
  static String builtinChannelRowKey(String route) =>
      'settings.builtinChannels.row.$route';

  /// 某个通道下某个模型键的 key 值（模型 id 同样带点与斜杠）。
  static String builtinChannelModelKey(String route, String modelId) =>
      'settings.builtinChannels.model.$route.$modelId';

  /// 全部已发布 key，遍历式断言（唯一性、格式）以本列表为准。
  // ---- 伙伴专属页与工作线（契约 `08` §8.2.2、§8.4.4、§8.5.1–8.5.4；M5a）----

  /// 伙伴专属页根（三段版式）。
  static const ValueKey<String> partnerHome = ValueKey<String>('partner.home');

  /// 伙伴专属页顶部的头像入口（本波只展示，不再进 persona 弹窗）。
  static const ValueKey<String> partnerHomeAvatar = ValueKey<String>(
    'partner.home.avatar',
  );

  /// 伙伴专属页下部的工作记录流。
  static const ValueKey<String> partnerHomeWorkline = ValueKey<String>(
    'partner.home.workline',
  );

  /// 伙伴专属页「正在刷新」这一帧（用户下拉触发、数据还没回来）。
  ///
  /// 刷新态只活几百毫秒，肉眼一扫就没了：给自动化留一个能判定的锚点，
  /// 断言「下拉之后确实进了刷新态」而不是只看列表内容变没变。
  static const ValueKey<String> partnerHomeRefreshing = ValueKey<String>(
    'partner.home.refreshing',
  );

  /// 伙伴专属页「上次刷新 HH:mm」这一行（用户下拉并读完之后出现）。
  ///
  /// 真实链路读本地库只要几十毫秒，刷新态那一帧常常渲染不出来；这一行是刷新
  /// 留下的**持久**痕迹，自动化用它在页面没被遮住时断言「刷新确实跑完了」。
  static const ValueKey<String> partnerHomeRefreshedAt = ValueKey<String>(
    'partner.home.refreshedAt',
  );

  /// 五键：列表（工作记录）。
  static const ValueKey<String> partnerKeyWorkline = ValueKey<String>(
    'partner.home.key.workline',
  );

  /// 五键：盾牌（权限与拦截）。
  static const ValueKey<String> partnerKeyShield = ValueKey<String>(
    'partner.home.key.shield',
  );

  /// 五键：屏幕（远控入口）。
  static const ValueKey<String> partnerKeyScreen = ValueKey<String>(
    'partner.home.key.screen',
  );

  /// 五键：时钟（日记与时间轴）。
  static const ValueKey<String> partnerKeyClock = ValueKey<String>(
    'partner.home.key.clock',
  );

  /// 五键：指纹（人物表与她的设置）。
  static const ValueKey<String> partnerKeyFingerprint = ValueKey<String>(
    'partner.home.key.fingerprint',
  );

  /// Worker 列表页根。
  static const ValueKey<String> partnerWorklineList = ValueKey<String>(
    'partner.workline.list',
  );

  /// Worker 列表/工作记录流的空态。
  static const ValueKey<String> partnerWorklineEmpty = ValueKey<String>(
    'partner.workline.empty',
  );

  /// Worker 详情页根。
  static const ValueKey<String> partnerWorklineDetail = ValueKey<String>(
    'partner.workline.detail',
  );

  /// 详情页的步骤区（没有步骤时也渲染，便于断言「如实显示没有」）。
  static const ValueKey<String> partnerWorklineDetailSteps = ValueKey<String>(
    'partner.workline.detail.steps',
  );

  /// 对话页回执气泡下的状态条。
  static const ValueKey<String> partnerStatusStrip = ValueKey<String>(
    'partner.chat.statusStrip',
  );

  /// 状态条上的「停」。
  static const ValueKey<String> partnerStatusStop = ValueKey<String>(
    'partner.chat.statusStrip.stop',
  );

  /// 状态条上的「看」。
  static const ValueKey<String> partnerStatusInspect = ValueKey<String>(
    'partner.chat.statusStrip.inspect',
  );

  /// 对话页气泡长按菜单的「复制」。
  static const ValueKey<String> partnerBubbleMenuCopy = ValueKey<String>(
    'partner.chat.bubble.menu.copy',
  );

  /// 远控页根（M5b：屏幕键 push 的上游远控页）。
  static const ValueKey<String> partnerRemoteScreen = ValueKey<String>(
    'partner.remote.screen',
  );

  /// 伙伴顶栏双动作胶囊里的「电脑工作台」槽。
  static const ValueKey<String> partnerTopBarRemoteButton = ValueKey<String>(
    'partner.topbar.remote',
  );

  /// 在运会话清单面板底部那行「执行会话」。
  static const ValueKey<String> partnerActiveSessionOpenRemote = ValueKey<String>(
    'partner.activeSession.openRemote',
  );

  /// 伙伴顶栏双动作胶囊整体。
  static const ValueKey<String> partnerTopBarDualCapsule = ValueKey<String>(
    'partner.topbar.dualCapsule',
  );

  /// 远控页顶部的路径标签（点它展开连接详情）。
  static const ValueKey<String> remotePathLabel = ValueKey<String>(
    'partner.remote.path',
  );

  /// 远控页左上角的返回键（W4-4：路径标签下方那一行）。
  static const ValueKey<String> partnerRemoteScreenBack = ValueKey<String>(
    'partner.remote.back',
  );

  /// 远控页的「查看会话」入口（W4-4：跳到会话列表并直接打开当前远控会话）。
  static const ValueKey<String> partnerRemoteScreenOpenSession =
      ValueKey<String>('partner.remote.openSession');

  /// 远控会话列表页根（W4-4）。
  static const ValueKey<String> partnerRemoteSessionList = ValueKey<String>(
    'partner.remote.session.list',
  );

  /// 远控会话列表页的消息流区（W4-4）。
  static const ValueKey<String> partnerRemoteSessionStream = ValueKey<String>(
    'partner.remote.session.stream',
  );

  /// 占位页根（盾牌 / 屏幕 / 时钟共用同一形状，各自一个 key）。
  static const ValueKey<String> partnerPlaceholderShield = ValueKey<String>(
    'partner.shield',
  );
  static const ValueKey<String> partnerPlaceholderScreen = ValueKey<String>(
    'partner.screen',
  );
  static const ValueKey<String> partnerPlaceholderClock = ValueKey<String>(
    'partner.clock',
  );

  /// 指纹页根（原 persona 弹窗内容）。
  static const ValueKey<String> partnerFingerprint = ValueKey<String>(
    'partner.fingerprint',
  );

  // ---------------------------------------------------------------------------
  // 盾牌页（M5c-1 W2）
  // ---------------------------------------------------------------------------

  /// 盾牌页根（权限与拦截）。
  static const ValueKey<String> partnerShieldPage = ValueKey<String>(
    'partner.shield.page',
  );

  /// 五行权限行的 key 前缀（后缀 accessibility / listener / sms / media / files）。
  ///
  /// 它是裸 String 前缀而不是 ValueKey，与 notesTypeFilterPrefix 同形：由行处
  /// 插值成 `ValueKey<String>`（前缀 + 后缀）。前缀本身不进 [all]。
  static const String partnerShieldPermRowPrefix = 'partner.shield.perm.';

  /// 规则块：「生效中正则」那一段的根。
  static const ValueKey<String> partnerShieldRuleRegex = ValueKey<String>(
    'partner.shield.rules.regex',
  );

  /// 规则块：「手动添加」那一段的根。
  static const ValueKey<String> partnerShieldRuleManual = ValueKey<String>(
    'partner.shield.rules.manual',
  );

  /// 命中统计块的根。
  static const ValueKey<String> partnerShieldHits = ValueKey<String>(
    'partner.shield.hits',
  );

  /// 误拦反馈块的根。
  static const ValueKey<String> partnerShieldFalsePositive = ValueKey<String>(
    'partner.shield.falsePositive',
  );

  /// 「文件（授权过的文件夹）」行在已开启时的那颗撤销按钮（D91）。
  ///
  /// 只在 files 行、只在 granted 时出现：其它四行的入口是「去设置」，
  /// 撤销按钮不跨行复用——自动化按这个 key 点，点错行就是点错动作。
  static const ValueKey<String> partnerShieldFilesRevoke = ValueKey<String>(
    'partner.shield.filesRevoke',
  );

  /// 高级操控与安全护栏块根（V1.6-W6）。
  static const ValueKey<String> partnerShieldAdvanced = ValueKey<String>(
    'partner.shield.advanced',
  );

  /// Shizuku / Sui 授权按钮（V1.6-W6）。
  static const ValueKey<String> partnerShieldShizukuAction = ValueKey<String>(
    'partner.shield.shizukuAction',
  );

  /// 安全确认三档选择器（V1.6-W6）。
  static const ValueKey<String> partnerShieldPolicySelector = ValueKey<String>(
    'partner.shield.policySelector',
  );

  /// 金融与支付护栏开关（V1.6-W6）。
  static const ValueKey<String> partnerShieldFinanceToggle = ValueKey<String>(
    'partner.shield.financeToggle',
  );

  /// 社交应用逐次确认开关（V1.6-W6）。
  static const ValueKey<String> partnerShieldSocialToggle = ValueKey<String>(
    'partner.shield.socialToggle',
  );

  /// 本机命令执行开关（默认关闭，V1.6-W6）。
  static const ValueKey<String> partnerShieldShellToggle = ValueKey<String>(
    'partner.shield.shellToggle',
  );

  // ---------------------------------------------------------------------------
  // 时钟页（M5c-1 W3）
  // ---------------------------------------------------------------------------

  /// 时钟页根（日记与时间轴）。
  static const ValueKey<String> partnerClockPage = ValueKey<String>(
    'partner.clock.page',
  );

  /// 日期轴那一条横向滚动区。
  static const ValueKey<String> partnerClockDateAxis = ValueKey<String>(
    'partner.clock.dateAxis',
  );

  /// 轴上单个区间的 key 前缀（后缀是该区间首日的 YYYY-MM-DD）。
  ///
  /// 裸 String 前缀而不是 ValueKey，与 [partnerShieldPermRowPrefix] 同形：由
  /// 轴格处插值成 `ValueKey<String>`。前缀本身不进 [all]。
  static const String partnerClockDayPrefix = 'partner.clock.day.';

  /// 区间内日期胶囊的 key 前缀（后缀是该日 YYYY-MM-DD）。
  /// 裸 String 前缀而不是 ValueKey，同样不进 [all]。
  static const String partnerClockPillPrefix = 'partner.clock.pill.';

  /// 展开区八格的根（一个 Column 包八格，不逐格折叠）。
  static const ValueKey<String> partnerClockGrid = ValueKey<String>(
    'partner.clock.grid',
  );

  /// 巩固记录列表的根。
  static const ValueKey<String> partnerClockRecords = ValueKey<String>(
    'partner.clock.records',
  );

  // ---------------------------------------------------------------------------
  // 人物表与设置（M5c-1 W4）
  // ---------------------------------------------------------------------------

  /// 人物表页根（指纹键 push 的真实页）。
  static const ValueKey<String> partnerFingerprintPage = ValueKey<String>(
    'partner.fingerprint.page',
  );

  /// 档案页顶部四段切换（底色与状态 / 自我认知 / 她的记忆 / 人物图谱）。
  static const ValueKey<String> partnerFingerprintSections = ValueKey<String>(
    'partner.fingerprint.sections',
  );

  /// 人物图谱段内部的人 / 关系 / 宠物 / 地点四类筛选胶囊行。
  ///
  /// 与顶部四段是两层：这个键管段内四类，[partnerFingerprintSections] 管顶层
  /// 四段。语义与人 / 关系 / 宠物 / 地点保持一致，不得改名。
  static const ValueKey<String> partnerPersonTabs = ValueKey<String>(
    'partner.fingerprint.personTabs',
  );

  /// 人物表列表本体的根。
  static const ValueKey<String> partnerPersonList = ValueKey<String>(
    'partner.fingerprint.personList',
  );

  /// 人物详情页根。
  static const ValueKey<String> partnerPersonDetail = ValueKey<String>(
    'partner.person.detail',
  );

  /// 详情页「已知事实」那一块的根。
  static const ValueKey<String> partnerPersonFactBlock = ValueKey<String>(
    'partner.person.factBlock',
  );

  /// 人物表行 key 前缀（后缀是人物 id）。
  ///
  /// 裸 String 前缀而不是 ValueKey，与 [partnerShieldPermRowPrefix] 同形：由行
  /// 处插值成 `ValueKey<String>`。前缀本身不进 [all]。
  static const String partnerPersonRowPrefix = 'partner.person.row.';

  /// 详情页事实行 key 前缀（后缀是事实序号）。
  /// 裸 String 前缀，同样不进 [all]。
  static const String partnerPersonFactPrefix = 'partner.person.fact.';

  /// 档案页「她的记忆」段的六类筛选胶囊条（含「全部」）。
  static const ValueKey<String> partnerMemoryFilterTabs = ValueKey<String>(
    'partner.memory.filterTabs',
  );

  /// 档案页「她的记忆」段的记忆内容搜索框。
  static const ValueKey<String> partnerMemorySearch = ValueKey<String>(
    'partner.memory.search',
  );

  /// 档案页「她的记忆」段的记忆列表本体。
  static const ValueKey<String> partnerMemoryList = ValueKey<String>(
    'partner.memory.list',
  );

  /// 记忆行 key 前缀（后缀是记忆对象 id）。
  ///
  /// 裸 String 前缀而不是 ValueKey，与 [partnerPersonRowPrefix] 同形：由行
  /// 处插值成 `ValueKey<String>`。前缀本身不进 [all]。
  static const String partnerMemoryRowPrefix = 'partner.memory.row.';

  /// 记忆详情弹窗的内容根（正文 / 溯源 / 移入回收站按钮都在它下面）。
  static const ValueKey<String> partnerMemoryDetail = ValueKey<String>(
    'partner.memory.detail',
  );

  /// 记忆列表上方的「另有 N 条读不出来」提示条。
  ///
  /// 盘上有文件但读不出（被移走、front-matter 坏掉）时出现：这些条目不成行，
  /// 只在这里报个数，避免用户以为「记忆自己少了」。
  static const ValueKey<String> partnerMemorySkippedNotice = ValueKey<String>(
    'partner.memory.skippedNotice',
  );

  /// 记忆详情里「移入回收站」二次确认的确认键。
  static const ValueKey<String> partnerMemoryForgetConfirm = ValueKey<String>(
    'partner.memory.forgetConfirm',
  );

  /// 档案页 L2 状态卡根（无快照时在主句里显示「尚未产生巩固快照」）。
  static const ValueKey<String> partnerFingerprintState = ValueKey<String>(
    'partner.fingerprint.state',
  );

  /// 档案页 L0 出厂锚点卡根（只读，折叠展示）。
  static const ValueKey<String> partnerFingerprintAnchor = ValueKey<String>(
    'partner.fingerprint.anchor',
  );

  /// 档案页底部折叠维护区根（可疑版本与清空记忆）。
  static const ValueKey<String> partnerFingerprintMaintenance = ValueKey<String>(
    'partner.fingerprint.maintenance',
  );

  /// 档案页「自我认知」段容器根。
  static const ValueKey<String> partnerFingerprintNarrative = ValueKey<String>(
    'partner.fingerprint.narrative',
  );

  /// 档案页「她的记忆」段容器根。
  static const ValueKey<String> partnerFingerprintMemory = ValueKey<String>(
    'partner.fingerprint.memory',
  );

  /// 档案页「人物图谱」段容器根。
  static const ValueKey<String> partnerFingerprintGraph = ValueKey<String>(
    'partner.fingerprint.graph',
  );

  /// 人物图谱四类筛选胶囊行根。
  static const ValueKey<String> partnerFingerprintGraphFilters = ValueKey<String>(
    'partner.fingerprint.graphFilters',
  );

  /// 人物表行「更多」按钮 key 前缀（后缀是人物 id）。
  ///
  /// 裸 String 前缀，与 [partnerPersonRowPrefix] 同形，不进 [all]。
  static const String partnerPersonMenuPrefix = 'partner.person.rowMore';

  /// 人物合并确认弹窗根。
  static const ValueKey<String> partnerPersonMergeConfirm = ValueKey<String>(
    'partner.person.mergeConfirm',
  );

  /// 人物撤销确认弹窗根。
  static const ValueKey<String> partnerPersonRetractConfirm = ValueKey<String>(
    'partner.person.retractConfirm',
  );

  /// 设置第一组：人格。
  static const ValueKey<String> partnerSettingsPersona = ValueKey<String>(
    'partner.fingerprint.group.persona',
  );

  /// 设置第二组：记忆。
  static const ValueKey<String> partnerSettingsMemory = ValueKey<String>(
    'partner.fingerprint.group.memory',
  );

  /// 设置第三组：巩固。
  static const ValueKey<String> partnerSettingsConsolidate = ValueKey<String>(
    'partner.fingerprint.group.consolidate',
  );

  /// 设置第四组：模型。
  static const ValueKey<String> partnerSettingsModel = ValueKey<String>(
    'partner.fingerprint.group.model',
  );

  /// 设置第五组：邮箱账号。
  static const ValueKey<String> partnerSettingsMail = ValueKey<String>(
    'partner.fingerprint.group.mail',
  );

  /// 设置第六组：可热改配置项。
  static const ValueKey<String> partnerSettingsHotConfig = ValueKey<String>(
    'partner.fingerprint.group.hotConfig',
  );

  /// 记忆组「导出」行。
  static const ValueKey<String> partnerMemoryExport = ValueKey<String>(
    'partner.fingerprint.memory.export',
  );

  /// 记忆组「导入」行。
  static const ValueKey<String> partnerMemoryImport = ValueKey<String>(
    'partner.fingerprint.memory.import',
  );

  /// 记忆组「清空」行。
  static const ValueKey<String> partnerMemoryClear = ValueKey<String>(
    'partner.fingerprint.memory.clear',
  );

  /// 记忆组第四行「可疑版本」（契约 `09` §9.4.4 第 2 档的入口）。
  static const ValueKey<String> partnerMemoryKeptUnsnapshotted =
      ValueKey<String>('partner.fingerprint.memory.keptUnsnapshotted');

  /// 可疑版本页根。
  static const ValueKey<String> partnerKeptUnsnapshottedPage =
      ValueKey<String>('partner.fingerprint.keptUnsnapshottedPage');

  /// 可疑版本行「确认保留」按钮 key 前缀（后缀是对象相对路径的稳定摘要）。
  ///
  /// 裸 String 前缀而不是 ValueKey，与 [partnerPersonRowPrefix] 同形：由行处
  /// 插值成 `ValueKey<String>`。前缀本身不进 [all]。
  static const String partnerKeptUnsnapshottedConfirmPrefix =
      'partner.fingerprint.keptUnsnapshotted.confirm.';

  /// 可疑版本页「去清理」按钮（`memory-storage-full` 的清理入口）。
  static const ValueKey<String> partnerKeptUnsnapshottedCleanup =
      ValueKey<String>('partner.fingerprint.keptUnsnapshotted.cleanup');

  /// 记忆组第五行「备份」（D110 的界面入口）。
  static const ValueKey<String> partnerMemoryBackup = ValueKey<String>(
    'partner.fingerprint.memory.backup',
  );

  /// 记忆组第六行「回收站」（D110 的界面入口）。
  static const ValueKey<String> partnerMemoryTrash = ValueKey<String>(
    'partner.fingerprint.memory.trash',
  );

  /// 记忆组第七行「忘掉这件事」（D111 的界面入口）。
  static const ValueKey<String> partnerMemoryForget = ValueKey<String>(
    'partner.fingerprint.memory.forget',
  );

  /// 备份页根。
  static const ValueKey<String> partnerBackupPage = ValueKey<String>(
    'partner.fingerprint.backup.page',
  );

  /// 备份页「现在备份一次」按钮。
  static const ValueKey<String> partnerBackupRunNow = ValueKey<String>(
    'partner.fingerprint.backup.runNow',
  );

  /// 回收站页根。
  static const ValueKey<String> partnerMemoryTrashPage = ValueKey<String>(
    'partner.fingerprint.memoryTrash.page',
  );

  /// 忘掉这件事页根。
  static const ValueKey<String> partnerMemoryForgetPage = ValueKey<String>(
    'partner.fingerprint.memoryForget.page',
  );

  /// 「她的记忆档案」页里直达「我的伙伴」设置组的入口行。
  static const ValueKey<String> partnerFingerprintToSettings =
      ValueKey<String>('partner.fingerprint.toSettings');

  /// 忘掉这件事行「忘掉」按钮 key 前缀（后缀是对象相对路径）。
  ///
  /// 裸 String 前缀而不是 ValueKey，与 [partnerKeptUnsnapshottedConfirmPrefix]
  /// 同形：由行处插值成 `ValueKey<String>`。前缀本身不进 [all]。
  static const String partnerMemoryForgetRowPrefix =
      'partner.fingerprint.memory.forget.';

  /// 巩固组「频率」行。
  static const ValueKey<String> partnerConsolidateInterval = ValueKey<String>(
    'partner.fingerprint.consolidate.interval',
  );

  /// 巩固组「抑制时段」行。
  static const ValueKey<String> partnerConsolidateSuppress = ValueKey<String>(
    'partner.fingerprint.consolidate.suppress',
  );

  /// 巩固组「手动跑一次」行。
  static const ValueKey<String> partnerConsolidateRunOnce = ValueKey<String>(
    'partner.fingerprint.consolidate.runOnce',
  );

  /// 模型组「伙伴（Router）」行。
  static const ValueKey<String> partnerModelRouterRow = ValueKey<String>(
    'partner.fingerprint.model.router',
  );

  /// 邮箱组「新增账号」行。
  static const ValueKey<String> partnerMailAccountAdd = ValueKey<String>(
    'partner.mail.account.add',
  );

  /// 账号列表行 key 前缀（后缀是账号 id）。
  /// 裸 String 前缀，不进 [all]。
  static const String partnerMailAccountRowPrefix = 'partner.mail.account.row.';

  /// 邮箱账号编辑页根。
  static const ValueKey<String> partnerMailAccountPage = ValueKey<String>(
    'partner.mail.account.page',
  );

  /// 已确认收件人子页根。
  static const ValueKey<String> partnerMailConfirmedPage = ValueKey<String>(
    'partner.mail.confirmed.page',
  );

  /// 已确认收件人列表的根。
  static const ValueKey<String> partnerMailConfirmedList = ValueKey<String>(
    'partner.mail.confirmed.list',
  );

  /// 已确认收件人子页的地址输入位。
  static const ValueKey<String> partnerMailConfirmedInput = ValueKey<String>(
    'partner.mail.confirmed.input',
  );

  /// 已确认收件人子页的「加入」按钮。
  static const ValueKey<String> partnerMailConfirmedAdd = ValueKey<String>(
    'partner.mail.confirmed.add',
  );

  /// 邮箱组「发信逐封确认」开关行。
  static const ValueKey<String> partnerMailConfirmEach = ValueKey<String>(
    'partner.mail.confirmEach',
  );

  /// 新收件人确认卡：卡片本体（根）。
  static const ValueKey<String> mailConfirmCard = ValueKey<String>(
    'mail.confirmCard',
  );

  /// 新收件人确认卡：「确认发送」按钮。
  static const ValueKey<String> mailConfirmCardConfirm = ValueKey<String>(
    'mail.confirmCard.confirm',
  );

  /// 新收件人确认卡：「这次不发」按钮。
  static const ValueKey<String> mailConfirmCardCancel = ValueKey<String>(
    'mail.confirmCard.cancel',
  );

  /// 账号编辑页「删除账号」按钮。
  static const ValueKey<String> partnerMailAccountDelete = ValueKey<String>(
    'partner.mail.account.delete',
  );

  // ---------------------------------------------------------------------------
  // 工作区登记页（设置 → 能力与权限 → 工作区；契约 `05` §5.1.6、`02` §2.4.1）
  //
  // 2026-11-18 批E1 逐页走查时补的：要点的按钮与要读的输入位原先只有字面量
  // 写在 widget 里，脚本只能靠坐标点（对话框里的坐标随键盘一变就错），
  // 所以按 K1/K2 收进本文件。值沿用走查时已经落盘的 `workspace.*` 字面值。
  // ---------------------------------------------------------------------------

  /// 工作区页「+ 登记工作区」按钮（值沿用走查时已落盘的 `workspace.add`）。
  static const ValueKey<String> workspaceAdd = ValueKey<String>(
    'workspace.add',
  );

  /// 登记对话框的四个输入位（区名 / 目录路径 / 引擎工作区 id / 职责 / 触发词）。
  static const ValueKey<String> workspaceFieldKey = ValueKey<String>(
    'workspace.field.key',
  );
  static const ValueKey<String> workspaceFieldPath = ValueKey<String>(
    'workspace.field.path',
  );
  static const ValueKey<String> workspaceFieldEngine = ValueKey<String>(
    'workspace.field.engine',
  );
  static const ValueKey<String> workspaceFieldDuty = ValueKey<String>(
    'workspace.field.duty',
  );
  static const ValueKey<String> workspaceFieldTriggers = ValueKey<String>(
    'workspace.field.triggers',
  );

  /// 登记对话框的「取消」「登记」。
  static const ValueKey<String> workspaceDialogCancel = ValueKey<String>(
    'workspace.dialog.cancel',
  );
  static const ValueKey<String> workspaceDialogConfirm = ValueKey<String>(
    'workspace.dialog.confirm',
  );

  /// 拒绝登记弹窗的「知道了」。
  static const ValueKey<String> workspaceRefuseOk = ValueKey<String>(
    'workspace.refuse.ok',
  );

  /// 「浏览电脑目录」按钮（路径输入位下方）。
  static const ValueKey<String> workspaceBrowseOpen = ValueKey<String>(
    'workspace.browse.open',
  );

  /// 浏览目录弹窗的「上一层」「选这个目录」以及「取消」。
  static const ValueKey<String> workspaceBrowseUp = ValueKey<String>(
    'workspace.browse.up',
  );
  static const ValueKey<String> workspaceBrowsePick = ValueKey<String>(
    'workspace.browse.pick',
  );

  /// 浏览目录里每一行的前缀（后缀是条目名）；裸 String 前缀，不进 [all]。
  static const String workspaceBrowseEntryPrefix = 'workspace.browse.entry.';

  /// 宿主待答卡（审批卡 / 提问卡）的根。
  ///
  /// 卡按 `eventId` 区分，键名里带 eventId 会污染自动化清单，所以这里只放
  /// 固定那几件：根、两个审批按钮、选项按钮前缀。
  ///
  /// **值保持 `hostAsk.card.*` 不变**（K3：已发布的 key 不重命名）。这四个值
  /// 随 M5c-2 的 `aa67f59` 之前的提交发布过，改成 `partner.*` 前缀等于静默
  /// 打断已存在的脚本；要改就新增一个 key、老 key 保留。
  static const ValueKey<String> partnerAskCardRoot = ValueKey<String>(
    'hostAsk.card.root',
  );

  /// 审批卡「允许一次」。
  static const ValueKey<String> partnerAskCardAllowOnce = ValueKey<String>(
    'hostAsk.card.allowOnce',
  );

  /// 审批卡「拒绝」。
  static const ValueKey<String> partnerAskCardReject = ValueKey<String>(
    'hostAsk.card.reject',
  );

  /// 提问卡的选项按钮前缀（后缀是 `<问题 id>.<选项标签>`）。
  /// 裸 String 前缀，与 [partnerShieldPermRowPrefix] 同形：不进 [all]。
  static const String partnerAskCardOptionPrefix = 'hostAsk.card.option.';

  /// 可热改组第四行「沉默上限」（D66）的输入框。
  ///
  /// 字面量**故意不带 `fingerprint` 段**：前三行是伙伴指纹页里模型可调的配置，
  /// 这一项是壳侧用户设置（契约 `02` §2.12.4），键名如实区分两者。
  static const ValueKey<String> partnerHotConfigSilenceLimit =
      ValueKey<String>('partner.hotConfig.silenceLimit');

  /// 「沉默上限」旁的保存按钮。
  static const ValueKey<String> partnerHotConfigSilenceLimitSave =
      ValueKey<String>('partner.hotConfig.silenceLimit.save');


  /// 可热改组「宿主提问多久后才打扰我」的档位选择器。
  static const ValueKey<String> partnerHotConfigAskDebounce = ValueKey<String>(
    'partner.hotConfig.askDebounce',
  );

  /// 可热改组「人插话后多久交还伙伴」的档位选择器。
  static const ValueKey<String> partnerHotConfigAutoResume = ValueKey<String>(
    'partner.hotConfig.autoResume',
  );

  /// 账号编辑页：邮箱地址。
  static const ValueKey<String> partnerMailFieldEmail = ValueKey<String>(
    'partner.mail.field.email',
  );

  /// 账号编辑页：显示名。
  static const ValueKey<String> partnerMailFieldDisplayName = ValueKey<String>(
    'partner.mail.field.displayName',
  );

  /// 账号编辑页：登录名。
  static const ValueKey<String> partnerMailFieldUserName = ValueKey<String>(
    'partner.mail.field.userName',
  );

  /// 账号编辑页：收信服务器。
  static const ValueKey<String> partnerMailFieldIncomingHost = ValueKey<String>(
    'partner.mail.field.incomingHost',
  );

  /// 账号编辑页：收信端口。
  static const ValueKey<String> partnerMailFieldIncomingPort = ValueKey<String>(
    'partner.mail.field.incomingPort',
  );

  /// 账号编辑页：收信加密方式。
  static const ValueKey<String> partnerMailFieldIncomingSecurity =
      ValueKey<String>('partner.mail.field.incomingSecurity');

  /// 账号编辑页：发信服务器。
  static const ValueKey<String> partnerMailFieldOutgoingHost = ValueKey<String>(
    'partner.mail.field.outgoingHost',
  );

  /// 账号编辑页：发信端口。
  static const ValueKey<String> partnerMailFieldOutgoingPort = ValueKey<String>(
    'partner.mail.field.outgoingPort',
  );

  /// 账号编辑页：发信加密方式。
  static const ValueKey<String> partnerMailFieldOutgoingSecurity =
      ValueKey<String>('partner.mail.field.outgoingSecurity');

  /// 账号编辑页：已发送文件夹。
  static const ValueKey<String> partnerMailFieldSentFolder = ValueKey<String>(
    'partner.mail.field.sentFolder',
  );

  /// 账号编辑页：授权码。
  static const ValueKey<String> partnerMailFieldPassword = ValueKey<String>(
    'partner.mail.field.password',
  );

  /// 账号编辑页「测试连接」按钮。
  static const ValueKey<String> partnerMailProbe = ValueKey<String>(
    'partner.mail.probe',
  );

  /// 账号编辑页「保存」按钮。
  static const ValueKey<String> partnerMailSave = ValueKey<String>(
    'partner.mail.save',
  );


  // ---- 设置四层重构新增（契约 08 §8.8.2）----
  /// 设置 hub 第一张卡首行的伙伴锚点。
  static const ValueKey<String> settingsHubPartnerAnchor = ValueKey<String>('settings.hub.partnerAnchor');

  /// 形象与人格页首部的头像 + 显示名 + 当前人格锚点。
  static const ValueKey<String> settingsPersonaAnchor = ValueKey<String>('settings.persona.anchor');

  /// 形象与人格页打开角色包入口。
  static const ValueKey<String> settingsPersonaOpenPacks = ValueKey<String>('settings.persona.openPacks');

  /// 形象与人格页重载人格入口。
  static const ValueKey<String> settingsPersonaReload = ValueKey<String>('settings.persona.reload');

  /// 形象与人格页「悬浮窗陪伴状态」行（点开选四种陪伴状态）。
  static const ValueKey<String> settingsPersonaOverlayPresence = ValueKey<String>('settings.persona.overlayPresence');

  /// 形象与人格页「有消息时临时露面」开关。
  static const ValueKey<String> settingsPersonaOverlayTempPeek = ValueKey<String>('settings.persona.overlayTempPeek');

  /// 形象与人格页「恢复冒泡 / 叫出来」召回行。
  static const ValueKey<String> settingsPersonaOverlayRecall = ValueKey<String>('settings.persona.overlayRecall');

  /// 记忆与成长页打开人物表入口。
  static const ValueKey<String> settingsMemoryOpenPeople = ValueKey<String>('settings.memory.openPeople');

  /// 沟通与协同页的进度轻推档位。
  static const ValueKey<String> settingsCadenceNudge = ValueKey<String>('settings.cadence.nudge');

  /// 沟通与协同页的进度同步间隔档位。
  static const ValueKey<String> settingsCadenceSyncInterval = ValueKey<String>('settings.cadence.syncInterval');

  /// 服务器与账号页的服务器地址输入。
  static const ValueKey<String> settingsRemoteAccountServer = ValueKey<String>('settings.remoteAccount.server');

  /// 服务器与账号页的登录入口。
  static const ValueKey<String> settingsRemoteAccountLogin = ValueKey<String>('settings.remoteAccount.login');

  /// 服务器与账号页的本机设备名输入。
  static const ValueKey<String> settingsRemoteAccountDeviceName = ValueKey<String>('settings.remoteAccount.deviceName');

  /// 服务器与账号页的扫码配对入口。
  static const ValueKey<String> settingsRemoteAccountPair = ValueKey<String>('settings.remoteAccount.pair');

  /// 服务器与账号页的退出登录入口。
  static const ValueKey<String> settingsRemoteAccountLogout = ValueKey<String>('settings.remoteAccount.logout');

  /// 已配对电脑页的连接与断开入口。
  static const ValueKey<String> settingsRemoteHostsConnect = ValueKey<String>('settings.remoteHosts.connect');

  /// 已配对电脑页的刷新列表入口。
  static const ValueKey<String> settingsRemoteHostsRefresh = ValueKey<String>('settings.remoteHosts.refresh');

  /// 已配对电脑页的现场直控入口。
  static const ValueKey<String> settingsRemoteHostsOpenScreen = ValueKey<String>('settings.remoteHosts.openScreen');

  /// 工作区管理页底部的「恢复默认顺序」（清掉用户拖拽顺序，回到默认排序）。
  static const ValueKey<String> remoteWorkspaceResetOrder = ValueKey<String>('remote.workspace.resetOrder');

  /// 宿主套件页的包装状态行。
  static const ValueKey<String> settingsHostKitState = ValueKey<String>('settings.hostKit.state');

  /// 宿主套件页的一键复检入口。
  static const ValueKey<String> settingsHostKitRecheck = ValueKey<String>('settings.hostKit.recheck');

  /// 宿主套件页的电脑端安装指引。
  static const ValueKey<String> settingsHostKitGuide = ValueKey<String>('settings.hostKit.guide');

  /// 系统权限总览页的授权汇总行。
  static const ValueKey<String> settingsPermissionsSummary = ValueKey<String>('settings.permissions.summary');

  /// 屏幕观察页的采集状态行。
  static const ValueKey<String> settingsObservationStatus = ValueKey<String>('settings.observation.status');

  /// 邮箱账号页的已确认收件人入口。
  static const ValueKey<String> settingsMailAccountsOpenConfirmed = ValueKey<String>('settings.mailAccounts.openConfirmed');

  /// 工作区页的宿主技能入口。
  static const ValueKey<String> settingsWorkspacesOpenSkills = ValueKey<String>('settings.workspaces.openSkills');

  /// 通知与提醒页的提醒默认值入口。
  static const ValueKey<String> settingsNotificationsLead = ValueKey<String>('settings.notifications.lead');

  /// 通知与提醒页的逻辑日起点输入。
  static const ValueKey<String> settingsNotificationsAlldayTime = ValueKey<String>('settings.notifications.alldayTime');

  /// 通知与提醒页的免打扰时段。
  static const ValueKey<String> settingsNotificationsQuietHours = ValueKey<String>('settings.notifications.quietHours');

  /// 通知与提醒页的「临时安静（不弹悬浮气泡）」行。
  static const ValueKey<String> settingsNotificationsOverlayQuiet = ValueKey<String>('settings.notifications.overlayQuiet');

  /// 数据存储页的观察留存天数档位。
  static const ValueKey<String> settingsStorageRetention = ValueKey<String>('settings.storage.retention');

  /// 数据存储页的脱敏策略档位。
  static const ValueKey<String> settingsStorageCapturePolicy = ValueKey<String>('settings.storage.capturePolicy');

  /// 日志诊断页的复制报告入口。
  static const ValueKey<String> settingsDiagnosticsCopyReport = ValueKey<String>('settings.diagnostics.copyReport');

  /// 历史「上传日志」按钮键（旧代码里的字面量键，K3 不改名，保留给既有脚本）。
  static const ValueKey<String> devpackUploadLogs = ValueKey<String>('devpack.uploadLogs');

  /// 日志诊断页的主操作：上传本次运行日志。
  static const ValueKey<String> settingsDiagnosticsUploadLogs = ValueKey<String>('settings.diagnostics.uploadLogs');

  /// 日志诊断页「附带诊断快照」开关。
  static const ValueKey<String> settingsDiagnosticsUploadDiagSnapshot = ValueKey<String>('settings.diagnostics.uploadDiagSnapshot');

  /// 日志诊断页「附带伙伴全量状态与记忆」开关。
  static const ValueKey<String> settingsDiagnosticsUploadPartnerState = ValueKey<String>('settings.diagnostics.uploadPartnerState');

  /// 日志诊断页「上传伙伴范围」分段选择器。
  static const ValueKey<String> settingsDiagnosticsPartnerStateScope = ValueKey<String>('settings.diagnostics.partnerStateScope');

  /// 上传成功后复制归档名。
  static const ValueKey<String> settingsDiagnosticsCopyArchive = ValueKey<String>('settings.diagnostics.copyArchive');

  /// 日志诊断页折叠区「日志面板与落点」的展开行。
  static const ValueKey<String> settingsDiagnosticsLogsToggle = ValueKey<String>('settings.diagnostics.logsToggle');

  /// 日志诊断页底部的「开发工具」三级页入口。
  static const ValueKey<String> settingsDevToolsEntry = ValueKey<String>('settings.diagnostics.devTools');

  static const List<ValueKey<String>> all = <ValueKey<String>>[
    boot,
    home,
    chatSend,
    taskOpen,
    taskNewButton,
    confirmCard,
    logMarker,
    updateCheck,
    storageGrant,
    routerProbe,
    observationToggle,
    observationPeriod,
    observationOpen,
    personaPanel,
    workspacePanel,
    notesWorkbench,
    notesFolderTree,
    notesTypeManager,
    notesSearch,
    notesList,
    notesEmptyState,
    notesCreate,
    notesEditorTitle,
    notesEditorContent,
    notesEditorMove,
    notesEditorSave,
    notesEditorDelete,
    notesEditorPreview,
    libraryDetail,
    libraryDetailOpen,
    taskSheet,
    taskSheetConfirm,
    taskSheetDoneToggle,
    taskSheetFocusEntry,
    taskSheetOrgAddChild,
    focusReviewOpen,
    calendarOpen,
    calendarTitle,
    calendarToday,
    calendarUnscheduled,
    calendarOverflow,
    calendarNewTask,
    settingsProviderName,
    settingsBaseUrl,
    settingsModelId,
    settingsApiKey,
    settingsMultimodal,
    settingsSave,
    settingsProbe,
    settingsStatus,
    settingsBuiltinChannels,
    settingsBuiltinChannelSource,
    settingsBuiltinEmpty,
    // 按需视图容器（契约 `09` §9.6.2 第 3 条；E8）
    onDemandView,
    onDemandViewExpand,
    onDemandViewSave,
    onDemandViewClose,
    // 伙伴专属页与工作线（M5a）
    partnerHome,
    partnerHomeAvatar,
    partnerHomeWorkline,
    partnerHomeRefreshing,
    partnerHomeRefreshedAt,
    partnerKeyWorkline,
    partnerKeyShield,
    partnerKeyScreen,
    partnerKeyClock,
    partnerKeyFingerprint,
    partnerWorklineList,
    partnerWorklineEmpty,
    partnerWorklineDetail,
    partnerWorklineDetailSteps,
    partnerStatusStrip,
    partnerStatusStop,
    partnerStatusInspect,
    partnerBubbleMenuCopy,
    partnerPlaceholderShield,
    partnerRemoteScreen,
    remotePathLabel,
    partnerRemoteScreenBack,
    partnerRemoteScreenOpenSession,
    partnerRemoteSessionList,
    partnerRemoteSessionStream,
    partnerPlaceholderScreen,
    partnerPlaceholderClock,
    partnerFingerprint,
    // 盾牌页（M5c-1 W2）
    partnerShieldPage,
    partnerShieldRuleRegex,
    partnerShieldRuleManual,
    partnerShieldHits,
    partnerShieldFalsePositive,
    partnerShieldFilesRevoke,
    partnerShieldAdvanced,
    partnerShieldShizukuAction,
    partnerShieldPolicySelector,
    partnerShieldFinanceToggle,
    partnerShieldSocialToggle,
    partnerShieldShellToggle,
    // 时钟页（M5c-1 W3）
    partnerClockPage,
    partnerClockDateAxis,
    partnerClockGrid,
    partnerClockRecords,
    // 人物表与设置（M5c-1 W4）
    partnerFingerprintPage,
    partnerFingerprintSections,
    partnerPersonTabs,
    partnerPersonList,
    partnerPersonDetail,
    partnerPersonFactBlock,
    partnerFingerprintState,
    partnerFingerprintAnchor,
    partnerFingerprintMaintenance,
    partnerFingerprintNarrative,
    partnerFingerprintMemory,
    partnerFingerprintGraph,
    partnerFingerprintGraphFilters,
    partnerPersonMergeConfirm,
    partnerPersonRetractConfirm,
    // 她的记忆浏览器（档案页第三段）
    partnerMemoryFilterTabs,
    partnerMemorySearch,
    partnerMemoryList,
    partnerMemorySkippedNotice,
    partnerMemoryDetail,
    partnerMemoryForgetConfirm,
    partnerSettingsPersona,
    partnerSettingsMemory,
    partnerSettingsConsolidate,
    partnerSettingsModel,
    partnerSettingsMail,
    partnerSettingsHotConfig,
    partnerMemoryExport,
    partnerMemoryImport,
    partnerMemoryClear,
    partnerMemoryKeptUnsnapshotted,
    partnerKeptUnsnapshottedPage,
    partnerMemoryBackup,
    partnerMemoryTrash,
    partnerMemoryForget,
    partnerBackupPage,
    partnerBackupRunNow,
    partnerMemoryTrashPage,
    partnerMemoryForgetPage,
    partnerFingerprintToSettings,
    partnerConsolidateInterval,
    partnerConsolidateSuppress,
    partnerConsolidateRunOnce,
    partnerModelRouterRow,
    partnerMailAccountAdd,
    partnerMailAccountPage,
    partnerMailConfirmedPage,
    partnerMailConfirmEach,
    partnerMailAccountDelete,
    partnerAskCardRoot,
    partnerAskCardAllowOnce,
    partnerAskCardReject,
    partnerHotConfigSilenceLimit,
    partnerHotConfigSilenceLimitSave,
    partnerHotConfigAskDebounce,
    partnerHotConfigAutoResume,
    partnerMailFieldEmail,
    partnerMailFieldDisplayName,
    partnerMailFieldUserName,
    partnerMailFieldIncomingHost,
    partnerMailFieldIncomingPort,
    partnerMailFieldIncomingSecurity,
    partnerMailFieldOutgoingHost,
    partnerMailFieldOutgoingPort,
    partnerMailFieldOutgoingSecurity,
    partnerMailFieldSentFolder,
    partnerMailFieldPassword,
    partnerMailProbe,
    partnerMailSave,
    partnerMailConfirmedList,
    partnerMailConfirmedAdd,
    partnerMailConfirmedInput,
    mailConfirmCard,
    mailConfirmCardConfirm,
    mailConfirmCardCancel,
    workspaceAdd,
    workspaceFieldKey,
    workspaceFieldPath,
    workspaceFieldEngine,
    workspaceFieldDuty,
    workspaceFieldTriggers,
    workspaceDialogCancel,
    workspaceDialogConfirm,
    workspaceRefuseOk,
    workspaceBrowseOpen,
    workspaceBrowseUp,
    workspaceBrowsePick,
    settingsDiagnosticsCopyReport,
    devpackUploadLogs,
    settingsDiagnosticsUploadLogs,
    settingsDiagnosticsUploadDiagSnapshot,
    settingsDiagnosticsUploadPartnerState,
    settingsDiagnosticsPartnerStateScope,
    settingsDiagnosticsCopyArchive,
    settingsDiagnosticsLogsToggle,
    settingsDevToolsEntry,
    settingsStorageCapturePolicy,
    settingsStorageRetention,
    settingsNotificationsOverlayQuiet,
    settingsNotificationsQuietHours,
    settingsNotificationsAlldayTime,
    settingsNotificationsLead,
    settingsWorkspacesOpenSkills,
    settingsMailAccountsOpenConfirmed,
    settingsObservationStatus,
    settingsPermissionsSummary,
    settingsHostKitGuide,
    settingsHostKitRecheck,
    settingsHostKitState,
    settingsRemoteHostsOpenScreen,
    remoteWorkspaceResetOrder,
    settingsRemoteHostsRefresh,
    settingsRemoteHostsConnect,
    settingsRemoteAccountLogout,
    settingsRemoteAccountPair,
    settingsRemoteAccountDeviceName,
    settingsRemoteAccountLogin,
    settingsRemoteAccountServer,
    settingsCadenceSyncInterval,
    settingsCadenceNudge,
    settingsMemoryOpenPeople,
    settingsPersonaOverlayRecall,
    settingsPersonaOverlayTempPeek,
    settingsPersonaOverlayPresence,
    settingsPersonaReload,
    settingsPersonaOpenPacks,
    settingsPersonaAnchor,
    settingsHubPartnerAnchor,
    partnerKeptUnsnapshottedCleanup,
    partnerTopBarRemoteButton,
  partnerActiveSessionOpenRemote,
    partnerTopBarDualCapsule,
  ];
}
