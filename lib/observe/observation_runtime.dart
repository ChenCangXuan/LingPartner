/// 观察链路的运行时宿主（契约 `08` §8.1.1、§8.5.5、§8.9；V1、V43）。
///
/// ## 为什么必须有这个文件（C12）
///
/// §8.11.5 列的八个组件在包 07 里各自都有实现与单测，但**「有实现 + 有单测」
/// 不等于「有生产调用点」**。C12 要防的失败形态正是「组件都在、没人调用」：
/// 那种交付在代码审阅时看起来完整，在设备上却永远不产生一行观察数据。
///
/// 本文件是那条链的**唯一装配点**：
///
/// ```
/// 无障碍服务（Kotlin） → ObserveBridge → ObservationRuntime（本文件）
///   → 采集前闸门 → 采样器 → 差分 → 拼图 → 送模 → 校验 → ObsStore
/// ```
///
/// ## 三条纪律
///
/// 1. **三个事实分列**（§8.1.1 末段）：服务连接、用户授权、采样器在跑
///    是三个不同事实，本类**不提供**合并的 `isObserving`。
/// 2. **不判语义**（C7）：本类不决定「这一帧重不重要」「该不该打扰」。
/// 3. **关掉就真的不采**（V29）：`setEnabled(false)` 之后
///    `beforeCapture` 返回 drop，调用方**不得**再调截图 API。
library;

import 'dart:async';

import '../core/logging/app_logger.dart';
import '../data/db/obs_store.dart';
import 'alignment_judge.dart';
import 'alignment_state.dart';
import 'care/care_coordinator.dart';
import 'care/care_presentation_binding.dart';
import 'care/care_runtime_binding_factory.dart';
import 'care/care_episode_store.dart';
import 'care/care_models.dart';
import 'care/care_runtime_adapter.dart';
import 'capture_matrix.dart';
import 'collage_builder.dart';
import 'observation_pipeline.dart';
import 'observation_sampler.dart';
import 'observation_segment_inbox.dart';
import 'perceptual_hash.dart';
import 'redaction.dart';
import 'retention_roller.dart';
import 'segment_engine.dart';
import 'two_level_filter.dart';

export 'care/care_runtime_actions.dart';

/// 观察总开关与采样周期的用户设置（§8.1.1、§8.2.5）。
///
/// **默认关**（§8.1.1「观察是可关闭的显式授权能力，不是默认开启的后台行为」）。
class ObservationSettings {
  const ObservationSettings({
    this.enabled = false,
    this.period = const Duration(seconds: 5),
    this.excludedPackages = const <String>{},
    this.excludedWindows = const <ExcludedTimeWindow>[],
    this.hashingThreshold = 6,
    this.deviationThresholdMinutes = defaultDeviationThresholdMinutes,
  });

  /// 总开关。
  final bool enabled;

  /// 采样周期（默认 5 秒，可配 1–60 秒）。
  final Duration period;

  /// 用户排除的包名（**用户设置，不是包名黑名单**，§8.5.3）。
  final Set<String> excludedPackages;

  /// 用户排除的时段。
  final List<ExcludedTimeWindow> excludedWindows;

  /// 感知哈希判同阈值（**来自配置，不写死**，§8.2.3）。
  final int hashingThreshold;

  /// 持续偏离触发提醒的阈值（分钟，默认 8 分钟，可配 3–30 分钟）。
  final int deviationThresholdMinutes;

  /// 周期的合法范围（§8.2.5：可配 1–60 秒）。
  static const Duration minPeriod = Duration(seconds: 1);
  static const Duration maxPeriod = Duration(seconds: 60);

  /// 偏离阈值范围与默认值（分钟）。
  static const int minDeviationThresholdMinutes = 3;
  static const int maxDeviationThresholdMinutes = 30;
  static const int defaultDeviationThresholdMinutes = 8;

  /// 校验并夹紧周期。
  ///
  /// **夹紧而不是抛错**：用户拖滑块拖到越界是常见操作，
  /// 抛错会让设置页崩掉；夹紧给出「最接近的合法值」是更好的体验。
  ObservationSettings normalized() => ObservationSettings(
    enabled: enabled,
    period: period < minPeriod
        ? minPeriod
        : (period > maxPeriod ? maxPeriod : period),
    excludedPackages: excludedPackages,
    excludedWindows: excludedWindows,
    hashingThreshold: hashingThreshold,
    deviationThresholdMinutes: deviationThresholdMinutes.clamp(
      minDeviationThresholdMinutes,
      maxDeviationThresholdMinutes,
    ),
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'enabled': enabled,
    'periodSeconds': period.inSeconds,
    'excludedPackages': excludedPackages.toList(),
    'excludedWindows': <Object?>[
      for (final ExcludedTimeWindow w in excludedWindows)
        <String, Object?>{
          'start': w.startMinutesOfDay,
          'end': w.endMinutesOfDay,
        },
    ],
    'hashingThreshold': hashingThreshold,
    'deviationThresholdMinutes': deviationThresholdMinutes,
  };
}

/// 观察运行时状态（**三个事实分列**）。
class ObservationRuntimeState {
  const ObservationRuntimeState({
    required this.serviceConnected,
    required this.observationEnabled,
    required this.samplerRunning,
    required this.pixelChannel,
    required this.canReadNodeText,
    required this.secureJudgement,
  });

  /// 事实一：无障碍服务是否连接（Kotlin 上报）。
  final bool serviceConnected;

  /// 事实二：用户是否开启观察（设置项）。
  final bool observationEnabled;

  /// 事实三：采样器是否真的在跑。
  final bool samplerRunning;

  final PixelChannel pixelChannel;
  final bool canReadNodeText;
  final SecureJudgement secureJudgement;

  /// 三态呈现的文案键（§8.1.1 表的 `GRANTED_ACTIVE` / `NOT_GRANTED` /
  /// `REVOKED` / `UNSUPPORTED` 四态闭集）。
  ///
  /// **刻意不做成布尔**：把「服务连上了」当成「观察已开启」显示，
  /// 正是 §8.1.1 明令禁止的那件事。
  String get stateWire {
    if (!serviceConnected) return 'not-granted';
    if (!observationEnabled) return 'revoked';
    if (!samplerRunning) return 'granted-inactive';
    if (pixelChannel == PixelChannel.unsupported) return 'unsupported';
    return 'granted-active';
  }

  /// 用户此刻能否看到观察数据在增长（即 `granted-active`）。
  bool get isActivelyObserving => stateWire == 'granted-active';
}

/// 观察运行时的平台端口（**运行时唯一需要的桥接能力**）。
///
/// 做成接口而不是直接依赖 `ObserveBridgeImpl`：单测不需要平台通道，
/// 而「运行时依赖具体桥接实现」会让每个运行时测试都要造一个 MethodChannel。
abstract class ObservationBridgePort {
  /// 请求取一帧。返回是否成功发起（**不代表已取到**——结果走事件流）。
  Future<bool> requestCapture(String requestId);

  /// 请求读节点。
  Future<bool> requestReadNodes(String requestId);

  /// 主动读一次亮灭/锁屏事实。
  ///
  /// **返回 null 表示「不知道」**（服务没连上 / 通道不可用）。
  /// 调用方拿到 null 时不得据此改判屏幕状态——猜一个值会让
  /// 「灭屏零截图」的判据在设备上重新变成不可达。
  Future<ScreenFacts?> getScreenFacts();

  /// 下发观察总开关。
  Future<void> setObservationEnabled(bool enabled);

  /// 回报采样器状态。
  Future<void> setSamplerRunning(bool running);

  /// 打开系统无障碍设置页。
  Future<bool> openAccessibilitySettings();
}

/// 一次节点读取的**中立投影**（V27 的第二、三段之间那颗铆钉）。
///
/// 为什么不直接把平台的 `NodesRead` 传进来：那是
/// `observe_bridge_impl.dart` 的类型，而运行时只认
/// [ObservationBridgePort]——「测配对逻辑要造一个 MethodChannel」
/// 正是这个接口存在的理由（同文件 `ObservationBridgePort` 的文档）。
/// 本类是纯数据，装配方（`main.dart`）用 [fromBridge] 做一次 `.map()` 适配。
///
/// **它不含任何节点原文**：`kept` 里只有摘要与引用，被丢弃的节点连条目都没有
/// （§8.7.4）。
class NodeReadResult {
  const NodeReadResult({
    required this.requestId,
    required this.redactionFlags,
    required this.redactedNodeCount,
    required this.kept,
  });

  /// 从平台上报的 `kept` 原始列表投影。
  ///
  /// 只认 `digest` + `nodeRef` 两个键。`className` / `editable` 是节点属性
  /// 不是内容，本投影刻意不带它们——它们进库需要 schema 列，而
  /// `lib/data/db/obs_tables.dart` 不在本轮改动范围（见施工报告「未完成项」）。
  ///
  /// **缺摘要的条目直接不进列表**：留一个空摘要的行就是「内容痕迹」
  /// 本身（§8.7.4 禁止 digest、hash、长度这类派生值）。
  factory NodeReadResult.fromBridge({
    required String requestId,
    required int redactionFlags,
    required int redactedNodeCount,
    required List<Map<String, Object?>> kept,
  }) {
    return NodeReadResult(
      requestId: requestId,
      redactionFlags: redactionFlags,
      redactedNodeCount: redactedNodeCount,
      kept: List<KeptNodeText>.unmodifiable(<KeptNodeText>[
        for (final Map<String, Object?> entry in kept)
          if (_digestOf(entry) != null)
            KeptNodeText(
              digest: _digestOf(entry)!,
              nodeRef: entry['nodeRef'] is String
                  ? entry['nodeRef']! as String
                  : '',
            ),
      ]),
    );
  }

