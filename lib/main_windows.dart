import 'dart:ffi';
import 'dart:io';

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/widgets.dart';

import 'core/diagnostics/diagnostic_runtime.dart';
import 'core/diagnostics/diagnostic_event.dart';
import 'core/diagnostics/diagnostic_store.dart';
import 'desktop/desktop_smoke.dart';
import 'desktop/desktop_channel_smoke.dart';
import 'desktop/companion/desktop_live_session.dart';
import 'desktop/desktop_appearance.dart';
import 'desktop/desktop_shell.dart';
import 'desktop/desktop_window.dart';
import 'desktop/desktop_data_startup.dart';
import 'desktop/desktop_window_frame.dart';
import 'desktop/windows_launch.dart';

Future<void> main(List<String> arguments) async {
  if (!Platform.isWindows) throw UnsupportedError('Windows required');
  if (arguments.isEmpty) {
    WidgetsFlutterBinding.ensureInitialized();
    await startDesktopDiagnostics(background: false);
    const platform = MethodChannelDesktopShellPlatform();
    final DesktopShellController shell = DesktopShellController(
      platform: platform,
      channel: desktopChannel.name,
    );
    if (!await shell.initialize()) {
      await shell.platform.exitApp();
      return;
    }
    await platform.configureFrame(DesktopWindowFrame.extent.toInt());
    await loadWindowsAppearance();
    DiagnosticJournal.record(DiagnosticArea.app, DiagnosticState.ok);
    runApp(
      DesktopWindowFrame(
        shell: shell,
        onCommand: platform.windowCommand,
        child: DesktopWindow(
          shell: shell,
          live: DesktopLiveSession.windows(),
          dataStartup: DesktopDataStartup.windows(),
        ),
      ),
    );
    return;
  }

  // Only the native runner supplies its own message thread. Never turn
  // a background startup error into a visible error window.
  final smokeWindow = kDebugMode && arguments.first == '--ling-smoke-window';
  if (arguments.length != (smokeWindow ? 4 : 2)) exit(2);
  final thread = int.tryParse(arguments.last);
  if (thread == null || thread <= 0) exit(2);
  var result = 0;
  try {
    if (arguments.first == '--ling-background') {
      WidgetsFlutterBinding.ensureInitialized();
      await startDesktopDiagnostics(background: true);
      await runWindowsBackground();
      await flushDesktopDiagnostics();
    } else if (kDebugMode && arguments.first == '--ling-smoke') {
      WidgetsFlutterBinding.ensureInitialized();
      await verifyDesktopDataChannel().timeout(const Duration(seconds: 14));
      await runDesktopSmoke(separateClients: true)
          .timeout(const Duration(seconds: 70));
    } else if (smokeWindow) {
      await runSmokeWindow(
        arguments[1],
        int.parse(arguments[2]),
      ).timeout(const Duration(seconds: 20));
    } else {
      result = 2;
    }
  } on Object catch (error, stack) {
    DiagnosticJournal.record(DiagnosticArea.app, DiagnosticState.crash);
    await flushDesktopDiagnostics();
    stderr.writeln('Startup failed: ${error.runtimeType}');
    if (kDebugMode && arguments.first.startsWith('--ling-smoke')) {
      stderr.writeln(stack);
    }
    result = 1;
  }
  final post = DynamicLibrary.open('user32.dll')
      .lookupFunction<
        Int32 Function(Uint32, Uint32, UintPtr, IntPtr),
        int Function(int, int, int, int)
      >('PostThreadMessageW');
  if (post(thread, 0x0012, result, 0) == 0) exit(result);
}
