import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import '../executors/work_tool_port.dart';

part 'desktop_dsh_windows.dart';

abstract interface class DesktopDshLauncher {
  Future<String?> discover();
  Future<DesktopDshInstance> start({
    required String revision,
    required String directory,
    Future<void>? cancelled,
  });
}

abstract interface class DesktopDshInstance {
  String get address;
  bool get running;
  Future<void> get exited;
  Future<void> stop();
}

const _failed = WorkToolFailure('本机 DSH 启动失败，请检查安装后重试。');
const _changed = WorkToolFailure('本机 DSH 已变化，请重新检测并授权。');
const _cancelled = WorkToolFailure('已取消启动本机 DSH。');
const _timeout = Duration(seconds: 30);

// 已核对的官方 cmd 包装脚本，禁止 PATH、工作区或远端指定命令。
const _wrapper =
    'c6c38be7f9f66a7bfb96d5ac9490618f9713df5ffb552cb7e66b831affb20ab9';

Iterable<String> _roots() sync* {
  // HKLM、HKCU 的 64/32 位安装器，仅查询已知产品。
  for (final hive in [-2147483646, -2147483647]) {
    for (final view in [0x10000, 0x20000]) {
      final root = _registeredRoot(hive, view);
      if (root != null) yield root;
    }
  }
  final programs = _folder(0x26);
  final local = _folder(0x1c);
  for (final parent in [
    ?programs,
    if (local != null) p.join(local, 'Programs'),
  ]) {
    for (final name in ['DSH', 'DeepSeek Harness', 'deepseek-harness']) {
      yield p.join(parent, name);
    }
  }
}

String _revision(List<String> files) {
  final wrapper = _digest(files.first);
  if (wrapper != _wrapper) throw _changed;
  return sha256
      .convert(
        utf8.encode(
          jsonEncode([files.first, wrapper, ...files.skip(1).map(_digest)]),
        ),
      )
      .toString();
}

Future<String> _compute(List<String> files) =>
    Isolate.run(() => _revision(files)).timeout(_timeout);

({String stamp, String revision})? _lastDiscovery;

Future<T?> _withInstall<T>(
  Future<T> Function(String script, String revision) use, {
  bool discovery = false,
}) async {
  if (!Platform.isWindows || sizeOf<IntPtr>() != 8) return null;
  for (final root in _roots()) {
    final files = [
      p.join(root, r'resources\runtime\cli\bin\dsh.cmd'),
      p.join(root, 'DeepSeek Harness.exe'),
      p.join(root, r'resources\app.asar'),
    ];
    if (!_local(root) || !File(files.first).existsSync()) continue;
    final held = <int>[];
    try {
      final parts = p.split(p.dirname(files.first));
      for (var i = 2; i <= parts.length; i++) {
        held.add(_lock(p.joinAll(parts.take(i)), directory: true));
      }
      for (final file in files) {
        held.add(_lock(file, directory: false));
      }
      final stamp = [
        root,
        ...held.reversed.take(files.length).map(_stamp),
      ].join('|');
      final cached = _lastDiscovery;
      final revision = discovery && cached != null && cached.stamp == stamp
          ? cached.revision
          : await _compute(files);
      _lastDiscovery = (stamp: stamp, revision: revision);
      return await use(files.first, revision);
    } finally {
      for (final handle in held.reversed) {
        _closeHandle(handle);
      }
    }
  }
  return null;
}

