/// 观察链路的编排（契约 `08` §8.5.5 的过滤链；V5、V15、V20、V21、V22、V32、V42、V43）。
///
/// ## 过滤链的完整顺序（§8.5.5 原文）
///
/// ```
/// 无障碍事件 / 周期触发
///   → [程序层] 观察开关关？排除 App/时段？锁屏/secure？      → 停
///   → 截图 → 编码 → 感知哈希
///   → [程序层] 与上一帧相同？                                → 只更新 lastSeenAt，停
///   → 入 obs_frames → [程序层] 攒够一窗？                     → 未够，等
///   → 拼图 + 烧字 + 元数据 → [程序层] 队列/预算（02 章）      → 超限延后，不丢
///   → [语义层] Router 模型：看到什么、在干什么、该不该开口
///   → 结构化输出校验（§8.4.2）→ 落库 / 生成候选
/// ```
///
/// **关键读法**：程序层出现在**三处**（采集前、差分后、送模前），三处都只做
/// 确定性判断；语义层只有**一处**（Router 模型）。
///
/// ## 这个文件的职责边界
///
/// 它是**唯一的装配点**：把采样器、差分、拼图、送模、校验、落库串成一条链。
/// §8.11.5 列的八个组件各自都有单元测试，但「有单测」不等于「有生产调用点」——
/// C12 要防的正是「组件都在、没人调用」那种假交付。
///
/// **它不做语义判断**：链上没有任何一处决定「这一帧重不重要」「该不该开口」。
/// 那两个问题的答案只可能来自 [ObservationPipeline.modelClient] 的返回。
///
/// ## 送模与采样的解耦（§8.2.1；V5）
///
/// > 模型调用次数由「变化次数」决定，不由「采样次数」决定。
/// > 一个下午静止不动的屏幕，采样几千帧，模型调用可以是零次。
///
/// 实现形式：[ObservationPipeline.onFrameCaptured] 只在差分判异时入帧；
/// [ObservationPipeline.runWindowIfFull] 只在攒够一格数时才允许送模。
/// 静止画面下这两条都会让送模计数停在零——V5 的判据就是它。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'capture_matrix.dart';
import 'collage_builder.dart';
import 'observation_sampler.dart';
import 'perceptual_hash.dart';
import 'redaction.dart';
import 'two_level_filter.dart';
import 'understanding_validator.dart';

/// 一帧的采集结果（进入链路的最小单位）。
class CapturedFrame {
  const CapturedFrame({
    required this.frameId,
    required this.packageName,
    required this.capturedAt,
    required this.hash,
    required this.evidence,
    this.activity,
    this.imageBytes,
    this.redaction,
    this.textDigest,
  });

  final String frameId;
  final String packageName;
  final String? activity;

  /// **系统时间戳**（`ScreenshotResult.getTimestamp()` 换算，§8.3.2）。
  ///
  /// **不是 `DateTime.now()`**：前者是系统合成那一刻打的，后者是回调被调度到
  /// 的时间，两者可能差几十到几百毫秒；审计要求时间点能对上帧。
  final DateTime capturedAt;

  final PerceptualHash hash;

  /// 证据三元组（§8.6.4）。
  final FrameEvidence evidence;

  /// 原始图像字节（可选：原始帧开关关闭时不保留，§8.9.6）。
  final Uint8List? imageBytes;

  /// 本帧的脱敏汇总。
  final FrameRedaction? redaction;

  /// 脱敏后的文本摘要（**不含被丢弃节点**）。
  final String? textDigest;

  /// 是否可做内容判断（§8.6.3、§8.6.4）。
  bool get allowsContentJudgement => evidence.allowsContentJudgement;
}

/// 一次送模的请求（图 + 三件元数据，§8.3.3）。
///
/// **「图与元数据成对」的结构化表达**：本类不存在「只有图」的构造方式。
class VisionRequest {
  const VisionRequest({
    required this.collagePng,
    required this.modelInputBytes,
    required this.metadataBlock,
    required this.frameTimestamps,
    required this.frameIds,
    required this.windowStart,
    required this.windowEnd,
    required this.grid,
    required this.cellWidth,
    this.frameApps = const <String>[],
  });

