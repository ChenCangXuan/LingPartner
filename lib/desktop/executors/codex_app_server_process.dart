/// Codex App Server 的受管进程边界。
///
/// 只接受已核实的绝对可执行文件，不拼接 shell 字符串，不从工作目录相对路径
/// 启动，也不按未校验的 PATH 文本直接执行。所有失败按「明确拒绝」与「结果未知」
/// 分开，未知永远不会被当成成功或失败。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'codex_protocol.dart';

/// Codex App Server 边界的失败。
///
/// [indeterminate] 为真表示请求可能已经被服务端处理，只是没有拿到回执；
/// 调用方不得把它当成明确失败后重派。
final class CodexAppServerFailure implements Exception {
  const CodexAppServerFailure(
    this.code, {
    this.detail,
    this.indeterminate = false,
  });

  final String code;
  final String? detail;
  final bool indeterminate;

  @override
  String toString() => 'CodexAppServerFailure($code)';
}

/// 已核实的 Codex CLI 可执行文件。
final class CodexTrustedExecutable {
  const CodexTrustedExecutable._(this.path);

  final String path;

  static const _allowedNames = <String>{'codex.exe', 'codex'};

  static CodexTrustedExecutable? tryCreate(String candidate) {
    final path = candidate.trim();
    if (path.isEmpty) return null;
    if (!File(path).isAbsolute) return null;
    if (!_allowedNames.contains(_baseName(path))) return null;
    final type = FileSystemEntity.typeSync(path, followLinks: true);
    if (type != FileSystemEntityType.file) return null;
    return CodexTrustedExecutable._(path);
  }
}

String _baseName(String path) {
  final normalized = path.replaceAll('/', '\\');
  final index = normalized.lastIndexOf('\\');
  return index < 0 ? normalized : normalized.substring(index + 1);
}

/// 在明确位置查找 Codex CLI。顺序固定：显式路径、受管环境变量、PATH 目录、
/// 本机安装目录。每一项都要通过 [CodexTrustedExecutable.tryCreate] 校验。
final class CodexExecutableLocator {
  const CodexExecutableLocator({
    this.explicitPath,
    this.environment,
    this.maxScanEntries = 64,
  });

  final String? explicitPath;
  final Map<String, String>? environment;
  final int maxScanEntries;

  Map<String, String> get _environment => environment ?? Platform.environment;

  CodexTrustedExecutable? resolve() {
    for (final candidate in _candidates()) {
      final executable = CodexTrustedExecutable.tryCreate(candidate);
      if (executable != null) return executable;
    }
    return null;
  }

  Iterable<String> _candidates() sync* {
    final explicit = explicitPath;
    if (explicit != null) yield explicit;
    final env = _environment;
    final managed = env['LINGPARTNER_CODEX_PATH'];
    if (managed != null) yield managed;
    final pathValue = env['PATH'] ?? env['Path'];
    if (pathValue != null) {
      for (final entry in pathValue.split(';')) {
        final dir = entry.trim();
        if (dir.isEmpty) continue;
        yield '$dir\\codex.exe';
        yield '$dir\\codex';
      }
    }
    final localAppData = env['LOCALAPPDATA'];
    if (localAppData != null) {
      yield* _scanInstallRoot('$localAppData\\OpenAI\\Codex\\bin');
      yield* _scanInstallRoot('$localAppData\\Programs\\Codex');
    }
  }

  Iterable<String> _scanInstallRoot(String root) sync* {
    final dir = Directory(root);
    if (!dir.existsSync()) return;
    final List<FileSystemEntity> entries;
    try {
      entries = dir.listSync(followLinks: false).take(maxScanEntries).toList();
    } on FileSystemException {
      return;
    }
    final directories = <Directory>[
      for (final entry in entries)
        if (entry is Directory) entry,
    ]..sort((left, right) => right.path.compareTo(left.path));
    for (final entry in directories) {
      yield '${entry.path}\\codex.exe';
      yield '${entry.path}\\codex';
      yield '${entry.path}\\bin\\codex.exe';
      yield '${entry.path}\\bin\\codex';
    }
  }
}

/// The outer launcher may set a different application name. Let the server
/// use the identity supplied by our own initialize message. Retain all
/// other environment settings, including explicit workspace isolation.
Map<String, String> codexServerEnvironment(
  Map<String, String> parent,
  Map<String, String>? overrides,
) {
  final merged = <String, String>{...parent, ...?overrides};
  merged.removeWhere(
    (name, _) => name.toUpperCase() == 'CODEX_INTERNAL_ORIGINATOR_OVERRIDE',
  );
  return merged;
}

