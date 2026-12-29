/// 设置 hub「连接与权限就绪条」的快照与读取口径（契约 `08` §8.6.1 / §8.8.2）。
///
/// 这一层只做三件事：把四项核心系统授权（无障碍、通知监听、短信、所有文件访问权限）
/// 收成 `x/4`、把电脑配套包三态收成「正常 / 要处理 / 中性」、把需要用户动手的缺口
/// 排成固定顺序的 issue 列表。
///
/// 读取口径与「系统权限总览」页共用 [SystemPermissionProbe]，两处不许各写一遍。
library;

import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';

import '../../core/platform/permission_channel.dart';
import '../../core/platform/storage_channel.dart';
import '../../core/providers/app_providers.dart' show SharedPreferencesCache;
import '../../remote/host_link.dart' show HostLinkErrorKind;
import '../../remote/remote_session_port.dart' show RemoteSessionPort;
import '../../remote/remote_host_settings.dart' show RemoteHostSettings;
import '../../router/tools/host_kit_probe.dart';
import '../../worker/assignment_assembly.dart' show runtimeAppVersion;
import '../../worker/host_kit_probe_impl.dart' show DshHostKitProbe;
import '../../worker/phone/phone_carrier.dart';
import '../../worker/phone/phone_worker_assembly.dart';
import '../runtime/app_runtime_container.dart';
import 'settings_index.dart';

/// 就绪条里一类缺项。
enum ReadinessIssueKind {
  /// 电脑端没连上。
  computerOffline,

  /// 电脑端插件缺装或装了没生效。
  hostKitNeedsAttention,

  /// 核心系统授权里有没开或读不到的。
  permissionMissing,
}

/// 一条需要用户动手的缺口。
class ReadinessIssue {
  const ReadinessIssue({
    required this.kind,
    required this.label,
    required this.actionLabel,
    this.targetPage,
    this.permissionKey,
  });

  /// 缺口类别。
  final ReadinessIssueKind kind;

  /// 一行文案（≤16 字）。
  final String label;

  /// 右侧按钮文字。
  final String actionLabel;

  /// 点击后要打开的二级页；权限类缺口为 null（直达系统授权页）。
  final SettingsPageId? targetPage;

  /// 权限类缺口的键（[SystemPermissionProbe.permissionKeys] 之一）。
  final String? permissionKey;
}

/// hub 第二组卡片内摘要条的一次读数。
class SettingsReadinessSnapshot {
  const SettingsReadinessSnapshot({
    required this.computerOnline,
    required this.hostKitReady,
    required this.grantedPermissions,
    required this.totalPermissions,
    required this.issues,
    this.unknownPermissions = 0,
  });

  /// 电脑端链路是否在线。
  final bool computerOnline;

  /// 插件是否确认「装好」；中性态（读不到）为 false 但不产生 issue。
  final bool hostKitReady;

  /// 核心授权里已开启的个数。
  final int grantedPermissions;

  /// 核心授权总数。
  final int totalPermissions;

  /// 读不到不等于没开，首页不能把它显示成明确拒绝。
  final int unknownPermissions;

  /// 需要用户动手的缺口，顺序固定：离线 → 插件 → 授权。
  final List<ReadinessIssue> issues;

  /// 仅属于「电脑端连接」分组的缺口（离线 / 电脑端插件）。
  List<ReadinessIssue> get computerIssues => issues
      .where(
        (ReadinessIssue i) =>
            i.kind == ReadinessIssueKind.computerOffline ||
            i.kind == ReadinessIssueKind.hostKitNeedsAttention,
      )
      .toList(growable: false);

  /// 仅属于「本机系统权限」的缺口。
  List<ReadinessIssue> get permissionIssues => issues
      .where(
        (ReadinessIssue i) => i.kind == ReadinessIssueKind.permissionMissing,
      )
      .toList(growable: false);

  /// 电脑端连接侧是否全绿（与手机本机权限解耦）。
  bool get computerAllReady => computerIssues.isEmpty;

  /// 没有缺口即全绿。
  bool get allReady => issues.isEmpty;

  static const Duration _hostKitCacheTtl = Duration(seconds: 30);
  static HostKitSnapshot? _cachedHostKit;
  static DateTime? _cachedHostKitAt;
  static String? _cachedHostKitHostKey;
  static RemoteSessionPort? _cachedHostKitPort;
  static int _hostKitRound = 0;

