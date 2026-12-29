/// 手机高级操控与安全护栏通道（`dshpartner/phone_control`，V1.6-W6 / v2.0）。
library;

import 'dart:convert' show base64Decode;
import 'dart:io';

import 'package:flutter/services.dart';

const String kPhoneControlChannelName = 'dshpartner/phone_control';

/// 三档执行信任模式（v2.0 权限与执行信任控制面唯一口径）。
enum ExecutionTrustMode {
  /// 全权托管：除金融支付硬黑名单外全程零弹窗静默直通。
  fullTrust('full_trust', '全权托管', '除金融支付硬黑名单外全程静默直通'),

  /// 智能自动：只读与常规跳转直通，外发、删除与高危命令弹窗确认。
  smartAuto('smart_auto', '智能自动', '只读与常规操作直通，外发删除弹确认'),

  /// 严格确认：所有敏感操作逐笔经全局根弹窗确认。
  strictConfirm('strict_confirm', '严格确认', '所有敏感操控逐笔经全局弹窗确认');

  const ExecutionTrustMode(this.wire, this.label, this.description);

  final String wire;
  final String label;
  final String description;

  /// 解析线上传输值（同时兼容新版三档与旧版 `always`/`task`/`ask`）。
  static ExecutionTrustMode parse(Object? raw) {
    final String value = raw?.toString().trim().toLowerCase() ?? '';
    return switch (value) {
      'full_trust' || 'always' => ExecutionTrustMode.fullTrust,
      'smart_auto' || 'task' => ExecutionTrustMode.smartAuto,
      'strict_confirm' || 'ask' => ExecutionTrustMode.strictConfirm,
      _ => ExecutionTrustMode.smartAuto,
    };
  }

  /// 映射回旧版原生 `SafetyConfirmPolicy` 枚举值。
  SafetyConfirmPolicy toSafetyPolicy() => switch (this) {
    ExecutionTrustMode.fullTrust => SafetyConfirmPolicy.always,
    ExecutionTrustMode.smartAuto => SafetyConfirmPolicy.task,
    ExecutionTrustMode.strictConfirm => SafetyConfirmPolicy.ask,
  };

  /// 从旧版原生 `SafetyConfirmPolicy` 映射为三档执行信任模式。
  static ExecutionTrustMode fromSafetyPolicy(SafetyConfirmPolicy policy) =>
      switch (policy) {
        SafetyConfirmPolicy.always => ExecutionTrustMode.fullTrust,
        SafetyConfirmPolicy.task => ExecutionTrustMode.smartAuto,
        SafetyConfirmPolicy.ask => ExecutionTrustMode.strictConfirm,
      };
}

/// 原生安全闸门三档确认策略（与 [ExecutionTrustMode] 双向对齐）。
enum SafetyConfirmPolicy {
  ask('ask', '每次询问'),
  task('task', '单次任务'),
  always('always', '自动放行');

  const SafetyConfirmPolicy(this.wire, this.label);

  final String wire;
  final String label;

  static SafetyConfirmPolicy parse(Object? raw) {
    final String value = raw?.toString().trim().toLowerCase() ?? '';
    return switch (value) {
      'task' || 'smart_auto' => SafetyConfirmPolicy.task,
      'always' || 'full_trust' => SafetyConfirmPolicy.always,
      _ => SafetyConfirmPolicy.ask,
    };
  }
}

/// 后台虚拟屏幕 `ImageReader` 抓取的单帧 PNG 结果。
class VirtualDisplayFrame {
  const VirtualDisplayFrame({
    required this.bytes,
    this.displayId,
    this.width,
    this.height,
    this.imagePath,
  });

  final Uint8List bytes;
  final int? displayId;
  final int? width;
  final int? height;
  final String? imagePath;
}

/// 手机高级操控与安全护栏实时状态快照。
class PhoneControlStatus {
  const PhoneControlStatus({
    required this.channelAvailable,
    required this.shizukuInstalled,
    required this.shizukuAlive,
    required this.shizukuGranted,
    required this.isSui,
    required this.writeSecureSettings,
    required this.a11yDriverConnected,
    required this.sdkInt,
    required this.virtualDisplaySupported,
    required this.virtualDisplayActive,
    required this.policy,
    required this.financeGuardLocked,
    required this.socialPerActionConfirm,
    required this.androidShellEnabled,
    this.overlayVisible = false,
    this.overlayForm = 'capsule',
    ExecutionTrustMode? trustMode,
    this.activeDisplayId,
  }) : _explicitTrustMode = trustMode;