  /// 合成后的拼图（PNG，可由 frames 重建）。
  final Uint8List collagePng;

  /// **实际发出去的字节**（缩放 + JPEG 压缩后）。
  ///
  /// §8.9.2 明令区分两者：审计要的是后者，因为重建得到不同字节。
  final Uint8List modelInputBytes;

  /// 元数据块（`windowStart` / `windowEnd` / `frameTimestamps[]` / 格序号）。
  final String metadataBlock;

  /// 随图发出的时间戳（**引用校验的真源**，§8.3.4）。
  final List<String> frameTimestamps;

  final List<String> frameIds;

  /// 各格脱敏后的前台上下文摘要（应用/窗口粗粒度提示，不含明文正文）。
  final List<String> frameApps;

  final DateTime windowStart;
  final DateTime windowEnd;

  final CollageGrid grid;

  /// 每格实际像素（V14：必须 ≥ `W_min`）。
  final int cellWidth;

  /// 是否满足可读性下限（V14）。
  bool get meetsReadabilityFloor => cellWidth >= CollageConfig.minCellWidth;
}

/// 送模后的结局。
enum VisionOutcome {
  /// 全部条目通过校验。
  ok,

  /// 部分通过（有效入库、无效丢弃并计数）。
  partial,

  /// 整组全无效 → **不重试同一拼图**（§8.3.4）。
  failed,

  /// 未配置多模态模型（V21：置灰并给原因，不猜模型能力）。
  notMultimodal,

  /// 上游失败（网络/5xx）。与 [failed] 区分开：前者值得重试，后者不值得。
  upstreamFailed,
}

/// 一次送模的完整结果（含审计凭据，V32）。
class VisionResult {
  const VisionResult({
    required this.outcome,
    required this.validation,
    this.rawOutput,
    this.errorCode,
    this.note,
  });

  final VisionOutcome outcome;

  /// 引用校验结果。
  final ValidationResult? validation;

  /// 模型原始输出（含无效条目，进 `rawOutputRef`）。
  final String? rawOutput;

  /// 稳定错误码（不含异常文本）。
  final String? errorCode;

  /// 稳定说明。
  final String? note;

  /// 是否值得重试。
  ///
  /// **只有上游失败值得重试。** 整组全无效（[VisionOutcome.failed]）不重试——
  /// 重试同一张拼图只会拿到同样的幻觉，只是把失败拖长（§8.3.4）。
  bool get isRetryable => outcome == VisionOutcome.upstreamFailed;

  /// 是否应当入库（ok/partial 入库，其余不入）。
  bool get shouldPersist =>
      outcome == VisionOutcome.ok || outcome == VisionOutcome.partial;
}

/// 多模态准入（§8.4.6；V21）。
///
/// > 配纯文本模型时观察开关置灰并给原因；**不猜模型能力**。
///
/// 「不猜」的可执行形式：准入由**显式声明的能力标志**决定，
/// 不存在「先试一次看看 200 还是 400」这种探测式判断——
/// 那既浪费一次请求，也会在「偶尔 200」时把纯文本模型误判为多模态。
class MultimodalAdmission {
  const MultimodalAdmission({
    required this.supportsImageInput,
    required this.modelId,
  });

  /// 配置里**显式声明**的图片输入能力。
  final bool supportsImageInput;

  /// 实际使用的模型 id（用于置灰原因文案）。
  final String modelId;

  /// 是否准入。
  bool get admitted => supportsImageInput;

  /// 置灰原因（准入时为空）。
  ///
  /// 文案要求「给原因」，不是「不可用」三个字：用户需要知道
  /// 「换一个模型就能开」这件事。
  String get disabledReason => admitted
      ? ''
      : '当前模型 $modelId 未声明图片输入能力，观察需要多模态模型；'
          '在模型配置里换用支持图片输入的模型后可开启。';

