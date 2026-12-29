import 'dart:async';

import 'package:path_provider/path_provider.dart';

import 'package:dshpartner/app/bootstrap.dart' as boot;
// 导航注入点（批 G14）：`navigate` / `pop` 的语义由 app 的路由表与内层
import 'package:dshpartner/app/runtime/attention_feeds.dart' as attention_feeds;
import 'package:dshpartner/app/runtime/attention_turn_bootstrap.dart'
    as attention_turn_bootstrap;
import 'package:dshpartner/app/runtime/bubble_interaction_router.dart';
import 'package:dshpartner/app/runtime/lightweight_composer.dart';
import 'package:dshpartner/app/runtime/lightweight_runner.dart' as lightweight_runner;
import 'package:dshpartner/app/runtime/presence_bootstrap.dart' as presence_bootstrap;
// Navigator 定义，devtest 只认注入。main 是唯一同时认识两边的地方。
import 'package:dshpartner/core/logging/app_logger.dart';
// `selectSentMailbox` 带 `@visibleForTesting`：发信归档与探针必须是同一份选择
// 逻辑（另写一份会让「探针说选它」与「归档真写它」脱钩）。唯一调用点在 debug-only
// 的探针读数里，生产路径不上这里，故就地压掉这条 lint。
// ignore: invalid_use_of_visible_for_testing_member
import 'package:dshpartner/present/bridge_impl.dart';
import 'package:dshpartner/present/outreach_arbiter.dart' show MergedOutreach;
import 'package:dshpartner/present/outreach_port_impl.dart';
import 'package:dshpartner/services/reminder/reminder_service.dart';
import 'package:dshpartner/present/host_launcher.dart';
import 'package:dshpartner/present/activity_tap.dart';
import 'package:dshpartner/present/pack_installer.dart';
import 'package:dshpartner/present/pack_paths.dart';
import 'package:dshpartner/present/pack_prefs.dart';
import 'package:dshpartner/present/presence_coordinator.dart';
// 会话窗口在进程内的持有者（契约 `04` §4.7.9）：窗口进程内只建一次，
// 两个装配点（轻量层提交、伙伴会话页）共用同一个单例。


Future<void> stageOutreachPipeline() async {
      // 触达投递管道（07 §7.13）：装配与取值口径见
      // lib/app/runtime/presence_bootstrap.dart::startOutreachDeliveryPipeline。
      presence_bootstrap.startOutreachDeliveryPipeline();
}

