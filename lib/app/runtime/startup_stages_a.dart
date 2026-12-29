import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:dshpartner/app/app.dart';
import 'package:dshpartner/app/bootstrap.dart' as boot;
import 'package:dshpartner/app/mail_confirm_card.dart' show mailConfirmHandlerFrom;
import 'package:dshpartner/app/settings/phone_confirm_dialog_host.dart' show phoneConfirmHandlerFrom, phoneConfirmRequestFromNativeMap;
// 导航注入点（批 G14）：`navigate` / `pop` 的语义由 app 的路由表与内层
import 'package:dshpartner/app/runtime/app_runtime_container.dart';
import 'package:dshpartner/app/runtime/persisted_turn_reachability.dart' show deliverReminderCard;
import 'package:dshpartner/app/runtime/lightweight_runner.dart' as lightweight_runner;
import 'package:dshpartner/app/runtime/live_routine_port.dart' as live_routine_port;
import 'package:dshpartner/app/runtime/memory_reads.dart' as memory_reads;
import 'package:dshpartner/bootstrap/edition_ports.dart';
import 'package:dshpartner/app/runtime/probes.dart' as probes;
import 'package:dshpartner/app/runtime/remote_session_bootstrap.dart' as remote_session_bootstrap;
// Navigator 定义，devtest 只认注入。main 是唯一同时认识两边的地方。
import 'package:dshpartner/core/providers/app_providers.dart' show SharedPreferencesCache;
import 'package:dshpartner/core/settings/logical_day_settings_provider.dart'
    show hydrateLogicalDayStartHourFromPrefs;
import 'package:dshpartner/core/config/app_version.dart';
import 'package:dshpartner/core/config/debug_tools.dart'; // 调试开关（用户 2026-11-08 裁定三层门）。
import 'package:dshpartner/core/logging/app_logger.dart';
import 'package:dshpartner/core/logging/stall_watchdog.dart';
import 'package:dshpartner/core/partner/companion_profile.dart';
import 'package:dshpartner/core/tts/tts_read_aloud_controller.dart';
import 'package:dshpartner/data/db/databases.dart' show RecordsDatabase;
import 'package:dshpartner/data/db/obs_store.dart';
import 'package:dshpartner/data/db/worker_assignment_store.dart';
import 'package:dshpartner/data/partner_data_layer.dart';
import 'package:dshpartner/app/automation_flow_binding.dart';
import 'package:dshpartner/data/session_history_store.dart';
// `selectSentMailbox` 带 `@visibleForTesting`：发信归档与探针必须是同一份选择
// 逻辑（另写一份会让「探针说选它」与「归档真写它」脱钩）。唯一调用点在 debug-only
// 的探针读数里，生产路径不上这里，故就地压掉这条 lint。
// ignore: invalid_use_of_visible_for_testing_member
import 'package:dshpartner/observe/automation/automation_rule_engine.dart' show AutomationNativeEvent, AutomationRuleEngine;
import 'package:dshpartner/observe/automation/automation_rule_store.dart' show AutomationRule, FileAutomationRuleStore;
import 'package:dshpartner/worker/local/agent_types.dart' show AssignmentRequest;
import 'package:dshpartner/worker/deferred_worker_step_sink.dart';
import 'package:dshpartner/worker/phone/mail_accounts.dart' show MailConfirmBridge;
import 'package:dshpartner/worker/phone/phone_carrier.dart' show CarrierOk, CarrierResult;
import 'package:dshpartner/worker/phone/phone_control_channel.dart' show PhoneControlChannel;
import 'package:dshpartner/worker/phone/phone_execution_guard.dart' show PhoneConfirmBridge, PhoneGuardDecision;
import 'package:dshpartner/worker/phone/phone_worker_assembly.dart' show PhoneWorkerRuntime;
import 'package:dshpartner/services/file_library/file_storage_service.dart'
    show FileStorageService;
import 'package:dshpartner/services/file_library/material_intake.dart'
    show BoundMaterialAttachments, MaterialIntake, NoteMaterialLinker;
