/// 观察桥接的 Dart 侧（契约 `08` §8.1.1、§8.2；V1、V9、V29）。
///
/// **方向纪律与 `present/bridge_impl.dart` 同构**：Kotlin 上报事实，
/// Dart 决定一切。通道名与方法名与 Kotlin 侧 `ObserveBridge.kt` 逐字对齐。
///
/// 三条纪律：
/// 1. **三个事实分列**：`serviceConnected` / `observationEnabled` /
///    `samplerRunning` 各自上报，**不合成 `isObserving`**（§8.1.1 末段）。
/// 2. **不猜能力**：像素通道、节点文本、secure 判定都由 Kotlin 侧的
///    `getStatus` 给出，Dart 侧不根据 SDK 版本自己推一遍（两处推会分叉）。
/// 3. **失败不静默**：通道不可用时 `isAvailable=false`，调用方据此给
///    「该功能要求权限 X」的提示，而不是假装成功。
library;

import 'dart:async';

import 'package:flutter/services.dart';

import 'capture_matrix.dart';
import 'observation_runtime.dart';

/// 观察通道的协议常量（与 `ObserveBridge.kt` 逐字对齐）。
abstract final class ObserveBridgeProtocol {
  static const String channel = 'dshpartner/observe';

  // Dart → Kotlin
  static const String requestCapture = 'requestCapture';
  static const String requestReadNodes = 'requestReadNodes';
  static const String setObservationEnabled = 'setObservationEnabled';
  static const String setSamplerRunning = 'setSamplerRunning';
  static const String getStatus = 'getStatus';

  /// 主动读一次亮灭/锁屏事实（V9 的恢复触发器，见运行时 `_screenRecoveryTimer`）。
  static const String getScreenFacts = 'getScreenFacts';

  static const String openAccessibilitySettings = 'openAccessibilitySettings';

  // Kotlin → Dart
  static const String onServiceState = 'onServiceState';

  /// 亮灭/锁屏状态变化（§8.2.4、§8.6.4；V9）。
  static const String onScreenState = 'onScreenState';

  static const String onForegroundChanged = 'onForegroundChanged';
  static const String onContentChanged = 'onContentChanged';
  static const String onCaptureSucceeded = 'onCaptureSucceeded';
  static const String onCaptureFailed = 'onCaptureFailed';

  /// 采集被**主动跳过**（灭屏/锁屏），与失败分流（V9）。
  static const String onCaptureSkipped = 'onCaptureSkipped';

  static const String onCaptureUnsupported = 'onCaptureUnsupported';
  static const String onNodesRead = 'onNodesRead';
  static const String onNodesUnavailable = 'onNodesUnavailable';
}


/// Kotlin 上报的能力快照。
class ObserveCapability {
  const ObserveCapability({
    required this.pixelChannel,
    required this.canReadNodeText,
    required this.canReadForegroundPackage,
    required this.secureJudgement,
    required this.sdkInt,
  });

  /// 像素通道 wire 值（`displayScreenshot` / `windowScreenshot` / `unsupported`）。
  final String pixelChannel;

  final bool canReadNodeText;

  /// **恒为 true**（§8.8.1：事件里的 packageName 不经过 PackageManager）。
  final bool canReadForegroundPackage;

  /// `perWindow` / `unknownOnly`。
  final String secureJudgement;

  final int sdkInt;

  bool get hasPixels => pixelChannel != 'unsupported';

  static ObserveCapability? tryParse(Object? json) {
    if (json is! Map) return null;
    final Object? pixel = json['pixelChannel'];
    if (pixel is! String) return null;
    return ObserveCapability(
      pixelChannel: pixel,
      canReadNodeText: json['canReadNodeText'] == true,
      canReadForegroundPackage: json['canReadForegroundPackage'] == true,
      secureJudgement:
          (json['secureJudgement'] as String?) ?? 'unknownOnly',
      sdkInt: (json['sdkInt'] as num?)?.toInt() ?? 0,
    );
  }

  static const ObserveCapability unknown = ObserveCapability(
    pixelChannel: 'unsupported',
    canReadNodeText: false,
    canReadForegroundPackage: false,
    secureJudgement: 'unknownOnly',
    sdkInt: 0,
  );
}

/// Kotlin 上报的状态（**三个事实分列**）。
class ObserveStatus {
  const ObserveStatus({
    required this.serviceConnected,
    required this.observationEnabled,
    required this.samplerRunning,
    required this.capability,
  });

