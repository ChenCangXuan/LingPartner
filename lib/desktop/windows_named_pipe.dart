import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'windows_storage_host.dart';

typedef _Handle = Pointer<Void>;
typedef _Text = Pointer<Uint16>;
typedef _Dword = Pointer<Uint32>;

final class _Attributes extends Struct {
  @Uint32()
  external int length;
  external _Handle descriptor;
  @Int32()
  external int inherit;
}

final _kernel = DynamicLibrary.open('kernel32.dll');
final _adv = DynamicLibrary.open('advapi32.dll');
final _alloc = _kernel
    .lookupFunction<
      _Handle Function(Uint32, IntPtr),
      _Handle Function(int, int)
    >('LocalAlloc');
final _free = _kernel
    .lookupFunction<_Handle Function(_Handle), _Handle Function(_Handle)>(
      'LocalFree',
    );
final _close = _kernel
    .lookupFunction<Int32 Function(_Handle), int Function(_Handle)>(
      'CloseHandle',
    );
final _error = _kernel.lookupFunction<Uint32 Function(), int Function()>(
  'GetLastError',
  isLeaf: true,
);
final _disconnect = _kernel
    .lookupFunction<Int32 Function(_Handle), int Function(_Handle)>(
      'DisconnectNamedPipe',
    );
final _connect = _kernel
    .lookupFunction<
      Int32 Function(_Handle, _Handle),
      int Function(_Handle, _Handle)
    >('ConnectNamedPipe', isLeaf: true);
final _peek = _kernel
    .lookupFunction<
      Int32 Function(_Handle, _Handle, Uint32, _Handle, _Dword, _Handle),
      int Function(_Handle, _Handle, int, _Handle, _Dword, _Handle)
    >('PeekNamedPipe', isLeaf: true);
final _read = _kernel
    .lookupFunction<
      Int32 Function(_Handle, _Handle, Uint32, _Dword, _Handle),
      int Function(_Handle, _Handle, int, _Dword, _Handle)
    >('ReadFile', isLeaf: true);
final _write = _kernel
    .lookupFunction<
      Int32 Function(_Handle, _Handle, Uint32, _Dword, _Handle),
      int Function(_Handle, _Handle, int, _Dword, _Handle)
    >('WriteFile', isLeaf: true);

enum PipeFailure implements Exception {
  denied,
  busy,
  closed,
  timeout,
  unavailable,
}

final class _Scratch {
  final blocks = <_Handle>[];

  _Handle take(int bytes) {
    final ptr = _alloc(0x40, bytes);
    if (ptr == nullptr) throw PipeFailure.unavailable;
    blocks.add(ptr);
    return ptr;
  }

  _Text text(String value) {
    final ptr = take(2 * (value.length + 1)).cast<Uint16>();
    ptr.asTypedList(value.length).setAll(0, value.codeUnits);
    return ptr;
  }

  void release() {
    for (final ptr in blocks.reversed) {
      _free(ptr);
    }
  }
}

T _using<T>(T Function(_Scratch) body) {
  final memory = _Scratch();
  try {
    return body(memory);
  } finally {
    memory.release();
  }
}

bool _valid(_Handle value) => value != nullptr && value.address != -1;

// An asserted SID/PID in a JSON hello is not proof of identity. Compare the
// peer process token with the current token before accepting any payload.
bool _sameUser(int processId, {required bool sameApplication}) => _using((
  memory,
) {
  final open = _kernel
      .lookupFunction<
        _Handle Function(Uint32, Int32, Uint32),
        _Handle Function(int, int, int)
      >('OpenProcess');
  final token = _adv
      .lookupFunction<
        Int32 Function(_Handle, Uint32, Pointer<_Handle>),
        int Function(_Handle, int, Pointer<_Handle>)
      >('OpenProcessToken');
  final info = _adv
      .lookupFunction<
        Int32 Function(_Handle, Uint32, _Handle, Uint32, _Dword),
        int Function(_Handle, int, _Handle, int, _Dword)
      >('GetTokenInformation');
  final equal = _adv
      .lookupFunction<
        Int32 Function(_Handle, _Handle),
        int Function(_Handle, _Handle)
      >('EqualSid');
  final process = open(0x1000, 0, processId);
  if (!_valid(process)) return false;
  final out = memory.take(sizeOf<IntPtr>()).cast<_Handle>();
  try {
    if (sameApplication) {
      final image = _kernel
          .lookupFunction<
            Int32 Function(_Handle, Uint32, _Text, _Dword),
            int Function(_Handle, int, _Text, _Dword)
          >('QueryFullProcessImageNameW');
      final size = memory.take(4).cast<Uint32>()..value = 32768;
      final path = memory.take(size.value * 2).cast<Uint16>();
      if (image(process, 0, path, size) == 0) return false;
      final actual = String.fromCharCodes(path.asTypedList(size.value));
      size.value = 32768;
      if (image(Pointer<Void>.fromAddress(-1), 0, path, size) == 0 ||
          actual != String.fromCharCodes(path.asTypedList(size.value))) {
        return false;
      }
    }
    if (token(process, 8, out) == 0) return false;
    final current = memory.take(1024);
    final other = memory.take(1024);
    final size = memory.take(4).cast<Uint32>();
    return info(Pointer<Void>.fromAddress(-4), 1, current, 1024, size) != 0 &&
        info(out.value, 1, other, 1024, size) != 0 &&
        equal(current.cast<_Handle>().value, other.cast<_Handle>().value) != 0;
  } finally {
    if (_valid(out.value)) _close(out.value);
    _close(process);
  }
});