import 'package:dshpartner/data/log_capture_policy_store.dart';
import 'package:dshpartner/present/bridge_impl.dart';
import 'package:dshpartner/present/bridge_protocol.dart';
import 'package:dshpartner/present/bridge_writer.dart';
import 'package:dshpartner/present/routine_assembly.dart'; // T11 例行任务端口装配（M6 W3）。
import 'package:dshpartner/present/routine_port_impl.dart'; // T11 例行端口与唤醒口类型（M6 W3）。
import 'package:dshpartner/present/routine_scheduler.dart'; // T11 到点扫描（M6 W4）。
import 'package:dshpartner/data/db/routine_store.dart'; // T11 例行任务仓储（M6 W2）。
import 'package:dshpartner/data/memory/persona_settings_store.dart';
// 会话窗口在进程内的持有者（契约 `04` §4.7.9）：窗口进程内只建一次，
// 两个装配点（轻量层提交、伙伴会话页）共用同一个单例。
import 'package:dshpartner/business/reminder_coordinator.dart';
import 'package:dshpartner/services/reminder/reminder_alarm_channel.dart';
import 'package:dshpartner/services/reminder/reminder_service.dart';
import 'package:dshpartner/features/remote_workbench/preview/remote_file_preview_launcher.dart'
    show RemoteFilePreviewLauncher;
import 'package:dshpartner/router/conversation_runner.dart'
    show PartnerConversationRunner;
import 'package:dshpartner/router/session_rotation.dart'
    show PartnerActivityClock;
import 'package:dshpartner/widgets/common/rich_markdown/partner_rich_markdown.dart'
    show PartnerRichMarkdown;
import 'package:dshpartner/worker/assignment_assembly.dart';
import 'package:dshpartner/worker/stopped_unreported_tracker.dart'
    show StoppedUnreportedRegistry;

import 'package:path/path.dart' as p;

Future<void> stageBindingsAndDebug() async {
      if (kDebugMode && EditionPorts.personal) {
        EditionPorts.owner!.bindDebug();
      } else {
        WidgetsFlutterBinding.ensureInitialized();
      }
}

Future<void> stageLoggingAndPreferences() async {
      try {
        await AppLogger.instance.init();
        AppLogger.diagnosticsProvider = probes.buildRuntimeDiagnosticSnapshot;
        PartnerConversationRunner.processTurnPersistedHook =
            lightweight_runner.dispatchPersistedTurnReachability;
        PartnerRichMarkdown.defaultMermaidPreviewOpener =
            (BuildContext ctx, String source) {
              unawaited(
                RemoteFilePreviewLauncher.openMermaidPreview(
                  ctx,
                  source: source,
                ),
              );
            };
        EditionPorts.owner?.bindDiagnostics();
        StallWatchdog.instance.start();
        AppLogger.instance.recordBreadcrumb('boot', 'logger_ready');
        final ({String version, int versionCode}) appInfo =
            await AppLogger.readAppInfoForTesting();
        final String version = appInfo.version.isEmpty ? 'unknown' : appInfo.version;
        AppLogger.instance.i(
          '应用启动 version=$version mode=${AppVersion.buildMode}',
          tag: LogTag.ui,
        );
        // 立即落盘：这一行是「启动到哪一步」的唯一锚点，留在内存缓冲里
        // 会在冷启失败或进程被杀时一起消失——而那正是最需要它的时刻。
        await AppLogger.instance.flush();
        // **运行态 App 版本**（D74）：配套包判定读运行时版本，不读编译期常量。
        //
        // `PackageInfo.fromPlatform()` 是异步的，而 Worker 端口装配是同步的
        // （`buildAssignmentPort` 必须在 Router 的同步 factory 里返回），所以
        // 启动期读一次、prime 进同步缓存；读不到只记一行、判定回落常量，
        // 绝不因为读版本失败阻断启动。
        try {
          final PackageInfo info = await PackageInfo.fromPlatform();
          primeRuntimeAppVersion(info.version);
        } catch (error) {
          AppLogger.instance.w(
            '运行态版本读取失败 ${AppLogger.summarizeError(error)}（配套判定回落常量）',
            tag: LogTag.ui,
          );
        }
        // **SharedPreferences 预热**（2026-11-10，迁入的 task 层需要）。
        //
        // 为什么必须在这里：`sharedPreferencesProvider` 是同步 `Provider`，
        // 而 `getInstance()` 是异步的。写在 `runApp` 之前的启动链里，
        // provider 就只读缓存、不碰异步（riverpod 的 overrides 数量
        // 不能在运行时变，同步缓存是唯一可行形态，详见
        // `lib/core/providers/app_providers.dart` 文件头）。
        //
        // 失败不阻断启动：读不到偏好只是"设置回到默认值"，
        // 比因为一个偏好库起不来就白屏好。provider 届时会抛
        // StateError 并在页面上暴露真实原因。
        try {
          SharedPreferencesCache.instance =
              await SharedPreferences.getInstance();
          hydrateLogicalDayStartHourFromPrefs(SharedPreferencesCache.instance);
          AppLogCapturePolicyState.current = await LogCapturePolicyStore()
              .read();
          unawaited(TtsReadAloudController.shared.initialize());
        } catch (prefsError) {
          AppLogger.instance.w(
            'SharedPreferences 初始化失败 ${AppLogger.summarizeError(prefsError)}',
            tag: LogTag.ui,
          );
        }
      } catch (error) {
        // 日志起不来时只能退到 print：这一行本身是它自己的最后证据。
        debugPrint('[boot] logger init failed: ${AppLogger.summarizeError(error)}');
      }

      // **调试开关读盘**（2026-11-08 用户裁定：调试工具只在 Debug 内保留，
      // 可从设置页开闭，也可被 Agent 直接操控）。
      //
      // 读盘失败不阻断启动：开关退回全关（那是安全默认——调试工具默认不显示）。
      try {
        await DebugTools.load();
      } catch (error) {
        debugPrint('[boot] debug tools load failed: ${AppLogger.summarizeError(error)}');
      }
      try {
        await CompanionProfileStore.load(
          prefs: SharedPreferencesCache.instance,
        );
      } catch (error) {
        debugPrint(
          '[boot] companion profile load failed: ${AppLogger.summarizeError(error)}',
        );
      }
}