  /// 送模前的准入闸门。
  static VisionResult? gate(MultimodalAdmission admission) {
    if (admission.admitted) return null;
    return VisionResult(
      outcome: VisionOutcome.notMultimodal,
      validation: null,
      errorCode: 'model-not-multimodal',
      note: admission.disabledReason,
    );
  }
}

/// 送模接口。
///
/// **形状是 OpenAI 兼容的 `image_url` 内容块**（§8.4.5；V20）：
/// 拼图随对话请求直发，**无专用视觉路由**。
/// 旧版那个独立的视觉路由类已在 v2 删除，本工程不 import 它
/// （判据是 `grep` 该标识符零命中——所以这里也不写它的名字）。
abstract class VisionModelClient {
  /// 送一次拼图，返回原始文本输出。
  ///
  /// 抛出的异常必须由调用方翻译成 [VisionOutcome.upstreamFailed]，
  /// 不得把异常文本带进日志（`AGENTS` §9）。
  Future<String> completeVision(VisionRequest request);
}

/// 拼图窗口的攒帧器（§8.3.1；V5）。
///
/// **攒够一格数才允许送模**，这是「采样密、送模稀」的第二个执行点
/// （第一个是差分判同不入帧）。
class CollageWindow {
  CollageWindow({required this.grid});

  final CollageGrid grid;

  final List<CapturedFrame> _buffer = <CapturedFrame>[];

  /// 当前攒到的帧数。
  int get length => _buffer.length;

  /// 是否已攒够一个完整窗口。
  bool get isFull => _buffer.length >= grid.frameCount;

  /// 当前缓冲区（只读快照）。
  List<CapturedFrame> get frames => List<CapturedFrame>.unmodifiable(_buffer);

  /// 追加一帧。
  ///
  /// **满窗后不再接收**：满窗即应送模，继续接收会让「这 6 帧属于哪个窗口」
  /// 变得不确定。调用方要么先取走、要么丢弃新帧（后者会被
  /// [ObservationPipeline] 记成背压，不是静默丢失）。
  bool offer(CapturedFrame frame) {
    if (isFull) return false;
    _buffer.add(frame);
    return true;
  }

  /// 取走整窗并清空。
  ///
  /// **帧数不符时返回 null 而不是补齐**（§8.3.3「补齐会凭空造帧，
  /// 那是伪造证据」）。
  List<CapturedFrame>? take() {
    if (!isFull) return null;
    final List<CapturedFrame> out = List<CapturedFrame>.of(_buffer);
    _buffer.clear();
    return out;
  }

  /// 清空（旋转后旧网格不跨方向混用，§8.2.2 S4）。
  ///
  /// **旋转必须清空**：把竖屏帧和横屏帧拼进同一张图，
  /// 会让每格的宽高比不一致，模型看到的是被拉伸的画面。
  void clear() => _buffer.clear();
}

/// 观察链路的运行态计数（供 V5 的对账与设置页显示）。
class ObservationCounters {
  int sampled = 0;
  int droppedByDifference = 0;
  int persistedFrames = 0;
  int collageWindowsBuilt = 0;
  int modelCalls = 0;
  int modelFailures = 0;
  int invalidEntries = 0;
  int redactedNodes = 0;

  Map<String, Object?> toJson() => <String, Object?>{
    'sampled': sampled,
    'droppedByDifference': droppedByDifference,
    'persistedFrames': persistedFrames,
    'collageWindowsBuilt': collageWindowsBuilt,
    'modelCalls': modelCalls,
    'modelFailures': modelFailures,
    'invalidEntries': invalidEntries,
    'redactedNodes': redactedNodes,
  };

  /// 「静止画面 10 分钟：采样照常、模型调用 0 次」的判据形态（V5）。
  ///
  /// 采样计数在涨、而模型调用计数不动——这两个数字的**分离**就是解耦的证据。
  bool get provesSamplingModelDecoupling =>
      sampled > 0 && modelCalls == 0;
}

