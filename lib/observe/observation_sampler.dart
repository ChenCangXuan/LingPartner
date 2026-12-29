/// 观察采样器（契约 `08` §8.2.2；V6、V8、V9）。
///
/// **职责闭集六项，全部确定性逻辑，不含任何语义判断**（C7）：
///
/// | # | 职责 | 行为 |
/// |---|---|---|
/// | S1 | 事件触发 | 收到前台变化立即补采一帧，不等周期 |
/// | S2 | 周期采样 | 按标称周期取帧 |
/// | S3 | 亮灭 | 灭屏立即停采，亮屏立即恢复；亮灭本身记事件 |
/// | S4 | 旋转 | 方向变化后重算格尺寸，旧网格不跨方向混用 |
/// | S5 | 感知哈希差分 | 每帧算哈希与上一帧比对 |
/// | S6 | 背压 | 上一帧未处理完不发新请求；队列满丢最旧并计数 |
///
/// **六项之外不许加职责**：不判「这一帧重不重要」，不打标签，不筛 App，
/// 不发模型请求。本类用 `sealed` 的事件类型 + 单入口 `onEvent` 把边界钉死。
library;

import 'perceptual_hash.dart';

/// 采样器能接收的事件闭集（对应 S1/S3/S4 + 周期）。
sealed class SamplerEvent {
  const SamplerEvent();
}

/// S1：前台变化（`TYPE_WINDOW_STATE_CHANGED`）。
class ForegroundChanged extends SamplerEvent {
  const ForegroundChanged({required this.packageName, required this.activityName});

  final String packageName;
  final String activityName;
}

/// S3：亮灭。
class ScreenStateChanged extends SamplerEvent {
  const ScreenStateChanged({required this.isOn});

  final bool isOn;
}

/// S4：旋转。
class ConfigurationChanged extends SamplerEvent {
  const ConfigurationChanged({required this.orientation});

  /// `portrait` / `landscape`。
  final String orientation;
}

/// S2：周期到点。
class Tick extends SamplerEvent {
  const Tick();
}

/// 采样器对每个事件给出的动作。
class SamplerDecision {
  const SamplerDecision({
    required this.shouldCapture,
    this.reason,
    this.recordKind,
    this.recordValue,
  });

  /// 是否应该取一帧。
  final bool shouldCapture;

  /// 为什么采 / 为什么不采（**只进日志，不含画面内容**）。
  final String? reason;

  /// 需要额外写一条 `obs_events` 的类型（亮灭/旋转/丢帧）。
  final String? recordKind;

  /// 该事件的值（`off` / `keyguard` / `portrait` / `dropped`）。
  final String? recordValue;

  static const SamplerDecision no = SamplerDecision(shouldCapture: false);
  static const SamplerDecision yes = SamplerDecision(shouldCapture: true);
}

/// 采样器。
class ObservationSampler {
  ObservationSampler({
    required this.period,
    required this.isObservationEnabled,
    required this.hashingEnabled,
    PictureComparator? comparator,
  }) : _tracker = FrameDifferenceTracker(
         comparator: comparator ?? const PictureComparator(threshold: 0),
       );

  /// 标称周期（默认 5 秒，可配 1–60 秒；§8.2.5）。
  final Duration period;

  /// 观察总开关（§8.1.1：默认关）。
  final bool isObservationEnabled;

  /// 是否启用感知哈希差分（关闭时每帧都判异）。
  final bool hashingEnabled;

  final FrameDifferenceTracker _tracker;

  /// 当前屏幕是否亮。
  bool _screenOn = true;

  /// 是否因背压暂停（上一帧未处理完）。
  bool _busy = false;

  /// 队列积压上限。
  int queueLimit = 8;

  /// 当前积压数。
  int queued = 0;

  /// 丢弃计数（S6）。
  int droppedCount = 0;

  /// 采样计数（供 V5 对账）。
  int capturedCount = 0;

  /// 当前方向（S4）。
  String _orientation = 'portrait';

  String get orientation => _orientation;

  bool get screenOn => _screenOn;