Future<void> stageDataLayerAndRoutines() async {
      // 托管技能安装链路已随 M0 删除（契约 `01` §1.6.1）：本机没有 rootfs，
      // 安装目标不存在；宿主侧技能由宿主自己管。这里不再有任何技能落盘动作。

      // 数据层自检：建物理布局、开三个库、扫心智目录白名单。
      // 必须在 runApp 之前 await —— 数据层的失败是静默的（写不进去要等到
      // 用户第一次说"记住这件事"才暴露），前移到启动期才能被日志抓住。
      // 失败不阻断启动：伙伴壳仍应能打开并显示"数据不可用"，而不是白屏。
      try {
        final PartnerDataLayer layer = await bootstrapPartnerDataLayer(
          filesDir: await boot.resolveAppFilesDir(),
          personaKeys: kBundledPersonaKeys,
        );
        AppRuntimeContainer.instance.partnerDataLayer = layer;
        AppLogger.instance.recordBreadcrumb('db', 'ready');
        // 启动期即同步完成 MissionAck 水位线持久化水合，杜绝离线/建连前水位线丢失与 partner.sync 竞态。
        try {
          await remote_session_bootstrap.ensureMissionControlSyncConfigured(
            layer,
          );
        } catch (error) {
          AppLogger.instance.w(
            '水位线协调器冷启水合失败 ${AppLogger.summarizeError(error)}',
            tag: LogTag.db,
          );
        }
        // 启动期恢复「已停下，未汇报」末句摘录持久化缓存（冷启看板即可展示模型停下前最后回复）。
        try {
          await StoppedUnreportedRegistry.shared.configurePersistence(
            File(
              p.join(layer.filesDir, 'runtime', 'stopped_unreported_excerpts.json'),
            ),
          );
        } catch (error) {
          AppLogger.instance.w(
            '停下未汇报摘录缓存水合失败 ${AppLogger.summarizeError(error)}',
            tag: LogTag.db,
          );
        }
        // 冷启从主对话 session_history 回读上一条真实用户消息时刻，作为深夜 awakeSinceEvening 基线。
        try {
          final DateTime? lastUserAt = await PartnerSessionHistoryStore(
            layer.partnerDatabase,
          ).latestUserMessageAt(memory_reads.activeMainConversationId(layer));
          if (lastUserAt != null) {
            PartnerActivityClock.shared.record(lastUserAt);
          }
        } catch (error) {
          AppLogger.instance.w(
            '用户活动时钟冷启回读失败 ${AppLogger.summarizeError(error)}',
            tag: LogTag.db,
          );
        }
        // 方案 P2-c：把当日查询脚本落到私有目录（幂等）。
        //
        // **必须在启动期做，不能等到第一次发消息**：否则「伙伴第一次被问
        // 今天干了什么」那一轮会因为脚本还没落地而返回 unknown——用户看到的
        // 是"查不到"，而实际原因只是"还没复制文件"。
        //
        // 失败不阻断启动（函数内部 catch）：脚本缺失时执行器返回 unknown，
        // 伙伴说"查不到"，不会把"没接"说成"今天没干活"。
        await boot.ensureLedgerScript(layer);

        // ---- 默认区缓存预热（契约 `02` §2.4.1：「'default' 永不落库」）----
        //
        // 装配层是**同步**的（`RouterAssembler.assemble` 的 `factory()` 要立即
        // 返回），而登记表查询是异步的，所以默认区的引擎身份串只能启动期查一次、
        // 写进装配层的同步缓存；四个派活装配点因此不必各自加实参，也不会漏一个。
        //
        // 不预热会怎样：未指定区的派活全落 `'default'` 并标
        // `workspace_backfill_state='unresolved'`——用户登记了默认区也等于没登记。
        //
        // 失败不阻断启动：`primeDefaultWorkspaceId` 内部 catch 只记日志，而这段
        // 本身也在启动期 try 里；登记表读不到时派活退回「没落进区」的诚实失败，
        // 比 App 起不来好。
        for (final String personaKey in layer.personaKeys) {
          await primeDefaultWorkspaceId(layer, personaKey);
        }

        // ---- 例行任务到点扫描的启动期入口（M6 W4；契约 `06` §6.2.4、`02` §2.9）----
        //
        // ## 为什么在启动期起一次扫描
        //
        // 例行的「到点触发」不靠系统闹钟说了算（闹钟会被省电策略吞、锁屏卡被
        // 清掉就没了），真源是 `routines` 表里的 `nextOccurrenceUtc`：每次冷启
        // 扫一遍，到点且还没跑的就补跑（补最近一次，契约 `01` §1）。系统闹钟
        // 只是「App 不在前台时把 App 叫醒」的加速器，排不上不等于例行失效。
        //
        // ## 为什么端口是「每次调用重建」的壳
        //
        // 见 `_LiveRoutinePort` 的文件头：启动时宿主多半没连上，把那一刻的
        // null 派活口钉死，之后连上也会一直 `no_port:T8`。
        //
        // 失败不阻断启动：扫描起不来只是「到点不会自动跑」，壳仍要能开。
        try {
          // **每个人格各起一台扫描（批 W2-1）**：`routines` 表按 personaKey 分键，
          // 修前用「活动人格 ?? 首键」只起一台，第二个人格的例行永远不到点。
          final Set<String> routinePersonaKeys = layer.personaKeys;
          final RoutineWakeSink routineWakes = WakeSchedulerRoutineWakeSink();
          final RoutineStore routineStore = RoutineStore(
            database: layer.partnerDatabase,
          );
          for (final String personaKey in routinePersonaKeys) {
            RoutineScheduler.ensureStarted(
              port: live_routine_port.LiveRoutinePort(
                layer: layer,
                personaKey: personaKey,
                wakes: routineWakes,
              ),
              store: routineStore,
              personaKey: personaKey,
              wakes: routineWakes,
              clock: DateTime.now,
            );
          }
          // 取证通道（`lib/devtest/` 只声明函数型注入面，实现留在这里）：
          // 读数口径见 `probes.routineProbeReading` 的注释。
          //
          // 探针口只有一个、没有 persona 槽位：按调用当时的**活动人格**取
          // （谁在用就探谁）；端口照例每次调用重建，不把启动那一刻的派活口钉死。
          EditionPorts.owner?.setRoutineProbe(
              ({
                String? routineId,
                int? advanceSeconds,
                Map<String, Object?>? create,
              }) {
                final String? probePersona = memory_reads
                    .resolveActivePersonaKey(layer);
                if (probePersona == null) {
                  return Future<Map<String, Object?>>.value(<String, Object?>{
                    'ok': false,
                    'code': 'no_persona',
                  });
                }
                return probes.routineProbeReading(
                  port: live_routine_port.LiveRoutinePort(
                    layer: layer,
                    personaKey: probePersona,
                    wakes: routineWakes,
                  ),
                  store: routineStore,
                  personaKey: probePersona,
                  routineId: routineId,
                  advanceSeconds: advanceSeconds,
                  create: create,
                );
              });
          AppLogger.instance.i(
            '例行任务扫描启动 interval=${kRoutineTickInterval.inSeconds}s '
            'personas=${routinePersonaKeys.join(",")}',
            tag: LogTag.router,
          );
        } catch (error) {
          AppLogger.instance.w(
            '例行任务扫描启动失败 ${AppLogger.summarizeError(error)}（本轮到点不自动跑）',
            tag: LogTag.router,
          );
        }

        // ---- 提醒排程的启动期入口（W2b 补：`recomputeAndApply` 的生产调用点）----
        //
        // ## 修前状态（第七个零调用点）
        //
        // `ReminderCoordinator.recomputeAndApply`
        // （`lib/business/reminder_coordinator.dart::ReminderCoordinator.recomputeAndApply`）
        // 在 `lib/` 内**零调用**；生产只调 `recompute`
        // （`lib/business/reminder_port_impl.dart` 的 `ReminderPortImpl.recompute`，
        // **只算不排**）。`ReminderService` 本身也从未被生产构造。
        //
        // 后果：**任务闹钟从未真的排上**。S4 的「插一条带 `planned_start` 的任务
        // → 等闹钟触发」永远不会触发——不是模拟器的问题，是没有东西去排。
        //
        // ## 为什么在 `main` 而不在任务仓储里
        //
        // 三个候选落点各有障碍（详见 `SubAgent_W2b_接线报告.md`）：
        // - `task_repository` 不持有 sink 与伙伴库（只有任务库）；
        // - `task_sheet` 的表单层明确写着「表单不隐式触发」——那是刻意设计；
        // - `router_assembler` **每会话重建**一套账本，在这里排会让每次开新会话都重排。
        //
        // `main` 是「每进程一份」的正确位置。任务写入侧的触发见
        // `partner_write_flow.dart` 的 `_notifyReminderDomain`。
        //
        // ## 失败不阻断启动
        //
        // 排程失败不该让 App 起不来：提醒是增强能力，壳的可用性优先。
        try {
          // **真读磁盘的两个读者**：不传就退回 `Absent*`，用户改的默认值与
          // 逻辑日设置重启即失效（`§0.14.7` 记过这条债）。
          final PersonaSettingsStore settingsStore = PersonaSettingsStore(
            personasRoot: p.join(layer.filesDir, 'personas'),
            jail: layer.jail,
          );
          final MethodChannelReminderAlarmSink alarmSink =
              MethodChannelReminderAlarmSink();
          AppRuntimeContainer.instance.reminderService =
              ReminderService.forDataLayer(
                layer: layer,
                // 进程级单例按活跃人格装配：两份账本会把同一条提醒排两次。
                personaKey: CompanionProfileStore.activePersonaKey,
                defaultsReader: FileReminderDefaultsReader(settingsStore),
                logicalDayReader: FileLogicalDaySettingsReader(settingsStore),
                sink: alarmSink,
                onFallbackBubble: deliverReminderCard,
              )..attachAlarmStream(alarmSink.alarmFiredEvents);
          // **登记进程级单例**：写入侧（`partner_write_flow`）靠它触发
          // `onTaskChanged`。两处必须共用同一实例——两个账本会让旧槽清不掉。
          ReminderService.instance =
              AppRuntimeContainer.instance.reminderService;
          // **不 await、不阻断启动**：提醒是增强能力，壳的可用性优先。
          // 失败只记一行，不把异常抛进启动闭包（那会让整个 `main` 挂掉）。
          unawaited(() async {
            try {
              final ReminderRecomputeReport report = await AppRuntimeContainer
                  .instance
                  .reminderService!
                  .onColdStart(now: DateTime.now());
              AppLogger.instance.i(
                '提醒冷启动重排 scheduled=${report.scheduled.length} '
                'cancelled=${report.cancelledKeys.length}',
                tag: LogTag.db,
              );
            } catch (error) {
              AppLogger.instance.w(
                '提醒冷启动重排失败 ${AppLogger.summarizeError(error)}',
                tag: LogTag.db,
              );
            }
          }());
        } catch (error) {
          AppLogger.instance.w(
            '提醒装配失败 ${AppLogger.summarizeError(error)}（提醒本轮不排）',
            tag: LogTag.db,
          );
        }
        // 会话历史按 30 天滚动清理（04 §4.7.9：保留期与 seq 可查边界同一数）。
        // 放在数据层 try 内：layer 必非空，无需对 partnerDataLayer 用 !；
        // 与提醒冷启动同样不 await，失败只记一行，绝不阻断启动。
        unawaited(() async {
          try {
            final int removed = await PartnerSessionHistoryStore(
              layer.partnerDatabase,
            ).pruneExpired(now: DateTime.now());
            AppLogger.instance.i('会话历史清理 removed=$removed', tag: LogTag.db);
          } catch (error) {
            AppLogger.instance.w(
              '会话历史清理失败 ${AppLogger.summarizeError(error)}',
              tag: LogTag.db,
            );
          }
        }());
      } catch (error) {
        AppLogger.instance.recordBreadcrumb(
          'db',
          'failed_${AppLogger.summarizeError(error)}',
        );
        AppLogger.instance.e('数据层自检失败', tag: LogTag.db, error: error);
      }
}

