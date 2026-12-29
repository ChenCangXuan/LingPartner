import 'dart:async';


import 'package:dshpartner/app/bootstrap.dart' as boot;
// 导航注入点（批 G14）：`navigate` / `pop` 的语义由 app 的路由表与内层
import 'package:dshpartner/app/runtime/app_runtime_container.dart';
import 'package:dshpartner/app/runtime/observation_bootstrap.dart' as observation_bootstrap;
// Navigator 定义，devtest 只认注入。main 是唯一同时认识两边的地方。
import 'package:dshpartner/core/config/keystore_secret_store.dart';
import 'package:dshpartner/observe/http_vision_model_client.dart'; // 视觉送模客户端与配置类型（A9-01 接线）。
import 'package:dshpartner/router/metered_model_client.dart';
import 'package:dshpartner/core/config/router_settings.dart';
import 'package:dshpartner/core/logging/app_logger.dart';
import 'package:dshpartner/core/partner/companion_profile.dart';
import 'package:dshpartner/data/db/databases.dart';
import 'package:dshpartner/data/db/obs_store.dart';
import 'package:dshpartner/data/db/token_usage_store.dart';
// `selectSentMailbox` 带 `@visibleForTesting`：发信归档与探针必须是同一份选择
// 逻辑（另写一份会让「探针说选它」与「归档真写它」脱钩）。唯一调用点在 debug-only
// 的探针读数里，生产路径不上这里，故就地压掉这条 lint。
// ignore: invalid_use_of_visible_for_testing_member
import 'package:dshpartner/observe/alignment_judge.dart'; // 计划窗缓存闭包的类型（实现已下沉）。
import 'package:dshpartner/observe/care/care_episode_store.dart';
import 'package:dshpartner/observe/capture_matrix.dart';
import 'package:dshpartner/observe/observation_pipeline.dart';
import 'package:dshpartner/observe/observation_runtime.dart';
import 'package:dshpartner/data/observation_settings_store.dart';
import 'package:dshpartner/observe/observe_bridge_impl.dart';
import 'package:dshpartner/present/attention_turn_trigger.dart';
// 会话窗口在进程内的持有者（契约 `04` §4.7.9）：窗口进程内只建一次，
// 两个装配点（轻量层提交、伙伴会话页）共用同一个单例。

import 'package:dshpartner/app/runtime/startup_stages_d.dart';
import 'package:path/path.dart' as p;

