part of 'windows_launch.dart';

/// Resolve the local system volume independently of the window, application
/// install path, network name and working directory.
String _localDevice(WindowsStorageHost host) {
  final kernel = DynamicLibrary.open('kernel32.dll');
  final get = kernel
      .lookupFunction<
        Uint32 Function(Pointer<Uint16>, Uint32),
        int Function(Pointer<Uint16>, int)
      >('GetSystemWindowsDirectoryW');
  final allocate = kernel
      .lookupFunction<
        Pointer<Uint16> Function(Uint32, IntPtr),
        Pointer<Uint16> Function(int, int)
      >('LocalAlloc');
  final free = kernel
      .lookupFunction<
        Pointer<Void> Function(Pointer<Uint16>),
        Pointer<Void> Function(Pointer<Uint16>)
      >('LocalFree');
  final path = allocate(0x40, 65536);
  if (path == nullptr) throw const StorageFailure('memory');
  try {
    final size = get(path, 32768);
    if (size < 3 || size >= 32768) throw const StorageFailure('identity');
    return host.volume(String.fromCharCodes(path.asTypedList(size)));
  } finally {
    free(path);
  }
}

Future<void> _codexSelfCheck(
  WindowsNamedPipe control, {
  bool fixture = false,
  bool production = false,
}) async {
  final fixtureAllowed =
      fixture &&
      CodexExecutionPort.selfCheckFixture &&
      !CodexExecutionPort.developmentDiagnosticEnabled;
  if (production ||
      (!CodexExecutionPort.developmentDiagnosticEnabled && !fixtureAllowed)) {
    await _send(control, {'error': 'forbidden'});
    return;
  }
  try {
    final result = await const CodexExecutionPort().localProtocolSelfCheck();
    await _send(control, result.toWire());
  } on Object {
    await _send(control, {'error': 'codex-self-check-failed'});
  }
}

Future<void> _waitForSelfCheck(
  WindowsNamedPipe control, {
  required bool production,
}) async {
  try {
    while (true) {
      final request = await _read(control, const Duration(minutes: 15));
      if (request.length == 1 &&
          request['action'] == CodexExecutionPort.controlMethod) {
        await _codexSelfCheck(
          control,
          fixture: !production,
          production: production,
        );
        continue;
      }
      if (request.length == 1 && request['action'] == 'stop') {
        await _stopped(control);
        return;
      }
      await _send(control, {'error': 'unexpected-request'});
    }
  } on PipeFailure {
    return;
  }
}

/// Stop this channel's idle background when no window control pipe exists.
/// A busy or foreign owner keeps running; exit never kills another process.
Future<void> stopWindowsBackground() async {
  WindowsNamedPipe control;
  try {
    control = await WindowsNamedPipe.connectApplication(
      _scope,
      const Duration(milliseconds: 220),
    );
  } on PipeFailure {
    return;
  }
  try {
    await _send(control, const <String, Object?>{'action': 'stop'});
    await _read(control, const Duration(seconds: 3));
  } on Object {
    /* Best effort; a busy owner remains alive. */
  } finally {
    control.close();
  }
}
