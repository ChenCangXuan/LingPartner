import 'dart:ui' show FlutterView, PlatformDispatcher;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'companion/desktop_tray_alert.dart';

/// Native desktop shell boundary: tray, close-to-tray, startup and instance.
abstract interface class DesktopShellPlatform {
  Future<bool> claimSingleInstance(String channel);
  Future<Map<String, Object?>> getState();
  Future<void> setCloseToTray(bool enabled);
  Future<void> setPaused(bool paused);
  Future<bool> setStartup(bool enabled);
  Future<void> exitApp();
  void setEventHandler(
    Future<void> Function(String method, Object? arguments)? handler,
  );
}

enum DesktopWindowCommand { minimizeWindow, toggleMaximizeWindow, closeWindow }

final class MethodChannelDesktopShellPlatform implements DesktopShellPlatform {
  const MethodChannelDesktopShellPlatform([
    this._channel = const MethodChannel('dshpartner/desktop_shell'),
  ]);

  final MethodChannel _channel;

  Future<void> configureFrame(int logicalExtent) =>
      _channel.invokeMethod<void>('configureFrame', logicalExtent);

  Future<void> placeToolbar(int offset, int directoryStart) async {
    try {
      await _channel.invokeMethod<void>('placeToolbar', <int>[
        offset,
        directoryStart,
      ]);
    } on MissingPluginException {
      // Widget tests or an embedded view can run without a native frame.
    }
  }

  Future<void> windowCommand(DesktopWindowCommand command) =>
      _channel.invokeMethod<void>(command.name);

  @override
  void setEventHandler(
    Future<void> Function(String method, Object? arguments)? handler,
  ) {
    if (handler == null) {
      _channel.setMethodCallHandler(null);
      return;
    }
    _channel.setMethodCallHandler((MethodCall call) async {
      await handler(call.method, call.arguments);
    });
  }

  @override
  Future<bool> claimSingleInstance(String channel) async {
    try {
      return await _channel.invokeMethod<bool>(
            'claimSingleInstance',
            <String, Object?>{'channel': channel},
          ) ??
          true;
    } on MissingPluginException {
      return true;
    }
  }

  @override
  Future<Map<String, Object?>> getState() async {
    try {
      final Map<Object?, Object?>? raw = await _channel
          .invokeMethod<Map<Object?, Object?>>('getState');
      if (raw == null) return const <String, Object?>{};
      return <String, Object?>{
        for (final MapEntry<Object?, Object?> entry in raw.entries)
          if (entry.key is String) entry.key as String: entry.value,
      };
    } on MissingPluginException {
      return const <String, Object?>{};
    }
  }

  @override
  Future<void> setCloseToTray(bool enabled) async {
    try {
      await _channel.invokeMethod<void>('setCloseToTray', <String, Object?>{
        'enabled': enabled,
      });
    } on MissingPluginException {
      /* Running without the Windows shell host. */
    }
  }

  @override
  Future<void> setPaused(bool paused) async {
    try {
      await _channel.invokeMethod<void>('setPaused', <String, Object?>{
        'paused': paused,
      });
    } on MissingPluginException {
      /* Running without the Windows shell host. */
    }
  }

  @override
  Future<bool> setStartup(bool enabled) async {
    try {
      return await _channel.invokeMethod<bool>('setStartup', <String, Object?>{
            'enabled': enabled,
          }) ??
          enabled;
    } on MissingPluginException {
      return enabled;
    }
  }

  @override
  Future<void> exitApp() async {
    try {
      await _channel.invokeMethod<void>('exitApp');
    } on MissingPluginException {
      /* Running without the Windows shell host. */
    }
  }
}

enum DesktopAlertDestination { reminder, conversation }

typedef DesktopAlertAction = VoidCallback? Function(DesktopAlertDestination);

/// Pure state machine for tray commands, pause intent and graceful exit.
final class DesktopShellController extends ChangeNotifier {
  DesktopShellController({
    required this.platform,
    required this.channel,
    FlutterView? Function(int)? viewById,
  }) : viewById =
           viewById ?? ((id) => PlatformDispatcher.instance.view(id: id));

  final FlutterView? Function(int) viewById;

  final DesktopShellPlatform platform;
  final String channel;

  bool _initialized = false;
  bool _maximized = false;
  bool _maximizeHovered = false;
  bool _maximizePressed = false;
  bool _closeToTray = true;
  bool _pausedNewWork = false;
  bool _startupEnabled = false;
  bool _quitting = false;
  bool _pauseSyncPending = false;
  int _openWorkRequests = 0;
  int _restoreCount = 0;
  String? _lastEvent;
  String? _syncError;

  Future<bool> Function()? canQuit;
  Future<void> Function()? onQuitRequested;
  Future<void> Function(bool paused)? onPauseChanged;
  void Function()? onOpenWork;

  DesktopAlertAction? _prepareAlert;
  VoidCallback? _openAlert;

  DesktopAlertAction? get prepareAlert => _prepareAlert;
  set prepareAlert(DesktopAlertAction? prepare) {
    _openAlert = null;
    _prepareAlert = prepare;
  }

  void Function()? onDirectory;
  void Function()? onSearch;
  VoidCallback? onQuickChat, onQuickChatHidden;
  Future<void> Function(List<String>)? onQuickChatFiles;
  void Function()? onDevices;
  final directoryExpanded = ValueNotifier<bool>(true);
  final directoryName = ValueNotifier<String?>('伙伴目录');