Future<void> stageObservationRuntime() async {
      // 观察链路（契约 08 §8.1.1、§8.5.5、§8.9；V1、V43）。
      //
      // **必须在这里有调用点**：§8.11.5 的八个组件在包 07 里都有实现与单测，
      // 但「有实现 + 有单测」不等于「有生产调用点」。C12 要防的正是
      // 「组件都在、没人调用」——那种交付在设备上表现为「永远没有一行观察数据」。
      //
      // **默认关**（§8.1.1）：本段只把运行时**装配起来**并把状态读出来，
      // 不开启采集。真正的采集要等用户在设置页显式授权。
      unawaited(() async {
        try {
          final String filesDir = await boot.resolveAppFilesDir();
          AppRuntimeContainer.instance.observeBridge = ObserveBridgeImpl(
            personaKey: CompanionProfileStore.activePersonaKey,
          );
          // **复用提前打开的库**（`refreshPlannedWindows` 之前那次）：同一进程只应有一个
          // `ObsDatabase` 实例，drift 对多实例会打警告并可能竞争。
          final ObsDatabase obsDb =
              AppRuntimeContainer.instance.obsStoreHandle ??
              openObsStore(filesDir: filesDir).database;
          AppRuntimeContainer.instance.obsStoreHandle = obsDb;
          final ObsStore obsStore = ObsStore(
            database: obsDb,
            filesDir: filesDir,
          );
          // **送模准入与客户端必须注入**（2026-11-08 修，审计 A9-01 P0）。
          //
          // 修前这两项都没传，于是：
          // - `admission` 缺省 = `MultimodalAdmission(supportsImageInput:false)`
          //   → `lib/observe/observation_pipeline.dart` 的 `gate()` **恒拒**；
          // - `modelClient` 缺省 = null
          //   → 同一处的 `model-client-missing` 分支恒返。
          //
          // 两道闸全闭的结果是「拼图/理解/校验/审计四段在设备上永不发生」——
          // 采集能跑，但观察永远出不了结论。这是「配了也不能用」的极端案例。
          //
          // 现在按壳侧模型配置构造：模型声明支持看图才放行，否则仍拒
          // （**不放松准入**，只是让「配了多模态模型」这件事真的能生效）。
          final (config: visionConfig,apiKey: visionKey) = await RouterSettings(
            secrets: KeystoreSecretStore(),
          ).readModelAccess();
          final MultimodalAdmission visionAdmission = MultimodalAdmission(
            supportsImageInput: visionConfig?.multimodal ?? false,
            modelId: visionConfig?.defaultModelId ?? 'unconfigured',
          );
          final VisionModelClient? visionClient =
              (visionConfig != null &&
                  visionKey != null &&
                  visionKey.isNotEmpty &&
                  visionConfig.multimodal)
              ? HttpVisionModelClient(
                  baseUrl: visionConfig.baseUrl,
                  modelId: visionConfig.defaultModelId,
                  apiKey: visionKey,
                  onUsage: (
                    int promptTokens,
                    int completionTokens,
                    int cachedTokens,
                    bool isRealSample,
                  ) {
                    final db = AppRuntimeContainer
                        .instance
                        .partnerDataLayer
                        ?.partnerDatabase;
                    if (db == null) return;
                    unawaited(() async {
                      try {
                        await TokenUsageStore(db).record(
                          caller: TokenUsageCaller.visionObserve,
                          modelId: visionConfig.defaultModelId,
                          promptTokens: promptTokens,
                          completionTokens: completionTokens,
                          cachedTokens: cachedTokens,
                          isRealSample: isRealSample,
                        );
                      } catch (_) {
                        AppLogger.instance.w(
                          '[usage] write failed caller=${TokenUsageCaller.visionObserve}',
                          tag: LogTag.model,
                        );
                      }
                    }());
                  },
                )
              : null;
          // **冷启读盘**（契约 `08` §8.1.1「跨冷启保持」）。修前这里直接构造 `const ObservationSettings()`，每次冷启都 `enabled:false`，用户打开的开关杀进程即丢。读失败退回默认（`read()` 已兜住解析异常）。日志只记结构化事实（开关与周期），不记排除包名（那是用户隐私，`AGENTS` §9）。
          final ObservationSettings obsSettings =
              await ObservationSettingsStore().read();
          CareEpisodeStore? careStore;
          try {
            careStore = SqliteCareEpisodeStore.open(
              path: p.join(filesDir, 'db', 'dshpartner_care.db'),
            );
          } catch (error) {
            AppLogger.instance.w(
              '关怀状态库打开失败 type=${error.runtimeType}',
              tag: LogTag.observe,
            );
          }
          AppLogger.instance.i(
            '观察设置已读盘 enabled=${obsSettings.enabled} '
            'period=${obsSettings.period.inSeconds}s '
            'excluded=${obsSettings.excludedPackages.length}',
            tag: LogTag.observe,
          );
          AppRuntimeContainer.instance.observationRuntime = ObservationRuntime(
            personaKey: CompanionProfileStore.activePersonaKey,
            store: obsStore,
            settings: obsSettings,
            careStore: careStore,
            admission: visionAdmission,
            modelClient: visionClient,
            // **桥接必须注入**：它是「请求采集」真正发出去的唯一通道。
            // 首版没传这一项，于是整条链在设备上永远停在「请求采集」，
            // 观察库一个字节都不会增长（实测：`files/db/` 里没有
            // `dshpartner_obs.db`、`files/obs_blobs/` 不存在）。
            bridge: AppRuntimeContainer.instance.observeBridge!,
            // **计划对齐判定的输入来源**（2026-11-08 修 A9-07，P0）。
            //
            // 修前 `applyAlignmentTransition` 零调用：`plan_alignments` 恒零行
            // -> `deviating` 永不可能出现 -> 观察候选与 Router 队列全空。
            // 观察跑了，但**没有任何「偏离」能被发现**。
            //
            // 判定必须由程序算而不是模型猜（契约 `08` §8.3.4：
            // 「不得让模型输出『持续了 N 分钟』这类时长结论；时长只由
            // `activity_segments.startAt/endAt` 与 `obs_events` 计算得出」）。
            //
            // **惰性闭包**：任务库由数据层晚于本类建好，装配时取必为 null
            // （与 `startOutreachDelivery` 的 `obsDatabase` 同款理由）。
            // 取不到就返回空表 -> 不判对齐（不是判成偏离）。
            plannedWindows: () {
              final TaskDatabase? db =
                  AppRuntimeContainer.instance.partnerDataLayer?.taskDatabase;
              if (db == null) return const <PlannedWindow>[];
              // **同步闭包拿不到异步查询结果**，所以这里用「最近一次成功
              // 查询的缓存」：`_refreshPlannedWindows` 在启动期与每次任务
              // 变更后刷新。首次为空表 = 不判对齐（不是判成偏离）。
              //
              // 为什么不在闭包里 await：`plannedWindows` 的签名是同步的，
              // 因为它在 `rollSegments` 的同步循环里被调用——那里改成异步会
              // 让「切段」与「判定」之间的时序不可控（段可能已被下一轮覆盖）。
              return observation_bootstrap.plannedWindowsCache;
            },
            onUrgentObservation: () => unawaited(
              AttentionTurnTrigger.shared?.poke() ?? Future<void>.value(),
            ),
          );

          // **脱敏链的接线点**（V27 第二段：`nodesReads` 的唯一消费者）。
          //
          // 补之前的事实：这条流在 `lib/` 内有定义、零消费方，而
          // `requestReadNodes` 也零调用——两头都没人动，于是
          // `obs_frames` 的 `redaction_flags` / `redacted_node_count` /
          // `text_digest` 三列恒为 `0 / 0 / NULL`，脱敏在代码里有实现、
          // 在单测里有断言，在库里没有任何凭据。
          //
          // **只在这里 listen**：配对由 `ObservationRuntime.bindNodeReads`
          // 内部的 Completer 表完成，每帧不再重新订阅（`AGENTS` §7 的
          // 单订阅流纪律；桥的 `nodesReads` 底下虽是 broadcast 控制器，
          // 每帧重订仍会让订阅数随帧数线性增长，且同一份上报会被投给
          // 多个历史订阅者——那是「帧配上别人的节点文本」的来源）。
          AppRuntimeContainer.instance.observationRuntime!.bindNodeReads(
            AppRuntimeContainer.instance.observeBridge!.nodesReads.map(
              (NodesRead read) => NodeReadResult.fromBridge(
                requestId: read.requestId,
                redactionFlags: read.redactionFlags,
                redactedNodeCount: read.redactedNodeCount,
                kept: read.kept,
              ),
            ),
          );

          // **刷新计划窗缓存**（2026-11-08 修 A9-07，P0）。
          //
          // 对齐判定的输入是「哪些任务有计划时间窗」。这个缓存必须在
          // 观察运行时开始切段**之前**至少填一次，否则第一批段会拿到空表
          // -> 不判对齐 -> `plan_alignments` 仍然是零行（那正是修前状态）。
          //
          // 之后由任务变更钩子刷新（见 `refreshPlannedWindows` 的调用点）。
          await observation_bootstrap.refreshPlannedWindows(
            AppRuntimeContainer.instance.partnerDataLayer?.taskDatabase,
          );

          // 巩固管线装配（契约 `04` §4.8；G4–G8、M8–M17 的输入侧）。
          //
          // **此前零生产构造点**：`Consolidator` 只在
          // `consolidation_test.dart` 里被 new 过，于是七步管线、四道闸、
          // 幂等、水位、审计全部「有实现、跑不到生产」——模型对用户说
          // 「我记住了」，而心智目录里什么都没有。
          //
          // **装出来但默认不跑**：调度闸（`ConsolidationScheduleGate`）
          // 先判抑制时段/空闲窗口/事件量，命中就返回 null 而不是硬跑。
          // 没有模型通道时候选生成器诚实返回空（`ProductionCandidateGenerator.lastReason
          // = 'no-model-channel'`），不伪造候选。
          unawaited(stageConsolidation());

          // 读一次真实状态：**三个事实分列**，不合成 `isObserving`。
          final ObserveStatus status = await AppRuntimeContainer
              .instance
              .observeBridge!
              .status();
          AppRuntimeContainer.instance.observationRuntime!.onServiceState(
            connected: status.serviceConnected,
            sdkInt: status.capability.sdkInt,
            canTakeScreenshot: status.capability.hasPixels,
            canRetrieveWindowContent: status.capability.canReadNodeText,
          );

          // 把两条流接上：服务状态与前台变化。
          //
          // **前台变化必须接**：没有它，采样器的 S1（事件触发）永远不触发，
          // 而 S1 是「画面真的变了」的主要证据来源。
          //
          // **服务状态变化必须重新读 `status()`，不能用启动时那份快照**：
          // 首版在闭包里捕获了 `status.capability`（启动时的值，
          // 那时服务还没连上，sdk=0、pixel=unsupported）。
          // 用户在系统设置里打开无障碍之后，事件来了、connected 变 true，
          // 但能力快照仍是那份陈旧的「unsupported」——
          // 表现是设置页显示「已授权」却永远采不到像素。
          // 设备实测抓到了这条（`connected=true sdk=0 pixel=unsupported`）。
          AppRuntimeContainer.instance.observeBridge!.serviceStates.listen((
            bool _,
          ) async {
            try {
              final ObserveStatus fresh = await AppRuntimeContainer
                  .instance
                  .observeBridge!
                  .status();
              AppRuntimeContainer.instance.observationRuntime!.onServiceState(
                // 用 `fresh.serviceConnected` 而不是事件里的布尔：
                // 事件到达与实际状态读取之间可能有竞态（服务刚断又连）。
                // 以「读到的状态」为准，事件只是触发器。
                connected: fresh.serviceConnected,
                sdkInt: fresh.capability.sdkInt,
                canTakeScreenshot: fresh.capability.hasPixels,
                canRetrieveWindowContent: fresh.capability.canReadNodeText,
              );
            } catch (error) {
              AppLogger.instance.w(
                '服务状态刷新失败 type=${error.runtimeType}',
                tag: LogTag.observe,
              );
            }
          });
          AppRuntimeContainer.instance.observeBridge!.foregroundChanges.listen((
            ({String packageName, String? activity}) change,
          ) {
            AppRuntimeContainer.instance.observationRuntime!
                .onForegroundChanged(change.packageName, change.activity);
          });

          // **亮灭/锁屏事实必须接**（§8.2.4、V9）。
          //
          // 补这条流之前，「灭屏与锁屏期间零截图」这条判据在设备上
          // **从未被执行过**：Dart 侧采样器的 `_screenOn` 默认 true 且
          // 生产装配从不更新它，`captureBlockReason` 又硬编码
          // `keyguardLocked=false`。谓词恒真 = 恒不触发 = 假通过。
          AppRuntimeContainer.instance.observeBridge!.screenFacts.listen((
            ScreenFacts facts,
          ) {
            unawaited(
              AppRuntimeContainer.instance.observationRuntime!.onScreenFacts(
                interactive: facts.interactive,
                keyguardLocked: facts.keyguardLocked,
              ),
            );
          });

          // 采集被主动跳过（灭屏/锁屏）：**不进失败流**，只留一行日志。
          // 混进失败流会让退避逻辑把「用户锁屏」当成「系统在节流」。
          AppRuntimeContainer.instance.observeBridge!.captureSkips.listen((
            String reason,
          ) {
            AppLogger.instance.i('采集被跳过 reason=$reason', tag: LogTag.observe);
          });

          // **采集结果必须接回运行时**：否则截了图也不入库，
          // 表现是「日志里有请求采集、库里零行」。
          bool captureInFlight = false;
          AppRuntimeContainer.instance.observeBridge!.captures.listen((
            CaptureSucceeded capture,
          ) async {
            if (captureInFlight) return;
            captureInFlight = true;
            try {
              final CapturedFrame? frame = await observation_bootstrap
                  .buildFrameFromCapture(capture);
              if (frame == null) return;
              // **secure 观察要回灌**：`clear` 清掉粘滞，`secure` 立起粘滞。
              final SecureState? secure = capture.secure;
              if (secure != null) {
                AppRuntimeContainer.instance.observationRuntime!
                    .onSecureStateObserved(secure);
              }
              // 成功 → 退回标称周期（§8.2.4「成功后退回标称周期」）。
              AppRuntimeContainer.instance.observationRuntime!
                  .onCaptureSucceeded();
              // **脱敏链四段在这里串**（V27）：请求读节点 → 有界等待配对
              // （300ms，超时按「无节点文本」继续，不阻塞入库）→
              // `redactNodes` 收敛 → 带 `nodeTexts` + `redaction` 入库。
              //
              // 之前这里是 `onFrameCaptured(frame)`：不传节点文本也不传脱敏
              // 汇总，而 `onFrameCaptured` 又不读那两个参数——两段叠在一起，
              // 密码框文本的丢弃结果到不了库。
              await AppRuntimeContainer.instance.observationRuntime!
                  .captureFrameWithNodes(frame);
              await AppRuntimeContainer.instance.observationRuntime!
                  .afterFrame();
            } catch (error, stack) {
              AppLogger.instance.e(
                '观察帧处理失败',
                tag: LogTag.observe,
                error: error,
                stackTrace: stack,
              );
            } finally {
              captureInFlight = false;
            }
          });
          AppRuntimeContainer.instance.observeBridge!.captureFailures.listen((
            CaptureFailed failure,
          ) {
            // **失败按错误码退避**（§8.1.3 第 1 条、§8.2.4 表）。
            //
            // 首版这里只打一行日志、周期照旧——设备实测的后果是
            // 快速切 App 时持续刷 `采集失败 code=3 interval-time-short`，
            // 而真正有效的采集被这些无效请求挤掉。
            AppRuntimeContainer.instance.observationRuntime!.onCaptureFailed(
              failure.errorCode,
              failure.detail,
            );
          });

          // 周期采样：没有它 `Tick` 永不触发，静止画面上不会产生任何帧。
          AppRuntimeContainer.instance.observationRuntime!
              .startPeriodicSampling();

          final ObservationRuntimeState state =
              AppRuntimeContainer.instance.observationRuntime!.state;
          AppLogger.instance.i(
            '观察运行时就绪 state=${state.stateWire} '
            'pixel=${state.pixelChannel.name} '
            'nodeText=${state.canReadNodeText} '
            'secure=${state.secureJudgement.name}',
            tag: LogTag.observe,
          );
          // 立即落盘：这一行是「观察层起没起来」的唯一锚点，
          // 留在缓冲里会在进程被杀时一起消失。
          await AppLogger.instance.flush();
        } catch (error, stack) {
          AppLogger.instance.e(
            '观察运行时启动失败',
            tag: LogTag.observe,
            error: error,
            stackTrace: stack,
          );
        }
      }());
}