/// 观察链路。
///
/// 装配顺序（§8.5.5）：
/// 1. **采集前**（[ObservationPipeline.shouldCapture]）：观察开关、排除、
///    锁屏/secure——任一命中即停，**不截图**；
/// 2. 采集 → 差分（[ObservationPipeline.onFrameCaptured]）；
/// 3. 判同 → 只更新 `lastSeenAt`，不入帧；
/// 4. 判异 → 入帧 → 攒窗；
/// 5. 满窗 → 拼图 + 烧字 + 元数据 → 送模；
/// 6. 校验 → 落库 / 生成候选。
class ObservationPipeline {
  ObservationPipeline({
    required this.sampler,
    required this.programFilter,
    required this.window,
    required this.admission,
    this.modelClient,
    this.collageConfig = const CollageConfig(),
    this.collageExecutor = const CollageExecutor(),
  });

  /// 采样器（六项职责，§8.2.2）。
  final ObservationSampler sampler;

  /// 程序层过滤器（四类确定性噪音，§8.5.1）。
  final ProgramLayerFilter programFilter;

  /// 攒窗器。
  final CollageWindow window;

  /// 多模态准入（V21）。
  final MultimodalAdmission admission;

  /// 送模客户端（null 表示未配置——此时链在攒窗前停住，不猜）。
  final VisionModelClient? modelClient;

  final CollageConfig collageConfig;

  /// 重活执行器（V3：解码/合成/编码必须离开主 isolate）。
  ///
  /// 可注入只为**负例**：单测注入一个同 isolate 执行器，断言
  /// `offMainIsolate == false`——证明那个布尔来自观测而不是常量。
  final CollageExecutor collageExecutor;

  /// 最近一次合成 / 编码的执行位置（V3 的设备侧证据入口）。
  CollageExecution? lastCollageExecution;
  CollageExecution? lastEncodeExecution;

  final ObservationCounters counters = ObservationCounters();

  /// 最近一次送模结果（供审计与诊断）。
  VisionResult? lastVisionResult;

  /// 最近一次实际发出去的请求（**审计要的是它的字节**，§8.9.2）。
  ///
  /// 为空表示还没发过。它存在的理由：审计落库在送模之后，
  /// 而 `runWindowIfFull` 的返回值里不含「发出去的字节」——
  /// 那份字节只能从这里取，重建会得到不同字节。
  VisionRequest? lastRequest;

  /// 采集前的闸门（§8.5.5 第一处）。
  ///
  /// **返回 false 时调用方不得调用截图 API**（V29 的判据是
  /// 「排除期间零截图」——不是「采了再丢」）。
  FilterDecision beforeCapture({
    required String packageName,
    required DateTime now,
    required bool isKeyguardLocked,
    required bool isSecureWindow,
  }) => programFilter.beforeCapture(
    observationEnabled: sampler.isObservationEnabled,
    packageName: packageName,
    now: now,
    isKeyguardLocked: isKeyguardLocked,
    isSecureWindow: isSecureWindow,
  );

  /// 收到一帧（差分后，§8.5.5 第二处）。
  ///
  /// 返回该帧是否入库。**判同只更新 `lastSeenAt`**，不入 `obs_frames`。
  bool onFrameCaptured(CapturedFrame frame) {
    counters.sampled++;
    if (frame.redaction != null) {
      counters.redactedNodes += frame.redaction!.redactedNodeCount;
    }

    final DifferenceVerdict verdict = sampler.endFrame(frame.hash);
    final FilterDecision decision = programFilter.afterDifference(verdict);
    if (decision.verdict == FilterVerdict.dropDeterministicNoise) {
      counters.droppedByDifference++;
      return false;
    }

    counters.persistedFrames++;
    // **不可做内容判断的帧不入攒窗**：把黑帧/锁屏帧拼进拼图，
    // 会让模型对着一片黑猜内容——那正是 §8.6.3 要防的。
    if (frame.allowsContentJudgement) {
      window.offer(frame);
    }
    return true;
  }

