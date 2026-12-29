/// 采集通道的 API 矩阵与证据状态（契约 `08` §8.1.2、§8.1.3、§8.6；V2、V3、V4、V8、V9、V25、V26）。
///
/// ## 这个文件回答四个问题
///
/// 1. **这台设备能采什么**（§8.1.2 的 API 矩阵）：像素通道是否可用、
///    节点文本是否可读、逐窗 secure 判定是否可能。
/// 2. **截出来的这一帧该怎么记**（§8.6.4 的三元证据状态）：
///    `screenState` / `keyguardState` / `secureState`。
/// 3. **采不到的时候记什么**（§8.1.3、§8.6.3）：退避、失败、不可用像素。
/// 4. **不许做什么**：区域截图参数（V4）、把 `unknown` 当 `clear`（§8.6.4）、
///    把黑帧解释成内容（§8.6.3）。
///
/// ## 三处「值集以契约 §8.6.4 为准」的修正（2026-11-03）
///
/// `obs_tables.dart` 早先写的 CHECK 是 `screen_state IN ('on','off')` 与
/// `secure_state IN ('none','secure','unknown')`，而 §8.6.4 明写
/// `screenState ∈ {interactive, off}`、`secureState ∈ {clear, secure, unknown}`。
/// **契约是唯一真源**，表定义跟着改（不是反过来改契约）。
///
/// 这类不一致的危险在于它不报错：写进去的行永远查不出来，
/// 而「查不出来」在下游表现为「没有观察数据」。
library;

/// 一次「屏幕事实」上报（**系统 API 读出来的，不是猜的**）。
///
/// 归属这里而不是桥接文件：它是 §8.6.4 三元证据里 `screenState` /
/// `keyguardState` 两项的**输入值**，与 [FrameEvidence] 同一族。
/// 放在桥接文件里会让「采样判据」反向依赖「平台通道」——而单测不该需要通道。
///
/// ## 两个事实必须分列
///
/// 契约 §8.2.4 要求「灭屏与锁屏期间零截图」，而这两种状态对用户是
/// 两件不同的事：
///
/// | 事实 | `obs_events.value` | 用户看到什么 | 怎么恢复 |
/// |---|---|---|---|
/// | 灭屏 | `off` | 黑屏 | 按电源键 |
/// | 亮屏但锁着 | `keyguard` | 锁屏界面 | 输入密码 |
///
/// 压成一个 `usable=false` 会让「为什么这段时间没数据」无法回答——
/// 而那是排查「叫不醒我」的起点。
class ScreenFacts {
  const ScreenFacts({required this.interactive, required this.keyguardLocked});

  /// 屏幕是否亮（`PowerManager.isInteractive`）。
  final bool interactive;

  /// 是否处于锁屏（`KeyguardManager.isKeyguardLocked`）。
  final bool keyguardLocked;

  /// 是否允许采集。**两条都满足才允许**（§8.2.4）。
  bool get allowsCapture => interactive && !keyguardLocked;

  /// 停采原因稳定码（进 `obs_events` 的 `value`，不含内容）。
  String? get blockReason {
    if (!interactive) return 'off';
    if (keyguardLocked) return 'keyguard';
    return null;
  }

  /// 解析 Kotlin 上报的事实。
  ///
  /// **缺字段时返回 null（= 不知道），不猜默认值**：
  /// 猜 `interactive=true` 会让「灭屏零截图」的判据重新变成不可达，
  /// 而那种假通过正是本次修复要消灭的东西。
  static ScreenFacts? tryParse(Object? json) {
    if (json is! Map) return null;
    final Object? interactive = json['interactive'];
    final Object? keyguard = json['keyguardLocked'];
    if (interactive is! bool || keyguard is! bool) return null;
    return ScreenFacts(interactive: interactive, keyguardLocked: keyguard);
  }
}