  final String requestId;

  /// 桥侧的丢弃原因并集（四值闭集，越界的位在 [ObservationRuntime.redactNodes] 里去掉）。
  final int redactionFlags;

  /// 桥侧报出的丢弃节点数。
  final int redactedNodeCount;

  /// 保留节点的摘要（**被丢弃的不在这里**）。
  final List<KeptNodeText> kept;

  static String? _digestOf(Map<String, Object?> entry) {
    final Object? raw = entry['digest'];
    if (raw is! String) return null;
    final String trimmed = raw.trim();
    return trimmed.isEmpty ? null : trimmed;
  }
}

/// 观察运行时。
class ObservationRuntime {
  ObservationRuntime({
    required this.personaKey,
    required this.store,
    required ObservationSettings settings,
    VisionModelClient? modelClient,
    MultimodalAdmission? admission,
    this.bridge,
    DateTime Function()? clock,
    ObservationSegmentInbox? segmentInbox,
    CareEpisodeStore? careStore,
    CareCoordinator? careCoordinator,

    /// 任务计划窗来源（对齐判定用；契约 `08` §8.3.4）。
    ///
    /// **惰性闭包而不是实例**：观察库异步打开、任务库由数据层晚于本类建好，
    /// 装配时取必为 null（与 `startOutreachDelivery` 的 `obsDatabase` 同款理由）。
    ///
    /// **不给 = 不判对齐**（不是「判成偏离」）：没有计划窗就无从判定，
    /// 静默跳过比造一条假结论好。这也让单测可以不碰任务库。
    this.plannedWindows,
    this.onUrgentObservation,
  }) : _settings = settings.normalized(),
       _clock = clock ?? DateTime.now,
       _segmentInbox = segmentInbox ?? ObservationSegmentInbox.instance,
       _pipeline = ObservationPipeline(
         sampler: ObservationSampler(
           period: settings.normalized().period,
           isObservationEnabled: settings.normalized().enabled,
           hashingEnabled: true,
           // 阈值来自配置（§8.2.3「不写死」）。
           comparator: PictureComparator(
             threshold: settings.normalized().hashingThreshold,
           ),
         ),
         programFilter: ProgramLayerFilter(
           exclusions: ExclusionConfig(
             excludedPackages: settings.normalized().excludedPackages,
             excludedWindows: <ExcludedWindow>[
               for (final ExcludedTimeWindow w
                   in settings.normalized().excludedWindows)
                 ExcludedWindow(
                   startMinutesOfDay: w.startMinutesOfDay,
                   endMinutesOfDay: w.endMinutesOfDay,
                 ),
             ],
           ),
         ),
         window: CollageWindow(
           grid: settings.normalized().enabled ? _defaultGrid : _defaultGrid,
         ),
         admission:
             admission ??
             const MultimodalAdmission(
               supportsImageInput: false,
               modelId: 'unconfigured',
             ),
         modelClient: modelClient,
       ) {
    // 切段起点在装配时刻，不是「第一次 afterFrame」：后者的后果是首个
    // 切段窗口从首帧算起，装配到首帧之间的活动事件永远不进段。
    _lastRollAt = _clock();
    _lastRetentionAt = _clock();
    _ownsCare = careCoordinator == null;
    _care =
        careCoordinator ??
        CareCoordinator(
          store: careStore ?? InMemoryCareEpisodeStore(),
          clock: _clock,
          config: CareConfig(
            thresholdSeconds: _settings.deviationThresholdMinutes * 60,
          ),
        );
    carePresentationBinding = buildCarePresentationBinding(
      care: _care,
      clock: _clock,
    );
    CarePresentationBinding.register(carePresentationBinding);
  }

  late final CarePresentationBinding carePresentationBinding;

  static const CollageGrid _defaultGrid = CollageGrid.threeByTwo;

  /// 本运行时归属的人格键（W2-1：键显式化，不在内部兜底取首键）。
  ///
  /// 采集逻辑一概不动：本类只把它记下来给装配层与日志对账用，
  /// 分键的目的在调用点——观察链按人格显式建，不再靠「活跃那个」。
  final String personaKey;

  final ObsStore store;

  /// 任务计划窗来源（对齐判定用）。null = 不判对齐。
  ///
  /// 返回的是「任务 id → (计划开始, 计划结束)」的清单。**只读**：
  /// 本类不写业务计划表，只读时间窗。
  final List<PlannedWindow> Function()? plannedWindows;

  /// 当检测到持续偏离计划且写入紧急候选时唤醒触发器的回调（由装配层注入，避免跨包反向依赖）。
  final void Function()? onUrgentObservation;

  late final CareCoordinator _care;
  late final bool _ownsCare;

  /// 主动关怀协调器（冷却、暂停、候选与回应都在这里，经注入时钟推进）。
  CareCoordinator get careCoordinator => _care;

  final DateTime Function() _clock;

  /// 段收件箱（RW-20 的唯一队列）。缺省是进程单例——
  /// `main.dart` 装配的运行时与对话页消费的必须是**同一个**对象，
  /// 否则「段写进去了、队列里没有」这种断裂在类型系统上完全看不见。
  final ObservationSegmentInbox _segmentInbox;

  /// 段收件箱（供装配与测试读）。
  ObservationSegmentInbox get segmentInbox => _segmentInbox;

  /// 切段的时间间隔。
  ///
  /// 为什么与采样周期解耦：采样是 5 秒级，切段是分钟级。两级节奏不同，
  /// 用采样节拍切段会让段碎成一地（30 秒的段不表达任何活动）。
  static const Duration segmentRollInterval = Duration(minutes: 1);

  /// 保留期滚动的节流间隔（§8.9.6）：滚动是日级维护，六小时一次足够。
  static const Duration retentionInterval = Duration(hours: 6);

  /// 上一次切到哪个时刻。
  DateTime? _lastRollAt;

  /// 上次保留期滚动的水位（与切段水位分开，见 [retentionInterval]）。
  DateTime? _lastRetentionAt;

  /// 平台桥（**可为 null**：单测不接平台）。
  ///
  /// **它是「请求采集」真正发出去的唯一通道**。首版 `_requestCaptureIfAllowed`
  /// 只打一行日志就返回——那让整条链在设备上永远停在「请求采集」，
  /// 观察库一个字节都不会增长。设备实测抓到了这条
  /// （`files/db/` 里没有 `dshpartner_obs.db`、`files/obs_blobs/` 不存在）。
  final ObservationBridgePort? bridge;

  ObservationSettings _settings;

  ObservationPipeline _pipeline;

  /// 无障碍服务是否连接（Kotlin 上报的**事实**，不是设置项）。
  bool _serviceConnected = false;

  /// 能力快照（Kotlin 上报）。
  CaptureCapability _capability = CaptureCapability.resolve(sdkInt: 0);

  /// 采集前是否允许（供 Kotlin 侧判断要不要发起截图）。
  bool get mayCapture => captureBlockReason() == null;

  /// 最近一次前台变化（供采集前的排除判定）。
  String? _foregroundPackage;

  /// 最近一次前台 Activity。
  String? _foregroundActivity;

  /// 屏幕是否亮（Kotlin 上报的**事实**）。
  ///
  /// 缺省 true 是刻意的：观察层刚装配、还没收到第一条事实时，
  /// 保守当「亮着」比当「灭着」安全——后者会让整条链永远不动，
  /// 而前者最坏是多发一次不该发的请求（那由 Kotlin 侧的最后一道闸拦下）。
  bool _screenInteractive = true;

  /// 是否锁屏（Kotlin 上报的**事实**）。
  bool _keyguardLocked = false;

  /// 是否已经收到过至少一条屏幕事实。
  ///
  /// 用途见 [onScreenFacts] 的状态短路：没有它，第一条「亮着且未锁」的事实
  /// 会被当成「没变化」吞掉（因为字段默认值正好也是这个组合）。
  bool _hasScreenFacts = false;

  /// 是否观察到过 secure 窗口（**粘滞**，直到下一次成功采集报告 clear）。
  ///
  /// 为什么粘滞而不是每帧清零：`secure` 只在采集时可能拿到（§8.6.2），
  /// 而「不该采」的判定发生在采集**之前**。所以一旦看见过 secure，
  /// 就当作「现在可能还在安全窗口里」，直到有一次采集明确报告 `clear`。
  bool _secureWindowSeen = false;

  /// 采集结果回报的 secure 状态（`clear` 时清掉粘滞标记）。
  void onSecureStateObserved(SecureState secure) {
    _secureWindowSeen = secure == SecureState.secure;
  }

  /// 采集节流器（§8.1.3 第 1 条、§8.2.4 表）。
  ///
  /// **它的存在是为了「被节流就退避」**：`takeScreenshot` 有系统级调用间隔
  /// 下限（`@hide` 常量，随时可能变），快速切 App 时会拿到
  /// `ERROR_TAKE_SCREENSHOT_INTERVAL_TIME_SHORT`。
  ///
  /// 首版收到这个错误码只记一行日志、然后照常按标称周期继续请求——
  /// 设备实测的后果是**持续刷 `采集失败 code=3`**，而真正有效的采集
  /// 反而被这些无效请求挤掉。
  CaptureThrottle _throttle = CaptureThrottle(
    nominalPeriod: const Duration(seconds: 5),
  );

  /// 当前生效的采集周期（含退避）。
  Duration get effectiveCapturePeriod => _throttle.currentPeriod;

