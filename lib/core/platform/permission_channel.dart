/// 系统权限的**事实读取与直达入口**通道。
///
/// ## 这个文件解决什么
///
/// 「设置 › 权限总览」要回答的只有两件事：
///
/// 1. 这一项**现在**是开着的吗（`已开启` / `未开启`）；
/// 2. 没开的话，点一下能不能**直接到系统里那个开关**。
///
/// 修前这两件事都缺：通知、精确闹钟、通知监听在 Dart 侧没有任何查询入口，
/// 悬浮窗只有 `PartnerWakeActivity` 里的私有方法 `canDrawOverlay()`。
/// 页面于是只能显示一种「读不到」的第三态——用户看到的不是自己设备的实况。
///
/// ## 与 `storage_channel.dart` 的关系
///
/// 存储权限已有 [StorageChannel]，本文件**不重复实现**它。风格逐条对齐：
/// 可注入 channel、可注入 `isAndroid`、非 Android 返回安全默认值、不向 UI 抛异常。
///
/// ## 原生侧接口对照（逐条核实过，不是推断）
///
/// | 能力 | 原生方法 | 通道 | 位置 |
/// |---|---|---|---|
/// | 电池白名单 | `battery.exempt` → `Boolean` | `dshpartner/permissions` | `PermissionBridge.kt` |
/// | 电池白名单 | `battery.request` → `Boolean` | `dshpartner/permissions` | `PermissionBridge.kt` |
/// | 安装未知应用 | `canRequestInstall` → `Boolean` | `dshpartner/apk_install` | `ApkInstallPlugin` |
/// | 安装未知应用 | `requestInstallPermission` → `null` | `dshpartner/apk_install` | `ApkInstallPlugin` |
/// | 通知 | `notifications.enabled` / `.open` | `dshpartner/permissions` | `PermissionBridge.kt` |
/// | 无障碍读数 | `accessibility.enabled` | `dshpartner/permissions` | `PermissionBridge.kt` |
/// | 无障碍跳转 | `openAccessibilitySettings` → `Map.ok` | `dshpartner/observe` | `ObserveBridge` |
/// | 悬浮窗 | `overlay.granted` / `.open` | `dshpartner/permissions` | `PermissionBridge.kt` |
/// | 精确闹钟 | `exactAlarm.granted` / `.open` | `dshpartner/permissions` | `PermissionBridge.kt` |
/// | 通知监听 | `listener.enabled` / `.open` | `dshpartner/permissions` | `PermissionBridge.kt` |
/// | 应用详情页 | `appDetails.open` | `dshpartner/permissions` | `PermissionBridge.kt` |
/// | 厂商权限页 | `permissionSettings.open` | `dshpartner/permissions` | `PermissionBridge.kt` |
/// | 运行时授权 | `runtime.request` | `dshpartner/permissions` | `PermissionBridge.kt` |
/// | 受限设置环境 | `device.permissionEnv` | `dshpartner/permissions` | `PermissionBridge.kt` |
library;

import 'dart:io' show Platform;

import 'package:flutter/services.dart';

import '../../worker/phone/phone_carrier.dart';
import '../../worker/phone/phone_worker_assembly.dart';

/// 一项权限的三态。
///
/// **为什么保留 `unknown`**：非 Android 宿主、通道未注册、调用异常这三种情况
/// 不是「未授予」。把它们压在 `denied` 上，这一层就说不清「我没问」和
/// 「答案是没开」的区别，调用方也没法自己决定怎么呈现。
///
/// 它与界面的呈现是两回事：这里是**事实**，那里是**呈现**。映射在页面里按三态做，
/// `granted` 已开启、`denied` 未开启、`unknown` 读不到（**不折成「未开启」**），三态都给撤销入口。
enum PermissionGrant {
  /// 已授予（原生侧明确回答 true）。
  granted,

  /// 未授予（原生侧明确回答 false）。
  denied,

  /// 读不到：非 Android、通道未注册、方法未实现、返回类型不符、调用异常。
  unknown,
}

/// 一次运行时权限请求的结果（参照 `dsh-go` `VoicePlugin` 三值返回）。
enum RuntimePermissionOutcome {
  /// 用户允许了权限（或此前已经授予）。
  granted,