Future<void> stageObsStoreAndUiBridge() async {
      // **观察库必须在触达管道之前打开**（W1-3 设备实测的根因）。
      //
      // 修前：触达在 `runApp` 之后就启动，而观察库在更晚的一个
      // `unawaited` 闭包里才 `openObsStore`。于是触达生产端的
      // `obsDatabase` 闭包第一次调用时必然拿到 null——设备日志里表现为
      // `触达生产端·主动介入未装（no-obs-database）`，主动介入那条
      // 永远不产。
      //
      // 这里提前打开并登记句柄；后面那个观察闭包复用它（`openObsStore`
      // 对同一路径重复调用会产生第二个 `ObsDatabase` 实例，drift 会打
      // `multiple databases` 警告并可能竞争）。打不开不阻断启动——
      // 触达会如实记 `no-obs-database` 并只产任务提醒。
      if (AppRuntimeContainer.instance.obsStoreHandle == null) {
        try {
          final String filesDir = await boot.resolveAppFilesDir();
          AppRuntimeContainer.instance.obsStoreHandle = openObsStore(
            filesDir: filesDir,
          ).database;
          AppLogger.instance.recordBreadcrumb('obs_db', 'opened');
        } catch (error) {
          AppLogger.instance.w(
            '观察库预打开失败 ${AppLogger.summarizeError(error)}',
            tag: LogTag.db,
          );
        }
      }

      // **桥接必须在触达管道之前建好**（与观察库同源的时序问题）。
      //
      // 修前：触达在 `runApp` 之后就启动，`presentBridge` 在更晚的在场闭包
      // 里才赋值。触达的 `roundInputs` 每轮判 `bubbleSink() == null` →
      // 返回 `skip('no-bridge')` → **投递轮整轮跳过**。
      //
      // 设备实测表现：生产端每轮 `scanned task=1`，但**投递日志一次都不出现**，
      // `outreach_effects` 表恒空。这条缺陷与上一轮的 `no-obs-database`
      // 完全同源——都是「异步装配晚于同步启动」。
      //
      // 预建实例并登记；在场闭包复用它（不新建第二个，否则轻量层的两条
      // 上行链路会挂到另一个实例的流上）。
      boot.presentBridge ??= MethodChannelPresentBridge();
}

