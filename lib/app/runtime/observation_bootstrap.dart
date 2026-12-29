/// 观察运行时的纯计算件与计划窗缓存（W5-1 第 3 笔 3d 从 lib/main.dart 下沉）。
///
/// ## 职责边界
///
/// 这里只放「装配观察运行时需要、但本身不持有装配顺序」的两件事：
///
/// 1. 计划窗缓存与其刷新（`ObservationRuntime.plannedWindows` 的同步输入源）；
/// 2. 模型配置热改后重算观察侧准入与视觉客户端。
///
/// ## 「采集 → CapturedFrame」的换算也在这里（3f-2 迁入）
///
/// 那段（算 dHash / 解证据三元组 / 脱敏默认汇总 / 用上报时间戳）3d 曾按裁定 A
/// 原地留在 `lib/main.dart`：索引表（`lib/observe/observation_pipeline.dart` 的
/// `consumerCallSites`）按（路径, 符号）声明感知哈希的生产调用点，表与测试当时
/// 都不在本段可改范围。3f-2 已把索引表那条 path 改指本文件，故整体迁入，
/// `lib/main.dart` 不留转发壳。
///
/// ## 与 main 的关系
///
/// 装配顺序（开观察库、建桥、起运行时、订阅五条流）仍留在 `lib/main.dart` 的
/// 启动装配块里；本文件**不反向 import 入口**，观察运行时句柄一律
/// 经 `AppRuntimeContainer.instance` 读写，因此不存在第二份状态。
library;

import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import '../../core/config/keystore_secret_store.dart';
import '../../core/config/router_settings.dart';
import '../../core/logging/app_logger.dart';
import '../../data/db/databases.dart';
import '../../data/db/token_usage_store.dart';
import '../../observe/alignment_judge.dart';
import '../../observe/capture_matrix.dart';
import '../../observe/http_vision_model_client.dart';
import '../../observe/observation_pipeline.dart';
import '../../observe/observe_bridge_impl.dart' show CaptureSucceeded;
import '../../observe/observation_runtime.dart';
import '../../router/metered_model_client.dart';
import '../../observe/perceptual_hash.dart';
import './app_runtime_container.dart';

/// 计划窗缓存（对齐判定用；2026-11-08 修 A9-07）。
///
/// ## 为什么是缓存而不是每次现查
///
/// `ObservationRuntime.plannedWindows` 的签名是**同步**的——它在
/// `rollSegments` 的循环里被调用。那里改成异步会让「切段」与「判定」
/// 之间的时序不可控：段可能已被下一轮覆盖，判定会拿错输入。
///
/// 所以：查询在别处做（[refreshPlannedWindows]），这里只存结果。
/// 首次为空表 = 不判对齐（不是判成偏离）。
List<PlannedWindow> _plannedWindowCache = const <PlannedWindow>[];

/// 计划窗缓存的只读视图（装配期的同步闭包按此读，写入只走 [refreshPlannedWindows]）。
List<PlannedWindow> get plannedWindowsCache => _plannedWindowCache;

/// 刷新计划窗缓存。**取不到就保持空表**（不猜、不造）。
///
/// 只取「未完成且两端时间都有」的任务：已完成的计划不需要再判偏离
/// （判了也只会得 `missed`，那是噪音）。
Future<void> refreshPlannedWindows(TaskDatabase? db) async {
  if (db == null) {
    _plannedWindowCache = const <PlannedWindow>[];
    return;
  }
  try {
    // 逐次 `where` 叠加（drift 会 AND 合并）。本仓既有写法同此
    // （`lib/business/task_repository.dart` 的 `TaskRepository` 里同款写法），不用 `&` 拼表达式——
    // 那个运算符在 `Expression<bool>` 上不存在。
    final q = db.select(db.tasks)
      ..where((t) => t.deletedAt.isNull())
      ..where((t) => t.completedAt.isNull())
      ..where((t) => t.plannedStart.isNotNull())
      ..where((t) => t.plannedEnd.isNotNull());
    final List<TaskRow> rows = await q.get();
    final List<PlannedWindow> out = <PlannedWindow>[];
    for (final TaskRow r in rows) {
      final DateTime? s = r.plannedStart;
      final DateTime? e = r.plannedEnd;
      if (!AlignmentJudge.hasJudgeableWindow(s, e)) continue;
      out.add(
        PlannedWindow(
          taskIdRef: 'task:${r.id}',
          start: s!,
          end: e!,
          planLabel: r.title.trim().isEmpty ? null : r.title.trim(),
        ),
      );
    }
    _plannedWindowCache = out;
    AppLogger.instance.i(
      '计划窗缓存刷新 windows=${out.length}',
      tag: LogTag.observe,
    );
  } catch (error) {
    // **只记类型**（AGENTS §9）。失败保持旧缓存，不清空——
    // 清空会让所有窗突然「不判」，比用旧数据更难排查。
    AppLogger.instance.w(
      '计划窗刷新失败 type=${error.runtimeType}',
      tag: LogTag.observe,
    );
  }
}

/// 若任务库已就绪则刷新计划窗缓存（写入提交/气泡完成任务后的统一刷新点）。
Future<void> refreshPlannedWindowsIfAvailable() =>
    refreshPlannedWindows(AppRuntimeContainer.instance.partnerDataLayer?.taskDatabase);