  /// 用户本次点了一次拒绝，后续仍可能再弹窗。
  denied,

  /// 永久拒绝（「不再询问」）、受系统受限设置拦截或当前无可用窗口，必须进系统设置页开启。
  blocked,

  /// 非 Android、通道异常或无能力响应。
  unknown,
}

/// 设备的权限环境（厂商族、系统版本、是否侧载与 Android 13+ 受限设置状态）。
class PermissionEnvironment {
  const PermissionEnvironment({
    this.vendor,
    this.sdkInt,
    this.sideloaded,
    this.restricted,
  });

  final String? vendor;
  final int? sdkInt;
  final bool? sideloaded;
  final String? restricted;

  /// Android 13+ 非商店安装（或已被系统标记 `guarded`/`acknowledged`）时可能受限。
  bool get mayNeedRestrictedSettings {
    if (restricted == 'guarded' || restricted == 'acknowledged') return true;
    if (restricted == 'clear') return false;
    return (sdkInt ?? 0) >= 33 && sideloaded == true;
  }

  /// 是否已明确命中「受限制的设置」拦截状态。
  bool get isRestrictedActive =>
      restricted == 'guarded' || restricted == 'acknowledged';

  static PermissionEnvironment? fromMap(Object? raw) {
    if (raw is! Map) return null;
    final Object? sdk = raw['sdkInt'];
    return PermissionEnvironment(
      vendor: raw['vendor'] as String?,
      sdkInt: sdk is int ? sdk : (sdk is num ? sdk.toInt() : null),
      sideloaded: raw['sideloaded'] as bool?,
      restricted: raw['restricted'] as String?,
    );
  }
}

/// 权限事实通道。
class PermissionChannel {
  /// [channel] 是**测试缝**：注入后所有原生调用都走它，便于用一个 mock
  /// 覆盖全部能力。生产不注入，各能力走各自的真实通道常量。
  ///
  /// [isAndroid] 可注入的理由同 `StorageChannel`：单测里不该由
  /// `Platform.isAndroid` 决定分支。缺省时才回落到真实平台。
  const PermissionChannel({MethodChannel? channel, bool? isAndroid})
    : this._(channel, isAndroid);

  /// 具名形参不能以下划线开头，`isAndroid` 无法直接写成初始化形参，故转一手到位置参数构造。
  const PermissionChannel._(this._override, this._isAndroid);

  /// 安装未知应用（`ApkInstallPlugin.kt`）。
  static const MethodChannel apkInstallChannel = MethodChannel(
    'dshpartner/apk_install',
  );

  /// 无障碍跳转（`ObserveBridge.kt`）。
  static const MethodChannel observeChannel = MethodChannel(
    'dshpartner/observe',
  );

  /// 通知 / 悬浮窗 / 精确闹钟 / 通知监听 / 无障碍读数（`PermissionBridge.kt`）。
  static const MethodChannel permissionsChannel = MethodChannel(
    'dshpartner/permissions',
  );

  final MethodChannel? _override;

  /// `null` 表示「没注入，按真实平台判」——const 构造不能直接调
  /// `Platform.isAndroid`，故延迟到 getter 里解析。
  final bool? _isAndroid;

  bool get _android => _isAndroid ?? Platform.isAndroid;

  MethodChannel get _apkInstall => _override ?? apkInstallChannel;

  MethodChannel get _observe => _override ?? observeChannel;

  MethodChannel get _bridge => _override ?? permissionsChannel;

  // ---------------------------------------------------------------------------
  // 通知
  // ---------------------------------------------------------------------------

  /// 应用通知当前是否被允许（`NotificationManagerCompat.areNotificationsEnabled()`）。
  Future<PermissionGrant> notificationsEnabled() =>
      _queryGrant(_bridge, 'notifications.enabled');

  /// 跳「本应用的通知」设置页。返回 `true` 只表示**设置页已拉起**。
  Future<bool> requestNotifications() =>
      _requestBool(_bridge, 'notifications.open');

  // ---------------------------------------------------------------------------
  // 悬浮窗
  // ---------------------------------------------------------------------------

  /// 当前是否已获得「显示在其他应用上层」（`Settings.canDrawOverlays`）。
  Future<PermissionGrant> overlayPermission() =>
      _queryGrant(_bridge, 'overlay.granted');