  factory PhoneControlStatus.unavailable() => const PhoneControlStatus(
    channelAvailable: false,
    shizukuInstalled: false,
    shizukuAlive: false,
    shizukuGranted: false,
    isSui: false,
    writeSecureSettings: false,
    a11yDriverConnected: false,
    sdkInt: 0,
    virtualDisplaySupported: false,
    virtualDisplayActive: false,
    policy: SafetyConfirmPolicy.ask,
    financeGuardLocked: true,
    socialPerActionConfirm: true,
    androidShellEnabled: false,
  );

  factory PhoneControlStatus.fromMap(Map<Object?, Object?> raw) {
    final SafetyConfirmPolicy parsedPolicy = SafetyConfirmPolicy.parse(
      raw['policy'] ?? raw['trustMode'],
    );
    final ExecutionTrustMode? explicitTrust = raw['trustMode'] != null
        ? ExecutionTrustMode.parse(raw['trustMode'])
        : null;
    final Object? rawDisplayId =
        raw['activeDisplayId'] ?? raw['virtualDisplayId'] ?? raw['displayId'];
    return PhoneControlStatus(
      channelAvailable: raw['ok'] == true,
      shizukuInstalled: raw['shizukuInstalled'] == true,
      shizukuAlive: raw['shizukuAlive'] == true,
      shizukuGranted: raw['shizukuGranted'] == true,
      isSui: raw['isSui'] == true,
      writeSecureSettings: raw['writeSecureSettings'] == true,
      a11yDriverConnected: raw['a11yDriverConnected'] == true,
      sdkInt: (raw['sdkInt'] as num?)?.toInt() ?? 0,
      virtualDisplaySupported: raw['virtualDisplaySupported'] == true,
      virtualDisplayActive: raw['virtualDisplayActive'] == true,
      policy: parsedPolicy,
      financeGuardLocked: raw['financeGuardLocked'] != false,
      socialPerActionConfirm: raw['socialPerActionConfirm'] != false,
      androidShellEnabled: raw['androidShellEnabled'] == true,
      overlayVisible: raw['overlayVisible'] == true,
      overlayForm: raw['overlayForm']?.toString() ?? 'capsule',
      trustMode: explicitTrust,
      activeDisplayId: rawDisplayId is num ? rawDisplayId.toInt() : null,
    );
  }

  final bool channelAvailable;
  final bool shizukuInstalled;
  final bool shizukuAlive;
  final bool shizukuGranted;
  final bool isSui;
  final bool writeSecureSettings;
  final bool a11yDriverConnected;
  final int sdkInt;
  final bool virtualDisplaySupported;
  final bool virtualDisplayActive;
  final SafetyConfirmPolicy policy;
  final bool financeGuardLocked;
  final bool socialPerActionConfirm;
  final bool androidShellEnabled;
  final bool overlayVisible;
  final String overlayForm;
  final ExecutionTrustMode? _explicitTrustMode;
  final int? activeDisplayId;

  ExecutionTrustMode get trustMode =>
      _explicitTrustMode ?? ExecutionTrustMode.fromSafetyPolicy(policy);

  PhoneControlStatus copyWith({
    bool? channelAvailable,
    bool? shizukuInstalled,
    bool? shizukuAlive,
    bool? shizukuGranted,
    bool? isSui,
    bool? writeSecureSettings,
    bool? a11yDriverConnected,
    int? sdkInt,
    bool? virtualDisplaySupported,
    bool? virtualDisplayActive,
    SafetyConfirmPolicy? policy,
    bool? financeGuardLocked,
    bool? socialPerActionConfirm,
    bool? androidShellEnabled,
    bool? overlayVisible,
    String? overlayForm,
    ExecutionTrustMode? trustMode,
    int? activeDisplayId,
  }) {
    return PhoneControlStatus(
      channelAvailable: channelAvailable ?? this.channelAvailable,
      shizukuInstalled: shizukuInstalled ?? this.shizukuInstalled,
      shizukuAlive: shizukuAlive ?? this.shizukuAlive,
      shizukuGranted: shizukuGranted ?? this.shizukuGranted,
      isSui: isSui ?? this.isSui,
      writeSecureSettings: writeSecureSettings ?? this.writeSecureSettings,
      a11yDriverConnected: a11yDriverConnected ?? this.a11yDriverConnected,
      sdkInt: sdkInt ?? this.sdkInt,
      virtualDisplaySupported:
          virtualDisplaySupported ?? this.virtualDisplaySupported,
      virtualDisplayActive: virtualDisplayActive ?? this.virtualDisplayActive,
      policy: policy ?? this.policy,
      financeGuardLocked: financeGuardLocked ?? this.financeGuardLocked,
      socialPerActionConfirm:
          socialPerActionConfirm ?? this.socialPerActionConfirm,
      androidShellEnabled: androidShellEnabled ?? this.androidShellEnabled,
      overlayVisible: overlayVisible ?? this.overlayVisible,
      overlayForm: overlayForm ?? this.overlayForm,
      trustMode: trustMode ?? _explicitTrustMode,
      activeDisplayId: activeDisplayId ?? this.activeDisplayId,
    );
  }
}