/// 系统 API 分档（§8.1.2 表）。
///
/// `minSdk = 26`，所以 24 以下不覆盖（§8.1.2 末行「<24 不覆盖」）。
enum ApiTier {  /// API 24–29：**无像素**（`takeScreenshot` 尚未提供），节点文本与前台包名可用。
  api24to29,

  /// API 30–33：display 级像素可用；**无法可靠判定 secure**（§8.6.3）。
  api30to33,

  /// API 34+：追加 `takeScreenshotOfWindow`，是**唯一**能可靠判定单窗 secure 的通道。
  api34plus;

  /// 由 `Build.VERSION.SDK_INT` 判定。
  ///
  /// 低于 24 归到 [api24to29] 只是为了闭集完整；实际 `minSdk=26` 不可达。
  static ApiTier forLevel(int sdkInt) {
    if (sdkInt >= 34) return api34plus;
    if (sdkInt >= 30) return api30to33;
    return api24to29;
  }
}

/// 像素通道（§8.1.2 表的第一列）。
///
/// **闭集三值**：API 24–29 上像素通道物理不存在，按 `01` 章 §1.8.1 第 2 条
/// 唯一允许的降级——如实记 `UNSUPPORTED`，**不伪装成「正在观察」**。
enum PixelChannel {
  /// `takeScreenshot(displayId, ...)`：整屏。
  displayScreenshot,

  /// `takeScreenshotOfWindow(windowId, ...)`：单窗（API 34+）。
  windowScreenshot,

  /// 系统物理能力不存在。
  unsupported;

  /// 是否有可能拿到像素。
  bool get isAvailable => this != unsupported;
}

/// 无障碍服务的三项配置（§8.1.2 表）。
///
/// **三项互相独立，按需打开，不多开**：
///
/// | 配置 | 本工程取值 | 理由 |
/// |---|---|---|
/// | `canTakeScreenshot` | **必开** | 不开则调用直接失败 |
/// | `canRetrieveWindowContent` | **必开** | 内容级信息唯一来源 |
/// | `FLAG_RETRIEVE_INTERACTIVE_WINDOWS` | **按需** | 只在逐窗 secure 判定时开 |
///
/// 最后一项开得越多，`getWindows()` 与 `TYPE_WINDOWS_CHANGED` 带来的权限面
/// 与事件量越大（§8.8.3 明确不用 `TYPE_WINDOWS_CHANGED`）。
class AccessibilityConfig {
  const AccessibilityConfig({
    required this.canTakeScreenshot,
    required this.canRetrieveWindowContent,
    required this.retrieveInteractiveWindows,
  });

  /// 本工程声明的配置：两项必开，第三项按需（默认关）。
  static const AccessibilityConfig declared = AccessibilityConfig(
    canTakeScreenshot: true,
    canRetrieveWindowContent: true,
    retrieveInteractiveWindows: false,
  );

  final bool canTakeScreenshot;
  final bool canRetrieveWindowContent;

  /// 是否声明了 `flagRetrieveInteractiveWindows`。
  final bool retrieveInteractiveWindows;

  /// 缺任一必开项即配置不成立。
  ///
  /// **这是「权限是前提不是降级路径」的可执行形式**（`00` §0.4）：
  /// 缺配置时不是「少采一点」，而是「这个能力不可用，要引导用户去开」。
  bool get satisfiesRequired => canTakeScreenshot && canRetrieveWindowContent;

  /// 缺少的必开项（用于设置页给用户明确提示）。
  List<String> get missingRequired => <String>[
    if (!canTakeScreenshot) 'canTakeScreenshot',
    if (!canRetrieveWindowContent) 'canRetrieveWindowContent',
  ];
}

/// secure 判定的能力档（§8.6.2、§8.6.3）。
enum SecureJudgement {
  /// 只能记 `unknown`（API 30–33）。
  ///
  /// display 级返回的是**抹黑的成功帧**，不是错误码 6（§8.6.3）。
  /// 黑图有无数成因：深色主题、全屏视频黑边、息屏、应用自己的黑底页面。
  unknownOnly,