  /// 当前设置。
  ObservationSettings get settings => _settings;

  /// 流水线（供测试与诊断读计数）。
  ObservationPipeline get pipeline => _pipeline;

  /// 当前状态（**每次调用都重算**，不缓存——缓存会让三个事实彼此脱节）。
  ObservationRuntimeState get state => ObservationRuntimeState(
    serviceConnected: _serviceConnected,
    observationEnabled: _settings.enabled,
    // 「采样器在跑」= 开关开着 + 服务连着 + **屏幕允许采集**。
    //
    // 第三项是 2026-11-04 补的，它修的是一个**自相矛盾**：
    // 补之前这里写 `_settings.enabled && _serviceConnected`，不看屏幕状态。
    // 于是锁屏期间设置页显示「采样器正在跑 = 是」，而同一时刻
    // V9 要求「灭屏/锁屏期间零截图」——两条判据在设备上互相打脸。
    // 用户看到「在跑」却一条数据都没有，那比显示「没跑」更难受。
    samplerRunning: _settings.enabled && _serviceConnected && _screenAllowsNow,
    pixelChannel: _capability.pixelChannel,
    canReadNodeText: _capability.canReadNodeText,
    secureJudgement: _capability.secureJudgement,
  );

  /// 屏幕当前是否允许采集（灭屏/锁屏时为 false）。
  bool get _screenAllowsNow => _screenInteractive && !_keyguardLocked;

  /// 无障碍服务连接状态变化（Kotlin 侧回调）。
  void onServiceState({
    required bool connected,
    required int sdkInt,
    required bool canTakeScreenshot,
    required bool canRetrieveWindowContent,
  }) {
    _serviceConnected = connected;
    _capability = CaptureCapability.resolve(
      sdkInt: sdkInt,
      config: AccessibilityConfig(
        canTakeScreenshot: canTakeScreenshot,
        canRetrieveWindowContent: canRetrieveWindowContent,
        retrieveInteractiveWindows: false,
      ),
    );
    AppLogger.instance.i(
      '观察服务状态 connected=$connected sdk=$sdkInt '
      'pixel=${_capability.pixelChannel.name} '
      'state=${state.stateWire}',
      tag: LogTag.observe,
    );
  }

  /// 前台变化（`TYPE_WINDOW_STATE_CHANGED`，§8.8.1）。
  void onForegroundChanged(String? packageName, String? activity) {
    _foregroundPackage = packageName;
    _foregroundActivity = activity;
    if (packageName == null) return;
    // S1：前台变化立即补采，不等周期。
    final SamplerDecision decision = _pipeline.sampler.onEvent(
      ForegroundChanged(packageName: packageName, activityName: activity ?? ''),
    );
    if (decision.shouldCapture) {
      _requestCaptureIfAllowed();
    }
  }

  /// 周期到点（由定时器驱动）。
  void onTick() {
    final SamplerDecision decision = _pipeline.sampler.onEvent(const Tick());
    // **tick 本身要留痕**：没有这一行，「定时器没跑」与
    // 「定时器跑了但判定不采」就无法区分——而这两种故障的修法完全不同。
    //
    // 用 INFO 而不是 DEBUG：DEBUG 行在设备取证时不可靠
    // （实测这条日志一行都没落盘），而「采样器到底有没有在跑」
    // 是 V1 的核心判据，不能用一条看不见的日志来表达。
    AppLogger.instance.i(
      'tick shouldCapture=${decision.shouldCapture} reason=${decision.reason}',
      tag: LogTag.observe,
    );
    if (decision.shouldCapture) {
      _requestCaptureIfAllowed();
    }
  }

  /// 亮灭（§8.2.4：灭屏立即停采，亮屏立即恢复）。
  Future<void> onScreenStateChanged(bool isOn) async {
    final SamplerDecision decision = _pipeline.sampler.onEvent(
      ScreenStateChanged(isOn: isOn),
    );
    // 亮灭本身记一条事件（S3）。
    if (decision.recordKind != null) {
      await store.insertEvent(
        id: 'screen-${_clock().millisecondsSinceEpoch}',
        occurredAt: _clock(),
        kind: decision.recordKind!,
        value: decision.recordValue,
      );
    }
    if (decision.shouldCapture) {
      _requestCaptureIfAllowed();
    }
  }

  /// 旋转（S4：重算格尺寸，旧网格不跨方向混用）。
  Future<void> onConfigurationChanged(String orientation) async {
    final SamplerDecision decision = _pipeline.sampler.onEvent(
      ConfigurationChanged(orientation: orientation),
    );
    if (decision.recordKind != null) {
      // **旋转必须清空攒窗**：把竖屏帧和横屏帧拼进同一张图，
      // 会让每格宽高比不一致，模型看到的是被拉伸的画面。
      _pipeline.window.clear();
      await store.insertEvent(
        id: 'rot-${_clock().millisecondsSinceEpoch}',
        occurredAt: _clock(),
        kind: decision.recordKind!,
        value: decision.recordValue,
      );
    }
  }

  /// 更新视觉送模准入与客户端（模型配置热更新时立即重建，无需重启）。
  void applyModelConfig({
    required MultimodalAdmission admission,
    VisionModelClient? modelClient,
  }) {
    _pipeline = ObservationPipeline(
      sampler: _pipeline.sampler,
      programFilter: _pipeline.programFilter,
      window: _pipeline.window,
      admission: admission,
      modelClient: modelClient,
    );
    AppLogger.instance.i(
      '观察模型热更新 model=${admission.modelId} multimodal=${admission.supportsImageInput}',
      tag: LogTag.observe,
    );
  }

  /// 更新设置（**改周期后下一次采样即生效**，V10）。
  void applySettings(ObservationSettings next) {
    final bool wasEnabled = _settings.enabled;
    final int previousThreshold = _settings.deviationThresholdMinutes;
    _settings = next.normalized();
    if (_settings.deviationThresholdMinutes != previousThreshold) {
      _care.updateConfig(
        _care.config.copyWith(
          thresholdSeconds: _settings.deviationThresholdMinutes * 60,
        ),
      );
    }
    if (wasEnabled && !_settings.enabled) {
      _care.revokeObservation(now: _clock());
    } else if (!wasEnabled && _settings.enabled) {
      _care.restoreObservation();
    }
    // **重建流水线**：`ObservationSampler.period` 是 final，改不了。
    // 重建的代价是一次对象分配，收益是「设置改了立刻生效」不需要重启。
    _pipeline = ObservationPipeline(
      sampler: ObservationSampler(
        period: _settings.period,
        isObservationEnabled: _settings.enabled,
        hashingEnabled: true,
        comparator: PictureComparator(threshold: _settings.hashingThreshold),
      ),
      programFilter: ProgramLayerFilter(
        exclusions: ExclusionConfig(
          excludedPackages: _settings.excludedPackages,
          excludedWindows: <ExcludedWindow>[
            for (final ExcludedTimeWindow w in _settings.excludedWindows)
              ExcludedWindow(
                startMinutesOfDay: w.startMinutesOfDay,
                endMinutesOfDay: w.endMinutesOfDay,
              ),
          ],
        ),
      ),
      window: CollageWindow(grid: _defaultGrid),
      admission: _pipeline.admission,
      modelClient: _pipeline.modelClient,
    );
    AppLogger.instance.i(
      '观察设置更新 enabled=${_settings.enabled} '
      'period=${_settings.period.inSeconds}s state=${state.stateWire}',
      tag: LogTag.observe,
    );
    // **开关或周期变了，定时器必须跟着重启**。
    //
    // 首版只重建了流水线，没碰定时器：开关打开后 `Tick` 永不触发，
    // 周期采样（S2）永远不发生——设备实测表现是
    // `state=granted-active` 但日志里一条「请求采集」都没有、
    // `files/` 下没有 `obs_blobs/`。
    //
    // 节流器也要按新周期重建：它的标称周期是 final，改不了。
    _throttle = CaptureThrottle(nominalPeriod: _settings.period);
    if (_settings.enabled) {
      startPeriodicSampling();
    } else {
      stopPeriodicSampling();
    }
  }

  /// 采集前的闸门（§8.5.5 第一处）。
  ///
  /// **返回 null 表示「现在不该采集」**，调用方**不得**调截图 API。
  /// 三种不该采的理由（观察关、排除、锁屏/secure）都在这里判完，
  /// 判完之后才有截图动作。
  ///
  /// ## 锁屏与亮灭用**真实输入**（2026-11-04 修）
  ///
  /// 首版这里硬编码 `isKeyguardLocked: false, isSecureWindow: false`——
  /// 于是「灭屏/锁屏期间零截图」这条判据**在设备上永远不可能触发**
  /// （谓词恒为「不拦」）。那不是实现了但没验，是**根本没接线**。
  ///
  /// 现在两条输入分别来自：
  /// - [onScreenFacts]：Kotlin 读 `PowerManager.isInteractive` 与
  ///   `KeyguardManager.isKeyguardLocked` 上报的实际事实；
  /// - [onSecureWindowSeen]：采集路径观察到 secure 窗口后的粘滞标记
  ///   （`secure` 是逐窗信号，只在采集时才可能拿到，见 §8.6.2）。
  String? captureBlockReason() {
    final FilterDecision decision = _pipeline.beforeCapture(
      packageName: _foregroundPackage ?? '',
      now: _clock(),
      isKeyguardLocked: _keyguardLocked,
      isSecureWindow: _secureWindowSeen,
    );
    if (decision.verdict == FilterVerdict.dropDeterministicNoise) {
      return decision.detail ?? decision.noiseKind;
    }
    return null;
  }

