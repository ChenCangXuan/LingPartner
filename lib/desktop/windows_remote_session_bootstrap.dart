import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../app/runtime/remote_session_bootstrap.dart'
    as remote_session_bootstrap;
import '../core/providers/app_providers.dart' show SharedPreferencesCache;

/// Retain the locally saved tool identity. Opening a window never dials a host.
Future<void> bootstrapWindowsRemoteSession() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    SharedPreferencesCache.instance = await SharedPreferences.getInstance();
  } on Object catch (error) {
    SharedPreferencesCache.instance = null;
    debugPrint('[windows] remote settings unavailable: ${error.runtimeType}');
  }
  remote_session_bootstrap.assembleRemoteSessionPort();
}