  /// 差分器（供外部读判同/判异计数）。
  FrameDifferenceTracker get tracker => _tracker;

  /// **唯一入口**。六项职责都在这里分发，没有第二个入口。
  SamplerDecision onEvent(SamplerEvent event) {
    // ---- 总开关：关着时除「亮灭状态记录」外一律不采 ----
    // 关掉观察后不得有新观察行（V1），但屏幕状态本身要记，
    // 否则「为什么没数据」无从解释。
    if (!isObservationEnabled) {
      if (event is ScreenStateChanged) {
        _screenOn = event.isOn;
        return SamplerDecision(
          shouldCapture: false,
          reason: 'observation-disabled',
          recordKind: 'screen',
          recordValue: event.isOn ? 'on' : 'off',
        );
      }
      return const SamplerDecision(
        shouldCapture: false,
        reason: 'observation-disabled',
      );
    }

    // ---- S3：亮灭 ----
    if (event is ScreenStateChanged) {
      _screenOn = event.isOn;
      return SamplerDecision(
        // **灭屏立即停采，亮屏立即恢复**。灭屏时不采。
        shouldCapture: event.isOn,
        reason: event.isOn ? 'screen-on' : 'screen-off',
        recordKind: 'screen',
        recordValue: event.isOn ? 'on' : 'off',
      );
    }

    // 灭屏期间任何采样请求都不采（V9：灭屏与锁屏期间零截图调用）。
    if (!_screenOn) {
      return const SamplerDecision(
        shouldCapture: false,
        reason: 'screen-off',
      );
    }

    // ---- S4：旋转（采样继续，网格重建）----
    if (event is ConfigurationChanged) {
      final bool changed = event.orientation != _orientation;
      _orientation = event.orientation;
      return SamplerDecision(
        shouldCapture: changed,
        reason: changed ? 'rotation' : 'rotation-same',
        recordKind: changed ? 'rotation' : null,
        recordValue: changed ? event.orientation : null,
      );
    }

    // ---- S1：前台变化 → 立即补采，不等周期 ----
    if (event is ForegroundChanged) {
      return _gateForCapture(reason: 'foreground-changed');
    }

    // ---- S2：周期到点 ----
    if (event is Tick) {
      return _gateForCapture(reason: 'periodic');
    }

    // `sealed` 保证不可达；写出来是为了编译期闭合。
    return const SamplerDecision(
      shouldCapture: false,
      reason: 'unknown-event',
    );
  }

  /// 背压闸门（S6）。
  SamplerDecision _gateForCapture({required String reason}) {
    if (_busy) {
      // **上一帧仍在处理 → 不发起新的取帧**（不排队叠加）。
      return const SamplerDecision(
        shouldCapture: false,
        reason: 'backpressure-busy',
      );
    }
    if (queued >= queueLimit) {
      // 队列满 → 丢最旧帧并计数。
      droppedCount++;
      queued = queueLimit - 1;
      return const SamplerDecision(
        shouldCapture: false,
        reason: 'queue-full-drop-oldest',
        recordKind: 'dropped',
        recordValue: 'dropped',
      );
    }
    return SamplerDecision(shouldCapture: true, reason: reason);
  }

  /// 标记「开始处理一帧」。
  void beginFrame() {
    _busy = true;
    queued++;
    capturedCount++;
  }

  /// 标记「这一帧处理完了」，并把哈希交给差分器。
  ///
  /// 返回差分判定（用于决定是否入 `obs_frames`）。[hashingEnabled] 为 false
  /// 时一律判异。
  DifferenceVerdict endFrame(PerceptualHash hash) {
    _busy = false;
    if (queued > 0) queued--;
    if (!hashingEnabled) {
      return const DifferenceVerdict(
        isSamePicture: false,
        distance: 64,
        threshold: 0,
      );
    }
    return _tracker.submit(hash);
  }

  /// 重置（用于测试与「关闭观察后重开」）。
  void reset() {
    _busy = false;
    queued = 0;
    droppedCount = 0;
    capturedCount = 0;
    _screenOn = true;
    _orientation = 'portrait';
  }
}