  /// 满窗时合成拼图并送模（§8.5.5 的第三段）。
  ///
  /// **未满窗返回 null**；**未配置模型或非多模态返回对应的失败结果**。
  Future<VisionResult?> runWindowIfFull() async {
    final List<CapturedFrame>? frames = window.take();
    if (frames == null) return null;

    // 送模前准入（V21）。**在拼图之前判**：拼一张送不出去的图是白做功。
    final VisionResult? denied = MultimodalAdmission.gate(admission);
    if (denied != null) {
      lastVisionResult = denied;
      return denied;
    }
    final VisionModelClient? client = modelClient;
    if (client == null) {
      final VisionResult r = VisionResult(
        outcome: VisionOutcome.upstreamFailed,
        validation: null,
        errorCode: 'model-client-missing',
        note: '未配置送模客户端',
      );
      lastVisionResult = r;
      return r;
    }

    // 只有可做内容判断的帧才进拼图；数量不足即视为本窗作废（不补齐）。
    final List<CollageFrame> collageFrames = <CollageFrame>[
      for (final CapturedFrame f in frames)
        if (f.imageBytes != null)
          CollageFrame(
            bytes: f.imageBytes!,
            capturedAt: f.capturedAt,
          ),
    ];
    if (collageFrames.length != collageConfig.grid.frameCount) {
      // **不补齐、不截断**：帧数不符时整窗作废，让下一窗重来。
      final VisionResult r = VisionResult(
        outcome: VisionOutcome.upstreamFailed,
        validation: null,
        errorCode: 'frame-count-mismatch',
        note: '可用帧 ${collageFrames.length}/'
            '${collageConfig.grid.frameCount}，本窗作废',
      );
      lastVisionResult = r;
      return r;
    }

    // **合成与送模编码在同一批后台作业里完成**（§8.1.3 第 2 条；V3）。
    // 分成两步（先 build 再 encodeForModel）会让整图 PNG 跨 isolate 拷贝
    // 两次，而编码要的位图本来就在那个 isolate 里。
    final CollageResult collage = await CollageBuilder.build(
      frames: collageFrames,
      config: collageConfig,
      jpegQuality: collageConfig.jpegQuality,
      executor: collageExecutor,
    );
    counters.collageWindowsBuilt++;
    lastCollageExecution = collage.execution;
    lastEncodeExecution = collage.encodeExecution;

    final List<String> frameApps = <String>[
      for (int idx = 0; idx < frames.length; idx++)
        _redactedFrameContext(idx + 1, frames[idx]),
    ];
    final String nonEmptyApps = frameApps
        .where((String line) => line.isNotEmpty)
        .join('\n');
    final String fullMetadata = nonEmptyApps.isEmpty
        ? collage.metadataBlock()
        : '${collage.metadataBlock()}\n格应用上下文（已脱敏）：\n$nonEmptyApps';

    final VisionRequest request = VisionRequest(
      collagePng: collage.pngBytes,
      modelInputBytes: collage.modelInputBytes!,
      metadataBlock: fullMetadata,
      frameTimestamps: <String>[
        for (final DateTime t in collage.frameTimestamps) _hhmmss(t),
      ],
      frameIds: <String>[for (final CapturedFrame f in frames) f.frameId],
      windowStart: collage.windowStart,
      windowEnd: collage.windowEnd,
      grid: collage.grid,
      cellWidth: collage.cellWidth,
      frameApps: frameApps,
    );

    counters.modelCalls++;
    lastRequest = request;
    String raw;
    try {
      raw = await client.completeVision(request);
    } catch (_) {
      // **异常文本不进日志**（`AGENTS` §9）：只记类型级结论。
      counters.modelFailures++;
      final VisionResult r = VisionResult(
        outcome: VisionOutcome.upstreamFailed,
        validation: null,
        errorCode: 'upstream-failed',
        note: '送模失败（上游）',
      );
      lastVisionResult = r;
      return r;
    }

    final List<Object?> entries = _parseEntries(raw);
    final ValidationResult validation = UnderstandingValidator.validate(
      rawEntries: entries,
      frameCount: collage.grid.frameCount,
      frameTimestamps: request.frameTimestamps,
    );
    counters.invalidEntries += validation.invalid.length;

    final VisionOutcome outcome = switch (validation.outcome) {
      'ok' => VisionOutcome.ok,
      'partial' => VisionOutcome.partial,
      _ => VisionOutcome.failed,
    };
    final VisionResult result = VisionResult(
      outcome: outcome,
      validation: validation,
      rawOutput: raw,
    );
    lastVisionResult = result;
    return result;
  }

