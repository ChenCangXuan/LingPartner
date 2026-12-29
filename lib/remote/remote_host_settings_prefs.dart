/// 从 `SharedPreferences` 读远程电脑配置（单一真源：`RemoteHostSettings`）。
///
/// 与 [RemoteHostSettings] 分开是因为本文件依赖 Flutter 插件：
/// 纯 Dart 的探针脚本（`tool/remote_check.dart`）只 import 前者，
/// 不会把 `dart:ui` 拖进来。
library;

import 'package:flutter/foundation.dart'
    show ErrorDescription, ErrorSummary, FlutterError, kDebugMode, kIsWeb;
import 'package:flutter/services.dart'
    show MissingPluginException, PlatformException, ServicesBinding;
import 'package:shared_preferences/shared_preferences.dart';

import '../core/config/app_edition.dart';
import '../core/config/router_secret_store.dart';
import 'remote_host_settings.dart';
import 'remote_secret_store.dart';

/// 尚未保存选择时使用的个人初始地址。显式清空后保持未配置。
const String kHostedRelayServerOrigin = AppEdition.relay;

RemoteHostSettings? readRemoteHostSettings(
  SharedPreferences prefs, {
  required RouterSecretStore secrets,
}) {
  return RemoteHostSettings.fromValues(
    serverUrl:
        prefs.getString(RemoteHostSettings.kServerUrlKey) ??
        kHostedRelayServerOrigin,
    hostId: prefs.getString(RemoteHostSettings.kHostIdKey),
    deviceName: prefs.getString(RemoteHostSettings.kDeviceNameKey),
    secrets: RouterSecretStoreAdapter(secrets),
  );
}

/// 写配置。只写非敏感项；凭据一律不进这里，全应用共享单一 serverUrl 真源。
Future<void> writeRemoteHostSettings(
  SharedPreferences prefs, {
  required String serverUrl,
  String? hostId,
  String? deviceName,
}) {
  _explicitHostIntent++;
  return _hostPreferenceWrite(() async {
    final previous = prefs.getString(RemoteHostSettings.kServerUrlKey);
    final changed = previous != null && previous != serverUrl;
    if (changed || serverUrl.isEmpty || hostId == null || hostId.isEmpty) {
      await prefs.remove(RemoteHostSettings.kHostIdKey);
    } else {
      await prefs.setString(RemoteHostSettings.kHostIdKey, hostId);
    }
    if (!await prefs.setString(RemoteHostSettings.kServerUrlKey, serverUrl)) {
      throw StateError('无法保存远控服务器地址');
    }
    if (deviceName != null && deviceName.isNotEmpty) {
      await prefs.setString(RemoteHostSettings.kDeviceNameKey, deviceName);
    }
  });
}

/// Serializes only local preference writes. A new explicit identity intent
/// invalidates an older automatic choice immediately, even before its I/O.
Future<void>? _hostPreferencesTail;
int _explicitHostIntent = 0;

Future<T> _hostPreferenceWrite<T>(Future<T> Function() action) {
  final previous = _hostPreferencesTail;
  final result = previous == null
      ? Future<T>.microtask(action)
      : previous.then((_) => action());
  late final Future<void> turn;
  void clearTail() {
    if (identical(_hostPreferencesTail, turn)) _hostPreferencesTail = null;
  }
  turn = result.then<void>(
    (_) => clearTail(),
    onError: (Object _, StackTrace _) => clearTail(),
  );
  _hostPreferencesTail = turn;
  return result;
}

bool _reportsMissingServicesBinding(FlutterError error) {
  final parts = error.diagnostics;
  return parts.length >= 2 &&
      parts[0] is ErrorSummary &&
      parts[0].toDescription() == 'Binding has not yet been initialized.' &&
      parts[1] is ErrorDescription &&
      parts[1].toDescription() ==
          'The "instance" getter on the ServicesBinding binding mixin is '
              'only available once that binding has been initialized.';
}