  /// 测试清理 SWR 缓存。
  @visibleForTesting
  static void resetCacheForTesting() {
    _cachedHostKit = null;
    _cachedHostKitAt = null;
    _cachedHostKitHostKey = null;
    _cachedHostKitPort = null;
    _hostKitRound += 1;
  }

  /// 从已成功初始化的偏好读非敏感配置；未初始化或读取失败保持未知。
  static bool? _knownMissingServer() {
    final prefs = SharedPreferencesCache.instance;
    if (prefs == null) return null;
    try {
      return (prefs.getString(RemoteHostSettings.kServerUrlKey) ?? '')
          .trim()
          .isEmpty;
    } catch (_) {
      return null;
    }
  }

  /// 读一次快照。
  static Future<SettingsReadinessSnapshot> read({
    required bool computerOnline,
    SystemPermissionProbe? probe,
    HostKitProbePort? hostKitProbe,
    bool forceRefresh = false,
  }) async {
    final port = AppRuntimeContainer.instance.remoteSessionPort;
    final String hostKey = port?.activeHostId ?? '';
    final HostLinkErrorKind? errorKind = port?.lastError?.kind;
    final bool? serverMissing = port == null ? _knownMissingServer() : null;
    final int hostRound = ++_hostKitRound;
    final SystemPermissionProbe effectiveProbe =
        probe ?? const SystemPermissionProbe();
    final Map<String, PermissionGrant> grants = await effectiveProbe.readAll();
    int granted = 0;
    for (final String key in SystemPermissionProbe.permissionKeys) {
      if (grants[key] == PermissionGrant.granted) granted += 1;
    }

    HostKitSnapshot? snap;
    if (!computerOnline) {
      // 断线时不消费任何上一台电脑的缓存或探针读数。
      _cachedHostKit = null;
      _cachedHostKitAt = null;
      _cachedHostKitPort = null;
    } else if (hostKitProbe != null) {
      try {
        snap = await hostKitProbe.read();
      } catch (_) {
        snap = null;
      }
    } else {
      final bool cacheFresh =
          !forceRefresh &&
          identical(port, _cachedHostKitPort) &&
          _cachedHostKitAt != null &&
          _cachedHostKitHostKey == hostKey &&
          DateTime.now().difference(_cachedHostKitAt!) < _hostKitCacheTtl;
      if (cacheFresh) {
        snap = _cachedHostKit;
      } else {
        final Object? client = port?.client;
        if (client != null) {
          final DshHostKitProbe liveProbe = DshHostKitProbe(
            client as dynamic,
            appVersion: runtimeAppVersion,
          );
          try {
            snap = await liveProbe.read();
            if (hostRound == _hostKitRound &&
                identical(
                  port,
                  AppRuntimeContainer.instance.remoteSessionPort,
                ) &&
                port?.activeHostId == hostKey &&
                port?.isHostConnected == true) {
              _cachedHostKit = snap;
              _cachedHostKitAt = DateTime.now();
              _cachedHostKitHostKey = hostKey;
              _cachedHostKitPort = port;
            }
          } catch (_) {
            snap = null;
          }
        }
      }
    }

    bool hostKitReady = false;
    ReadinessIssue? hostKitIssue;
    if (snap != null && !snap.probeUnavailable) {
      switch (snap.state) {
        case HostKitState.ready:
          hostKitReady = true;
        case HostKitState.notInstalled:
          hostKitIssue = const ReadinessIssue(
            kind: ReadinessIssueKind.hostKitNeedsAttention,
            label: '电脑端插件未装或未启用',
            actionLabel: '去检查',
            targetPage: SettingsPageId.hostKit,
          );
        case HostKitState.installedNotActive:
          hostKitIssue = const ReadinessIssue(
            kind: ReadinessIssueKind.hostKitNeedsAttention,
            label: '电脑端插件未生效',
            actionLabel: '去检查',
            targetPage: SettingsPageId.hostKit,
          );
      }
    }

    final List<ReadinessIssue> issues = <ReadinessIssue>[];
    if (!computerOnline) {
      final HostLinkErrorKind? errKind = errorKind;
      if (errKind == HostLinkErrorKind.authRequired) {
        issues.add(
          const ReadinessIssue(
            kind: ReadinessIssueKind.computerOffline,
            label: '电脑端未登录',
            actionLabel: '去登录',
            targetPage: SettingsPageId.remoteAccount,
          ),
        );
      } else if (errKind == HostLinkErrorKind.notConfigured ||
          serverMissing == true) {
        issues.add(
          const ReadinessIssue(
            kind: ReadinessIssueKind.computerOffline,
            label: '未配置服务器',
            actionLabel: '去配置',
            targetPage: SettingsPageId.remoteAccount,
          ),
        );
      } else if (port == null) {
        issues.add(
          const ReadinessIssue(
            kind: ReadinessIssueKind.computerOffline,
            label: '电脑连接状态未读取',
            actionLabel: '查看设置',
            targetPage: SettingsPageId.remoteAccount,
          ),
        );
      } else {
        issues.add(
          const ReadinessIssue(
            kind: ReadinessIssueKind.computerOffline,
            label: '电脑没连上',
            actionLabel: '去连接',
            targetPage: SettingsPageId.remoteHosts,
          ),
        );
      }
    }
    if (hostKitIssue != null) issues.add(hostKitIssue);
    for (final String key in SystemPermissionProbe.permissionKeys) {
      final PermissionGrant? grant = grants[key];
      if (grant == PermissionGrant.granted) continue;
      final String name = _permissionNames[key] ?? key;
      issues.add(
        ReadinessIssue(
          kind: ReadinessIssueKind.permissionMissing,
          label: grant == PermissionGrant.denied ? '$name没开' : '$name读不到',
          actionLabel: '去开启',
          permissionKey: key,
        ),
      );
    }

    return SettingsReadinessSnapshot(
      computerOnline: computerOnline,
      hostKitReady: hostKitReady,
      grantedPermissions: granted,
      totalPermissions: SystemPermissionProbe.permissionKeys.length,
      unknownPermissions: SystemPermissionProbe.permissionKeys
          .where(
            (String key) =>
                grants[key] == null || grants[key] == PermissionGrant.unknown,
          )
          .length,
      issues: issues,
    );
  }
}