  /// 亮灭/锁屏事实变化（Kotlin 上报）。
  ///
  /// **这是「灭屏立即停采」的唯一入口**（§8.2.4、V9）。它做三件事：
  /// 1. 把事实交给采样器（S3：灭屏停采、亮屏恢复）；
  /// 2. 灭屏/锁屏时**立即取消定时器**——只靠「下一 tick 判定不采」不够：
  ///    灭屏期间定时器还在跑，每一 tick 都发一次「请求采集」判定，
  ///    用户看到的是日志在刷、电量在耗；
  /// 3. 记一条 `obs_events`（`screen|off` 或 `screen|keyguard`），
  ///    让「为什么这段时间没数据」可查。
  Future<void> onScreenFacts({
    required bool interactive,
    required bool keyguardLocked,
  }) async {
    // **事实没变就别重做一遍**（2026-11-04 实测抓到）。
    //
    // 恢复轮询每 2 秒问一次屏幕状态；如果不在这里短路，每次都会：
    // 重启周期定时器（`startPeriodicSampling` 会重建 Timer → **采样周期
    // 被反复重置**，永远不会走到下一个 5 秒 tick）、重复写一条
    // `obs_events`、重复刷一行日志。
    //
    // 设备实测证据：解锁后日志出现连续的
    // `周期采样启动 period=5000ms` / `亮屏恢复采样` 成对刷屏。
    //
    // 只处理**状态迁移**，这与 §8.2.4「亮灭变化立即停采/恢复」的语义
    // 一致：判据关心的是变化，不是轮询次数。
    //
    // **第一条事实必须处理**（`_hasScreenFacts`）：默认值是
    // 「亮着且未锁」，如果设备实际也是这样，光比值会把首条事实吞掉，
    // 于是「首次启动按当前状态决定要不要起定时器」这一步就永不发生。
    if (_hasScreenFacts &&
        interactive == _screenInteractive &&
        keyguardLocked == _keyguardLocked) {
      return;
    }
    _hasScreenFacts = true;

    _screenInteractive = interactive;
    _keyguardLocked = keyguardLocked;

    final SamplerDecision decision = _pipeline.sampler.onEvent(
      ScreenStateChanged(isOn: interactive),
    );
    if (decision.recordKind != null) {
      // **事件值分三态**（§8.6.4、§8.2.4），不是两态。
      //
      // 采样器的 `ScreenStateChanged` 只知道亮灭，`recordValue` 只有
      // `on`/`off`。而「为什么这段时间没数据」有三个不同的答案，用户能做
      // 的处置也不同：
      //
      // | 事实 | 值 | 用户看到什么 |
      // |---|---|---|
      // | 灭屏 | `off` | 黑屏，按电源键亮起 |
      // | 亮屏但锁着 | `keyguard` | 锁屏界面，需要输入密码 |
      // | 亮屏且解锁 | `on` | 正常界面 |
      //
      // 把后两者压成 `off` 会让「锁屏 3 小时」看起来像「关屏 3 小时」——
      // 那是最常见的误读，也是「为什么叫不醒我」的排查起点。
      final String eventValue = !interactive
          ? 'off'
          : (keyguardLocked ? 'keyguard' : 'on');
      //
      // **id 必须带事件值**，不能只用毫秒时间戳。
      //
      // `insertEvent` 用的是 `insertOrReplace`，而灭屏与锁屏可能落在同一毫秒
      // （用户关屏的瞬间就是锁屏那一刻，实测两次 `onScreenFacts` 的
      // `millisecondsSinceEpoch` 相同）。只用时间戳做 id 会让后一条
      // **覆盖**前一条：`obs_events` 里只剩一行，而「为什么会停采」
      // 恰好需要那两行分别是 `off` 与 `keyguard`。
      //
      // 新测试 `test/observe/screen_state_test.dart` 直接钉住这一点
      // （断言两条 screen 事件都在）。
      await store.insertEvent(
        id: 'screen-${_clock().millisecondsSinceEpoch}-$eventValue',
        occurredAt: _clock(),
        kind: decision.recordKind!,
        value: eventValue,
      );
    }

    if (!interactive || keyguardLocked) {
      // **停采必须真的停**：取消定时器，而不只是在判定里返回 false。
      stopPeriodicSampling();
      // **停采期间启动恢复轮询**：广播可能丢失（实测 `USER_PRESENT`
      // 在 adb 上滑解锁路径下不来），而定时器已经停了，
      // 没有这个轮询就会**永久停采**——一个只在解锁路径上出现的死锁。
      _startScreenRecoveryPolling();
      AppLogger.instance.i(
        '灭屏/锁屏停采 interactive=$interactive keyguard=$keyguardLocked',
        tag: LogTag.observe,
      );
      return;
    }

    // 亮屏且已解锁：停掉恢复轮询，按开关状态恢复周期采样。
    _stopScreenRecoveryPolling();
    if (_settings.enabled) {
      startPeriodicSampling();
    }
    AppLogger.instance.i(
      '亮屏恢复采样 interactive=true keyguard=false',
      tag: LogTag.observe,
    );
  }

  /// 停采期间的恢复轮询周期。
  ///
  /// 2 秒是一个折中：够快（解锁后 2 秒内恢复），又不至于在长时间锁屏时
  /// 把电量吃在轮询上（每次只是一次跨进程方法调用，不取帧、不读节点）。
  static const Duration screenRecoveryInterval = Duration(seconds: 2);

  Timer? _screenRecoveryTimer;
  bool _recoveryInFlight = false;

  /// 停采期间低频轮询屏幕事实（广播丢失时的兜底）。
  void _startScreenRecoveryPolling() {
    if (_screenRecoveryTimer != null) return;
    final ObservationBridgePort? port = bridge;
    if (port == null) return; // 单测/无平台：没有可问的对象，不轮询。
    _screenRecoveryTimer = Timer.periodic(screenRecoveryInterval, (_) async {
      if (_recoveryInFlight) return;
      _recoveryInFlight = true;
      try {
        final ScreenFacts? facts = await port.getScreenFacts();
        // **null = 不知道**，保持现状（不猜「屏幕亮了」）。
        if (facts == null) return;
        if (!facts.allowsCapture) return;
        await onScreenFacts(
          interactive: facts.interactive,
          keyguardLocked: facts.keyguardLocked,
        );
      } catch (error) {
        AppLogger.instance.w(
          '锁屏恢复探测失败 type=${error.runtimeType}',
          tag: LogTag.observe,
        );
      } finally {
        _recoveryInFlight = false;
      }
    });
  }

  void _stopScreenRecoveryPolling() {
    _screenRecoveryTimer?.cancel();
    _screenRecoveryTimer = null;
  }

  /// 是否正在恢复轮询（供测试断言「锁屏后确实在等恢复信号」）。
  bool get isRecoveryPolling => _screenRecoveryTimer != null;

  /// 是否处于可采集的屏幕状态（**真实事实**，不是设置项）。
  bool get screenAllowsCapture => _screenInteractive && !_keyguardLocked;

  /// 屏幕是否亮（真实事实，供帧证据三元组使用）。
  bool get screenInteractive => _screenInteractive;

  /// 是否锁屏（真实事实，供帧证据三元组使用）。
  bool get keyguardLocked => _keyguardLocked;

  /// 记一帧采集结果（Kotlin 上报成功后调用）。
  ///
  /// [nodeTexts] 是同一帧**脱敏后保留**的节点摘要；[redaction] 是桥侧上报的
  /// 汇总（`redactionFlags` + `redactedNodeCount`）；[nodes] 是调用方手里
  /// 有逐属性事实的那批节点（见 [redactNodes]）。
  ///
  /// ## 「收了不用」是 V27 断在第四段的样子（2026-11-05 修）
  ///
  /// `store.insertFrame` 落的是 `frame.redaction` 与 `frame.textDigest`
  /// 两个字段（`ObsStore`），而本方法过去把调用方传来的
  /// `frame` **原样**入库。那两个字段在这条链上恒为 null，于是
  /// `redaction_flags=0 / redacted_node_count=0 / text_digest=NULL`
  /// 是所有帧的库内形态——脱敏在代码里有实现、在单测里有断言，
  /// 在库里没有任何凭据。现在两者经 [redactNodes] 收敛后回写进帧。
  ///
  /// 返回是否入库。判同的帧**不入库**（只更新 `lastSeenAt`，§8.2.3）。
  Future<bool> onFrameCaptured(
    CapturedFrame frame, {
    List<KeptNodeText> nodeTexts = const <KeptNodeText>[],
    FrameRedaction? redaction,
    List<NodeSensitivity> nodes = const <NodeSensitivity>[],
  }) async {
    final FrameRedaction reduced = redactNodes(
      nodes,
      reportedFlags:
          redaction?.aggregateMask ?? frame.redaction?.aggregateMask ?? 0,
      reportedDroppedCount:
          redaction?.redactedNodeCount ??
          frame.redaction?.redactedNodeCount ??
          0,
      reportedKept: nodeTexts.isNotEmpty
          ? nodeTexts
          : (redaction?.keptTextDigests ?? const <KeptNodeText>[]),
    );
    final CapturedFrame stamped = _applyRedaction(frame, reduced);
    // 先判同（`onFrameCaptured` 内部会调 `endFrame` 做差分）。
    final bool persisted = _pipeline.onFrameCaptured(stamped);
    if (!persisted) {
      // 判同：只更新 lastSeenAt。**上一帧 ID 从攒窗末尾取**。
      final List<CapturedFrame> buffered = _pipeline.window.frames;
      if (buffered.isNotEmpty) {
        await store.touchLastSeen(buffered.last.frameId, stamped.capturedAt);
      }
      return false;
    }
    await store.insertFrame(stamped);
    // **采集成功必须写一条 `kind='window'` 事件**（2026-11-08 修 A9-08，P0）。
    //
    // 修前：`CaptureProhibitions.eventKindFor` 是唯一把「采集成功」映射成
    // `kind='window'` 的地方，而它在 `lib/` 内**零调用**（只有单测）。
    // 后果是链条式的：
    // - `SegmentEngine.isActivityBoundary` 只认 `window`/`interaction`/`input_settle`
    // - 而 `obs_events` 里从来没有 `window` 行
    // - 于是段引擎切不出活动段 → `plan_alignments` 恒零行 → `deviating` 不可能出现
    //   → 观察候选与 Router 队列全空
    //
    // 也就是说：帧采到了、入库了，但**没有任何下游能看见它**。
    //
    // 为什么放在 `insertFrame` 之后：事件是「这一帧成功入库」的事实，
    // 帧没写成功就不该有这条事件（否则段引擎会按一条指向不存在帧的事件切段）。
    //
    // 为什么用 `eventKindFor` 而不是直接写字面量 `'window'`：
    // 那是「采集结果 → 事件类型」映射的唯一真源。写死字面量会让
    // `throttled`/`failed` 这些分支在别处再实现一遍，两处必然漂移。
    await store.insertEvent(
      id: 'win-${stamped.frameId}',
      occurredAt: stamped.capturedAt,
      kind: CaptureProhibitions.eventKindFor(CaptureOutcome.captured),
      packageName: stamped.packageName,
      activity: stamped.activity,
      // 把帧 id 挂上：段引擎按事件切段时要能反查到帧（`frameIds` 是那层关联）。
      frameIds: <String>[stamped.frameId],
    );
    return true;
  }

