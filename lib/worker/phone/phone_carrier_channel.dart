/// 手机载体的 Flutter 侧通道（契约 `06` §6.3.1 的载体表在 Dart 侧的唯一接缝）。
///
/// ## 协议
///
/// 通道名 `dshpartner/phone`，双向：
///
/// **Dart → Kotlin**：`invokeMethod(<方法名>, <扁平参数映射>)`，返回
///
/// ```
/// {ok: true,  payload: Map<String, Object?>}
/// {ok: false, code: String, hint?: String}
/// ```
///
/// 方法名与 [PhoneCarrier] 的方法名逐字相同（`smsList` / `screenRead` …），
/// 参数名与工具参数名也逐字相同。**不做名字映射**：多一层翻译就多一处
/// 「Dart 传了 a、Kotlin 读成 b」的静默错位，而这种错位在两端各自都能自圆其说。
///
/// **Kotlin → Dart**：两条上行调用
///
/// - `filterNotification`（**带返回值**）：Kotlin 的 `NotificationListenerService`
///   收到一条通知时调用，Dart 侧同步回 `{action, ruleId}`。之所以要同步回值，
///   是因为「drop」必须在系统把通知显示出来之前决定——异步回话就只能事后撤回。
/// - `onNotification`（不带返回值）：同一条通知的事实上报（Dart 侧落库，
///   供 `notification_list` / `notification_stats` 用）。
///
/// ## 为什么失败是返回值而不是异常
///
/// 载体缺失（未装/未授权/服务没连）是**可预期状态**，不是异常。抛异常会让
/// 执行器把它压成 `tool_error:PlatformException`，模型看不懂也修不了。
/// 所以通道层把 `MissingPluginException` / `PlatformException` 全部翻成
/// [CarrierFailure]（`06` §6.3.1 的三类稳定码）。
library;

import 'package:flutter/services.dart';

import 'notification_hub.dart';
import 'phone_carrier.dart';

/// 通道名（Kotlin 侧 `PhoneCarrierChannel.CHANNEL` 必须与此逐字相同）。
const String kPhoneChannelName = 'dshpartner/phone';

/// Kotlin 上行：判定一条通知该不该拦（**带返回值**）。
const String kPhoneMethodFilterNotification = 'filterNotification';

/// Kotlin 上行：一条通知的事实（落库用）。
const String kPhoneMethodOnNotification = 'onNotification';

/// Kotlin 上行：通知被撤回（`notification_list` 的软删除）。
const String kPhoneMethodOnNotificationRemoved = 'onNotificationRemoved';

/// Kotlin 上行：浮窗红色急停按钮触发紧急中止。
const String kPhoneMethodOnEmergencyStop = 'onEmergencyStop';

/// 通道的注册点。
///
/// **只允许注册一次**（`06` §6.6.2 注册点唯一）：壳在
/// `PartnerEngineHolder.registerShellChannels` 里调一次，测试里换成内存载体。
class PhoneChannelLink {
  PhoneChannelLink._();

  static PhoneNotificationHub? _hub;
  static VoidCallback? _onEmergencyStop;
  static bool _registered = false;

  /// 注册上行处理。
  static void register({
    required PhoneNotificationHub hub,
    VoidCallback? onEmergencyStop,
  }) {
    _hub = hub;
    if (onEmergencyStop != null) {
      _onEmergencyStop = onEmergencyStop;
    }
    if (_registered) return;
    _registered = true;
    const MethodChannel channel = MethodChannel(kPhoneChannelName);
    channel.setMethodCallHandler((MethodCall call) async {
      if (call.method == kPhoneMethodOnEmergencyStop ||
          call.method == 'emergencyStop' ||
          call.method == 'cancelAll') {
        _onEmergencyStop?.call();
        return const <String, Object?>{'ok': true, 'cancelled': true};
      }
      final PhoneNotificationHub? target = _hub;
      if (target == null) return null;
      final Map<String, Object?> args = _asMap(call.arguments);
      switch (call.method) {
        case kPhoneMethodFilterNotification:
          return target.filterNotification(args);
        case kPhoneMethodOnNotification:
          await target.ingest(args);
          return null;
        case kPhoneMethodOnNotificationRemoved:
          target.remove(args['key']?.toString() ?? '');
          return null;
        default:
          // 未知上行调用：**不猜**，回 null 让 Kotlin 侧自己兜底。
          return null;
      }
    });
  }

  /// 更新急停回调（装配完成后直连 `PhoneWorkerRuntime.cancelAll`）。
  static void setEmergencyStopHandler(VoidCallback? handler) {
    _onEmergencyStop = handler;
  }