// cwd 经 CreateProcessW 的独立参数传入，测试目录只写入环境块。
// 接受 Dart 拼接的混合分隔符，不把目录拼进命令，也不放宽安装路径规则。
String _privateDirectory(String raw) {
  const invalid = WorkToolFailure('请检查本机 DSH 启动目录是否存在且可用。');
  final value = raw.replaceAll('/', '\\');
  if (!RegExp(r'^[A-Za-z]:\\').hasMatch(value) ||
      RegExp(r'[:*?"<>|\x00-\x1f]').hasMatch(value.substring(2)) ||
      value
          .substring(3)
          .split('\\')
          .any(
            (part) =>
                part == '..' ||
                part.endsWith(' ') ||
                (part != '.' && part.endsWith('.')),
          )) {
    throw invalid;
  }
  final path = p.normalize(value);
  if (path.length <= 3 || !_fixedDrive(path)) throw invalid;
  try {
    final resolved = Directory(path).resolveSymbolicLinksSync();
    if (!p.equals(path, resolved) || !Directory(path).existsSync()) {
      throw invalid;
    }
    return path;
  } on FileSystemException {
    throw invalid;
  }
}

String _environment(String? home) {
  final system = _system;
  final windows = p.dirname(system);
  final values = <String, String>{
    'SYSTEMROOT': windows,
    'WINDIR': windows,
    'SYSTEMDRIVE': windows.substring(0, 2),
    'COMSPEC': p.join(system, 'cmd.exe'),
    'PATH': '$system;$windows;$system\\Wbem',
    'PATHEXT': '.COM;.EXE;.BAT;.CMD',
    'NoDefaultCurrentDirectoryInExePath': '1',
    for (final key in [
      'USERNAME',
      'USERPROFILE',
      'HOMEDRIVE',
      'HOMEPATH',
      'APPDATA',
      'LOCALAPPDATA',
      'PROGRAMDATA',
      'PROGRAMFILES',
      'PROGRAMFILES(X86)',
      'TEMP',
      'TMP',
      'PROCESSOR_ARCHITECTURE',
    ])
      if (Platform.environment[key] case final String value) key: value,
    if (home != null) ...{
      'DSH_HOME': home,
      'USERPROFILE': home,
      'HOME': home,
      'HOMEDRIVE': home.substring(0, 2),
      'HOMEPATH': home.substring(2),
      'APPDATA': home,
      'LOCALAPPDATA': home,
      'TEMP': home,
      'TMP': home,
    },
  };
  final keys = values.keys.toList()
    ..sort((a, b) => a.toUpperCase().compareTo(b.toUpperCase()));
  return [for (final key in keys) '$key=${values[key]}', ''].join('\x00');
}

// Future 无法同步查询状态。先登记，再让已完成的信号有机会送达。
// 只在启动期间持有就绪通知，交付实例后由调用方显式停止。
final class _StartCancellation {
  _StartCancellation(Future<void>? signal) {
    if (signal != null) {
      unawaited(
        signal.then<void>((_) => _cancel(), onError: (Object _) => _cancel()),
      );
    }
  }

  bool _requested = false;
  Completer<void>? waiting;

  void _cancel() {
    _requested = true;
    final ready = waiting;
    if (ready != null && !ready.isCompleted) ready.completeError(_cancelled);
  }

  void check() {
    if (_requested) throw _cancelled;
  }
}

final class WindowsDshLauncher implements DesktopDshLauncher {
  const WindowsDshLauncher() : _home = null;

  /// 仅供隔离联测。启动目录与 DSH_HOME 必须是两个不同的本地目录。
  const WindowsDshLauncher.forTesting({required String isolatedHome})
    : _home = isolatedHome;
  final String? _home;

  /// 只模拟管道和回收，不接收命令或安装路径。
  static Future<DesktopDshInstance> monitorForTesting({
    required bool Function() alive,
    required List<int>? Function() read,
    required Future<void> Function() close,
    Duration timeout = _timeout,
    Future<void>? cancelled,
  }) => _Instance.attach(
    alive,
    read,
    close,
    timeout,
    _StartCancellation(cancelled),
  );

  @override
  Future<String?> discover() async {
    try {
      return await _withInstall(
        (_, revision) async => revision,
        discovery: true,
      );
    } catch (_) {
      throw const WorkToolFailure('无法核验本机 DSH，请检查安装后重试。');
    }
  }