  // ---------------------------------------------------------------------------
  // 节点读取的配对（V27 的第一、二段）
  // ---------------------------------------------------------------------------

  /// 节点读取的**有界等待**时长。
  ///
  /// 为什么必须有界而不是「等上报」：无障碍服务未授权时 Kotlin 走
  /// `onNodesUnavailable`，而那条事件在 Dart 侧被直接吞掉
  /// （`ObserveBridgeImpl` 的分支没有出口流，且该文件是平台桥、
  /// 签名已定）。也就是说「读不到」在这条链上**没有任何显式信号**，
  /// 超时是唯一能收敛的手段。300ms 的取值口径：它必须明显小于标称采样
  /// 周期（5 秒），否则节点读会把入库节拍拖慢一个量级。
  static const Duration nodeReadTimeout = Duration(milliseconds: 300);

  /// 节点读取结果的订阅（**整个运行时只订一次**）。
  StreamSubscription<NodeReadResult>? _nodeReadSub;

  /// 在等的请求：`requestId` → 配对 completer。
  final Map<String, Completer<NodeReadResult?>> _nodeReadWaiters =
      <String, Completer<NodeReadResult?>>{};

  int _nodeReadRequested = 0;
  int _nodeReadTimedOut = 0;
  int _nodeReadRejected = 0;

  /// 已发起的节点读取次数（供测试与设置页对账）。
  int get nodeReadRequested => _nodeReadRequested;

  /// 超时次数（=「帧入库了但这帧没有节点文本」的次数，可观测不是静默）。
  int get nodeReadTimedOut => _nodeReadTimedOut;

  /// 请求被拒次数（服务未连 / 通道不可用）。
  int get nodeReadRejected => _nodeReadRejected;

  /// 节点读取流是否已接线。
  bool get nodeReadsBound => _nodeReadSub != null;

  /// 接线节点读取结果流（**由装配方调用一次**）。
  ///
  /// **单订阅流纪律**（`AGENTS` §7）：配对靠 `Completer` 表完成，每帧
  /// 只登记一个 waiter，不再 `listen`。桥的 `nodesReads` 底下是
  /// `StreamController.broadcast()`，重复 listen 不报错，但每帧留一个
  /// 订阅 = 订阅数随帧数线性增长，且**同一份上报会被投递给多个历史
  /// 订阅者**——那正是「配对到了上一帧的节点文本」这种错账的来源。
  ///
  /// 第二次调用被忽略（不重复订阅）。
  void bindNodeReads(Stream<NodeReadResult> results) {
    if (_nodeReadSub != null) return;
    _nodeReadSub = results.listen((NodeReadResult read) {
      final Completer<NodeReadResult?>? waiter = _nodeReadWaiters.remove(
        read.requestId,
      );
      if (waiter == null) return;
      // **迟到的上报直接丢**：waiter 已被超时摘掉。不缓存它们——
      // 缓存等于让下一帧配上上一帧的节点文本。
      if (!waiter.isCompleted) waiter.complete(read);
    });
  }

  /// 请求一次节点读取并**有界等待**它的配对结果。
  ///
  /// 返回 null 表示「这一帧没有节点文本」，调用方**必须继续入库**
  /// （§8.7.4：脱敏失败不得升级成「这一帧不入库」——时间轴上的空白
  /// 本身就是「这里有敏感内容」的强信号）。
  Future<NodeReadResult?> requestNodeRead(
    String requestId, {
    Duration? timeout,
  }) async {
    final ObservationBridgePort? port = bridge;
    if (port == null) return null; // 单测/无平台：没有可问的对象。
    if (!nodeReadsBound) {
      AppLogger.instance.w(
        '节点读取未接线 code=nodes-stream-unbound',
        tag: LogTag.observe,
      );
      return null;
    }
    final Completer<NodeReadResult?> waiter = Completer<NodeReadResult?>();
    // **先登记再请求**：反过来的话，上报可能在登记之前就到达，
    // 那条结果会被当成「没人等」而丢掉，本帧只能等超时。
    _nodeReadWaiters[requestId] = waiter;

    bool accepted;
    try {
      accepted = await port.requestReadNodes(requestId);
    } catch (error) {
      _nodeReadWaiters.remove(requestId);
      _nodeReadRejected++;
      AppLogger.instance.w(
        '节点读取请求异常 code=read-nodes-threw '
        'type=${error.runtimeType}',
        tag: LogTag.observe,
      );
      return null;
    }
    if (!accepted) {
      _nodeReadWaiters.remove(requestId);
      _nodeReadRejected++;
      // 只记稳定码，不记正文（`AGENTS` §9）。
      AppLogger.instance.w(
        '节点读取请求未被接受 code=read-nodes-rejected',
        tag: LogTag.observe,
      );
      return null;
    }
    _nodeReadRequested++;

    final Duration bound = timeout ?? nodeReadTimeout;
    return waiter.future.timeout(
      bound,
      onTimeout: () {
        _nodeReadWaiters.remove(requestId);
        _nodeReadTimedOut++;
        AppLogger.instance.w(
          '节点读取超时 code=nodes-read-timeout '
          'timeoutMs=${bound.inMilliseconds}',
          tag: LogTag.observe,
        );
        return null;
      },
    );
  }

  /// 排除类拦停理由（§8.7.4 的「零节点读、零行」**只对这组成立**。
  ///
  /// 字符串取自 `ProgramLayerFilter.beforeCapture` 的 `detail`
  /// （`ProgramLayerFilter`）。
  static const Set<String> exclusionBlockReasons = <String>{
    'observation-disabled',
    'package',
    'time-window',
  };

  /// **脱敏链四段的串接点**（V27）。
  ///
  /// ```
  /// 帧到达 → 采集前闸门（排除优先于节点读）
  ///        → requestReadNodes(nodes-<frameId>)
  ///        → 有界等待 nodesReads 里 requestId 匹配的那一条
  ///        → redactNodes 收敛成 FrameRedaction
  ///        → onFrameCaptured(frame, nodeTexts:, redaction:)
  /// ```
  ///
  /// 三条纪律各挡一种失败形态：
  /// 1. **排除优先于节点读**：命中闸门（观察关、排除 App、排除时段）时
  ///    直接返回 false——不读节点、不落行。§8.7.4 要的是「排除 App 与
  ///    时段内零截图、零节点读、零行」；只保证「不截图」却仍然去读节点，
  ///    等于用节点树把画面内容补回来。
  /// 2. **超时不阻塞入库**：见 [nodeReadTimeout]。到点按「无节点文本」继续。
  /// 3. **失败不静默**：被拒/超时各记一行 WARN，且计数器可对外对账。
  ///
  /// 返回是否入库。
  Future<bool> captureFrameWithNodes(CapturedFrame frame) async {
    final String? blocked = captureBlockReason();
    if (blocked != null) {
      AppLogger.instance.w(
        '节点读被闸门跳过 code=nodes-read-skipped reason=$blocked',
        tag: LogTag.observe,
      );
      if (exclusionBlockReasons.contains(blocked)) return false;
      // 锁屏 / secure 帧：**不读节点，但行仍入库**。
      //
      // 这两个的理由不同：`obs_frames.secure_state` 与 `keyguard_state` 的
      // 值集（§8.6.4 的 interactive/off、locked/unlocked、clear/secure/unknown）
      // 要求这些行**存在**，实现者如果把拦停理由一律当成「不落行」，
      // 那三列在库里永远只有 `clear`+`unlocked`，反而看不出「这段时间
      // 是锁屏」——空白与证据是两回事。内容侧已有另一道闸：
      // `allowsContentJudgement` 为 false 的帧不进攒窗、不进模型。
      return onFrameCaptured(frame);
    }
    final NodeReadResult? read = await requestNodeRead(
      'nodes-${frame.frameId}',
    );
    return onFrameCaptured(
      frame,
      nodeTexts: read?.kept ?? const <KeptNodeText>[],
      redaction: read == null
          ? null
          : FrameRedaction(
              aggregateMask: read.redactionFlags,
              redactedNodeCount: read.redactedNodeCount,
              keptTextDigests: read.kept,
            ),
    );
  }