Future<void> stageRunAppAndMailConfirm() async {
      runApp(const DshPartnerApp());
      AppLogger.instance.recordBreadcrumb('ui', 'runApp');

      // ---- 新收件人确认卡的注册点（契约 `06` §6.3.9 S3 / 债 D104）----
      //
      // **闸的判定不在这里**：`PersistentMailRecipientGate.check` 负责「这次要不要
      // 问、问完怎么记」。本处只把「怎么问用户」这一件 App 层的事登记进去——
      // 修前生产链上 `MailConfirmBridge.handler` 恒为 null，第一次发给集合外地址
      // 必然 `declined('confirm_ui_unavailable')`，用户只能去设置页手工加地址。
      //
      // 为什么登记在 `runApp` 之后也行：这里只登记一个闭包，不碰树；真正的
      // context 在被叫到时才取（`rootNavigatorKey.currentContext`），所以启动
      // 时机不影响它。拿不到 context 时 handler 返回 false 并记一行警告——
      // **绝不返回 true**，那等于绕过整道闸。
      PhoneConfirmBridge.handler = phoneConfirmHandlerFrom(
        AppRuntimeContainer.instance.rootNavigatorKey,
      );
      PhoneControlChannel.bindNativeCallbacks(
        onEmergencyStop: () {
          final PhoneWorkerRuntime? runtime = PhoneWorkerRuntime.current;
          if (runtime != null) {
            unawaited(runtime.cancelAll());
          }
        },
        onConfirmRequest: (Map<String, Object?> args) async {
          final handler = PhoneConfirmBridge.handler;
          if (handler == null) return false;
          return handler(phoneConfirmRequestFromNativeMap(args));
        },
      );
      MailConfirmBridge.handler = mailConfirmHandlerFrom(
        AppRuntimeContainer.instance.rootNavigatorKey,
      );
}