  final bool serviceConnected;
  final bool observationEnabled;
  final bool samplerRunning;
  final ObserveCapability capability;

  static const ObserveStatus disconnected = ObserveStatus(
    serviceConnected: false,
    observationEnabled: false,
    samplerRunning: false,
    capability: ObserveCapability.unknown,
  );

  static ObserveStatus? tryParse(Object? json) {
    if (json is! Map) return null;
    return ObserveStatus(
      serviceConnected: json['serviceConnected'] == true,
      observationEnabled: json['observationEnabled'] == true,
      samplerRunning: json['samplerRunning'] == true,
      capability:
          ObserveCapability.tryParse(json['capability']) ??
          ObserveCapability.unknown,
    );
  }
}

/// 一次取帧成功（Kotlin → Dart）。
class CaptureSucceeded {
  const CaptureSucceeded({
    required this.requestId,
    required this.bytes,
    required this.timestampMillis,
    required this.width,
    required this.height,
    required this.pixelUsable,
    this.secureState,
  });

  final String requestId;
  final Uint8List bytes;

  /// **系统时间戳**（`ScreenshotResult.getTimestamp()` 换算的墙钟毫秒）。
  final int timestampMillis;

  final int width;
  final int height;

  /// 这一帧有没有可用像素（**全黑帧只记这个事实，不解释内容**，§8.6.3）。
  final bool pixelUsable;

  /// secure 状态 wire 值（`clear` / `secure` / `unknown`，§8.6.4 闭集）。
  ///
  /// **它是「这帧能不能做内容判断」的输入**：null / `unknown` 时
  /// 按契约不得据此判内容，于是该帧不进拼图。
  final String? secureState;

  /// 解析成闭集枚举（闭集外值 → null，**不猜**）。
  SecureState? get secure => SecureState.tryParse(secureState);

  static CaptureSucceeded? tryParse(Object? json) {
    if (json is! Map) return null;
    final Object? id = json['requestId'];
    final Object? bytes = json['bytes'];
    if (id is! String || bytes is! Uint8List) return null;
    return CaptureSucceeded(
      requestId: id,
      bytes: bytes,
      timestampMillis: (json['timestampMillis'] as num?)?.toInt() ?? 0,
      width: (json['width'] as num?)?.toInt() ?? 0,
      height: (json['height'] as num?)?.toInt() ?? 0,
      pixelUsable: json['pixelUsable'] == true,
      secureState: json['secureState'] as String?,
    );
  }
}

/// 一次取帧失败。
class CaptureFailed {
  const CaptureFailed({
    required this.requestId,
    required this.errorCode,
    this.detail,
  });

  final String requestId;

  /// 系统错误码（**稳定整数**，不是文本）。
  final int errorCode;

  /// 稳定描述（不含画面内容）。
  final String? detail;

  static CaptureFailed? tryParse(Object? json) {
    if (json is! Map) return null;
    final Object? id = json['requestId'];
    if (id is! String) return null;
    return CaptureFailed(
      requestId: id,
      errorCode: (json['errorCode'] as num?)?.toInt() ?? -1,
      detail: json['detail'] as String?,
    );
  }
}

/// 一次节点读取结果（**被丢弃节点只贡献掩码与计数**）。
class NodesRead {
  const NodesRead({
    required this.requestId,
    required this.redactionFlags,
    required this.redactedNodeCount,
    required this.kept,
  });

  final String requestId;
  final int redactionFlags;
  final int redactedNodeCount;

  /// 保留的节点（`digest` + `nodeRef` + `className` + `editable`）。
  final List<Map<String, Object?>> kept;

  static NodesRead? tryParse(Object? json) {
    if (json is! Map) return null;
    final Object? id = json['requestId'];
    if (id is! String) return null;
    final Object? rawKept = json['kept'];
    return NodesRead(
      requestId: id,
      redactionFlags: (json['redactionFlags'] as num?)?.toInt() ?? 0,
      redactedNodeCount: (json['redactedNodeCount'] as num?)?.toInt() ?? 0,
      kept: <Map<String, Object?>>[
        if (rawKept is List)
          for (final Object? e in rawKept)
            if (e is Map)
              <String, Object?>{
                for (final MapEntry<Object?, Object?> entry in e.entries)
                  entry.key.toString(): entry.value,
              },
      ],
    );
  }
}