  /// 摘掉在等的 waiter（关观察 / 停采样时用，避免遗留 completer）。
  void _releaseNodeReadWaiters() {
    for (final Completer<NodeReadResult?> waiter in _nodeReadWaiters.values) {
      if (!waiter.isCompleted) waiter.complete(null);
    }
    _nodeReadWaiters.clear();
  }

  /// 对一组节点的敏感性判定做汇总（**写库之前的脱敏步骤**，§8.7.1）。
  ///
  /// 这是 `Redactor.judge` 的生产调用点：它把「逐节点判定」变成
  /// 「一帧的 `redactionFlags` + `redactedNodeCount` + 保留摘要」。
  ///
  /// **被丢弃节点不产生 digest**——`RedactionAccumulator.offer` 在
  /// `mustDropText` 为真时**不接收** digest，所以「短密码的 hash 被字典反推」
  /// 这条风险在类型层面就不成立（§8.7.4）。
  ///
  /// ## 两条来路在这里取并集（V27 的 Dart 侧收敛点）
  ///
  /// [nodes] 是**调用方手里有逐节点敏感性事实**的那部分（本地节点树、
  /// 离线导入、单测）；三个可选具名参数是**桥侧已经判定过的上报值**
  /// （`NodesRead.redactionFlags` / `redactedNodeCount` / `kept`）。
  ///
  /// 生产的节点读取来自 Kotlin `PartnerAccessibilityService.readNodes`，
  /// 它只上报**保留下来的**节点（被丢弃的已在采集侧连文本一起扔掉），
  /// 所以链路上 `nodes` 为空、掩码与计数走 `reported*`。取**并集而不是互相
  /// 覆盖**的理由：任何一侧报出的丢弃位与计数都进库，「桥侧漏报一个原因」
  /// 与「Dart 侧多判一个节点」都不会让敏感节点带着 digest 落库。
  ///
  /// `reportedKept` 里**缺摘要的条目不进列表**，并与已保留的 `nodeRef` 去重。
  /// 这是 §8.7.4「不留任何内容痕迹」在 Dart 侧的对应物：没有摘要就没有行，
  /// 而不是有一行内容留空。
  ///
  /// 桥侧掩码里落在四值闭集之外的位会被**去掉并记一行 WARN**：
  /// `redactionFlags` 是闭集列，收下未知位等于让「这一帧为什么脱敏」
  /// 变成不可枚举的解释。
  FrameRedaction redactNodes(
    List<NodeSensitivity> nodes, {
    int reportedFlags = 0,
    int reportedDroppedCount = 0,
    List<KeptNodeText> reportedKept = const <KeptNodeText>[],
  }) {
    final RedactionAccumulator acc = RedactionAccumulator();
    for (int i = 0; i < nodes.length; i++) {
      final NodeRedaction verdict = Redactor.judge(nodes[i]);
      acc.offer(
        verdict,
        // 保留节点才给 digest；被丢弃节点这里给的是 null，
        // 且 accumulator 即便收到也会拒收。
        digest: verdict.mustDropText ? null : 'node-$i',
        nodeRef: 'node-$i',
      );
    }
    final FrameRedaction local = acc.result;

    int bridgeFlags = reportedFlags;
    if (!RedactionFlag.isValidMask(bridgeFlags)) {
      AppLogger.instance.w(
        '节点脱敏掩码含闭集外的位 code=redaction-flags-out-of-set '
        'known=${RedactionFlag.all.length}',
        tag: LogTag.observe,
      );
      int known = 0;
      for (final int bit in RedactionFlag.all) {
        known |= bit;
      }
      bridgeFlags &= known;
    }

    final List<KeptNodeText> kept = List<KeptNodeText>.of(
      local.keptTextDigests,
    );
    for (final KeptNodeText entry in reportedKept) {
      if (entry.digest.trim().isEmpty) continue;
      if (entry.nodeRef.isNotEmpty &&
          kept.any((KeptNodeText k) => k.nodeRef == entry.nodeRef)) {
        continue;
      }
      if (kept.length >= maxKeptDigestsPerFrame) break;
      kept.add(entry);
    }

    return FrameRedaction(
      aggregateMask: local.aggregateMask | bridgeFlags,
      redactedNodeCount: local.redactedNodeCount + reportedDroppedCount,
      keptTextDigests: List<KeptNodeText>.unmodifiable(kept),
    );
  }

  /// 单帧保留摘要的入库上限（行尺寸有界；超出部分不写，不报错）。
  static const int maxKeptDigestsPerFrame = 64;

  /// 保留摘要 → `obs_frames.text_digest` 的列值。
  ///
  /// **只拼摘要本身**（`a|b|c`），不含原文、不含节点引用：`nodeRef` 是
  /// 「这条摘要来自哪个节点」的回溯键，而该列在这一版没有对应的 schema
  /// 列（`lib/data/db/obs_tables.dart` 不在本轮改动范围）。
  ///
  /// 列表为空时返回 **null 而不是空串**：空串在库里是「有一行、内容为空」，
  /// 而 §8.7.4 要的是「没有任何内容痕迹」。
  static String? encodeKeptDigests(List<KeptNodeText> kept) {
    if (kept.isEmpty) return null;
    final List<String> digests = <String>[
      for (final KeptNodeText k in kept)
        if (k.digest.trim().isNotEmpty) k.digest,
    ];
    if (digests.isEmpty) return null;
    return digests.join('|');
  }

  /// 把脱敏汇总回写进帧（`CapturedFrame` 不可变，只能重建）。
  static CapturedFrame _applyRedaction(
    CapturedFrame frame,
    FrameRedaction redaction,
  ) {
    return CapturedFrame(
      frameId: frame.frameId,
      packageName: frame.packageName,
      activity: frame.activity,
      capturedAt: frame.capturedAt,
      hash: frame.hash,
      evidence: frame.evidence,
      imageBytes: frame.imageBytes,
      redaction: redaction,
      textDigest: encodeKeptDigests(redaction.keptTextDigests),
    );
  }

  /// 满窗时跑一次送模（由调用方在合适时机驱动）。
  ///
  /// 送模成功后**立刻落审计链**（V32）：`model_input` blob + 帧时间戳 +
  /// 原始输出，三者可互相核对。审计落库是 `persistVisionResult` 的
  /// 生产调用点——没有它，「模型当时到底看到了什么」永远不可复核。
  ///
  /// [modelId] 缺省时用**当前准入配置里的模型**（[MultimodalAdmission.modelId]），
  /// 不再写死一个占位串：审计链里的 `modelId` 是「这一帧是谁看的」的唯一记录，
  /// 写死会让每次热更新之后的审计都指向同一个不存在的模型。
  Future<VisionResult?> runVisionIfReady({String? modelId}) async {
    // 显式给了就用给的（探针与回放要能指定）；没给才回落到准入配置。
    final String effectiveModelId = modelId ?? _pipeline.admission.modelId;
    final VisionResult? result = await _pipeline.runWindowIfFull();
    if (result == null) return null;
    AppLogger.instance.i(
      '观察送模 outcome=${result.outcome.name} '
      'valid=${result.validation?.valid.length ?? 0} '
      'invalid=${result.validation?.invalid.length ?? 0}',
      tag: LogTag.observe,
    );
    // 只有真的发出去了才落审计（`shouldPersist` 覆盖 ok/partial）。
    if (result.shouldPersist) {
      final VisionRequest? request = _pipeline.lastRequest;
      if (request != null) {
        final String? noteId = await persistVisionResult(
          store: store,
          request: request,
          result: result,
          modelId: effectiveModelId,
          at: _clock(),
        );
        if (noteId != null) {
          AppLogger.instance.d('送模审计已落库 note=$noteId', tag: LogTag.observe);
        }
      }
    }
    return result;
  }

  /// 最近一次送模请求（供审计落库）。
  ///
  /// 从流水线取——**必须是实际发出去的那一份**，重建会得到不同字节
  /// （§8.9.2「审计要的是后者」）。
  VisionRequest? get lastRequest => _pipeline.lastRequest;

  /// 每帧之后尝试一次（先按时切段，攒满再送模）。
  ///
  /// **切段必须在攒窗判定之前**：下面那句 `if (!window.isFull) return;` 是
  /// 早退，攒窗未满时直接返回。把切段放到它之后，低变化率场景（几分钟才变
  /// 一次）里窗口永远攒不满，于是**永远不切段**——观察段一个都不会落库，
  /// RW-20 的整条链在设备上表现为「队列永远是空的」，而代码看起来是对的。
  Future<void> afterFrame() async {
    await _rollIfDue();
    if (!_pipeline.window.isFull) return;
    await runVisionIfReady();
  }

  /// 距上次切段满 [segmentRollInterval] 就切一次。
  ///
  /// 切段不是「每帧一次」：`rollSegments` 要读库、要落库，5 秒一次是浪费；
  /// 也不是「窗满才切」：那会让低变化率场景饿死（见 [afterFrame]）。
  Future<void> _rollIfDue() async {
    final DateTime now = _clock();
    await _retainIfDue(now);
    final DateTime? last = _lastRollAt;
    if (last == null) {
      _lastRollAt = now;
      return;
    }
    if (now.difference(last) < segmentRollInterval) return;
    // 先推进水位再切段：切段过程里抛错也不会让下一个窗口重复覆盖同一段。
    _lastRollAt = now;
    await rollSegments(from: last, to: now);
  }