  /// 测试用：卸掉注册。
  static void unregisterForTest() {
    const MethodChannel(kPhoneChannelName).setMethodCallHandler(null);
    _hub = null;
    _onEmergencyStop = null;
    _registered = false;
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

/// 走 MethodChannel 的载体实现。
///
/// 通知三工具不在这里：它们的真源是 Dart 侧的 [PhoneNotificationHub]
/// （Kotlin 只上报事实、Dart 决定一切，`08` §8.1 的同一条分工）。
class ChannelPhoneCarrier implements PhoneCarrier {
  ChannelPhoneCarrier({
    MethodChannel? channel,
    required PhoneNotificationHub hub,
  }) : _channel = channel ?? const MethodChannel(kPhoneChannelName),
       _hub = hub;

  final MethodChannel _channel;
  final PhoneNotificationHub _hub;

  /// 一次往返。
  Future<CarrierResult> _call(String method, [Map<String, Object?>? args]) async {
    try {
      final Object? raw = await _channel.invokeMethod<Object?>(method, args);
      if (raw is Map) {
        final Map<String, Object?> map = <String, Object?>{
          for (final MapEntry<Object?, Object?> entry in raw.entries)
            '${entry.key}': entry.value,
        };
        if (map['ok'] == true) {
          final Object? payload = map['payload'];
          return CarrierOk(payload is Map ? _stringKeyed(payload) : const <String, Object?>{});
        }
        final String code = (map['code'] ?? 'carrier_error:unknown').toString();
        final Object? hint = map['hint'];
        return CarrierFailure(code, hint: hint?.toString());
      }
      // 载体回了非映射：这是实现缺陷，仍以稳定码回话（不抛）。
      return const CarrierFailure('carrier_error:bad_result');
    } on MissingPluginException {
      // 原生侧没注册：能力整体缺席。
      return CarrierFailure('carrier_missing:$method');
    } on PlatformException catch (error) {
      // 原生侧主动抛（例如权限被撤后没走返回值分支）。
      final String code = error.code.isEmpty ? 'carrier_error:platform' : error.code;
      return CarrierFailure(code, hint: error.message);
    }
  }

  static Map<String, Object?> _stringKeyed(Map<Object?, Object?> raw) => <String, Object?>{
    for (final MapEntry<Object?, Object?> entry in raw.entries) '${entry.key}': entry.value,
  };

  @override
  Future<CarrierResult> capability(String capability) =>
      _call('capability', <String, Object?>{'capability': capability});

  @override
  Future<CarrierResult> smsList({
    required int limit,
    String? cursor,
    String? since,
  }) => _call('smsList', <String, Object?>{
    'limit': limit,
    'cursor': ?cursor,
    'since': ?since,
  });

  @override
  Future<CarrierResult> smsSearch({
    required String query,
    String? sender,
    String? since,
    String? until,
    required int limit,
  }) => _call('smsSearch', <String, Object?>{
    'query': query,
    'sender': ?sender,
    'since': ?since,
    'until': ?until,
    'limit': limit,
  });

  @override
  Future<CarrierResult> smsReadThread({
    required String threadId,
    required int maxMessages,
  }) => _call('smsReadThread', <String, Object?>{
    'threadId': threadId,
    'maxMessages': maxMessages,
  });

  @override
  Future<CarrierResult> notificationList({
    required int limit,
    String? cursor,
    String? since,
    String? app,
  }) async => CarrierOk(_hub.list(limit: limit, cursor: cursor, since: since, app: app));

  @override
  Future<CarrierResult> notificationApps({
    String? since,
    required bool includeStats,
  }) async => CarrierOk(_hub.apps(since: since, includeStats: includeStats));

  @override
  Future<CarrierResult> notificationStats({
    required String from,
    required String to,
    required String groupBy,
  }) async => CarrierOk(_hub.stats(from: from, to: to, groupBy: groupBy));

  @override
  Future<CarrierResult> notificationCancel(String notificationKey) =>
      _call('notificationCancel', <String, Object?>{'notificationKey': notificationKey});

  @override
  Future<CarrierResult> galleryList({
    required int limit,
    String? cursor,
    String? from,
    String? to,
  }) => _call('galleryList', <String, Object?>{
    'limit': limit,
    'cursor': ?cursor,
    'from': ?from,
    'to': ?to,
  });

  @override
  Future<CarrierResult> galleryRead({
    required String mediaId,
    required bool includeOcr,
    required int maxTextChars,
  }) => _call('galleryRead', <String, Object?>{
    'mediaId': mediaId,
    'includeOcr': includeOcr,
    'maxTextChars': maxTextChars,
  });

  @override
  Future<CarrierResult> gallerySearch({
    required String query,
    String? album,
    String? from,
    String? to,
    required int limit,
  }) => _call('gallerySearch', <String, Object?>{
    'query': query,
    'album': ?album,
    'from': ?from,
    'to': ?to,
    'limit': limit,
  });

  @override
  Future<CarrierResult> fileList({
    required String root,
    String? cursor,
    required int limit,
    List<String>? extensions,
  }) => _call('fileList', <String, Object?>{
    'root': root,
    'cursor': ?cursor,
    'limit': limit,
    if (extensions != null && extensions.isNotEmpty) 'extensions': extensions,
  });

  @override
  Future<CarrierResult> fileRead({
    required String fileId,
    required int maxChars,
    required String encoding,
  }) => _call('fileRead', <String, Object?>{
    'fileId': fileId,
    'maxChars': maxChars,
    'encoding': encoding,
  });

  @override
  Future<CarrierResult> fileBytes({
    required String fileId,
    required int maxBytes,
  }) => _call('fileBytes', <String, Object?>{
    'fileId': fileId,
    'maxBytes': maxBytes,
  });

  @override
  Future<CarrierResult> fileSearch({
    required String query,
    String? root,
    required bool contentSearch,
    required int limit,
  }) => _call('fileSearch', <String, Object?>{
    'query': query,
    'root': ?root,
    'contentSearch': contentSearch,
    'limit': limit,
  });

  @override
  Future<CarrierResult> safTrees() => _call('safTrees');

  @override
  Future<CarrierResult> pickSafTree() => _call('pickSafTree');

  @override
  Future<CarrierResult> forgetSafTree({required String treeId}) =>
      _call('forgetSafTree', <String, Object?>{'treeId': treeId});

  @override
  Future<CarrierResult> screenRead({
    required String detail,
    required bool includeImage,
    required bool background,
    required int maxPages,
  }) => _call('screenRead', <String, Object?>{
    'detail': detail,
    'includeImage': includeImage,
    'background': background,
    'maxPages': maxPages,
  });

  @override
  Future<CarrierResult> screenTap({
    required String screenId,
    String? elementId,
    int? x,
    int? y,
    String? text,
    required bool long,
    required String action,
    int? x2,
    int? y2,
    bool background = false,
    int? displayId,
  }) => _call('screenTap', <String, Object?>{
    'screenId': screenId,
    'elementId': ?elementId,
    'x': ?x,
    'y': ?y,
    'text': ?text,
    'long': long,
    'action': action,
    'x2': ?x2,
    'y2': ?y2,
    if (background) 'background': true,
    'displayId': ?displayId,
  });

  @override
  Future<CarrierResult> screenScroll({
    required String screenId,
    required String direction,
    required int distance,
    String? elementId,
    bool background = false,
    int? displayId,
  }) => _call('screenScroll', <String, Object?>{
    'screenId': screenId,
    'direction': direction,
    'distance': distance,
    'elementId': ?elementId,
    if (background) 'background': true,
    'displayId': ?displayId,
  });

  @override
  Future<CarrierResult> screenKey({
    required String screenId,
    required String key,
    List<String>? modifiers,
    bool background = false,
    int? displayId,
  }) => _call('screenKey', <String, Object?>{
    'screenId': screenId,
    'key': key,
    if (modifiers != null && modifiers.isNotEmpty) 'modifiers': modifiers,
    if (background) 'background': true,
    'displayId': ?displayId,
  });

  @override
  Future<CarrierResult> handoff({
    required String reason,
    required String action,
    required int timeoutMinutes,
  }) => _call('handoff', <String, Object?>{
    'reason': reason,
    'action': action,
    'timeoutMinutes': timeoutMinutes,
  });

  @override
  Future<CarrierResult> appUsageStats({
    required String from,
    required String to,
    String? app,
    required String granularity,
    required int limit,
  }) => _call('appUsageStats', <String, Object?>{
    'from': from,
    'to': to,
    'app': ?app,
    'granularity': granularity,
    'limit': limit,
  });

  @override
  Future<CarrierResult> appForegroundStats({
    required String from,
    required String to,
    required bool includeSessions,
    required int limit,
  }) => _call('appForegroundStats', <String, Object?>{
    'from': from,
    'to': to,
    'includeSessions': includeSessions,
    'limit': limit,
  });

  @override
  Future<CarrierResult> appOpen({
    required String packageName,
    String? activity,
    required bool background,
  }) => _call('appOpen', <String, Object?>{
    'packageName': packageName,
    'activity': ?activity,
    'background': background,
  });

  @override
  Future<CarrierResult> androidShell({
    required String command,
    required int timeoutMs,
  }) => _call('androidShell', <String, Object?>{
    'command': command,
    'timeoutMs': timeoutMs,
  });
}