/// A single, non-inheritable local pipe. PIPE_NOWAIT avoids a blocking native
/// call on the Dart isolate. No FlushFileBuffers wait on an untrusted reader.
final class WindowsNamedPipe {
  WindowsNamedPipe._(this._handle, this._server, [this._address]);

  // Keep duplicate listeners in this isolate deterministic. Windows still
  // enforces FIRST_PIPE_INSTANCE across isolates and other processes.
  static final _listeners = <String>{};
  final String? _address;
  static const maxBytes = 64 * 1024;
  static const _chunk = 16384;
  final _Handle _handle;
  final bool _server;
  bool _closed = false;
  int? _peerPid;
  int get peerPid => _peerPid ?? (throw PipeFailure.denied);

  static String _path(String scope, String user) {
    final token = sha256.convert(utf8.encode(jsonEncode([user, scope])));
    return r'\\.\pipe\LingPartner-' + token.toString();
  }

  factory WindowsNamedPipe.listen(String scope) => _using((memory) {
    final user = WindowsStorageHost().userId;
    final address = _path(scope, user);
    if (_listeners.contains(address)) throw PipeFailure.busy;
    // Resolve GetLastError before a failed native call needs its value.
    _error();
    final security = _adv
        .lookupFunction<
          Int32 Function(_Text, Uint32, Pointer<_Handle>, _Handle),
          int Function(_Text, int, Pointer<_Handle>, _Handle)
        >('ConvertStringSecurityDescriptorToSecurityDescriptorW');
    final create = _kernel
        .lookupFunction<
          _Handle Function(
            _Text,
            Uint32,
            Uint32,
            Uint32,
            Uint32,
            Uint32,
            Uint32,
            Pointer<_Attributes>,
          ),
          _Handle Function(
            _Text,
            int,
            int,
            int,
            int,
            int,
            int,
            Pointer<_Attributes>,
          )
        >('CreateNamedPipeW', isLeaf: true);
    // Read and write data/attributes, excluding FILE_CREATE_PIPE_INSTANCE.
    final descriptor = memory.take(sizeOf<IntPtr>()).cast<_Handle>();
    if (security(
          memory.text('D:P(A;;0x00120183;;;$user)'),
          1,
          descriptor,
          nullptr,
        ) ==
        0) {
      throw PipeFailure.denied;
    }
    memory.blocks.add(descriptor.value);
    final attrs = memory.take(sizeOf<_Attributes>()).cast<_Attributes>();
    attrs.ref
      ..length = sizeOf<_Attributes>()
      ..descriptor = descriptor.value;
    // DUPLEX | FIRST_PIPE_INSTANCE, NOWAIT | REJECT_REMOTE_CLIENTS.
    final handle = create(
      memory.text(address),
      0x80003,
      9,
      1,
      maxBytes,
      maxBytes,
      0,
      attrs,
    );
    final code = _error();
    if (!_valid(handle)) {
      if (code == 5 || code == 231) throw PipeFailure.busy;
      throw PipeFailure.unavailable;
    }
    _listeners.add(address);
    return WindowsNamedPipe._(handle, true, address);
  });

  static Future<WindowsNamedPipe> connect(
    String scope,
    int serverPid,
    Duration timeout,
  ) => _openClient(scope, serverPid, timeout);

  /// Bootstrap only. The OS provides the PID and executable path. Subsequent
  /// business connections pin this PID and a fresh per-window identity.
  static Future<WindowsNamedPipe> connectApplication(
    String scope,
    Duration timeout,
  ) => _openClient(scope, null, timeout);

  static Future<WindowsNamedPipe> _openClient(
    String scope,
    int? serverPid,
    Duration timeout,
  ) async {
    final address = _path(scope, WindowsStorageHost().userId);
    _error();
    final clock = Stopwatch()..start();
    while (true) {
      final pipe = _using((memory) {
        final open = _kernel
            .lookupFunction<
              _Handle Function(
                _Text,
                Uint32,
                Uint32,
                _Handle,
                Uint32,
                Uint32,
                _Handle,
              ),
              _Handle Function(_Text, int, int, _Handle, int, int, _Handle)
            >('CreateFileW', isLeaf: true);
        final set = _kernel
            .lookupFunction<
              Int32 Function(_Handle, _Dword, _Handle, _Handle),
              int Function(_Handle, _Dword, _Handle, _Handle)
            >('SetNamedPipeHandleState');
        // SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION. The server may
        // identify this peer, never impersonate it to open unrelated files.
        final h = open(
          memory.text(address),
          0x00120183,
          0,
          nullptr,
          3,
          0x110000,
          nullptr,
        );
        final status = _error();
        if (!_valid(h)) {
          if (status == 5) throw PipeFailure.denied;
          // One instance. Allow the previous peer to finish disconnecting.
          // A missing error code still requires a fresh, validated handle.
          if (const {0, 2, 109, 231, 232, 233, 536}.contains(status)) {
            return null;
          }
          throw PipeFailure.unavailable;
        }
        final mode = memory.take(4).cast<Uint32>()..value = 1;
        final client = WindowsNamedPipe._(h, false);
        if (set(h, mode, nullptr, nullptr) == 0 || !client._peer(serverPid)) {
          client.close();
          throw PipeFailure.denied;
        }
        return client;
      });
      if (pipe != null) return pipe;
      if (clock.elapsed >= timeout) throw PipeFailure.timeout;
      await Future<void>.delayed(const Duration(milliseconds: 12));
    }
  }