  /// 跳「显示在其他应用上层」设置页（带 `package:`，直达本应用）。
  Future<bool> requestOverlayPermission() =>
      _requestBool(_bridge, 'overlay.open');

  // ---------------------------------------------------------------------------
  // 精确闹钟
  // ---------------------------------------------------------------------------

  /// 当前是否允许精确闹钟（`AlarmManager.canScheduleExactAlarms`，API 31+）。
  ///
  /// API 31 以下原生侧回 `true`——那不是「假通过」，是那个版本不需要授权。
  Future<PermissionGrant> exactAlarmPermission() =>
      _queryGrant(_bridge, 'exactAlarm.granted');

  /// 跳「闹钟和提醒」授权页（`ACTION_REQUEST_SCHEDULE_EXACT_ALARM`）。
  Future<bool> requestExactAlarmSetting() =>
      _requestBool(_bridge, 'exactAlarm.open');

  // ---------------------------------------------------------------------------
  // 通知监听
  // ---------------------------------------------------------------------------

  /// 本应用是否在系统的通知使用权列表里。
  Future<PermissionGrant> notificationListenerEnabled() =>
      _queryGrant(_bridge, 'listener.enabled');

  /// 跳「通知使用权」设置页（`ACTION_NOTIFICATION_LISTENER_SETTINGS`）。
  Future<bool> requestNotificationListener() =>
      _requestBool(_bridge, 'listener.open');

  // ---------------------------------------------------------------------------
  // 安装未知应用
  // ---------------------------------------------------------------------------

  /// 当前是否允许安装未知来源应用（`PackageManager.canRequestPackageInstalls`）。
  ///
  /// 原生侧可直接读，故有确定答案。注意 `ApkInstallPlugin.canRequestInstall`
  /// 在没有 context 时返回 false——那种情况会被读成 `denied`，
  /// 但注册后 `appContext` 恒存在（`ApkInstallPlugin`），实际不会发生。
  Future<PermissionGrant> installPackagesPermission() =>
      _queryGrant(_apkInstall, 'canRequestInstall');

  /// 跳「安装未知应用」授权页。返回 `true` 表示**已发起**。
  ///
  /// 原生侧此方法回 `null`（`ApkInstallPlugin`），所以只要没抛异常就
  /// 认为已发起；真实结果要回前台后重新 [installPackagesPermission]。
  Future<bool> requestInstallPackagesPermission() =>
      _requestBool(_apkInstall, 'requestInstallPermission');

  // ---------------------------------------------------------------------------
  // 电池优化白名单
  // ---------------------------------------------------------------------------

  /// 当前是否已加入电池优化白名单（`PowerManager.isIgnoringBatteryOptimizations`）。
  ///
  /// **M0 改动**：走 `dshpartner/permissions`（原走内核运行时通道，那条通道随
  /// 内核控制器一起删除，契约 `01` §1.6.1）。语义不变：这是一条**权限事实读取**，
  /// 与「引擎运行时控制」本来就不是一回事，归到权限桥才是它该在的地方。
  Future<PermissionGrant> batteryExempt() =>
      _queryGrant(_bridge, 'battery.exempt');

  /// 发起「忽略电池优化」授权。返回 `true` 表示**已发起**，不是「已授予」——
  /// 系统弹窗是异步的，调用方回到前台后必须重新 [batteryExempt]。
  Future<bool> requestBatteryExempt() =>
      _requestBool(_bridge, 'battery.request');

  // ---------------------------------------------------------------------------
  // 无障碍
  // ---------------------------------------------------------------------------