/// 模型配置热改后重算观察侧的准入与视觉客户端（W5-1 第 3 笔 3d 下沉）。
///
/// 与 `lightweight_runner.onGlobalModelConfigChanged` 的分工：那边负责作废
/// 客户端与还掉缓存 runner，这边只负责「观察运行时要不要换模型」。
Future<void> refreshObservationModelConfig() async {
  final ObservationRuntime? runtime =
      AppRuntimeContainer.instance.observationRuntime;
  if (runtime == null) return;
  try {
    final RouterSettings settings = RouterSettings(
      secrets: KeystoreSecretStore(),
    );
    final (config: cfg,apiKey: key) = await settings.readModelAccess();
    final MultimodalAdmission admission = MultimodalAdmission(
      supportsImageInput: cfg?.multimodal ?? false,
      modelId: cfg?.defaultModelId ?? 'unconfigured',
    );
    final VisionModelClient? client =
        (cfg != null && key != null && key.isNotEmpty && cfg.multimodal)
        ? HttpVisionModelClient(
            baseUrl: cfg.baseUrl,
            modelId: cfg.defaultModelId,
            apiKey: key,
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
                    modelId: cfg.defaultModelId,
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
    runtime.applyModelConfig(admission: admission, modelClient: client);
  } catch (error) {
    AppLogger.instance.w(
      '观察模型热更新失败 type=${error.runtimeType}',
      tag: LogTag.observe,
    );
  }
}

/// 把 Kotlin 上报的一次采集转成链路能吃的 `CapturedFrame`。
///
/// 四件事在这里做（**全部是确定性计算，不含语义判断**）：
/// 1. **算感知哈希**（dHash）——判同/判异的唯一输入（§8.2.3）；
/// 2. **解出证据三元组**（§8.6.4）：屏幕、锁屏、secure；
/// 3. **脱敏**：节点文本还没到，这里先给「无节点」的默认汇总；
/// 4. **时间戳**：用 `capture.timestampMillis`（`getTimestamp()` 换算），
///    **不是 `DateTime.now()`**（§8.3.2）。
///
/// 返回 null 表示这帧无法构成有效输入（字节解不出缩略图）。
Future<CapturedFrame?> buildFrameFromCapture(CaptureSucceeded capture) async {
  final ObservationRuntime? runtime =
      AppRuntimeContainer.instance.observationRuntime;
  if (runtime == null) return null;
  // 解码成灰度缩略图再算 dHash：dHash 只需要 9×8 的亮度网格。
  final GrayThumbnail? thumb = await thumbnailFromBytes(capture.bytes);
  if (thumb == null) return null;

  final DateTime capturedAt = DateTime.fromMillisecondsSinceEpoch(
    capture.timestampMillis,
  );

  return CapturedFrame(
    frameId: capture.requestId,
    packageName: runtime.foregroundPackage ?? '',
    activity: runtime.foregroundActivity,
    capturedAt: capturedAt,
    hash: DHash.compute(thumb),
    evidence: FrameEvidence.fromCapture(
      // **用运行时的真实屏幕事实，不是硬编码**（2026-11-04 修）。
      //
      // 首版这里写死 `screenInteractive: true, keyguardLocked: false`，
      // 于是 `allowsContentJudgement` 的「屏幕亮且已解锁」两条恒成立，
      // V9「灭屏/锁屏零截图」的谓词永不被执行。
      //
      // 事实来源：Kotlin 侧 `PowerManager.isInteractive` 与
      // `KeyguardManager.isKeyguardLocked`（经 `screenFacts` 流回灌运行时）。
      screenInteractive: runtime.screenInteractive,
      keyguardLocked: runtime.keyguardLocked,
      // **用 Kotlin 上报的 secure 判定，不是硬编码 null**。
      //
      // 首版这里写 `null` → 每一帧都记 `unknown` → 按 §8.6.4
      // 「unknown 不得据此做内容判断」→ `allowsContentJudgement` 恒为 false
      // → 攒窗永远为空 → **送模永不发生**。
      // 设备实测抓到：17 帧全部 `secure_state=unknown`、`obs_blobs/` 不存在。
      secureVerdict: capture.secure,
      // **全黑帧只记「无可用像素」**（§8.6.3、V26）：
      // `pixelUsable` 是 Kotlin 侧抽样算出的，不是「猜内容」。
      pixelUsable: capture.pixelUsable,
    ),
    imageBytes: capture.bytes,
  );
}

/// 顶层解码函数，交给 [Isolate.run] 避免大图解码阻塞 UI 主线程。
GrayThumbnail? decodeThumbnailSync(Uint8List bytes) {
  final img.Image? decoded = img.decodeImage(bytes);
  if (decoded == null) return null;
  return GrayThumbnail.fromRgba(
    rgba: Uint8List.fromList(decoded.getBytes(order: img.ChannelOrder.rgba)),
    srcWidth: decoded.width,
    srcHeight: decoded.height,
  );
}

/// 从 JPEG/PNG 字节异步解出 9×8 灰度缩略图，不阻塞 UI isolate。
Future<GrayThumbnail?> thumbnailFromBytes(Uint8List bytes) {
  return Isolate.run(() => decodeThumbnailSync(bytes));
}