/// 手机高级操控与安全护栏通道客户端（支持单测注入假实现）。
class PhoneControlChannel {
  const PhoneControlChannel({MethodChannel? channel, bool? isAndroid})
    : _channel = channel ?? const MethodChannel(kPhoneControlChannelName),
      _androidOverride = isAndroid;

  final MethodChannel _channel;
  final bool? _androidOverride;

  bool get _android => _androidOverride ?? Platform.isAndroid;

  /// 绑定原生上行回调：接收 `ControlOverlay` 急停信号与原生确认请求。
  static void bindNativeCallbacks({
    MethodChannel? channel,
    VoidCallback? onEmergencyStop,
    Future<bool> Function(Map<String, Object?> args)? onConfirmRequest,
  }) {
    final MethodChannel target =
        channel ?? const MethodChannel(kPhoneControlChannelName);
    target.setMethodCallHandler((MethodCall call) async {
      final Map<String, Object?> args = _asMap(call.arguments);
      switch (call.method) {
        case 'onEmergencyStop':
        case 'emergencyStop':
        case 'cancelAll':
          onEmergencyStop?.call();
          return const <String, Object?>{'ok': true, 'cancelled': true};
        case 'requestConfirm':
        case 'confirmAction':
        case 'confirmShell':
          if (onConfirmRequest == null) {
            return const <String, Object?>{'ok': true, 'accepted': false};
          }
          final bool accepted = await onConfirmRequest(args);
          return <String, Object?>{'ok': true, 'accepted': accepted};
        default:
          return null;
      }
    });
  }

  /// 解绑原生上行回调（测试清理用）。
  static void unbindNativeCallbacks({MethodChannel? channel}) {
    final MethodChannel target =
        channel ?? const MethodChannel(kPhoneControlChannelName);
    target.setMethodCallHandler(null);
  }

  Future<PhoneControlStatus> readStatus() => _invokeStatus('status');

  Future<PhoneControlStatus> requestShizukuPermission() =>
      _invokeStatus('requestShizukuPermission');

  Future<PhoneControlStatus> grantSecureSettings() =>
      _invokeStatus('grantSecureSettings');

  Future<PhoneControlStatus> updatePolicy({
    SafetyConfirmPolicy? policy,
    bool? financeGuardLocked,
    bool? socialPerActionConfirm,
    bool? androidShellEnabled,
  }) => _invokeStatus('updatePolicy', <String, Object?>{
    if (policy != null) 'policy': policy.wire,
    if (policy != null)
      'trustMode': ExecutionTrustMode.fromSafetyPolicy(policy).wire,
    'financeGuardLocked': ?financeGuardLocked,
    'socialPerActionConfirm': ?socialPerActionConfirm,
    'androidShellEnabled': ?androidShellEnabled,
  });

  /// 同步三档执行信任模式至原生安全闸门。
  Future<PhoneControlStatus> updateTrustMode(
    ExecutionTrustMode trustMode, {
    bool? financeGuardLocked,
    bool? androidShellEnabled,
  }) => _invokeStatus('updatePolicy', <String, Object?>{
    'trustMode': trustMode.wire,
    'policy': trustMode.toSafetyPolicy().wire,
    'financeGuardLocked': ?financeGuardLocked,
    'socialPerActionConfirm': trustMode != ExecutionTrustMode.fullTrust,
    'androidShellEnabled': ?androidShellEnabled,
  });