  /// 无障碍服务当前是否已在系统里启用。
  ///
  /// 主读 `dshpartner/permissions` 的 `accessibility.enabled`——它直接看
  /// `Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES` 里有没有本应用的
  /// `PartnerAccessibilityService`，所以 `false` 是**确定的没开**，不是
  /// 「还没绑上」。
  ///
  /// 只在读取通道本身缺失时回落到 `dshpartner/observe.getStatus`：那条路
  /// 只能确认「已连接」，确认不了「没开」，故回落到它时 false 仍是 `unknown`。
  Future<PermissionGrant> accessibilityService() async {
    final PermissionGrant? direct = await _askBool(
      _bridge,
      'accessibility.enabled',
    );
    if (direct != null) return direct;
    if (!_android) return PermissionGrant.unknown;
    try {
      final Object? raw = await _observe.invokeMethod<Object?>('getStatus');
      if (raw is! Map) return PermissionGrant.unknown;
      // **只认 true**：false / 缺失 / 类型不符都归 unknown，不往下猜。
      return raw['serviceConnected'] == true
          ? PermissionGrant.granted
          : PermissionGrant.unknown;
    } on PlatformException {
      return PermissionGrant.unknown;
    } on MissingPluginException {
      return PermissionGrant.unknown;
    } catch (_) {
      // 原生返回类型不符（例如 map 里是字符串 "true"）会抛 TypeError，
      // 那是 Error 不是 Exception——不能让设置页崩在这一行。
      return PermissionGrant.unknown;
    }
  }

  /// 打开系统无障碍设置页（直达授权入口）。
  ///
  /// 返回 `true` 表示**设置页已拉起**，不代表已授权。
  Future<bool> openAccessibilitySettings() async {
    if (!_android) return false;
    try {
      final Object? raw = await _observe.invokeMethod<Object?>(
        'openAccessibilitySettings',
      );
      // 原生回 `{ok: true}` / `{ok: false, code: ...}`（`ObserveBridge`）。
      return raw is Map && raw['ok'] == true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    } catch (_) {
      return false;
    }
  }

  // ---------------------------------------------------------------------------
  // 应用详情页
  // ---------------------------------------------------------------------------

  /// 打开本应用的系统「应用信息」页（`ACTION_APPLICATION_DETAILS_SETTINGS`）。
  ///
  /// 返回 `true` 只表示**设置页已拉起**，不代表权限变了；调用方回到前台后
  /// 必须重新读，不假设已经改过。
  Future<bool> openAppDetails() => _requestBool(_bridge, 'appDetails.open');

  /// 打开本应用的权限设置页（按手机厂商直达权限管理页，不支持的机型回退应用信息）。
  ///
  /// [capability] 为 `'sms'` / `'media'` 等能力名，ColorOS 等系统会据此高亮对应权限。
  Future<bool> openPermissionSettings({String? capability}) => _requestBool(
    _bridge,
    'permissionSettings.open',
    arguments: capability == null
        ? null
        : <String, Object?>{'capability': capability},
  );

  /// 发起运行时权限弹窗请求（`sms` / `media`）。
  Future<RuntimePermissionOutcome> requestRuntimePermission(
    String capability,
  ) async {
    if (!_android) return RuntimePermissionOutcome.unknown;
    try {
      final String? raw = await _bridge.invokeMethod<String>(
        'runtime.request',
        <String, Object?>{'permission': capability},
      );
      return switch (raw) {
        'granted' => RuntimePermissionOutcome.granted,
        'denied' => RuntimePermissionOutcome.denied,
        'blocked' => RuntimePermissionOutcome.blocked,
        _ => RuntimePermissionOutcome.unknown,
      };
    } on PlatformException {
      return RuntimePermissionOutcome.unknown;
    } on MissingPluginException {
      return RuntimePermissionOutcome.unknown;
    } catch (_) {
      return RuntimePermissionOutcome.unknown;
    }
  }

  /// 读取厂商、SDK、是否侧载与 Android 13+ 受限设置状态；失败回 `null`。
  Future<PermissionEnvironment?> permissionEnvironment() async {
    if (!_android) return null;
    try {
      final Object? raw = await _bridge.invokeMethod<Object?>(
        'device.permissionEnv',
      );
      return PermissionEnvironment.fromMap(raw);
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    } catch (_) {
      return null;
    }
  }