/// 一条已启动的 Codex App Server 标准流进程。
///
/// 关闭顺序固定：先关 stdin，等退出，超时才 kill，确保没有孤儿进程。
final class CodexAppServerProcess {
  CodexAppServerProcess._(this._process, this._maxStderrBytes);

  /// 接管一个已经由受控调用方启动的标准流进程。
  ///
  /// 只允许测试夹具或已经完成可执行文件核实的上层使用；产品路径统一走
  /// [CodexExecutableLauncher]。
  factory CodexAppServerProcess.attach(
    Process process, {
    int maxStderrBytes = 64 * 1024,
  }) {
    final instance = CodexAppServerProcess._(process, maxStderrBytes);
    instance._drainStderr();
    return instance;
  }

  final Process _process;
  final int _maxStderrBytes;
  final List<int> _stderr = <int>[];
  bool _closed = false;

  Stream<List<int>> get output => _process.stdout;

  int get pid => _process.pid;

  String get stderrTail {
    if (_stderr.isEmpty) return '';
    try {
      return utf8.decode(_stderr, allowMalformed: true);
    } on Object {
      return '';
    }
  }

  static Future<CodexAppServerProcess> start({
    required CodexTrustedExecutable executable,
    required String workspace,
    List<String> arguments = const <String>['app-server'],
    Map<String, String>? environment,
    int maxStderrBytes = 64 * 1024,
  }) async {
    if (!Directory(workspace).existsSync()) {
      throw const CodexAppServerFailure('workspace-unavailable');
    }
    final Process process;
    try {
      process = await Process.start(
        executable.path,
        arguments,
        workingDirectory: workspace,
        includeParentEnvironment: false,
        environment: codexServerEnvironment(Platform.environment, environment),
        runInShell: false,
        mode: ProcessStartMode.normal,
      );
    } on ProcessException catch (error) {
      throw CodexAppServerFailure('launch-failed', detail: error.message);
    }
    final instance = CodexAppServerProcess._(process, maxStderrBytes);
    instance._drainStderr();
    return instance;
  }

  void _drainStderr() {
    _process.stderr.listen(
      (List<int> bytes) {
        _stderr.addAll(bytes);
        if (_stderr.length > _maxStderrBytes * 2) {
          _stderr.removeRange(0, _stderr.length - _maxStderrBytes);
        }
      },
      onError: (Object _) {},
    );
  }

  Future<void> write(List<int> bytes) async {
    if (_closed) throw const CodexAppServerFailure('closed');
    try {
      _process.stdin.add(bytes);
      await _process.stdin.flush();
    } on Object {
      throw const CodexAppServerFailure(
        'write-failed',
        indeterminate: true,
      );
    }
  }

  Future<void> close({Duration grace = const Duration(seconds: 3)}) async {
    if (_closed) return;
    _closed = true;
    try {
      await _process.stdin.close();
    } on Object {
      // stdin 已经随进程关闭。
    }
    try {
      await _process.exitCode.timeout(grace);
      return;
    } on TimeoutException {
      _process.kill();
    }
    try {
      await _process.exitCode.timeout(const Duration(seconds: 2));
    } on TimeoutException {
      _process.kill(ProcessSignal.sigkill);
    }
  }
}

/// 启动 Codex App Server 的唯一入口。测试可替换为受控夹具。
abstract interface class CodexAppServerLauncher {
  Future<CodexAppServerProcess> launch({required String workspace});
}

/// 用已核实的绝对路径启动 `codex app-server`。
final class CodexExecutableLauncher implements CodexAppServerLauncher {
  const CodexExecutableLauncher({
    required this.executable,
    this.environment,
    this.arguments = const <String>['app-server'],
    this.maxStderrBytes = 64 * 1024,
  });

  final CodexTrustedExecutable executable;
  final Map<String, String>? environment;
  final List<String> arguments;
  final int maxStderrBytes;

  @override
  Future<CodexAppServerProcess> launch({required String workspace}) =>
      CodexAppServerProcess.start(
        executable: executable,
        workspace: workspace,
        arguments: arguments,
        environment: environment,
        maxStderrBytes: maxStderrBytes,
      );
}

/// 把一条对象写成一行 NDJSON。
List<int> codexLine(CodexObject value, {int maxBytes = 8 * 1024 * 1024}) {
  final bytes = utf8.encode('${jsonEncode(value)}\n');
  if (bytes.length > maxBytes) {
    throw const CodexAppServerFailure('line-too-long');
  }
  return bytes;
}