Future<void> stagePresenceCoordinator() async {
      // 伙伴宿主服务 + 在场协调器（契约 07 §7.3.1、§7.5.1、§7.11）。
      //
      // **只调用一次 `start()`**。首版写了两处：先 `unawaited(start())`，
      // 又在下面的闭包里再 `start()` 一次。两个并发 MethodChannel 调用打到
      // 同一条通道，第二个 Future 永不完成——表现是日志停在「宿主已启动」
      // 之后全静默，协调器根本没跑起来。
      //
      // 顺序也是必须的：**先等服务起来再下发快照**。Kotlin 侧
      // `applySnapshot` 在服务不存在时返回 `service-not-running`，
      // 快照被丢弃，宠物就是一个空白方块。
      unawaited(() async {
        try {
          // 先打印再 await：如果这条都不出现，说明闭包本身没执行；
          // 如果出现了但没有下一条，说明 `start()` 的 Future 没完成。
          // 这两种情况的排查方向完全不同，所以必须分开观测。
          AppLogger.instance.i('[trace] 在场闭包进入', tag: LogTag.ui);
          final bool started = await PartnerHostLauncher.start();
          AppLogger.instance.i('[trace] start() 返回 $started', tag: LogTag.ui);
          if (!started) {
            AppLogger.instance.w('伙伴宿主未启动，跳过首帧下发', tag: LogTag.ui);
            return;
          }
          AppLogger.instance.i('在场协调器启动中', tag: LogTag.ui);
          // **保存桥接实例**：轻量层的两条上行链路（输入提交 / 展开完整对话）
          // 要靠它的流来消费。首版把它内联在构造参数里，实例没人持有，
          // 于是 `.listen` 永远无处可挂——那两条链在协议层是通的、
          // 在运行时是死的。用户看到的是「打字发出去没下文」「点展开没反应」。
          // **复用预建实例**（见 `runApp` 之前那次）：新建第二个会让
          // 轻量层的上行链路挂到另一个实例的流上。
          final MethodChannelPresentBridge bridge =
              boot.presentBridge ?? MethodChannelPresentBridge();
          boot.presentBridge = bridge;
          await PartnerPackPrefs().loadIntoNotifier();
          final String? startupPack = currentCompanionPackId;
          final String supportPath =
              (await getApplicationSupportDirectory()).path;
          final String? initialExternal = startupPack == null
              ? null
              : externalPackRootIfPresent(supportPath, startupPack);
          final PresenceCoordinator presenceCoordinator =
              await presence_bootstrap.startPresenceCoordinator(
                bridge: bridge,
                externalPackRoot: initialExternal,
              );
          // **多角色素材后台检查 / 首装自动拉取**：若本机尚无任何外部角色包，
          // 拉取在线目录 `catalog.json` 并自动下载默认角色包（如 gemini）；
          // 已有启用角色时后台静默比对哈希并在有更新时平滑切换。
          unawaited(() async {
            if (PackInstaller.defaultCatalogUrl.isEmpty) return;
            final PackInstaller installer = PackInstaller();
            try {
              if (startupPack == null) return;
              final PackCatalog? catalog = await installer.fetchCatalog();
              final PackCatalogEntry? entry = catalog?.findPack(startupPack);
              if (entry == null || currentCompanionPackId != startupPack) return;
              final PackInstallResult install = await installer.installDescriptor(entry.toDescriptor());
              if (install.outcome == PackInstallOutcome.installed &&
                  currentCompanionPackId == startupPack) {
                await presenceCoordinator.switchPackFromConfig(supportDir: supportPath);
              }
            } catch (error) {
              AppLogger.instance.w(
                '伙伴素材安装失败 type=${error.runtimeType}',
                tag: LogTag.ui,
              );
            } finally {
              installer.dispose();
            }
          }());
          // **活动转译层接线**（2026-11-08 补，A9/在场链的 W3 收口项）。
          //
          // 修前：`lib/present/presence_coordinator.dart` 的注释自己写着
          // 「第一段（`ActivityTap`）的事件源由 `main.dart` / Router 推进来
          // ——那属 W3 的收口项，不在本类能力范围内」。
          //
          // 也就是说：聚合器（`ActivityAggregator`）在跑、协调器在听，
          // **但上游没有输入**——`ActivityTap` 的 24 个回调零调用。
          // 后果是活动信号恒 `unknown`，`drowsy` / `completed` 的窗口判定
          // 永远不触发，宠物永远停在 idle。
          //
          // 现在把转译层的输出接到 `pushActivity`（聚合器的唯一入口）。
          // 转译层本身不聚合、不定时、不决策——那些归聚合器与协调器。
          boot.activityTap = ActivityTap(
            emit: presenceCoordinator.pushActivity,
            clock: () => DateTime.now(),
          );
          // 起手先报一次「宿主就绪」：协调器据此把 state 从 unknown 推进到 idle，
          // 而不是等第一次用户手势（那可能几分钟都不来）。
          boot.activityTap!.onHostReady();
          wireLightweightLinks(
            bridge,
            onSubmit: lightweight_runner.handleLightweightSubmit,
            onOfferDuePromises: attention_feeds.offerDuePromises,
          );
          // 无论此前是否打开过完整对话页或提交过轻量消息，冷启就无条件点亮唯一触发链；
          // 并把增强气泡交互单写路由及 pack/投递回执一并挂到共享桥接上。
          attention_turn_bootstrap.ensureLightweightAttentionTurnTrigger();
          BubbleInteractionRouter.instance.attach(bridge);
          OutreachPortImpl.globalPackProvider = () => presenceCoordinator.pack;
          OutreachPortImpl.onGlobalBubbleDelivered = (MergedOutreach item) {
            ReminderService.instance?.markBubbleDelivered(
              taskId: item.taskId,
              occurrenceId: item.occurrenceId,
            );
          };
          // **不要在这里收起悬浮层**。
          // 首页是壳的容器（`DevHomePage`），宠物由 overlay 承载——它默认就该可见。
          // 只有真正打开 `PartnerConversationPage` 时才收起，那由该页的
          // `initState` 负责（§7.3.1 唯一例外）。
          //
          // 曾经在这里写过 `setFullPageVisible(true)`，理由是「首页就是对话页」。
          // 首页改回容器后，那句会让悬浮层一启动就收起——
          // **用户永远看不到宠物**，产品前提直接失效。
          AppLogger.instance.i(
            '在场协调器就绪 state=${presenceCoordinator.state.wire} '
            'tier=${presenceCoordinator.tier} '
            'pack=${presenceCoordinator.pack != null}',
            tag: LogTag.ui,
          );
        } catch (error, stack) {
          // **必须捕获**：这是 unawaited 的 async 闭包，异常会被 zone
          // 吞掉而不出现在日志里——首版就是这样，日志停在「宿主已启动」，
          // 后面的失败完全不可见。
          AppLogger.instance.e(
            '在场协调器启动失败',
            tag: LogTag.ui,
            error: error,
            stackTrace: stack,
          );
        }
      }());
}