  /// 逐窗确定（API 34+，需 `takeScreenshotOfWindow` + 交互窗口 flag）。
  perWindow,
}

/// 一台设备上的采集能力（§8.1.2 的合成结论）。
class CaptureCapability {
  const CaptureCapability({required this.tier, required this.config});

  /// 由 API 档与配置解析。
  factory CaptureCapability.resolve({
    required int sdkInt,
    AccessibilityConfig config = AccessibilityConfig.declared,
  }) => CaptureCapability(
    tier: ApiTier.forLevel(sdkInt),
    config: config,
  );

  final ApiTier tier;
  final AccessibilityConfig config;

  /// 像素通道。
  ///
  /// 两条判据叠加：API 档（24–29 物理不存在）与配置（`canTakeScreenshot`）。
  /// **任一不成立都是 `unsupported`，不尝试调用**（V2 原文「API 29 设备上
  /// 像素通道显示 `UNSUPPORTED` 且不尝试截图」）。
  PixelChannel get pixelChannel {
    if (!config.canTakeScreenshot) return PixelChannel.unsupported;
    switch (tier) {
      case ApiTier.api24to29:
        return PixelChannel.unsupported;
      case ApiTier.api30to33:
        return PixelChannel.displayScreenshot;
      case ApiTier.api34plus:
        return PixelChannel.windowScreenshot;
    }
  }

  /// 节点文本是否可读（内容级信息唯一来源，§8.7.5）。
  bool get canReadNodeText => config.canRetrieveWindowContent;

  /// 前台包名是否可读。
  ///
  /// **恒为 true，与 `canRetrieveWindowContent` 无关**（§8.8.1：
  /// `TYPE_WINDOW_STATE_CHANGED` 携带 `packageName`，不需要该配置）。
  /// 若日后为缩小权限面关掉节点文本，前台识别仍成立。
  bool get canReadForegroundPackage => true;

  /// secure 判定能力。
  SecureJudgement get secureJudgement =>
      tier == ApiTier.api34plus ? SecureJudgement.perWindow : SecureJudgement.unknownOnly;

  /// 要拿到 [SecureJudgement.perWindow] 是否必须先开交互窗口 flag。
  ///
  /// §8.6.2 末行：拿 `windowId` 的前提是必须先开
  /// `FLAG_RETRIEVE_INTERACTIVE_WINDOWS` 才能 `getWindows()`。
  bool get needsInteractiveWindowsForSecure =>
      secureJudgement == SecureJudgement.perWindow &&
      !config.retrieveInteractiveWindows;

  /// 该设备是否**完全不能**做像素观察（只能降级为窗口事件 + 节点文本）。
  bool get isTextOnly => pixelChannel == PixelChannel.unsupported;
}

/// 一次取帧请求。
///
/// **刻意只有两个粒度字段**（§8.1.2 末段「区域不可指定」）：
/// 公开 API 只有 `displayId` 与 `accessibilityWindowId` 两种粒度，
/// 源码侧 `captureDisplay(displayId, null, ...)` 的 `CaptureArgs` 传 `null`，
/// `mSourceCrop` 为空则取整个 display 边界。
///
/// **所以本类型没有、也不许有 `region` / `rect` / `sourceCrop` 一类字段**
/// （V4 判据「代码中不存在区域截图参数；截图始终全屏后裁剪」）。
/// 要减小体积只能降目标分辨率与 JPEG 质量（§8.3.5），
/// 区域裁剪只能在截完之后自己做——省不了采集与传输成本。
class CaptureRequest {
  const CaptureRequest.display({required this.displayId}) : windowId = null;

  const CaptureRequest.window({required this.windowId}) : displayId = null;

  /// display 粒度（`takeScreenshot` 的唯一粒度参数）。
  final int? displayId;

