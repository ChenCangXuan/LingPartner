part of 'acp_execution_service.dart';

/// 不搜索 PATH，不跟随程序别名或目录跳转。目录授权仍须由 DesktopWorkspaces 核实。
final class _AcpProcess implements AcpTransport {
  _AcpProcess(this._handles, this.workspace);

  final _Handles _handles;
  final String workspace;
  bool _closed = false;
  Future<void>? _writing;

  static _AcpProcess start(String executable, String workspace) {
    if (!Platform.isWindows || sizeOf<IntPtr>() != 8) {
      throw const AcpFailure('platform-unsupported');
    }
    final path = _checkedPath(executable, program: true);
    final cwd = _checkedPath(workspace, program: false);
    try {
      return _AcpProcess(_spawn(path, cwd, _environment()), cwd);
    } on Object {
      throw const AcpFailure('launch-failed');
    }
  }

  static String _checkedPath(String value, {required bool program}) {
    final failure = AcpFailure(
      program ? 'untrusted-executable' : 'invalid-workspace',
    );
    if (!RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(value) ||
        RegExp(r'[:*?"<>|\x00-\x1f]').hasMatch(value.substring(2)) ||
        value
            .substring(3)
            .split(RegExp(r'[\\/]'))
            .any((part) => part.endsWith('.') || part.endsWith(' '))) {
      throw failure;
    }
    final path = p.normalize(value);
    if (program && p.basename(path).toLowerCase() != 'agy.exe') throw failure;
    try {
      final kind = FileSystemEntity.typeSync(path, followLinks: false);
      if (kind !=
          (program
              ? FileSystemEntityType.file
              : FileSystemEntityType.directory)) {
        throw failure;
      }
      final resolved = program
          ? File(path).resolveSymbolicLinksSync()
          : Directory(path).resolveSymbolicLinksSync();
      if (!p.equals(path, resolved)) throw failure;
      return path;
    } on Object {
      throw failure;
    }
  }

  // 仅保留工具自行定位系统和本机登录所需的环境。不转交宿主令牌、密钥或代理。
  static String _environment() {
    const keys = {
      'APPDATA',
      'COMSPEC',
      'HOMEDRIVE',
      'HOMEPATH',
      'LOCALAPPDATA',
      'PATH',
      'PATHEXT',
      'PROCESSOR_ARCHITECTURE',
      'PROGRAMDATA',
      'PROGRAMFILES',
      'PROGRAMFILES(X86)',
      'SYSTEMDRIVE',
      'SYSTEMROOT',
      'TEMP',
      'TMP',
      'USERNAME',
      'USERPROFILE',
      'WINDIR',
    };
    final entries = <String>[];
    for (final entry in Platform.environment.entries) {
      if (keys.contains(entry.key.toUpperCase())) {
        entries.add('${entry.key}=${entry.value}');
      }
    }
    entries.sort((a, b) => a.toUpperCase().compareTo(b.toUpperCase()));
    // toNativeUtf16 追加最后一个 NUL。
    return [...entries, ''].join('\x00');
  }

  @override
  Stream<List<int>> get output async* {
    // 管道只有一个读者。只读 PeekNamedPipe 确认可用的字节，避免阻塞桌面线程。
    var quiet = 0;
    while (!_closed) {
      final bytes = _readAvailable(_handles.output);
      if (bytes == null) return;
      if (bytes.isEmpty) {
        if (_wait(_handles.process, 0) != 258) return; // WAIT_TIMEOUT
        if (quiet < 10) quiet++;
        await Future<void>.delayed(
          Duration(milliseconds: quiet < 10 ? 12 : 60),
        );
        continue;
      }
      quiet = 0;
      yield bytes;
      await Future<void>.delayed(Duration.zero);
    }
  }

  @override
  Future<void> write(List<int> bytes) async {
    if (_closed || _writing != null) throw _lost;
    try {
      _writing = _writePipe(_handles.input, bytes);
      await _writing;
    } finally {
      _writing = null;
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    // Job 覆盖由本次启动产生的子树。先中断对端，阻塞中的 WriteFile 才能返回。
    final stopped = _closeHandle(_handles.job) != 0;
    _closeHandle(_handles.output);
    try {
      try {
        await _writing;
      } on Object {
        // 对端退出时管道已断。
      }
      for (var i = 0; i < 60 && _wait(_handles.process, 0) == 258; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 40));
      }
      if (!stopped || _wait(_handles.process, 0) != 0) {
        throw const AcpFailure('cleanup-failed');
      }
    } finally {
      _closeHandle(_handles.input);
      _closeHandle(_handles.process);
    }
  }
}

Uint8List? _readAvailable(int pipe) => using((arena) {
  final count = arena<Uint32>();
  if (_peek(pipe, nullptr, 0, nullptr, count, nullptr) == 0) return null;
  final size = count.value > 65536 ? 65536 : count.value;
  if (size == 0) return Uint8List(0);
  final buffer = arena<Uint8>(size);
  if (_readFile(pipe, buffer, size, count, nullptr) == 0 || count.value == 0) {
    return null;
  }
  return Uint8List.fromList(buffer.asTypedList(count.value));
});

// 写管道可能阻塞，独立于读取、审批过期和强制回收的计时器。
Future<void> _writePipe(int pipe, List<int> bytes) => Isolate.run<void>(() {
  using((arena) {
    final count = arena<Uint32>();
    final data = arena<Uint8>(bytes.length);
    data.asTypedList(bytes.length).setAll(0, bytes);
    if (_writeFile(pipe, data, bytes.length, count, nullptr) == 0 ||
        count.value != bytes.length) {
      throw _lost;
    }
  });
});