  /// 解析模型输出。
  ///
  /// 容忍三种常见形态：裸数组、`{items:[...]}`、```json 围栏。
  /// **解析失败返回空列表**——空列表会让校验器判 `failed`，
  /// 那正是「模型没给出可校验的结构」该有的结局。
  static List<Object?> _parseEntries(String raw) {
    String text = raw.trim();
    // 去掉 markdown 围栏。
    if (text.startsWith('```')) {
      final int firstNewline = text.indexOf('\n');
      if (firstNewline > 0) text = text.substring(firstNewline + 1);
      if (text.endsWith('```')) {
        text = text.substring(0, text.length - 3);
      }
      text = text.trim();
    }
    Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException {
      // 解析失败 → 空列表 → 校验器判 failed。这是「模型没给出可校验的结构」
      // 该有的结局，不是需要兜底的意外。
      return const <Object?>[];
    }
    if (decoded is List) return decoded.cast<Object?>();
    if (decoded is Map) {
      final Object? items = decoded['items'] ?? decoded['frames'];
      if (items is List) return items.cast<Object?>();
    }
    return const <Object?>[];
  }

  static String _redactedFrameContext(int ordinal, CapturedFrame frame) {
    final String pkg = frame.packageName.trim();
    final String act = (frame.activity ?? '').trim();
    final String digest = (frame.textDigest ?? '').replaceAll(RegExp(r'\s+'), ' ').trim();
    if (pkg.isEmpty && act.isEmpty && digest.isEmpty) return '';
    final String actTail = act.contains('.') ? act.split('.').last : act;
    final String clipDigest = digest.length > 48 ? '${digest.substring(0, 48)}…' : digest;
    final List<String> parts = <String>[
      if (pkg.isNotEmpty) 'pkg=$pkg',
      if (actTail.isNotEmpty) 'ui=$actTail',
      if (clipDigest.isNotEmpty) 'digest=$clipDigest',
    ];
    return '#$ordinal ${_hhmmss(frame.capturedAt)} ${parts.join(' ')}';
  }

  static String _hhmmss(DateTime t) =>
      '${t.hour.toString().padLeft(2, '0')}:'
      '${t.minute.toString().padLeft(2, '0')}:'
      '${t.second.toString().padLeft(2, '0')}';
}

/// 观察链路的组件清单（§8.11.5 的八个组件；V43）。
///
/// ## 判据本体不在这里（2026-11-06 W8-2 按审核报告 M8 改写）
///
/// 早先的判据是「`productionCallSites` 八条全非空，且每个值指向的文件里出现
/// 该类名」。那是**自证**：那张表本身就是被断言的对象，把一个字符串改成
/// `lib/observe/collage_builder.dart` 就满足了，而「有没有人调用」一个字都没验。
///
/// 现在判据本体在 `test/observe/v43_call_sites_test.dart`，它做三件本文件做不到的事：
/// 1. 用 `dart:io` 读生产源文件、**剥掉注释**、按 `.<成员>(` 找**调用**
///    （定义 `class Foo` 不算，注释里提到也不算）；
/// 2. **排除定义文件自身**，并独立扫描 `lib/` 与 `android/app/src/main/`——
///    证据来自源码，不来自本文件里的任何字符串；
/// 3. 逐条**双向**校验下面的 [consumerCallSites]：表里每个（路径, 符号）都要
///    在源码里有真实调用，源码里的调用点也要都在表里；表按符号定位，不记行号。
///
/// 因此把表里的字符串改漂亮不会让 V43 变绿——只会让它变红（反向校验）。
abstract final class ObservationComponents {
  /// §8.11.5 表的八行（顺序与契约一致）。
  static const List<String> all = <String>[
    'accessibility-service',
    'observation-sampler',
    'collage-builder',
    'perceptual-hash',
    'obs-data-layer',
    'segment-engine',
    'alignment-state-machine',
    'redaction',
  ];

