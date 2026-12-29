import 'dart:async';

import 'package:flutter/foundation.dart';

import 'diagnostic_event.dart';
import 'diagnostic_store.dart';

/// Keep platform error propagation intact. No exception text, console output
/// or native dump enters a diagnostics package.
Future<void> startDesktopDiagnostics({required bool background}) async {
  await DiagnosticJournal.start(windows: true, background: background);
  final flutter = FlutterError.onError;
  FlutterError.onError = (details) {
    DiagnosticJournal.record(DiagnosticArea.ui, DiagnosticState.fail);
    flutter?.call(details);
  };
  final old = PlatformDispatcher.instance.onError;
  PlatformDispatcher.instance.onError = (error, stack) {
    DiagnosticJournal.record(DiagnosticArea.app, DiagnosticState.crash);
    return old?.call(error, stack) ?? false;
  };
}

Future<void> flushDesktopDiagnostics() async {
  try {
    await DiagnosticJournal.current?.flush().timeout(
      const Duration(seconds: 1),
    );
  } on Object {
    // A slow disk must not keep an exiting background engine alive.
  }
}