  /// window 粒度（`takeScreenshotOfWindow`，API 34+）。
  final int? windowId;

  /// 该请求需要的通道。
  PixelChannel get channel => windowId != null
      ? PixelChannel.windowScreenshot
      : PixelChannel.displayScreenshot;

  /// 该请求能否在 [capability] 下执行。
  bool isServiceableBy(CaptureCapability capability) {
    switch (channel) {
      case PixelChannel.windowScreenshot:
        return capability.pixelChannel == PixelChannel.windowScreenshot;
      case PixelChannel.displayScreenshot:
        return capability.pixelChannel != PixelChannel.unsupported;
      case PixelChannel.unsupported:
        return false;
    }
  }
}

/// 屏幕状态（§8.6.4 闭集两值）。
///
/// **值集以契约 §8.6.4 为准**：`interactive` / `off`（不是 `on` / `off`）。
enum ScreenState {
  interactive('interactive'),
  off('off');

  const ScreenState(this.wire);

  final String wire;

  static ScreenState? tryParse(String? value) {
    for (final ScreenState s in values) {
      if (s.wire == value) return s;
    }
    return null;
  }

  /// 闭集全部 wire 值（`check_state_enum.py` 与 schema CHECK 共用）。
  static const List<String> allWires = <String>['interactive', 'off'];
}

/// 锁屏状态（§8.6.4 闭集两值）。
enum KeyguardState {
  unlocked('unlocked'),
  locked('locked');

  const KeyguardState(this.wire);

  final String wire;

  static KeyguardState? tryParse(String? value) {
    for (final KeyguardState s in values) {
      if (s.wire == value) return s;
    }
    return null;
  }

  static const List<String> allWires = <String>['unlocked', 'locked'];
}

/// secure 状态（§8.6.4 闭集三值）。
///
/// **`unknown` 是合法终态，不是待补字段。** 它表达「系统没告诉我，我也不猜」。
/// 任何把 `unknown` 当 `clear` 处理的代码路径都违反 §8.6.4。
enum SecureState {
  clear('clear'),
  secure('secure'),
  unknown('unknown');

  const SecureState(this.wire);

  final String wire;

  static SecureState? tryParse(String? value) {
    for (final SecureState s in values) {
      if (s.wire == value) return s;
    }
    return null;
  }

  static const List<String> allWires = <String>['clear', 'secure', 'unknown'];

  /// 是否**可以**据此帧做内容判断。
  ///
  /// 只有 `clear` 可以。`secure` 与 `unknown` 都不行——
  /// 后者尤其重要：把 `unknown` 当 `clear` 会让「系统没告诉我」
  /// 变成「我看见了一切」。
  bool get allowsContentJudgement => this == clear;
}

/// 一帧的证据状态三元组（§8.6.4）。
///
/// 这三个状态**必须分别记录**，不得压成一个「能不能用」的布尔：
/// 息屏（`off`）、锁屏（`locked`）、安全窗口（`secure`）是三种不同的
/// 「为什么没有内容」，混在一起会让「他为什么没数据」无法回答。
class FrameEvidence {
  const FrameEvidence({
    required this.screen,
    required this.keyguard,
    required this.secure,
    required this.pixelUsable,
  });

  /// 由一次取帧结果解析。
  ///
  /// [secureVerdict] 为 null 表示系统没给信号（API 30–33 的常态）。
  factory FrameEvidence.fromCapture({
    required bool screenInteractive,
    required bool keyguardLocked,
    SecureState? secureVerdict,
    required bool pixelUsable,
  }) => FrameEvidence(
    screen: screenInteractive ? ScreenState.interactive : ScreenState.off,
    keyguard: keyguardLocked ? KeyguardState.locked : KeyguardState.unlocked,
    secure: secureVerdict ?? SecureState.unknown,
    pixelUsable: pixelUsable,
  );