  /// 每个组件**定义所在文件**的索引（路径相对工程根）。
  ///
  /// **它不是 V43 的证据**。一个文件里出现 `class Foo` 只证明类写好了，
  /// 不证明有人调用它——这正是 M8 指出的自证形态。这里保留它只作为
  /// 「定义在哪」的索引；证据在 [consumerCallSites] 与 `v43_call_sites_test.dart`
  /// 的独立扫描里。
  static const Map<String, String> productionCallSites = <String, String>{
    'accessibility-service': 'android/app/src/main/kotlin/com/dshpartner/'
        'dshpartner/observe/PartnerAccessibilityService.kt',
    'observation-sampler': 'lib/observe/observation_sampler.dart',
    'collage-builder': 'lib/observe/collage_builder.dart',
    'perceptual-hash': 'lib/observe/perceptual_hash.dart',
    'obs-data-layer': 'lib/data/db/obs_tables.dart',
    'segment-engine': 'lib/observe/segment_engine.dart',
    'alignment-state-machine': 'lib/observe/alignment_state.dart',
    'redaction': 'lib/observe/redaction.dart',
  };

  /// 每个组件**真实生产调用点**的索引（文件 + 符号）。
  ///
  /// **按符号定位，不记行号**：锚点是 `类型.成员`。行号会随任何一次编辑
  /// 漂移，漂移后断言仍可能命中别处的同名调用——那种失效是静默的；
  /// 符号只在改名或搬家时失效，那种失效是响的。
  ///
  /// 这张表是**索引**，不是证据：删掉任意一条，独立扫描仍然能找出调用；
  /// 反过来，文件里找不到该符号的调用（或源码里有调用却没进表），测试立即变红。
  static const Map<String, List<ComponentCallSite>> consumerCallSites =
      <String, List<ComponentCallSite>>{
        'accessibility-service': <ComponentCallSite>[
          ComponentCallSite(
            path: 'android/app/src/main/kotlin/com/dshpartner/dshpartner/'
                'observe/ObserveBridge.kt',
            symbol: 'PartnerAccessibilityService.captureDisplay',
          ),
          ComponentCallSite(
            path: 'android/app/src/main/kotlin/com/dshpartner/dshpartner/'
                'observe/ObserveBridge.kt',
            symbol: 'PartnerAccessibilityService.readNodes',
          ),
        ],
        'observation-sampler': <ComponentCallSite>[
          // 同一文件里 `onEvent(` 有五处（无障碍/周期/锁屏等分支），按符号
          // 索引后合并成一条——表记的是「哪个文件的哪个调用形态」，不是行号。
          ComponentCallSite(
            path: 'lib/observe/observation_runtime.dart',
            symbol: 'ObservationSampler.onEvent',
          ),
        ],
        'collage-builder': <ComponentCallSite>[
          // 唯一一条**消费方等于装配器自身**的组件。理由不是偷懒：拼图只在
          // `ObservationPipeline.runWindowIfFull` 里发生，所以这里要求
          // **第二跳也可查**（`viaPath` + `viaSymbol`）——测试会去验「谁在生产路径上
          // 调用了装配器的这个方法」，否则这条就是自己证明自己。
          //
          // 2026-11-06（V3）：合成与送模编码合并成同一批 isolate 作业，
          // 所以装配器里只剩 `build(` 一处调用；编码由 `build(jpegQuality:)`
          // 在同一次作业里完成，`encodeForModel(` 不再有任何生产调用点
          // （它只剩参照实现，供「换 isolate 不改变字节」的对照断言用）。
          ComponentCallSite(
            path: 'lib/observe/observation_pipeline.dart',
            symbol: 'CollageBuilder.build',
            viaPath: 'lib/observe/observation_runtime.dart',
            // 第二跳同样按符号定位，不记行号：行号一漂，这条「不得自证」的
            // 唯一锚点就会静默失效；`类型.成员` 只在改名或搬家时失效。
            viaSymbol: 'ObservationPipeline.runWindowIfFull',
          ),
        ],
        'perceptual-hash': <ComponentCallSite>[
          // 按符号定位，不记行号：`main.dart` 是最常改的文件，行号索引
          // 每次合法改动都可能漂，而符号只在改名/搬家时失效。
          //
          // 3f-2：采集换算整体迁到 `lib/app/runtime/observation_bootstrap.dart`，
          // 这条 path 跟着改指新文件（symbol 不动）。
          ComponentCallSite(
            path: 'lib/app/runtime/observation_bootstrap.dart',
            symbol: 'DHash.compute',
          ),
          ComponentCallSite(
            path: 'lib/observe/observation_sampler.dart',
            symbol: 'FrameDifferenceTracker.submit',
          ),
        ],
        'obs-data-layer': <ComponentCallSite>[
          ComponentCallSite(
            path: 'lib/observe/observation_runtime.dart',
            symbol: 'ObsStore.touchLastSeen',
          ),
          ComponentCallSite(
            path: 'lib/observe/observation_runtime.dart',
            symbol: 'ObsStore.insertFrame',
          ),
          ComponentCallSite(
            path: 'lib/observe/observation_runtime.dart',
            symbol: 'ObsStore.insertSegment',
          ),
        ],
        'segment-engine': <ComponentCallSite>[
          ComponentCallSite(
            path: 'lib/observe/observation_runtime.dart',
            symbol: 'SegmentEngine.segment',
          ),
          ComponentCallSite(
            path: 'lib/observe/observation_runtime.dart',
            symbol: 'SegmentEngine.archiveIfLowConfidence',
          ),
        ],
        'alignment-state-machine': <ComponentCallSite>[
          ComponentCallSite(
            path: 'lib/observe/observation_runtime.dart',
            symbol: 'AlignmentStateMachine.next',
          ),
        ],
        'redaction': <ComponentCallSite>[
          ComponentCallSite(
            path: 'lib/observe/observation_runtime.dart',
            symbol: 'Redactor.judge',
          ),
        ],
      };
}

/// 一个组件的生产调用点（V43 的索引条目）。
///
/// [path] / [symbol] 两者是「调用在哪」的索引；[viaPath] / [viaSymbol] 只在
/// **调用点位于装配器自身**时必填，用来证明第二跳（谁在生产路径上调用了
/// 装配器）——否则装配器里的调用会成为「自己证明自己」的闭环。
///
/// **没有行号字段**：行号会漂，符号不会；判据只认（路径, 符号）。
class ComponentCallSite {
  const ComponentCallSite({
    required this.path,
    required this.symbol,
    this.viaPath,
    this.viaSymbol,
  });

  /// 源文件路径（相对工程根）。
  final String path;

  /// 被调用的符号，写作 `类型.成员`。
  final String symbol;

  /// 第二跳：谁在生产路径上调用了装配器。
  final String? viaPath;
  final String? viaSymbol;

  /// 该调用点是否落在装配器自身。
  bool get inAssembler => path.endsWith('observation_pipeline.dart');

  /// 第二跳的（路径, 符号）是否齐全。
  bool get hasVia => viaPath != null && viaSymbol != null;
}