  /// 距上次保留期滚动满 [retentionInterval] 就滚一次。
  ///
  /// 保留期滚动**必须有自己的节流**：它和切段是两件事（切段一分钟一次、
  /// 滚动六小时一次），共用一个水位会让滚动要么跑得太勤（每分钟读全表
  /// blob），要么永远轮不到（切段先推进了水位）。
  Future<void> _retainIfDue(DateTime now) async {
    final DateTime? last = _lastRetentionAt;
    if (last == null) {
      _lastRetentionAt = now;
      return;
    }
    if (now.difference(last) < retentionInterval) return;
    // 先推进水位再滚动：滚动过程里抛错也不会让下一帧重复扫同一批。
    _lastRetentionAt = now;
    await runRetention();
  }

  /// 跑一次保留期滚动（§8.9.6；V36）。
  ///
  /// 这是 `RetentionRoller.plan` 与 `ObsStore.applyRetention` 的**生产调用点**：
  /// 决策与执行都在这里串起来。滚动是日任务，调用方由定时器驱动。
  ///
  /// 返回实际删掉的条数；同时返回被推迟的条数（供调用方去补段）。
  Future<({int deleted, int deferred})> runRetention({
    RetentionPolicy policy = const RetentionPolicy(),
  }) async {
    final List<BlobRecord> records = await store.blobRecords();
    final List<DeletionDecision> plan = RetentionRoller.plan(
      blobs: records,
      policy: policy,
      now: _clock(),
    );
    final int deleted = await store.applyRetention(plan);
    final int deferred = plan.where((DeletionDecision d) => d.deferred).length;
    AppLogger.instance.i(
      '观察滚动 deleted=$deleted deferred=$deferred '
      'policy=${policy.frameRetentionDays}d',
      tag: LogTag.observe,
    );
    return (deleted: deleted, deferred: deferred);
  }

  /// 由事件流切段并落库（**时长的唯一来源是 `obs_events`**，§8.3.4）。
  ///
  /// 这是段引擎的**生产调用点**：`SegmentEngine.segment` 在这里被调用，
  /// 输入是 `ObsStore.eventsBetween` 读出的真实事件，不是造出来的数据。
  ///
  /// [from] / [to] 由调用方给（通常是「上一轮切到哪里」到「现在」）。
  /// 返回本次落库的段数。
  Future<int> rollSegments({
    required DateTime from,
    required DateTime to,
    SegmentConfig config = const SegmentConfig(),
  }) async {
    final List<ObsEventRecord> events = await store.eventsBetween(
      from: from,
      to: to,
    );
    if (events.isEmpty) return 0;
    final List<VisualNoteEntry> visualNotes = await store.visualNotesBetween(
      from: from,
      to: to,
    );
    VisualNoteEntry? matchNoteFor(ObsEventRecord event) {
      if (visualNotes.isEmpty) return null;
      VisualNoteEntry? best;
      int bestDiffMs = 1 << 60;
      for (final VisualNoteEntry n in visualNotes) {
        final DateTime? at = n.approximateOccurredAt();
        if (at != null) {
          final int diff =
              (at.millisecondsSinceEpoch -
                      event.occurredAt.millisecondsSinceEpoch)
                  .abs();
          if (diff <= 10 * 60 * 1000 && diff < bestDiffMs) {
            bestDiffMs = diff;
            best = n;
          }
        } else if (!event.occurredAt.isBefore(n.windowStart) &&
            !event.occurredAt.isAfter(n.windowEnd)) {
          return n;
        }
      }
      return best;
    }

    final List<ActivitySegment> segments = SegmentEngine.segment(
      events: events,
      config: config,
      idPrefix: 'seg-${from.millisecondsSinceEpoch}',
      labelFor: visualNotes.isEmpty
          ? null
          : (ObsEventRecord event) {
              final VisualNoteEntry? matched = matchNoteFor(event);
              if (matched == null) return SegmentLabel.unknown;
              return SegmentLabel.tryParse(matched.activityLabel.wire) ??
                  SegmentLabel.unknown;
            },
      confidenceFor: visualNotes.isEmpty
          ? null
          : (ObsEventRecord event) {
              final VisualNoteEntry? matched = matchNoteFor(event);
              if (matched == null) return 0;
              return (matched.confidence * 1000).round().clamp(0, 1000);
            },
      labelSourceFor: visualNotes.isEmpty
          ? null
          : (ObsEventRecord event) {
              final VisualNoteEntry? matched = matchNoteFor(event);
              return matched == null ? LabelSource.rule : LabelSource.model;
            },
      interleavedFor: visualNotes.isEmpty
          ? null
          : (ObsEventRecord event) =>
                matchNoteFor(event)?.isInterleaved ?? false,
    );
    String? latestVisualSummary;
    if (visualNotes.isNotEmpty) {
      final String s = visualNotes.last.summary.trim();
      if (s.isNotEmpty) latestVisualSummary = s;
    }
    for (final ActivitySegment segment in segments) {
      await store.insertSegment(segment);
      // **落库之后立刻按规则 2 准入投递**（`02` §2.11.1）。
      //
      // 放在同一个循环里而不是循环之后再遍历一遍：两遍遍历中间若抛错，
      // 会出现「段落库了、队列里没有」，而这两种状态在库里读起来一模一样。
      // [ObservationSegmentInbox.offer] 自己判 interleaved / wellbeing / 去重，
      // 不接收时返回 false，这里不需要分支。
      _segmentInbox.offer(segment);
      // 低置信段归档（**不是删除**，§8.9.3）。
      final SegmentArchival? archival = SegmentEngine.archiveIfLowConfidence(
        segment: segment,
        config: config,
        at: to,
      );
      if (archival != null) {
        await store.insertEvent(
          id: 'archive-${segment.id}',
          occurredAt: to,
          kind: 'interaction',
          value: 'archived:${archival.reason}',
        );
      }
    }
    AppLogger.instance.i(
      '切段落库 events=${events.length} segments=${segments.length} notes=${visualNotes.length}',
      tag: LogTag.observe,
    );
    await _judgeAlignmentsForNewSegments(
      segments: segments,
      now: to,
      latestVisualSummary: latestVisualSummary,
    );

    return segments.length;
  }

  /// 对刚产出的段做计划对齐判定，并走 `applyAlignmentTransition` 落库。
  ///
  /// 这是 `applyAlignmentTransition` 的**生产调用点**（修前它零调用，
  /// 导致 `plan_alignments` 恒零行、`deviating` 永不可能出现）。
  ///
  /// 三条纪律：
  /// 1. **没有计划窗来源就跳过**（`plannedWindows == null`）：不判，不是判成偏离。
  /// 2. **单条判定失败不中断整轮**：一条计划窗的判定炸了不该让别的窗也不判。
  /// 3. **不写业务计划**：本类只读计划窗，写的是观察库的 `plan_alignments`。
  Future<void> _judgeAlignmentsForNewSegments({
    required List<ActivitySegment> segments,
    required DateTime now,
    String? latestVisualSummary,
  }) async {
    final List<PlannedWindow> Function()? source = plannedWindows;
    if (source == null) return;
    List<PlannedWindow> windows;
    try {
      windows = source();
    } catch (error) {
      // 取计划窗失败不中断切段（段已经落库了，那是更重要的产物）。
      AppLogger.instance.w(
        '读计划窗失败 type=${error.runtimeType}',
        tag: LogTag.observe,
      );
      return;
    }
    if (windows.isEmpty || segments.isEmpty) return;
    syncCareWindows(_care, windows, now);
    recordCareSegments(_care, segments, now);
    final int deviationMinutes = _settings.deviationThresholdMinutes;
    for (final PlannedWindow window in windows) {
      try {
        final List<ActivitySegment> inWindow = <ActivitySegment>[
          for (final ActivitySegment s in segments)
            if (s.startAt.isBefore(window.end) && s.endAt.isAfter(window.start))
              s,
        ];
        if (inWindow.isNotEmpty) {
          // 读当前状态：没有历史行时从 `planned` 起算（契约的状态机起点）。
          final CarePlanState? plan = _care.planState(window.taskIdRef);
          final bool pausedNow =
              window.isPaused ||
              (plan?.isPausedAt(now.millisecondsSinceEpoch) ?? false);
          final AlignmentState current =
              await _currentAlignmentState(window.taskIdRef) ??
              AlignmentState.planned;
          final AlignmentJudgment judgment = AlignmentJudge.judge(
            windowStart: window.start,
            windowEnd: window.end,
            segments: inWindow,
            now: now,
            isPaused: pausedNow,
            currentState: current,
          );
          final TransitionResult result = await applyAlignmentTransition(
            taskIdRef: window.taskIdRef,
            current: current,
            proposed: judgment.state,
            windowStart: window.start,
            windowEnd: window.end,
            evidenceEventIds: judgment.segmentIds,
            isInterleaved: judgment.isInterleaved,
          );
          if (result.accepted) {
            AppLogger.instance.i(
              '对齐判定 task=${window.taskIdRef} state=${judgment.state.wire} '
              'ratio=${judgment.coveredRatio.toStringAsFixed(2)} reason=${judgment.reason}',
              tag: LogTag.observe,
            );
          }
        }
        final bool enqueued = offerSettledCare(
          care: _care,
          inbox: _segmentInbox,
          window: window,
          now: now,
          deviationMinutes: deviationMinutes,
          latestVisualSummary: latestVisualSummary,
          fallbackActivityLabel: inWindow.isNotEmpty
              ? inWindow.last.primaryLabel.wire
              : null,
        );
        if (enqueued) onUrgentObservation?.call();
      } catch (error) {
        // **只记类型**（AGENTS §9）。单条失败不影响其它窗。
        AppLogger.instance.w(
          '对齐判定失败 task=${window.taskIdRef} type=${error.runtimeType}',
          tag: LogTag.observe,
        );
      }
    }
  }