  final ScreenState screen;
  final KeyguardState keyguard;
  final SecureState secure;

  /// 这一帧有没有可用像素。
  ///
  /// **全黑帧只记「无可用像素」，不产出任何内容判断**（§8.6.3、V26）。
  /// 黑图有无数成因，把它解释成「用户在看不该看的东西」是错的。
  final bool pixelUsable;

  /// 是否允许对这帧做内容判断。
  ///
  /// 三条与：有像素、没锁屏、secure 明确为 clear。
  bool get allowsContentJudgement =>
      pixelUsable &&
      screen == ScreenState.interactive &&
      keyguard == KeyguardState.unlocked &&
      secure.allowsContentJudgement;

  /// 「无可用像素」的稳定原因码（进 `obs_events` / 日志，**不含内容**）。
  String? get unusableReason {
    if (allowsContentJudgement) return null;
    if (screen == ScreenState.off) return 'screen-off';
    if (keyguard == KeyguardState.locked) return 'keyguard';
    if (secure == SecureState.secure) return 'secure-window';
    if (!pixelUsable) return 'no-usable-pixels';
    // secure == unknown：系统没给信号。
    return 'secure-unknown';
  }
}

/// 一次取帧的结局。
enum CaptureOutcome {
  /// 拿到了帧。
  captured,

  /// 被节流（`ERROR_TAKE_SCREENSHOT_INTERVAL_TIME_SHORT`）。
  throttled,

  /// 其他错误（带错误码）。
  failed,

  /// 系统物理能力不存在（API 24–29）。
  unsupported,

  /// 主动跳过（灭屏/锁屏/排除/背压）——**不是失败**。
  skipped,
}

/// 采不到时的处置结果。
class CaptureDecision {
  const CaptureDecision({
    required this.outcome,
    required this.recordKind,
    this.errorCode,
    this.nextPeriod,
    this.detail,
  });

  final CaptureOutcome outcome;

  /// 要写进 `obs_events` 的 kind（`throttled` / `failed` / `screen` …），null 表示不写。
  final String? recordKind;

  /// 系统错误码（稳定整数，不是文本）。
  final int? errorCode;

  /// 退避后的下一次周期（null 表示沿用当前周期）。
  final Duration? nextPeriod;

  /// 稳定描述（**不含画面内容**）。
  final String? detail;

  bool get shouldCapture => outcome == CaptureOutcome.captured;
}

/// 取帧退避器（§8.1.3 第 1 条、§8.2.4 表）。
///
/// ## 三条纪律的代码形态
///
/// 1. **333 ms 不是公开契约**：它是 `@hide` 常量，随时可能变。所以本类
///    **不含 333 这个数字**，也不据此推断「最多 3 帧/秒」；它只按
///    「调用失败就按错误码退避」处理（V3 的代码级判据）。
/// 2. 被节流 → **1.5 倍周期退避**，成功后退回标称周期。
/// 3. 其他错误 → 记 `failed` + 错误码，**不重试同一时刻**，等下一周期。
///
/// 内存压力（`onTrimMemory >= RUNNING_LOW`）暂停周期采样但**保留事件触发采样**：
/// 事件触发是「画面真的变了」的证据，停掉会让时间轴失去解释力。
class CaptureThrottle {
  CaptureThrottle({required this.nominalPeriod})
    : _currentPeriod = nominalPeriod,
      _backoffFactor = 1.0;

  /// 标称周期（默认 5 秒，可配 1–60 秒；§8.2.5）。
  final Duration nominalPeriod;

  Duration _currentPeriod;
  double _backoffFactor;

  /// 是否因内存压力暂停周期采样。
  bool _periodicPaused = false;

  /// 当前生效周期。
  Duration get currentPeriod => _currentPeriod;

  /// 当前退避倍率（1.0 = 未退避）。
  double get backoffFactor => _backoffFactor;

  bool get isPeriodicPaused => _periodicPaused;