  bool get initialized => _initialized;
  bool get maximized => _maximized;
  bool get maximizeHovered => _maximizeHovered;
  bool get maximizePressed => _maximizePressed;
  bool get closeToTray => _closeToTray;
  bool get pausedNewWork => _pausedNewWork;
  bool get startupEnabled => _startupEnabled;
  bool get quitting => _quitting;
  bool get pauseSyncPending => _pauseSyncPending;
  int get openWorkRequests => _openWorkRequests;
  int get restoreCount => _restoreCount;
  String? get lastEvent => _lastEvent;
  String? get syncError => _syncError;

  Future<bool> initialize() async {
    if (_initialized) return true;
    platform.setEventHandler(_onNativeEvent);
    final bool claimed = await platform.claimSingleInstance(channel);
    if (!claimed) return false;
    final Map<String, Object?> state = await platform.getState();
    _maximized = state['maximized'] == true;
    _closeToTray = state['closeToTray'] is bool
        ? state['closeToTray'] as bool
        : true;
    _pausedNewWork = state['paused'] is bool ? state['paused'] as bool : false;
    _startupEnabled = state['startupEnabled'] is bool
        ? state['startupEnabled'] as bool
        : false;
    _initialized = true;
    await platform.setCloseToTray(_closeToTray);
    await platform.setPaused(_pausedNewWork);
    notifyListeners();
    return true;
  }

  Future<void> setCloseToTray(bool enabled) async {
    if (_closeToTray == enabled) return;
    _closeToTray = enabled;
    notifyListeners();
    await platform.setCloseToTray(enabled);
  }

  Future<void> setPausedNewWork(bool paused, {bool fromNative = false}) async {
    final bool changed = _pausedNewWork != paused;
    _pausedNewWork = paused;
    if (paused) _openAlert = null;
    _syncError = null;
    if (changed) notifyListeners();
    if (!fromNative) await platform.setPaused(paused);
    final Future<void> Function(bool paused)? sync = onPauseChanged;
    if (sync == null) return;
    try {
      await sync(paused);
      _pauseSyncPending = false;
    } on Object catch (error) {
      _pauseSyncPending = true;
      _syncError = error.toString();
    }
    notifyListeners();
  }

  Future<bool> setStartup(bool enabled) async {
    final bool previous = _startupEnabled;
    _startupEnabled = enabled;
    notifyListeners();
    try {
      final bool actual = await platform.setStartup(enabled);
      _startupEnabled = actual;
      notifyListeners();
      return actual;
    } on Object {
      _startupEnabled = previous;
      notifyListeners();
      rethrow;
    }
  }

  Future<void> handleQuit() async {
    if (_quitting) return;
    _quitting = true;
    _openAlert = null;
    notifyListeners();
    try {
      if (await canQuit?.call() == false) {
        _quitting = false;
        notifyListeners();
        return;
      }
      await onQuitRequested?.call();
      await platform.exitApp();
    } on Object {
      _syncError = '无法退出后台，请稍后重试。';
      _quitting = false;
      notifyListeners();
    }
  }

  Future<void> _onNativeEvent(String method, Object? arguments) async {
    _lastEvent = method;
    switch (method) {
      case 'onQuickChatFiles' when arguments is List:
        if (!_quitting) {
          await onQuickChatFiles?.call(arguments.whereType<String>().toList());
        }
        break;
      case 'onQuickChatHidden':
        onQuickChatHidden?.call();
        break;
      case 'onQuickChat':
        if (!_quitting) onQuickChat?.call();
        break;
      case 'onMaximized' when arguments is bool:
        _maximized = arguments;
        notifyListeners();
        break;
      case 'onMaximizeHover' when arguments is bool:
        _maximizeHovered = arguments;
        notifyListeners();
        break;
      case 'onMaximizePress' when arguments is bool:
        _maximizePressed = arguments;
        notifyListeners();
        break;
      case 'onOpenWork':
        _openWorkRequests++;
        onOpenWork?.call();
        notifyListeners();
        break;
      case 'onPauseChanged':
        if (arguments is bool) {
          await setPausedNewWork(arguments, fromNative: true);
        }
        break;
      case 'onStartupChanged':
        if (arguments is bool) {
          _startupEnabled = arguments;
          notifyListeners();
        }
        break;
      case 'onQuitRequested':
        await handleQuit();
        break;
      case 'onTrayAlertAccepted':
        // Refused attempts (including the tray rate limit) never replace
        // the destination of a balloon that Windows already accepted.
        if (_quitting || _pausedNewWork) return;
        final destination = switch (arguments) {
          DesktopTrayAlert.general => DesktopAlertDestination.reminder,
          DesktopTrayAlert.reply ||
          DesktopTrayAlert.confirmation ||
          DesktopTrayAlert.completed => DesktopAlertDestination.conversation,
          _ => null,
        };
        _openAlert = destination == null
            ? null
            : _prepareAlert?.call(destination);
        break;
      case 'onRestored':
        _restoreCount++;
        final open = _openAlert;
        _openAlert = null;
        if (arguments == true && !_quitting && !_pausedNewWork) open?.call();
        notifyListeners();
        break;
    }
  }

  @override
  void dispose() {
    prepareAlert = null;
    directoryExpanded.dispose();
    directoryName.dispose();
    platform.setEventHandler(null);
    super.dispose();
  }
}