  bool _peer(int? expected) => _using((memory) {
    final remote = _kernel
        .lookupFunction<
          Int32 Function(_Handle, _Dword),
          int Function(_Handle, _Dword)
        >(
          _server
              ? 'GetNamedPipeClientProcessId'
              : 'GetNamedPipeServerProcessId',
        );
    final actual = memory.take(4).cast<Uint32>();
    if (remote(_handle, actual) == 0 ||
        actual.value == 0 ||
        (expected != null && actual.value != expected) ||
        !_sameUser(actual.value, sameApplication: expected == null)) {
      return false;
    }
    _peerPid = actual.value;
    return true;
  });

  Future<void> accept(int clientPid) => _accept(clientPid);
  Future<void> acceptApplication() => _accept(null);

  Future<void> _accept(int? clientPid) async {
    if (!_server) throw PipeFailure.denied;
    while (!_closed) {
      final ok = _connect(_handle, nullptr) != 0;
      final status = ok ? 0 : _error();
      if (status == 535) {
        if (!_peer(clientPid)) throw PipeFailure.denied;
        return;
      }
      if (status == 232 || status == 109 || status == 233) {
        disconnect();
      } else if (status != 536 && status != 0 && !ok) {
        throw PipeFailure.unavailable;
      }
      await Future<void>.delayed(const Duration(milliseconds: 15));
    }
    throw PipeFailure.closed;
  }

  Future<Uint8List> readExact(int size, Duration? timeout) async {
    if (size < 1 || size > maxBytes) throw PipeFailure.denied;
    final data = Uint8List(size);
    await _transfer(data, timeout, writing: false);
    return data;
  }

  Future<void> write(Uint8List data, Duration timeout) =>
      _transfer(data, timeout, writing: true);

  Future<void> _transfer(
    Uint8List data,
    Duration? timeout, {
    required bool writing,
  }) async {
    if (data.isEmpty || data.length > maxBytes + 4) throw PipeFailure.denied;
    final memory = _Scratch();
    try {
      final buffer = memory.take(_chunk);
      final count = memory.take(4).cast<Uint32>();
      final clock = Stopwatch()..start();
      var offset = 0;
      while (offset < data.length) {
        if (_closed) throw PipeFailure.closed;
        // A window control pipe has a peer for its entire lifetime. Wait
        // indefinitely for the next request header, still detecting close
        // and still bounding an incomplete header once the first bytes arrive.
        if (timeout == null) {
          if (offset > 0 && clock.elapsed >= const Duration(seconds: 10)) {
            throw PipeFailure.timeout;
          }
        } else if (clock.elapsed >= timeout) {
          throw PipeFailure.timeout;
        }
        final length = (data.length - offset).clamp(1, _chunk);
        final bytes = buffer.cast<Uint8>().asTypedList(length);
        if (writing) bytes.setRange(0, length, data, offset);
        count.value = 0;
        // Nonblocking ReadFile signals both no data and disconnection with
        // false. Peek reports readiness directly without a second FFI call
        // to retrieve the thread's last error. There is only one reader.
        if (!writing) {
          if (_peek(_handle, nullptr, 0, nullptr, count, nullptr) == 0) {
            throw PipeFailure.closed;
          }
          if (count.value == 0) {
            await Future<void>.delayed(
              timeout == null || timeout > const Duration(minutes: 1)
                  ? const Duration(milliseconds: 60)
                  : const Duration(milliseconds: 4),
            );
            continue;
          }
        }
        final ok = (writing ? _write : _read)(
          _handle,
          buffer,
          length,
          count,
          nullptr,
        );
        if (ok == 0) throw PipeFailure.closed;
        final n = count.value;
        if (n == 0) {
          await Future<void>.delayed(
            timeout == null || timeout > const Duration(minutes: 1)
                ? const Duration(milliseconds: 60)
                : const Duration(milliseconds: 4),
          );
          continue;
        }
        if (!writing) data.setRange(offset, offset + n, bytes);
        if (offset == 0 && timeout == null) clock.reset();
        offset += n;
      }
    } finally {
      memory.release();
    }
  }

  void disconnect() {
    _peerPid = null;
    if (_server && !_closed) _disconnect(_handle);
  }

  void close() {
    if (_closed) return;
    disconnect();
    _closed = true;
    _close(_handle);
    if (_server) _listeners.remove(_address);
  }
}