  /// 读某个任务当前的最近一次对齐状态（没有则 null）。
  Future<AlignmentState?> _currentAlignmentState(String taskIdRef) async {
    final String? wire = await store.latestAlignmentState(taskIdRef);
    if (wire == null) return null;
    for (final AlignmentState s in AlignmentState.values) {
      if (s.wire == wire) return s;
    }
    return null;
  }

  /// 应用一次对齐状态迁移（§8.9.4；V35）。
  ///
  /// **程序只校验迁移合法性，不判「该不该迁」**（C7）：
  /// [proposed] 是**模型给的结论**，本方法只回答「从 [current] 到
  /// [proposed] 这条路合不合法」。
  ///
  /// 这是 `AlignmentStateMachine.next` 的生产调用点。
  ///
  /// [isInterleaved] 为真时**拒绝迁移**：多任务交替的段不产生候选
  /// （§8.9.4 原文「交替段催一句毫无价值」）。
  Future<TransitionResult> applyAlignmentTransition({
    required String taskIdRef,
    required AlignmentState current,
    required AlignmentState proposed,
    required DateTime windowStart,
    required DateTime windowEnd,
    required List<String> evidenceEventIds,
    bool isInterleaved = false,
  }) async {
    if (isInterleaved) {
      // **交替抑制不是第九个状态**：它是「这段观察不可用于判断」的独立标记。
      // 用 `InterleavedSuppression.applyTo` 而不是手写分支——
      // 那样「交替段不改状态」这条语义只有一份实现。
      return const InterleavedSuppression(isInterleaved: true)
          .applyTo(current: current, proposed: proposed);
    }
    final TransitionResult result = AlignmentStateMachine.next(
      from: current,
      to: proposed,
    );
    if (!result.accepted) {
      AppLogger.instance.d(
        '对齐迁移被拒 from=${current.wire} to=${proposed.wire} '
        'reason=${result.rejection}',
        tag: LogTag.observe,
      );
      return result;
    }
    await store.insertAlignment(
      id: 'align-${windowStart.millisecondsSinceEpoch}-$taskIdRef',
      taskIdRef: taskIdRef,
      windowStart: windowStart,
      windowEnd: windowEnd,
      state: result.next.wire,
      evidenceEventIds: evidenceEventIds,
      judgedAt: _clock(),
    );
    return result;
  }

  /// 处理一次采集失败（**按错误码退避**，§8.1.3 第 1 条）。
  ///
  /// 三种结局：
  /// - `interval-time-short`（3）→ **1.5 倍退避**，成功后退回标称周期；
  /// - `secure-window`（6）→ 不是失败（这一帧确实取到了），不退避；
  /// - 其余 → 记 `failed`，周期不变（不重试同一时刻，等下一周期）。
  ///
  /// **333 ms 那个数字不在本方法里**：它是 `@hide` 常量，
  /// 不得据此推断帧率（`CaptureThrottle` 的注释解释了这一点）。
  void onCaptureFailed(int errorCode, String? detail) {
    final CaptureOutcome outcome = ScreenshotErrorCodes.outcomeFor(errorCode);
    switch (outcome) {
      case CaptureOutcome.throttled:
        _throttle.onThrottled();
        AppLogger.instance.w(
          '采集被节流，退避到 ${_throttle.currentPeriod.inMilliseconds}ms '
          '(×${_throttle.backoffFactor})',
          tag: LogTag.observe,
        );
        // **退避后要真的改变定时器周期**：只改一个字段而定时器还按旧周期跑，
        // 退避就是空操作。
        startPeriodicSampling();
      case CaptureOutcome.failed:
        _throttle.onFailed();
        AppLogger.instance.w(
          '采集失败 code=$errorCode detail=$detail',
          tag: LogTag.observe,
        );
      case CaptureOutcome.captured:
      case CaptureOutcome.unsupported:
      case CaptureOutcome.skipped:
        AppLogger.instance.w(
          '采集异常结局 code=$errorCode outcome=${outcome.name}',
          tag: LogTag.observe,
        );
    }
  }

  /// 处理一次采集成功（**退回标称周期**，§8.2.4）。
  void onCaptureSucceeded() {
    if (_throttle.backoffFactor > 1.0) {
      _throttle.onSuccess();
      AppLogger.instance.i(
        '采集恢复正常周期 ${_throttle.currentPeriod.inMilliseconds}ms',
        tag: LogTag.observe,
      );
      // 周期变了，定时器要跟着换。
      startPeriodicSampling();
    }
  }

  /// 内存压力（§8.2.4：只暂停周期采样，事件触发采样仍运行）。
  void onMemoryPressure({required bool underPressure}) {
    _throttle.onMemoryPressure(underPressure: underPressure);
    if (underPressure) {
      stopPeriodicSampling();
    } else if (_settings.enabled) {
      startPeriodicSampling();
    }
  }

  /// 当前前台包名（供排除判定与呈现）。
  String? get foregroundPackage => _foregroundPackage;
  String? get foregroundActivity => _foregroundActivity;

  /// 周期采样定时器。
  ///
  /// **没有它，`Tick` 永不触发**：S2（周期采样）就永远不发生，
  /// 只剩 S1（前台变化触发）——而那在静止画面上不产生任何帧。
  Timer? _periodicTimer;

  /// 启动周期采样。
  ///
  /// **只在开关开着时才启动**：关掉观察不该还在跑一个空转的定时器。
  ///
  /// **周期取 [effectiveCapturePeriod] 而不是 `_settings.period`**：
  /// 被节流时定时器必须跟着放慢，否则「退避」只改了字段、
  /// 请求照旧按原速发出去——设备实测的后果是持续刷
  /// `采集失败 code=3 interval-time-short`。
  void startPeriodicSampling() {
    stopPeriodicSampling();
    if (!_settings.enabled) return;
    if (!_throttle.shouldRunPeriodic) return;
    _periodicTimer = Timer.periodic(effectiveCapturePeriod, (Timer _) {
      onTick();
    });
    // **用毫秒而不是秒**：退避后周期是 7.5 秒这类非整数值，
    // `inSeconds` 会截断成 7，日志读数与实际周期不符——
    // 那会让「退避没生效」与「日志口径错」无法区分。
    AppLogger.instance.i(
      '周期采样启动 period=${effectiveCapturePeriod.inMilliseconds}ms',
      tag: LogTag.observe,
    );
  }

  /// 停止周期采样。
  void stopPeriodicSampling() {
    _periodicTimer?.cancel();
    _periodicTimer = null;
  }

  /// 是否正在周期采样。
  bool get isPeriodicSampling => _periodicTimer != null;

  /// 释放（应用退出或观察层重建时调）。
  ///
  /// **两条定时器都要停**：只停周期采样会让「锁屏中退出」留下一个
  /// 每 2 秒跨进程读一次屏幕状态的幽灵轮询——它不会报错，只会一直耗电。
  void dispose() {
    stopPeriodicSampling();
    CarePresentationBinding.unregister(carePresentationBinding);
    _stopScreenRecoveryPolling();
    // **节点读取的订阅与在等的配对一起收掉**：留一个不摘的订阅，
    // 观察层重建（设置页改周期会重建运行时）之后会出现两条流同时
    // 投递同一份上报，而两条都能 completer——表现为「偶发帧配上
    // 别人的节点文本」，这种错账在设备上查不出来。
    final StreamSubscription<NodeReadResult>? sub = _nodeReadSub;
    _nodeReadSub = null;
    sub?.cancel();
    _releaseNodeReadWaiters();
    if (_ownsCare) _care.close();
  }

  void _requestCaptureIfAllowed() {
    if (!mayCapture) {
      AppLogger.instance.d(
        '跳过采集 reason=${captureBlockReason()}',
        tag: LogTag.observe,
      );
      return;
    }
    final ObservationBridgePort? port = bridge;
    if (port == null) {
      // 单测路径：没有平台桥，链在「请求采集」处停住。
      AppLogger.instance.d('请求采集（无桥接，仅记录）', tag: LogTag.observe);
      return;
    }
    // **真的发出去**。这一行是整条链唯一把「想采」变成「采」的地方。
    //
    // 用 INFO 而不是 DEBUG：这一行是「采样器在跑」的**唯一可观测签名**，
    // 而 DEBUG 在设备取证时容易被日志级别过滤掉——
    // 那样「采样器没跑」与「日志没写」就无法区分了。
    final String requestId = 'cap-${_clock().microsecondsSinceEpoch}';
    AppLogger.instance.i('请求采集 id=$requestId', tag: LogTag.observe);
    port.requestCapture(requestId).catchError((Object error) {
      // 桥接失败不升级成功能故障：观察是诊断性能力，
      // 它的失败不该让伙伴对话跟着坏。
      AppLogger.instance.w(
        '请求采集失败 ${AppLogger.summarizeError(error)}',
        tag: LogTag.observe,
      );
      return false;
    });
  }
}