bool _isMissingServicesBinding(FlutterError error) {
  if (!kDebugMode ||
      (!kIsWeb && ServicesBinding.rootIsolateToken == null) ||
      !_reportsMissingServicesBinding(error)) {
    return false;
  }
  // Confirm the getter itself fails. Do not hide a FlutterError from the
  // preferences plugin or a different binding failure.
  try {
    final ServicesBinding _ = ServicesBinding.instance;
  } on FlutterError catch (bindingError) {
    return _reportsMissingServicesBinding(bindingError);
  }
  return false;
}

enum RemoteDefaultRemember { written, unavailable, superseded }

/// Evidence captured before any asynchronous account/host resolution.
class RemoteDefaultHostPreferences {
  RemoteDefaultHostPreferences._(this._prefs, this._intent)
    : rawServer = _prefs.getString(RemoteHostSettings.kServerUrlKey),
      rawHost = _prefs.getString(RemoteHostSettings.kHostIdKey);

  final SharedPreferences _prefs;
  final int _intent;
  final String? rawServer;
  final String? rawHost;

  static Future<RemoteDefaultHostPreferences> capture() {
    final intent = _explicitHostIntent;
    // Enqueue at the time of opening, not after SharedPreferences wakes up.
    // The snapshot is ordered against auto writes as well as explicit writes.
    return _hostPreferenceWrite(() async {
      final prefs = await SharedPreferences.getInstance();
      return RemoteDefaultHostPreferences._(prefs, intent);
    });
  }

  // Only legacy, automatic connection can proceed without disk preferences.
  // The explicit-intent revision is still captured before waiting for storage.
  static ({
    Future<RemoteDefaultHostPreferences?> snapshot,
    bool Function() intentIsCurrent,
  }) captureForAutomaticConnection() {
    final intent = _explicitHostIntent;
    return (
      snapshot: _hostPreferenceWrite(() async {
        final SharedPreferences prefs;
        try {
          prefs = await SharedPreferences.getInstance();
        } on MissingPluginException {
          return null;
        } on PlatformException {
          return null;
        } on FlutterError catch (error) {
          // Read first: a caller may already have a usable in-memory store
          // without a ServicesBinding.
          if (!_isMissingServicesBinding(error)) {
            rethrow;
          }
          return null;
        }
        return RemoteDefaultHostPreferences._(prefs, intent);
      }),
      intentIsCurrent: () => _explicitHostIntent == intent,
    );
  }

  bool matchesServer(Uri expected) {
    final raw = rawServer;
    if (raw == null) return true;
    final parsed = Uri.tryParse(raw);
    return parsed != null &&
        parsed.hasAuthority &&
        (parsed.scheme == 'http' || parsed.scheme == 'https') &&
        parsed.origin == expected.origin;
  }

  bool current({String? committedHost}) =>
      _explicitHostIntent == _intent &&
      _prefs.getString(RemoteHostSettings.kServerUrlKey) == rawServer &&
      _prefs.getString(RemoteHostSettings.kHostIdKey) ==
          (committedHost ?? rawHost);

  Future<RemoteDefaultRemember> remember(
    String id, {
    required bool Function() stillCurrent,
  }) => _hostPreferenceWrite(() async {
    if (!current() || !stillCurrent()) return RemoteDefaultRemember.superseded;
    var saved = false;
    try {
      saved = await _prefs.setString(RemoteHostSettings.kHostIdKey, id);
    } on Object {
      // The local API may optimistically cache the value even on failure.
    }
    if (!stillCurrent() ||
        !(current(committedHost: id) || (!saved && current()))) {
      return RemoteDefaultRemember.superseded;
    }
    return saved
        ? RemoteDefaultRemember.written
        : RemoteDefaultRemember.unavailable;
  });
}

/// Used by the settings chooser and the legacy public explicit setter.
Future<void> writeExplicitRemoteDefaultHost(
  SharedPreferences? prefs,
  String id,
) {
  _explicitHostIntent++;
  return _hostPreferenceWrite(() async {
    final storage = prefs ?? await SharedPreferences.getInstance();
    if (!await storage.setString(RemoteHostSettings.kHostIdKey, id)) {
      throw StateError('无法保存默认远控电脑');
    }
  });
}