/// 观察桥接的 Dart 侧实现。
///
/// 它同时实现 [ObservationBridgePort]：运行时通过这个接口请求采集，
/// 不必知道底下是 MethodChannel。
class ObserveBridgeImpl implements ObservationBridgePort {
  ObserveBridgeImpl({required this.personaKey, MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(ObserveBridgeProtocol.channel) {
    _channel.setMethodCallHandler(_handle);
  }

  /// 本桥接归属的人格键（W2-1：键显式化）。通道本身仍只有一条
  /// ——Android 侧只服务本进程，人格差别在上层运行时与落库键上。
  final String personaKey;

  final MethodChannel _channel;

  final StreamController<bool> _serviceStateController =
      StreamController<bool>.broadcast();
  final StreamController<({String packageName, String? activity})>
      _foregroundController =
      StreamController<({String packageName, String? activity})>.broadcast();
  final StreamController<CaptureSucceeded> _captureController =
      StreamController<CaptureSucceeded>.broadcast();
  final StreamController<CaptureFailed> _captureFailedController =
      StreamController<CaptureFailed>.broadcast();
  final StreamController<NodesRead> _nodesController =
      StreamController<NodesRead>.broadcast();
  final StreamController<ScreenFacts> _screenFactsController =
      StreamController<ScreenFacts>.broadcast();
  final StreamController<String> _captureSkippedController =
      StreamController<String>.broadcast();

  /// 通道是否可用（原生侧注册失败时为 false）。
  bool isAvailable = true;

  /// 服务连接状态流。
  Stream<bool> get serviceStates => _serviceStateController.stream;

  /// 前台变化流（`packageName` + `activity`）。
  Stream<({String packageName, String? activity})> get foregroundChanges =>
      _foregroundController.stream;

  /// 取帧成功流。
  Stream<CaptureSucceeded> get captures => _captureController.stream;

  /// 取帧失败流。
  Stream<CaptureFailed> get captureFailures =>
      _captureFailedController.stream;

  /// 节点读取流。
  Stream<NodesRead> get nodesReads => _nodesController.stream;

  /// 亮灭/锁屏事实流（**「灭屏零截图」的唯一信号来源**，V9）。
  ///
  /// 补这条流之前，Dart 侧的采样器把 `_screenOn` 默认置 true 而后端从不更新，
  /// 于是「灭屏停采」这条判据在设备上从未被执行过——谓词恒真即恒不触发。
  Stream<ScreenFacts> get screenFacts => _screenFactsController.stream;

  /// 采集被主动跳过的原因流（`screen-off` / `keyguard`）。
  Stream<String> get captureSkips => _captureSkippedController.stream;

  Future<ObserveStatus> status() async {
    try {
      final Object? raw = await _channel.invokeMethod<Object?>(
        ObserveBridgeProtocol.getStatus,
      );
      return ObserveStatus.tryParse(raw) ?? ObserveStatus.disconnected;
    } on MissingPluginException {
      isAvailable = false;
      return ObserveStatus.disconnected;
    } on PlatformException {
      return ObserveStatus.disconnected;
    }
  }

  /// 请求取一帧（**调用方必须先过采集前闸门**，§8.5.5）。
  @override
  Future<bool> requestCapture(String requestId) async {
    try {
      final Object? raw = await _channel.invokeMethod<Object?>(
        ObserveBridgeProtocol.requestCapture,
        <String, Object?>{'requestId': requestId},
      );
      return raw is Map && raw['ok'] == true;
    } on MissingPluginException {
      isAvailable = false;
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// 请求读节点。
  @override
  Future<bool> requestReadNodes(String requestId) async {
    try {
      final Object? raw = await _channel.invokeMethod<Object?>(
        ObserveBridgeProtocol.requestReadNodes,
        <String, Object?>{'requestId': requestId},
      );
      return raw is Map && raw['ok'] == true;
    } on MissingPluginException {
      isAvailable = false;
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// 主动读一次亮灭/锁屏事实（V9 的**恢复触发器**）。
  ///
  /// 服务没连上时返回 null（= **不知道**），调用方不得据此猜「屏幕亮着」。
  @override
  Future<ScreenFacts?> getScreenFacts() async {
    try {
      final Object? raw = await _channel.invokeMethod<Object?>(
        ObserveBridgeProtocol.getScreenFacts,
      );
      if (raw is! Map || raw['ok'] != true) return null;
      return ScreenFacts.tryParse(raw);
    } on MissingPluginException {
      isAvailable = false;
      return null;
    } on PlatformException {
      return null;
    }
  }

  /// 下发观察总开关。
  @override
  Future<void> setObservationEnabled(bool enabled) async {
    try {
      await _channel.invokeMethod<void>(
        ObserveBridgeProtocol.setObservationEnabled,
        <String, Object?>{'enabled': enabled},
      );
    } on MissingPluginException {
      isAvailable = false;
    } on PlatformException {
      // 忽略：开关下发失败由 `status()` 的下一次读取暴露。
    }
  }

  /// 回报采样器状态。
  @override
  Future<void> setSamplerRunning(bool running) async {
    try {
      await _channel.invokeMethod<void>(
        ObserveBridgeProtocol.setSamplerRunning,
        <String, Object?>{'running': running},
      );
    } on MissingPluginException {
      isAvailable = false;
    } on PlatformException {
      // 同上。
    }
  }

  /// 打开系统无障碍设置页（**权限是前提不是降级路径**，`00` §0.4）。
  @override
  Future<bool> openAccessibilitySettings() async {    try {
      final Object? raw = await _channel.invokeMethod<Object?>(
        ObserveBridgeProtocol.openAccessibilitySettings,
      );
      return raw is Map && raw['ok'] == true;
    } on MissingPluginException {
      isAvailable = false;
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<Object?> _handle(MethodCall call) async {
    switch (call.method) {
      case ObserveBridgeProtocol.onServiceState:
        final Object? args = call.arguments;
        if (args is Map) {
          _serviceStateController.add(args['connected'] == true);
        }
        return null;
      case ObserveBridgeProtocol.onForegroundChanged:
        final Object? args = call.arguments;
        if (args is Map) {
          final Object? pkg = args['packageName'];
          if (pkg is String) {
            _foregroundController.add(
              (packageName: pkg, activity: args['activity'] as String?),
            );
          }
        }
        return null;
      case ObserveBridgeProtocol.onCaptureSucceeded:
        final CaptureSucceeded? parsed =
            CaptureSucceeded.tryParse(call.arguments);
        if (parsed != null) _captureController.add(parsed);
        return null;
      case ObserveBridgeProtocol.onCaptureFailed:
        final CaptureFailed? parsed = CaptureFailed.tryParse(call.arguments);
        if (parsed != null) _captureFailedController.add(parsed);
        return null;
      case ObserveBridgeProtocol.onScreenState:
        final ScreenFacts? facts = ScreenFacts.tryParse(call.arguments);
        if (facts != null) _screenFactsController.add(facts);
        return null;
      case ObserveBridgeProtocol.onCaptureSkipped:
        // **跳过不是失败**：不进失败流（否则退避逻辑会把「用户锁屏」
        // 当成「系统在节流」，锁屏越久周期拉得越长，解锁后很久才恢复）。
        final Object? skipArgs = call.arguments;
        if (skipArgs is Map) {
          final Object? reason = skipArgs['reason'];
          if (reason is String) {
            _captureSkippedController.add(reason);
          }
        }
        return null;
      case ObserveBridgeProtocol.onNodesRead:
        final NodesRead? parsed = NodesRead.tryParse(call.arguments);
        if (parsed != null) _nodesController.add(parsed);
        return null;
      case ObserveBridgeProtocol.onCaptureUnsupported:
        final Object? args = call.arguments;
        if (args is Map) {
          final Object? id = args['requestId'];
          if (id is String) {
            // **API 24–29 上像素通道物理不存在**：如实记 unsupported，
            // 不伪装成「正在观察」（V2）。
            _captureFailedController.add(
              CaptureFailed(
                requestId: id,
                errorCode: -3,
                detail: (args['reason'] as String?) ?? 'unsupported',
              ),
            );
          }
        }
        return null;
      case ObserveBridgeProtocol.onNodesUnavailable:
        return null;
      default:
        return null;
    }
  }

  Future<void> dispose() async {
    _channel.setMethodCallHandler(null);
    await _serviceStateController.close();
    await _foregroundController.close();
    await _captureController.close();
    await _captureFailedController.close();
    await _nodesController.close();
    await _screenFactsController.close();
    await _captureSkippedController.close();
  }
}