  @override
  Future<DesktopDshInstance> start({
    required String revision,
    required String directory,
    Future<void>? cancelled,
  }) async {
    try {
      final cancellation = _StartCancellation(cancelled);
      if (cancelled != null) await Future<void>.value();
      cancellation.check();
      if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(revision)) throw _changed;
      return await _withInstall((script, current) async {
            cancellation.check();
            if (current != revision) throw _changed;
            final cwd = _privateDirectory(directory);
            final home = _home == null ? null : _privateDirectory(_home);
            if (home != null && p.equals(home, cwd)) throw _failed;
            final handles = _spawn(
              p.join(_system, 'cmd.exe'),
              script,
              cwd,
              _environment(home),
            );
            return _Instance.attach(
              () => _wait(handles.process, 0) == 258,
              () => _readAvailable(handles.output),
              () => _closeTree(handles),
              _timeout,
              cancellation,
            );
          }) ??
          (throw _changed);
    } on WorkToolFailure {
      rethrow;
    } catch (_) {
      throw _failed;
    }
  }
}

/// 只从本次启动的 stdout 接收完整行，忽略诊断文本和过长行。
final class _DshLaunchOutput {
  final _line = <int>[];
  bool _skip = false;
  static final _pattern = RegExp(
    r'^dsh web: (http://127\.0\.0\.1:([1-9][0-9]{0,4})/\?token=[A-Za-z0-9._~-]+)\r?$',
  );
  String? add(List<int> chunk) {
    for (final byte in chunk) {
      if (byte == 10) {
        final match = _skip
            ? null
            : _pattern.firstMatch(String.fromCharCodes(_line));
        _line.clear();
        _skip = false;
        if (match == null) continue;
        final port = int.parse(match[2]!);
        if (port <= 65535 && port != 8559) return match[1];
      } else if (_line.length >= 4096) {
        _skip = true;
      } else {
        _line.add(byte);
      }
    }
    return null;
  }
}

final class _Instance implements DesktopDshInstance {
  _Instance(this._alive, this._read, this._release);
  final bool Function() _alive;
  final List<int>? Function() _read;
  final Future<void> Function() _release;

  static Future<_Instance> attach(
    bool Function() alive,
    List<int>? Function() read,
    Future<void> Function() close,
    Duration timeout,
    _StartCancellation cancellation,
  ) async {
    final instance = _Instance(alive, read, close);
    final ready = instance._ready.future.timeout(timeout);
    cancellation.waiting = instance._ready;
    unawaited(instance._watch());
    try {
      await ready;
      cancellation.check();
      if (!instance.running) throw _failed;
      return instance;
    } catch (_) {
      await instance.stop();
      cancellation.check();
      throw _failed;
    } finally {
      cancellation.waiting = null;
    }
  }

  final _ready = Completer<void>();
  final _done = Completer<void>();
  Future<void>? _stopping;
  @override
  String get address => _address;
  String _address = '';
  @override
  bool get running => _stopping == null && _alive();
  @override
  Future<void> get exited => _done.future;

  Future<void> _watch() async {
    final parser = _DshLaunchOutput();
    try {
      while (running) {
        final bytes = _read();
        if (bytes == null) break;
        if (!_ready.isCompleted) {
          final value = parser.add(bytes);
          if (value != null) {
            _address = value;
            _ready.complete();
          }
        }
        await Future<void>.delayed(
          bytes.isEmpty ? const Duration(milliseconds: 60) : Duration.zero,
        );
      }
    } catch (_) {
      // 管道异常与提前退出同样处理，不传播原始信息。
    } finally {
      if (!_ready.isCompleted) _ready.completeError(_failed);
      try {
        await stop();
      } on WorkToolFailure {
        // 显式 stop 仍可取得相同失败。
      }
    }
  }

  @override
  Future<void> stop() => _stopping ??= _close();
  Future<void> _close() async {
    _address = '';
    try {
      await _release();
    } catch (_) {
      throw const WorkToolFailure('本机 DSH 未能正常停止。');
    } finally {
      _done.complete();
    }
  }
}