  /// 请求原生后台虚拟屏幕 `ImageReader` 抓取最新帧 PNG（支持字节、base64 或文件路径）。
  Future<VirtualDisplayFrame?> captureVirtualDisplayFrame({
    int? displayId,
  }) async {
    if (!_android) return null;
    try {
      final Object? raw = await _channel.invokeMethod<Object?>(
        'captureVirtualDisplay',
        <String, Object?>{'displayId': ?displayId},
      );
      if (raw is! Map) return null;
      final Map<String, Object?> map = _asMap(raw);
      if (map['ok'] == false) return null;
      final Uint8List? bytes = await _extractPngBytes(map);
      if (bytes == null || bytes.isEmpty) return null;
      final Object? rawId = map['displayId'] ?? displayId;
      final Object? rawW = map['imageWidth'] ?? map['width'];
      final Object? rawH = map['imageHeight'] ?? map['height'];
      return VirtualDisplayFrame(
        bytes: bytes,
        displayId: rawId is num ? rawId.toInt() : null,
        width: rawW is num ? rawW.toInt() : null,
        height: rawH is num ? rawH.toInt() : null,
        imagePath: map['imagePath']?.toString(),
      );
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// 确定性快轨 Shizuku Shell 执行入口（零大模型延迟与 Token，供 `automation_rule` 快轨调用）。
  Future<bool> executeFastTrackShell({
    required String command,
    int timeoutMs = 10000,
  }) async {
    if (!_android) return false;
    try {
      final Object? raw = await _channel.invokeMethod<Object?>(
        'executeFastTrackShell',
        <String, Object?>{'command': command, 'timeoutMs': timeoutMs},
      );
      return raw is Map && raw['ok'] == true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 销毁后台虚拟屏幕并释放 `ImageReader` / `VirtualDisplay` 资源（急停或收工调用）。
  Future<bool> destroyVirtualDisplay({int? displayId}) async {
    if (!_android) return false;
    try {
      final Object? raw = await _channel.invokeMethod<Object?>(
        'destroyVirtualDisplay',
        <String, Object?>{'displayId': ?displayId},
      );
      return raw is Map && raw['ok'] == true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<bool> previewOverlay({
    required String form,
    String? appLabel,
    String? actionLabel,
  }) async {
    if (!_android) return false;
    try {
      final Object? raw = await _channel.invokeMethod<Object?>(
        'previewOverlay',
        <String, Object?>{
          'form': form,
          'appLabel': ?appLabel,
          'actionLabel': ?actionLabel,
        },
      );
      return raw is Map && raw['ok'] == true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<bool?> previewShellConfirm({
    String command = 'getprop ro.build.version.release',
    int timeoutMs = 10000,
  }) async {
    if (!_android) return null;
    try {
      final Object? raw = await _channel.invokeMethod<Object?>(
        'previewShellConfirm',
        <String, Object?>{'command': command, 'timeoutMs': timeoutMs},
      );
      if (raw is Map && raw['ok'] == true) {
        return raw['accepted'] == true;
      }
      return null;
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  Future<PhoneControlStatus> _invokeStatus(
    String method, [
    Map<String, Object?>? args,
  ]) async {
    if (!_android) {
      return PhoneControlStatus.unavailable();
    }
    try {
      final Object? raw = await _channel.invokeMethod<Object?>(method, args);
      if (raw is Map) {
        return PhoneControlStatus.fromMap(raw);
      }
      return PhoneControlStatus.unavailable();
    } on MissingPluginException {
      return PhoneControlStatus.unavailable();
    } on PlatformException {
      return PhoneControlStatus.unavailable();
    }
  }

  static Future<Uint8List?> _extractPngBytes(Map<String, Object?> map) async {
    final Object? direct = map['imageBytes'] ?? map['bytes'];
    if (direct is Uint8List && direct.isNotEmpty) return direct;
    if (direct is List<int> && direct.isNotEmpty) {
      return Uint8List.fromList(direct);
    }
    final Object? rawB64 = map['imageBase64'];
    if (rawB64 is String && rawB64.trim().isNotEmpty) {
      try {
        return base64Decode(rawB64.trim());
      } on FormatException {
        return null;
      }
    }
    final Object? rawPath = map['imagePath'] ?? map['path'];
    if (rawPath is String && rawPath.trim().isNotEmpty) {
      try {
        final File file = File(rawPath.trim());
        if (await file.exists()) {
          final Uint8List bytes = await file.readAsBytes();
          if (bytes.isNotEmpty) return bytes;
        }
      } on FileSystemException {
        return null;
      }
    }
    return null;
  }

  static Map<String, Object?> _asMap(Object? raw) {
    if (raw is Map) {
      return <String, Object?>{
        for (final MapEntry<Object?, Object?> entry in raw.entries)
          '${entry.key}': entry.value,
      };
    }
    return const <String, Object?>{};
  }
}