  /// 被节流后的退避倍率上限。
  ///
  /// 上限存在的理由：无上限时一次持续节流会把周期拉到分钟级，
  /// 而「周期拉得太长」与「采样器停了」在用户眼里是同一件事。
  static const double maxBackoffFactor = 8.0;

  /// 节流退避倍率（1.5 倍）。
  static const double throttleStep = 1.5;

  /// 处理一次被节流。
  void onThrottled() {
    final double next = _backoffFactor * throttleStep;
    _backoffFactor = next > maxBackoffFactor ? maxBackoffFactor : next;
    _currentPeriod = _scaled(nominalPeriod, _backoffFactor);
  }

  /// 处理一次成功：**退回标称周期**（不是退回上一档）。
  ///
  /// 退回上一档的理由看似「更平滑」，实际会让一次偶发节流留下永久的小幅退避，
  /// 而用户看不到任何症状——只是采样比配置值慢。
  void onSuccess() {
    _backoffFactor = 1.0;
    _currentPeriod = nominalPeriod;
  }

  /// 处理其他错误：周期不变（不重试同一时刻，等下一周期）。
  void onFailed() {
    // 刻意的空操作：`failed` 不该改变周期。
  }

  /// 内存压力变化（§8.2.4）。
  void onMemoryPressure({required bool underPressure}) {
    _periodicPaused = underPressure;
  }

  /// 这一刻是否应该做周期采样。
  bool get shouldRunPeriodic => !_periodicPaused;

  /// 这一刻是否应该做事件触发采样。
  ///
  /// **恒为 true**：内存压力只暂停周期采样（§8.2.4 表）。
  bool get shouldRunEventTriggered => true;

  static Duration _scaled(Duration base, double factor) =>
      Duration(microseconds: (base.inMicroseconds * factor).round());
}

/// 系统错误码（`AccessibilityService` 的公开常量）。
///
/// ## 这组值必须与 AOSP 逐字一致（2026-11-03 实测修正）
///
/// 首版按「顺序编号」猜了一组值（`intervalTimeShort=1`、`invalidDisplay=3`、
/// `invalidWindow=4`、`timeout=5`），**四个里错了三个**，而 `timeout` 这个
/// 常量在 AOSP 里**根本不存在**。
///
/// 真源是 `android.accessibilityservice.AccessibilityService` 的字段
/// （`javap -constants` 从 `android.jar` 直接读出）：
///
/// | 常量 | 值 |
/// |---|---|
/// | `ERROR_TAKE_SCREENSHOT_INTERNAL_ERROR` | **1** |
/// | `ERROR_TAKE_SCREENSHOT_NO_ACCESSIBILITY_ACCESS` | **2** |
/// | `ERROR_TAKE_SCREENSHOT_INTERVAL_TIME_SHORT` | **3** |
/// | `ERROR_TAKE_SCREENSHOT_INVALID_DISPLAY` | **4** |
/// | `ERROR_TAKE_SCREENSHOT_INVALID_WINDOW` | **5** |
/// | `ERROR_TAKE_SCREENSHOT_SECURE_WINDOW` | **6** |
///
/// 这类错**不会报错**：`outcomeFor(1)` 会把「内部错误」当成「被节流」，
/// 于是退避逻辑对着一个不该退避的错误退避，而日志说「throttled」。
/// 所以本组值由 `scripts/check_observe_consts.py` 与 `android.jar`
/// 逐条比对（门禁，不是人工核对）。
///
/// **节流间隔 333 ms 仍然不能写死**：那是 `@hide @TestApi` 常量，
/// 与下面这些公开常量不是一个性质（见 [CaptureThrottle]）。
abstract final class ScreenshotErrorCodes {
  /// 取帧成功（**不是系统常量**，是本工程的成功标记）。
  static const int success = 0;

  /// 内部错误（`ERROR_TAKE_SCREENSHOT_INTERNAL_ERROR`）。
  static const int internalError = 1;