/// 收敛后的四项核心系统授权名称（只用于就绪条文案）。
const Map<String, String> _permissionNames = <String, String>{
  'files': '所有文件权限',
  'accessibility': '无障碍',
  'listener': '通知监听',
  'sms': '短信权限',
};

/// 四项核心系统授权的读取与点击入口。
///
/// 相册与散乱目录权限已统一收敛为单一「所有文件访问权限（`MANAGE_EXTERNAL_STORAGE`）」
/// 总开关（`files`），并列无障碍、通知监听、短信；两处（hub 与权限页）共用本类。
class SystemPermissionProbe {
  const SystemPermissionProbe({
    this.permissions = const PermissionChannel(),
    this.carrier,
    this.storageChannel,
    this.isAndroid,
  });

  /// 系统权限通道（测试注入假通道）。
  final PermissionChannel permissions;

  /// 载体（测试注入假载体；null 时回落运行时里的那个）。
  final PhoneCarrier? carrier;

  /// 存储权限通道（可选测试缝；默认走 `dshpartner/storage`）。
  final StorageChannel? storageChannel;

  /// 平台判定覆写（测试用）。
  final bool? isAndroid;

  bool get _android => isAndroid ?? Platform.isAndroid;

  /// 四项核心授权的键与顺序：所有文件访问权限、无障碍、通知监听、短信。
  static const List<String> permissionKeys = <String>[
    'files',
    'accessibility',
    'listener',
    'sms',
  ];

  /// 生效载体：显式注入优先，否则取 Worker 运行时当前装配的载体。
  PhoneCarrier? get effectiveCarrier =>
      carrier ?? PhoneWorkerRuntime.current?.carrier;

  /// 读四项核心授权；键就是 [permissionKeys]，单项异常一律 `unknown`。
  Future<Map<String, PermissionGrant>> readAll() async {
    final Map<String, PermissionGrant> out = <String, PermissionGrant>{};
    for (final String key in permissionKeys) {
      out[key] = await _readOne(key);
    }
    return out;
  }