  /// 统一处理五项系统权限的点击入口（供「系统权限总览」与「权限与拦截」共用）：
  /// - 无障碍 / 通知监听：直达对应系统开关页（支持高亮本应用）；
  /// - 短信 / 相册：未开启时先弹系统授权窗，已开启或永久拒绝时直达厂商权限配置页。
  Future<RuntimePermissionOutcome> openCapabilityPermission(
    String capability, {
    PermissionGrant? currentGrant,
  }) async {
    switch (capability) {
      case PhoneCapabilities.accessibility:
        await openAccessibilitySettings();
        return RuntimePermissionOutcome.unknown;
      case PhoneCapabilities.notificationAccess:
        await requestNotificationListener();
        return RuntimePermissionOutcome.unknown;
      case PhoneCapabilities.sms:
      case PhoneCapabilities.media:
        if (currentGrant == PermissionGrant.granted) {
          await openPermissionSettings(capability: capability);
          return RuntimePermissionOutcome.granted;
        }
        final RuntimePermissionOutcome outcome =
            await requestRuntimePermission(capability);
        if (outcome == RuntimePermissionOutcome.blocked ||
            outcome == RuntimePermissionOutcome.unknown) {
          await openPermissionSettings(capability: capability);
        }
        return outcome;
      default:
        await openPermissionSettings(capability: capability);
        return RuntimePermissionOutcome.unknown;
    }
  }

  // ---------------------------------------------------------------------------
  // 载体能力
  // ---------------------------------------------------------------------------

  /// 问载体「某项能力现在能不能用」（`08` §8.6.1 权限页那五项各问一行）。
  ///
  /// 与上面那些 `*Permission()` 不是一回事：那些问的是**系统开关**（用户
  /// 点一下就能改），这里问的是[PhoneCarrier.capability]的回答——它可能因为
  /// 机型没有这个 API、或桥没实现而回失败，那种失败不是「没授权」。
  ///
  /// [carrier] 是测试缝，也让页面复用同一通道；缺省取当前 Worker 装配的载体。
  /// **取不到载体回 `unknown`**：「还没装配」不等于「手机不支持」，折成
  /// `denied` 会让用户跑去设置页找一个根本不存在的开关。
  Future<PermissionGrant> capability(
    String capability, {
    PhoneCarrier? carrier,
  }) async {
    final PhoneCarrier? effective =
        carrier ?? PhoneWorkerRuntime.current?.carrier;
    if (effective == null) return PermissionGrant.unknown;
    try {
      final CarrierResult result = await effective.capability(capability);
      if (result is! CarrierOk) return PermissionGrant.unknown;
      final Object? granted = result.payload['granted'];
      if (granted == true) return PermissionGrant.granted;
      if (granted == false) return PermissionGrant.denied;
      return PermissionGrant.unknown;
    } catch (_) {
      // 载体实现抛错（原生侧未接、返回类型不符）：仍只是「读不到」。
      return PermissionGrant.unknown;
    }
  }

  // ---------------------------------------------------------------------------
  // 内部
  // ---------------------------------------------------------------------------

  /// 问一个 `Boolean` 型事实。**回 `null` 表示没问出答案**（不是「没开」）。
  Future<PermissionGrant?> _askBool(
    MethodChannel channel,
    String method,
  ) async {
    if (!_android) return null;
    try {
      final bool? value = await channel.invokeMethod<bool>(method);
      if (value == null) return null;
      return value ? PermissionGrant.granted : PermissionGrant.denied;
    } on PlatformException {
      return null;
    } on MissingPluginException {
      // 通道不存在说明原生没注册：这是接线错误，不是权限问题。
      return null;
    } catch (_) {
      // 返回类型不符会抛 TypeError（Error 不是 Exception），一并收口。
      return null;
    }
  }

  /// [PermissionGrant] 形态的读取：没问出答案时落到 [PermissionGrant.unknown]。
  Future<PermissionGrant> _queryGrant(
    MethodChannel channel,
    String method,
  ) async => await _askBool(channel, method) ?? PermissionGrant.unknown;

  /// 发起一个授权动作，返回「是否已发起」。
  ///
  /// 原生侧有的方法回 `null`（只跳页面），有的回 `Boolean`（是否成功拉起）；
  /// 两者对调用方同义：**没抛异常就算已发起**。
  Future<bool> _requestBool(
    MethodChannel channel,
    String method, {
    Object? arguments,
  }) async {
    if (!_android) return false;
    try {
      final bool? started = await channel.invokeMethod<bool>(method, arguments);
      // 回 null 的方法（`requestInstallPermission`）也走这里：不算失败。
      return started ?? true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    } catch (_) {
      return false;
    }
  }
}
