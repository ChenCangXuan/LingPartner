/// 在场层与触达管道的启动装配（W5-1 第 3 笔 3e-1 从 `lib/main.dart` 下沉）。
///
/// 本文件只承接两件事：触达投递管道的启动，与在场协调器的构造 + 启动。
/// 两者读的都是「同一时刻的在场 / 观察 / 数据层句柄」，所以放在同一处；
/// 入口文件只调本文件的公开函数，不再持有这两段被源码级测试钉住的原文。
///
/// 状态一律落在 [AppRuntimeContainer.instance]，本文件不持第二份。
library;

import '../../core/partner/companion_profile.dart';
import '../../data/partner_data_layer.dart';
import '../../present/bridge_impl.dart';
import '../../present/derivation_inputs_source.dart';
import '../../present/outreach_dispatcher.dart';
import '../../present/pack_paths.dart';
import '../../present/presence_coordinator.dart';
import '../../router/conversation_runner.dart';
import '../../router/partner_runner_pool.dart';
import '../bootstrap.dart' as boot;
import 'app_runtime_container.dart';
import 'lightweight_runner.dart' as lightweight_runner;

/// 真实思考态的取值口：口径只有一条——会话运行器对外的
/// `PartnerTurnBusySnapshot.isUserTurnBusy`（契约 `02` §2.12.1）。
///
/// 系统唤醒轮即使正在跑也是假；没有 runner（还没跑过一轮）时如实为假，
/// 不拿上次发言时间推测。
PartnerConversationRunner? get _activeRunner => lightweight_runner.activeRunner;

/// 启动触达投递管道（`07` §7.13）。
///
/// 低频定时，间隔只在 `kOutreachDispatchInterval` 一处取值；依赖都是惰性闭包
/// （桥接在在场闭包里才建好）。`taskDatabase` 是 W1-3 候选生产端的数据源
/// （任务提醒）。
///
/// **2026-11-08 补 `lockScreen` / `fullPageVisible` 两个现场事实**（A8-12）：
/// 修前只传 `overlayShown`，抑制表六条件里四条恒不成立。锁屏态复用
/// `ObservationRuntime.keyguardLocked`（它是 `screenFacts` 流的唯一消费者，已是
/// 真源），不新建第二份查询。
///
/// **2026-11-09 修正 `fullPageVisible` 的取值来源**：A8-12 当时把它与
/// `overlayShown` 接成同一个表达式（都是 `presentBridge?.desiredVisible`），于是
/// `routeFor` 第 1 步 `overlayShown && !isFullPageVisible` 恒假、第 2 步恒真，
/// 触达**一律走未实现的 `fullPageStrip`**
/// （`lib/present/outreach_port_impl.dart` 返 `surface-not-wired`）
/// → `recordShown` 不写 → `outreach_effects` 恒空 → 预算与静默窗两道闸同时归零。
/// 二者语义互斥，必须取互补量：`fullPageVisible` 的真源是
/// `PresenceCoordinator.desiredVisible` 的取反
/// （`lib/present/presence_coordinator.dart::PresenceCoordinator.desiredVisible`
/// 即 `desiredVisible => !_fullPageVisible`），而 `overlayShown` 保留
/// `presentBridge.desiredVisible`（桥接侧「请系统显示过没有」的期望态，初值 true
/// 与服务起来即 show 对齐）。**不要**再让这两个参数指向同一个 getter。
void startOutreachDeliveryPipeline() {
  final PresenceCoordinator? presenceCoordinator =
      AppRuntimeContainer.instance.presenceCoordinator;
  startOutreachDelivery(
    partnerDatabase: () => AppRuntimeContainer.instance.partnerDataLayer
        ?.partnerDatabase,
    bubbleSink: () => boot.presentBridge,
    taskDatabase: () => AppRuntimeContainer.instance.partnerDataLayer
        ?.taskDatabase,
    obsDatabase: () => AppRuntimeContainer.instance.obsStoreHandle,
    overlayShown: () => boot.presentBridge?.desiredVisible ?? false,
    lockScreen: () => AppRuntimeContainer.instance.observationRuntime
        ?.keyguardLocked ?? false,
    // **2026-11-11 改为读独立事实**：修前写成
    // `!(presenceCoordinator?.desiredVisible ?? true)`，那时 `desired` 只有
    // 「完整页可见」一个输入，取反恰好等于 `fullPageVisible`。
    // 现在 `desired` 多了「用户临时关掉伙伴」这个输入，取反会在用户关掉
    // 宠物后变成 `true` —— 触达会误判「用户在完整对话页里」，把气泡
    // 推给一个用户明确关掉的表面。两个事实各自读自己的 getter。
    fullPageVisible: () => presenceCoordinator?.fullPageVisible ?? false,
    onDeliveredReminder: cueDeliveredReminder,
  );
}

/// 构造并启动在场协调器（契约 `07` §7.5.1、§7.11）。
///
/// **只调用一次 `start()`**。首版写了两处：先 `unawaited(start())`，又在下面
/// 的闭包里再 `start()` 一次。两个并发 MethodChannel 调用打到同一条通道，
/// 第二个 Future 永不完成——表现是日志停在「宿主已启动」之后全静默，
/// 协调器根本没跑起来。
///
/// 返回的就是写进容器的那个实例（调用方接着用它下发快照 / 装活动转译层）。
Future<PresenceCoordinator> startPresenceCoordinator({
  required MethodChannelPresentBridge bridge,
  required String? externalPackRoot,
}) async {
  // **浮窗只有一张脸**：显式传当前活跃人格，不在构造点兜底取首键。
  final PresenceCoordinator presenceCoordinator = PresenceCoordinator(
    personaKey: CompanionProfileStore.activePersonaKey,
    writer: bridge,
    inputs: () => DerivationInputsSource.forFilesDir(
      AppRuntimeContainer.instance.partnerDataLayer?.filesDir,
      personaKeys: kBundledPersonaKeys,
      // 真实思考态与流式态：同时聚合轻量层 runner 与完整对话页 PartnerRunnerPool。
      userTurnBusy: () =>
          (_activeRunner?.busySnapshot.isUserTurnBusy ?? false) ||
          PartnerRunnerPool.shared.anyUserTurnBusy,
      userTurnStreaming: () =>
          (_activeRunner?.isUserTurnStreaming ?? false) ||
          PartnerRunnerPool.shared.anyUserTurnStreaming,
    ).read(),
    packAssetRoot: kPlaceholderPackRoot,
    externalPackRoot: externalPackRoot,
  );
  AppRuntimeContainer.instance.presenceCoordinator = presenceCoordinator;
  PartnerConversationRunner.processTurnPersistedHook =
      lightweight_runner.dispatchPersistedTurnReachability;
  await presenceCoordinator.start();
  return presenceCoordinator;
}