  /// 读取「所有文件访问权限（`MANAGE_EXTERNAL_STORAGE`）」状态：
  /// 优先问 `dshpartner/permissions#allFiles.granted`，回落 `dshpartner/storage#isGranted`，
  /// 均无响应时兜底载体 `saf` 能力状态。
  Future<PermissionGrant> readAllFilesAccess() async {
    if (_android) {
      try {
        final bool? direct = await PermissionChannel.permissionsChannel
            .invokeMethod<bool>('allFiles.granted');
        if (direct != null) {
          return direct ? PermissionGrant.granted : PermissionGrant.denied;
        }
      } on MissingPluginException {
        // 回落存储通道。
      } on PlatformException {
        // 回落存储通道。
      } catch (_) {
        // 回落存储通道。
      }
      try {
        final bool? viaStorage = await StorageChannel.defaultChannel
            .invokeMethod<bool>('isGranted');
        if (viaStorage != null) {
          return viaStorage ? PermissionGrant.granted : PermissionGrant.denied;
        }
      } on MissingPluginException {
        // 回落载体能力。
      } on PlatformException {
        // 回落载体能力。
      } catch (_) {
        // 回落载体能力。
      }
    }
    if (storageChannel != null) {
      try {
        final bool granted = await storageChannel!.isGranted();
        return granted ? PermissionGrant.granted : PermissionGrant.denied;
      } catch (_) {
        // 回落载体能力。
      }
    }
    return permissions.capability(
      PhoneCapabilities.saf,
      carrier: effectiveCarrier,
    );
  }

  /// 一键跳转到系统「所有文件访问权限（`MANAGE_EXTERNAL_STORAGE`）」授权开关页。
  Future<bool> openAllFilesAccess() async {
    if (_android) {
      try {
        final bool? opened = await PermissionChannel.permissionsChannel
            .invokeMethod<bool>('allFiles.open');
        if (opened == true) return true;
      } on MissingPluginException {
        // 回落存储通道。
      } on PlatformException {
        // 回落存储通道。
      } catch (_) {
        // 回落存储通道。
      }
      try {
        final bool? started = await StorageChannel.defaultChannel
            .invokeMethod<bool>('requestAccess');
        if (started == true) return true;
      } on MissingPluginException {
        // 回落应用详情页。
      } on PlatformException {
        // 回落应用详情页。
      } catch (_) {
        // 回落应用详情页。
      }
    }
    if (storageChannel != null) {
      try {
        if (await storageChannel!.requestAccess()) return true;
      } catch (_) {
        // 回落应用详情页。
      }
    }
    return permissions.openAppDetails();
  }

  /// 查询当前是否存在历史授权的 SAF 目录树（供双向撤销行显示）。
  Future<bool> hasSafTrees() async {
    final PhoneCarrier? effective = effectiveCarrier;
    if (effective == null) return false;
    try {
      final CarrierResult res = await effective.safTrees();
      if (res is! CarrierOk) return false;
      final Object? raw = res.payload['trees'];
      return raw is List && raw.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  Future<PermissionGrant> _readOne(String key) async {
    try {
      switch (key) {
        case 'files':
          return await readAllFilesAccess();
        case 'accessibility':
          return await permissions.accessibilityService();
        case 'listener':
          return await permissions.notificationListenerEnabled();
        case 'sms':
          return await permissions.capability(
            PhoneCapabilities.sms,
            carrier: effectiveCarrier,
          );
      }
    } catch (_) {
      return PermissionGrant.unknown;
    }
    return PermissionGrant.unknown;
  }

  /// 读厂商 / SDK / 受限设置状态；读不到回 null。
  Future<PermissionEnvironment?> readEnvironment() async {
    try {
      return await permissions.permissionEnvironment();
    } catch (_) {
      return null;
    }
  }

  /// 按键一步直达：文件直达系统「所有文件访问权限」页，其余走对应系统授权页。
  Future<void> openByKey(String key, {PermissionGrant? currentGrant}) async {
    if (key == 'files') {
      await openAllFilesAccess();
      return;
    }
    final String capability = switch (key) {
      'accessibility' => PhoneCapabilities.accessibility,
      'listener' => PhoneCapabilities.notificationAccess,
      'sms' => PhoneCapabilities.sms,
      _ => PhoneCapabilities.saf,
    };
    await permissions.openCapabilityPermission(
      capability,
      currentGrant: currentGrant,
    );
  }
}