Future<void> stageRemoteSessionAndModelHooks() async {
      // The mobile app reads historical records locally. Do not instantiate
      // an auto-reconnecting host client from historic preferences.
      // 历史记录可供查阅，两版都由灵伙伴接管手机的工作连接。
      lightweight_runner.ensureModelHotReloadHook(
        lightweight_runner.onGlobalModelConfigChanged,
      );
}

Future<void> stagePhoneWorker() async {
      // ---- 手机 Worker 装配（M2，契约 `01` §1.1.4、`02` §2.3）----
      //
      // 三件必须做的事，全在 `PhoneWorkerRuntime.ensure` 里：
      // 1. 把 38 个语义工具按 11 族装成注册表（唯一装配点）；
      // 2. 建通知事实中转站与规则库（跨派活共享，重建会让本轮看不到上一轮的通知）；
      // 3. **注册上行通道** `PhoneChannelLink.register(hub:)`——Kotlin 的通知监听
      //    要靠它回调 `filterNotification`。漏了这一步不会报错，只是规则永远
      //    没人问，表现为「拦截规则写了但不生效」。
      //
      // **不 await、不阻断启动**：手机 Worker 是增强能力，壳的可用性优先。
      // 失败只记一行类型（AGENTS §9：不把异常文本写进日志）。
      unawaited(() async {
        try {
          final String filesDir =
              AppRuntimeContainer.instance.partnerDataLayer?.filesDir ??
              await boot.resolveAppFilesDir();
          final FileAutomationRuleStore automationStore =
              FileAutomationRuleStore(filesDir: filesDir);
          await automationStore.load();
          final AutomationRuleEngine automationEngine = AutomationRuleEngine(
            store: automationStore,
            onRunShell: (String command, int timeoutMs) async {
              final PhoneWorkerRuntime? runtime = PhoneWorkerRuntime.current;
              if (runtime == null) return false;
              final PhoneGuardDecision decision = await runtime.executionGuard
                  .checkAndroidShell(command: command, timeoutMs: timeoutMs);
              if (!decision.allowed) return false;
              final bool fastOk = await runtime.controlChannel
                  .executeFastTrackShell(
                    command: command,
                    timeoutMs: timeoutMs,
                  );
              if (fastOk) return true;
              final CarrierResult res = await runtime.carrier.androidShell(
                command: command,
                timeoutMs: timeoutMs,
              );
              return res is CarrierOk;
            },
            onOpenApp: (
              String packageName, {
              String? activity,
              bool background = false,
            }) async {
              final PhoneWorkerRuntime? runtime = PhoneWorkerRuntime.current;
              if (runtime == null) return false;
              final PhoneGuardDecision decision = await runtime.executionGuard
                  .checkAppOpen(
                    packageName: packageName,
                    background: background,
                  );
              if (!decision.allowed) return false;
              final CarrierResult res = await runtime.carrier.appOpen(
                packageName: packageName,
                activity: activity,
                background: background,
              );
              return res is CarrierOk;
            },
            onSendReminder: (String title, String body) async {
              final bridge = boot.presentBridge;
              if (bridge == null) return false;
              await BridgeWriter(resolveSink: () => bridge).showEnhancedBubble(
                EnhancedBubblePayload(
                  bubbleId: 'auto_${DateTime.now().microsecondsSinceEpoch}',
                  text: title.isEmpty ? body : '$title\n$body',
                  category: 'automation',
                ),
              );
              return true;
            },
            onRunSmartWorker: (
              AutomationRule rule,
              AutomationNativeEvent event,
              String instruction,
            ) async {
              final PhoneWorkerRuntime? runtime = PhoneWorkerRuntime.current;
              if (runtime == null) return false;
              final String id =
                  'auto-${rule.ruleId}-${DateTime.now().microsecondsSinceEpoch}';
              unawaited(
                runtime.run(
                  AssignmentRequest(
                    assignmentId: id,
                    sessionId: id,
                    title: rule.name,
                    description: instruction,
                  ),
                ),
              );
              return true;
            },
          );
          // 资料入库与笔记挂载：记录库与热层存储这时都已经就绪（本段之前完成），
          // 这里把两个共用对象交给手机工具。装配失败不影响其它工具族：两个资料工具
          // 会如实回 `capability_lost`，而不是假装成功。
          MaterialIntake? materialIntake;
          NoteMaterialLinker? materialLinker;
          try {
            final RecordsDatabase? records = AppRuntimeContainer
                .instance
                .partnerDataLayer
                ?.recordsDatabase;
            if (records != null) {
              materialIntake = MaterialIntake(
                database: records,
                storage: await FileStorageService.create(),
              );
              materialLinker = NoteMaterialLinker(database: records);
            }
          } catch (error) {
            AppLogger.instance.w(
              '资料库写入服务装配失败 ${AppLogger.summarizeError(error)}',
              tag: LogTag.worker,
            );
          }
          boot.phoneWorkerRuntime = await PhoneWorkerRuntime.ensure(
            automationRules: automationStore,
            automationEngine: automationEngine,
            materialIntake: materialIntake,
            materialLinker: materialLinker,
            materialAttachments: BoundMaterialAttachments.shared,
            stepSink: DeferredWorkerStepSink(
              () => AppRuntimeContainer
                  .instance
                  .partnerDataLayer
                  ?.partnerDatabase,
            ),
            progressWriter: (String assignmentId, String text) async {
              final db = AppRuntimeContainer
                  .instance
                  .partnerDataLayer
                  ?.partnerDatabase;
              if (db == null) return;
              await WorkerAssignmentStore(db: db)
                  .setPlainSummary(assignmentId, text);
            },
          );
          boot.automationRuleEngine = automationEngine;
          automationEngine.startListening();
          try {
            await bindPhoneFlows(filesDir: filesDir, engine: automationEngine, rules: automationStore);
          } on Object {
            AppLogger.instance.w('多步安排暂时不可用，原有提醒仍由手机处理', tag: LogTag.worker);
          }
          AppLogger.instance.i(
            '手机 Worker 装配完成 tools=${boot.phoneWorkerRuntime!.registry.length} automationRules=${automationStore.list().length}',
            tag: LogTag.worker,
          );
        } catch (error) {
          AppLogger.instance.w(
            '手机 Worker 装配失败 ${AppLogger.summarizeError(error)}',
            tag: LogTag.worker,
          );
        }
      }());
}