  /// 无权限（`ERROR_TAKE_SCREENSHOT_NO_ACCESSIBILITY_ACCESS`）。
  static const int noAccessibilityAccess = 2;

  /// 调用间隔过短（`ERROR_TAKE_SCREENSHOT_INTERVAL_TIME_SHORT`）。
  static const int intervalTimeShort = 3;

  /// 无效 display（`ERROR_TAKE_SCREENSHOT_INVALID_DISPLAY`）。
  static const int invalidDisplay = 4;

  /// 无效窗口（`ERROR_TAKE_SCREENSHOT_INVALID_WINDOW`）。
  static const int invalidWindow = 5;

  /// **secure 窗口**（`ERROR_TAKE_SCREENSHOT_SECURE_WINDOW`，API 34+，
  /// **只可能来自 `takeScreenshotOfWindow`**）。
  static const int secureWindow = 6;

  /// 六个系统常量（供门禁脚本与单测穷举，**不含本工程的 [success]**）。
  static const Map<String, int> systemConstants = <String, int>{
    'ERROR_TAKE_SCREENSHOT_INTERNAL_ERROR': internalError,
    'ERROR_TAKE_SCREENSHOT_NO_ACCESSIBILITY_ACCESS': noAccessibilityAccess,
    'ERROR_TAKE_SCREENSHOT_INTERVAL_TIME_SHORT': intervalTimeShort,
    'ERROR_TAKE_SCREENSHOT_INVALID_DISPLAY': invalidDisplay,
    'ERROR_TAKE_SCREENSHOT_INVALID_WINDOW': invalidWindow,
    'ERROR_TAKE_SCREENSHOT_SECURE_WINDOW': secureWindow,
  };

  /// 把错误码翻译成退避动作（§8.2.4 表）。
  static CaptureOutcome outcomeFor(int code) {
    switch (code) {
      case success:
        return CaptureOutcome.captured;
      case intervalTimeShort:
        return CaptureOutcome.throttled;
      case secureWindow:
        // secure 不是「失败」：这一帧确实取到了，只是内容被系统抹掉。
        // 记 `secure` 状态而不是 `failed`，否则「用户在安全窗口里」会
        // 被当成「采集器坏了」。
        return CaptureOutcome.captured;
      default:
        return CaptureOutcome.failed;
    }
  }
}

/// 采集通道的「不许做什么」清单（V4、V26、§8.6.4）。
///
/// 这个类的存在方式与 `ObservationWriteBoundary` 同构：**它不提供任何
/// 可以让违反发生的方法**，只把禁令落成可枚举的常量，供单测与审阅对照。
abstract final class CaptureProhibitions {
  /// 明令禁止的截图参数（V4）。
  ///
  /// 公开 API 只有 `displayId` 与 `accessibilityWindowId` 两种粒度，
  /// 没有「只截一块区域」的参数。
  static const List<String> forbiddenRegionParams = <String>[
    'region',
    'rect',
    'sourceCrop',
    'cropRect',
    'bounds',
  ];

  /// 明令禁止的解释（§8.6.3）。
  ///
  /// 黑帧只能记「这一帧没有可用像素」，
  /// **不得**解释成「用户在看不该看的东西」。
  static const List<String> forbiddenBlackFrameInterpretations = <String>[
    'viewing-private-content',
    'hiding-from-observer',
    'secure-content-detected',
  ];

  /// 系统错误码到事件的映射（供 `obs_events.kind` 写入）。
  static String eventKindFor(CaptureOutcome outcome) {
    switch (outcome) {
      case CaptureOutcome.captured:
        return 'window';
      case CaptureOutcome.throttled:
        return 'throttled';
      case CaptureOutcome.failed:
        return 'failed';
      case CaptureOutcome.unsupported:
      case CaptureOutcome.skipped:
        return 'screen';
    }
  }
}
