part of 'desktop_dsh_launcher.dart';

// Win32 STARTUPINFOEXW、PROCESS_INFORMATION、JOBOBJECT_EXTENDED_LIMIT_INFORMATION。
// 用系统 ABI 对齐，避免手写偏移。这里只调用系统 DLL，与 executors/acp_windows.dart 保持一致。
final class _Startup extends Struct {
  @Uint32()
  external int cb;
  @Array(3)
  external Array<IntPtr> desktopAndTitle;
  @Array(7)
  external Array<Uint32> dimensionsAndFill;
  @Uint32()
  external int flags;
  @Uint16()
  external int show;
  @Uint16()
  external int reserved;
  external Pointer<Uint8> reservedData;
  @IntPtr()
  external int input;
  @IntPtr()
  external int output;
  @IntPtr()
  external int error;
  external Pointer<Void> attributes;
}

final class _ProcessInfo extends Struct {
  @IntPtr()
  external int process;
  @IntPtr()
  external int thread;
  @Uint32()
  external int pid;
  @Uint32()
  external int tid;
}

final class _JobLimits extends Struct {
  @Array(2)
  external Array<Int64> times;
  @Uint32()
  external int flags;
  @Array(2)
  external Array<UintPtr> workingSet;
  @Uint32()
  external int activeProcessLimit;
  @UintPtr()
  external int affinity;
  @Uint32()
  external int priority;
  @Uint32()
  external int scheduling;
  @Array(6)
  external Array<Uint64> io;
  @Array(4)
  external Array<UintPtr> memory;
}

final _kernel = DynamicLibrary.open('kernel32.dll');
typedef _Ptr = Pointer<Void>;
typedef _Wide = Pointer<Utf16>;
typedef _HandlePtr = Pointer<IntPtr>;
typedef _CountPtr = Pointer<Uint32>;
typedef _IoNative = Int32 Function(
  IntPtr,
  Pointer<Uint8>,
  Uint32,
  _CountPtr,
  _Ptr,
);
typedef _Io = int Function(int, Pointer<Uint8>, int, _CountPtr, _Ptr);

final _closeHandle = _kernel
    .lookupFunction<Int32 Function(IntPtr), int Function(int)>('CloseHandle');
final _wait = _kernel
    .lookupFunction<Uint32 Function(IntPtr, Uint32), int Function(int, int)>(
      'WaitForSingleObject',
    );
final _readFile = _kernel.lookupFunction<_IoNative, _Io>('ReadFile');
final _peek = _kernel
    .lookupFunction<
      Int32 Function(IntPtr, _Ptr, Uint32, _CountPtr, _CountPtr, _CountPtr),
      int Function(int, _Ptr, int, _CountPtr, _CountPtr, _CountPtr)
    >('PeekNamedPipe');
final _pipe = _kernel
    .lookupFunction<
      Int32 Function(_HandlePtr, _HandlePtr, _Ptr, Uint32),
      int Function(_HandlePtr, _HandlePtr, _Ptr, int)
    >('CreatePipe');
final _inherit = _kernel
    .lookupFunction<
      Int32 Function(IntPtr, Uint32, Uint32),
      int Function(int, int, int)
    >('SetHandleInformation');
final _openFile = _kernel
    .lookupFunction<
      IntPtr Function(_Wide, Uint32, Uint32, _Ptr, Uint32, Uint32, IntPtr),
      int Function(_Wide, int, int, _Ptr, int, int, int)
    >('CreateFileW');
final _job = _kernel
    .lookupFunction<IntPtr Function(_Ptr, _Wide), int Function(_Ptr, _Wide)>(
      'CreateJobObjectW',
    );
final _configureJob = _kernel
    .lookupFunction<
      Int32 Function(IntPtr, Int32, _Ptr, Uint32),
      int Function(int, int, _Ptr, int)
    >('SetInformationJobObject');
final _initList = _kernel
    .lookupFunction<
      Int32 Function(_Ptr, Uint32, Uint32, Pointer<UintPtr>),
      int Function(_Ptr, int, int, Pointer<UintPtr>)
    >('InitializeProcThreadAttributeList');
final _setAttribute = _kernel
    .lookupFunction<
      Int32 Function(_Ptr, Uint32, UintPtr, _Ptr, UintPtr, _Ptr, _Ptr),
      int Function(_Ptr, int, int, _Ptr, int, _Ptr, _Ptr)
    >('UpdateProcThreadAttribute');
final _freeList = _kernel
    .lookupFunction<Void Function(_Ptr), void Function(_Ptr)>(
      'DeleteProcThreadAttributeList',
    );
final _create = _kernel
    .lookupFunction<
      Int32 Function(
        _Wide,
        _Wide,
        _Ptr,
        _Ptr,
        Int32,
        Uint32,
        _Wide,
        _Wide,
        Pointer<_Startup>,
        Pointer<_ProcessInfo>,
      ),
      int Function(
        _Wide,
        _Wide,
        _Ptr,
        _Ptr,
        int,
        int,
        _Wide,
        _Wide,
        Pointer<_Startup>,
        Pointer<_ProcessInfo>,
      )
    >('CreateProcessW');

void _check(int result) {
  if (result == 0) throw _failed;
}

typedef _Handles = ({int job, int process, int input, int output});

_Handles _spawn(
  String path,
  String script,
  String cwd,
  String environment,
) => using((arena) {
  final owned = <int>{};
  int own(int handle) {
    if (handle == 0 || handle == -1) throw _failed;
    owned.add(handle);
    return handle;
  }

  try {
    final job = own(_job(nullptr, nullptr));
    final limits = arena<_JobLimits>();
    limits.ref.flags = 0x2000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
    _check(_configureJob(job, 9, limits.cast(), sizeOf<_JobLimits>()));

    final handles = arena<IntPtr>(3);
    final input = arena<IntPtr>();
    final output = arena<IntPtr>();
    _check(_pipe(handles, input, nullptr, 0));
    own(handles[0]);
    own(input.value);
    _check(_pipe(output, handles + 1, nullptr, 0));
    own(output.value);
    own(handles[1]);
    handles[2] = own(
      _openFile(
        'NUL'.toNativeUtf16(allocator: arena),
        0x40000000,
        3,
        nullptr,
        3,
        0,
        0,
      ),
    );
    for (var i = 0; i < 3; i++) {
      _check(_inherit(handles[i], 1, 1));
    }

    final bytes = arena<UintPtr>();
    _initList(nullptr, 2, 0, bytes);
    if (bytes.value == 0) throw _failed;
    final list = arena<Uint8>(bytes.value).cast<Void>();
    _check(_initList(list, 2, 0, bytes));
    try {
      // 仅继承标准流；在子进程首次运行前即加入专属 Job。系统不支持时拒绝启动。
      _check(
        _setAttribute(
          list,
          0,
          0x20002,
          handles.cast(),
          sizeOf<IntPtr>() * 3,
          nullptr,
          nullptr,
        ),
      );
      final jobs = arena<IntPtr>()..value = job;
      _check(
        _setAttribute(
          list,
          0,
          0x2000d,
          jobs.cast(),
          sizeOf<IntPtr>(),
          nullptr,
          nullptr,
        ),
      );
      final startup = arena<_Startup>();
      startup.ref
        ..cb = sizeOf<_Startup>()
        ..flags =
            0x101 // STARTF_USESTDHANDLES | STARTF_USESHOWWINDOW
        ..show = 0
        ..input = handles[0]
        ..output = handles[1]
        ..error = handles[2]
        ..attributes = list;
      final info = arena<_ProcessInfo>();
      const noWindow = 0x08000000;
      const extendedStartup = 0x00080000;
      const unicodeEnvironment = 0x00000400;
      _check(
        _create(
          path.toNativeUtf16(allocator: arena),
          '"$path" /d /q /v:off /s /c ""$script" web --host 127.0.0.1 --port 0 --no-open"'
              .toNativeUtf16(allocator: arena),
          nullptr,
          nullptr,
          1,
          noWindow | extendedStartup | unicodeEnvironment,
          environment.toNativeUtf16(allocator: arena),
          cwd.toNativeUtf16(allocator: arena),
          startup,
          info,
        ),
      );
      _closeHandle(info.ref.thread);
      owned.removeAll([job, input.value, output.value]);
      return (
        job: job,
        process: info.ref.process,
        input: input.value,
        output: output.value,
      );
    } finally {
      _freeList(list);
    }
  } finally {
    for (final handle in owned) {
      _closeHandle(handle);
    }
  }
});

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

final _systemDirectory = _kernel
    .lookupFunction<Uint32 Function(_Wide, Uint32), int Function(_Wide, int)>(
      'GetSystemDirectoryW',
    );
final _attributes = _kernel
    .lookupFunction<Uint32 Function(_Wide), int Function(_Wide)>(
      'GetFileAttributesW',
    );

String get _system => using((arena) {
  final buffer = arena<Uint16>(260).cast<Utf16>();
  final length = _systemDirectory(buffer, 260);
  if (length == 0 || length >= 260) throw _failed;
  return buffer.toDartString();
});

String? _folder(int id) => using((arena) {
  final getFolder = DynamicLibrary.open('$_system\\shell32.dll')
      .lookupFunction<
        Int32 Function(IntPtr, Int32, IntPtr, Uint32, _Wide),
        int Function(int, int, int, int, _Wide)
      >('SHGetFolderPathW');
  final buffer = arena<Uint16>(260).cast<Utf16>();
  if (getFolder(0, id | 0x4000, 0, 0, buffer) != 0) return null; // DONT_VERIFY
  final value = buffer.toDartString();
  return _local(value) ? value : null;
});

final _driveType = _kernel
    .lookupFunction<Uint32 Function(_Wide), int Function(_Wide)>(
      'GetDriveTypeW',
    );

bool _local(String path) =>
    RegExp(r'^[A-Za-z]:\\').hasMatch(path) &&
    !RegExp(r'[:*?"<>|%&!^()\x00-\x1f]').hasMatch(path.substring(2)) &&
    p.normalize(path) == path &&
    _fixedDrive(path);

bool _fixedDrive(String path) => using(
  (arena) =>
      _driveType(path.substring(0, 3).toNativeUtf16(allocator: arena)) == 3,
); // DRIVE_FIXED

// 排除目录联接与符号链接，验证期间禁止更名、替换或写入程序文件。
int _lock(String path, {required bool directory}) => using((arena) {
  final name = path.toNativeUtf16(allocator: arena);
  const openReparsePoint = 0x00200000;
  const backupSemantics = 0x02000000;
  final handle = _openFile(
    name,
    directory ? 0x80 : 0x80000000,
    directory ? 3 : 1,
    nullptr,
    3,
    openReparsePoint | (directory ? backupSemantics : 0),
    0,
  );
  if (handle == 0 || handle == -1) throw _failed;
  final attributes = _attributes(name);
  if (attributes == 0xffffffff ||
      attributes & 0x400 != 0 ||
      (attributes & 0x10 != 0) != directory) {
    _closeHandle(handle);
    throw _failed;
  }
  return handle;
});

final _bcrypt = DynamicLibrary.open('$_system\\bcrypt.dll');
final _openAlgorithm = _bcrypt
    .lookupFunction<
      Int32 Function(_HandlePtr, _Wide, _Wide, Uint32),
      int Function(_HandlePtr, _Wide, _Wide, int)
    >('BCryptOpenAlgorithmProvider');
final _createHash = _bcrypt
    .lookupFunction<
      Int32 Function(IntPtr, _HandlePtr, _Ptr, Uint32, _Ptr, Uint32, Uint32),
      int Function(int, _HandlePtr, _Ptr, int, _Ptr, int, int)
    >('BCryptCreateHash');
typedef _HashNative = Int32 Function(IntPtr, Pointer<Uint8>, Uint32, Uint32);
typedef _Hash = int Function(int, Pointer<Uint8>, int, int);
final _hashData = _bcrypt.lookupFunction<_HashNative, _Hash>('BCryptHashData');
final _finishHash = _bcrypt.lookupFunction<_HashNative, _Hash>(
  'BCryptFinishHash',
);
final _destroyHash = _bcrypt
    .lookupFunction<Int32 Function(IntPtr), int Function(int)>(
      'BCryptDestroyHash',
    );
final _closeAlgorithm = _bcrypt
    .lookupFunction<Int32 Function(IntPtr, Uint32), int Function(int, int)>(
      'BCryptCloseAlgorithmProvider',
    );

// 安装包与运行时各有数百 MB。后台分块计算完整 SHA-256，避免阻塞界面。
String _digest(String path) => using((arena) {
  void verify(int status) {
    if (status != 0) throw _failed;
  }

  final provider = arena<IntPtr>();
  final hash = arena<IntPtr>();
  verify(
    _openAlgorithm(
      provider,
      'SHA256'.toNativeUtf16(allocator: arena),
      nullptr,
      0,
    ),
  );
  try {
    verify(_createHash(provider.value, hash, nullptr, 0, nullptr, 0, 0));
    try {
      const size = 1024 * 1024;
      final buffer = arena<Uint8>(size);
      final view = buffer.asTypedList(size);
      final file = File(path).openSync();
      try {
        while (true) {
          final count = file.readIntoSync(view);
          if (count == 0) break;
          verify(_hashData(hash.value, buffer, count, 0));
        }
      } finally {
        file.closeSync();
      }
      verify(_finishHash(hash.value, buffer, 32, 0));
      return view
          .take(32)
          .map((v) => v.toRadixString(16).padLeft(2, '0'))
          .join();
    } finally {
      _destroyHash(hash.value);
    }
  } finally {
    _closeAlgorithm(provider.value, 0);
  }
});

Future<void> _closeTree(_Handles handles) async {
  final killed = _closeHandle(handles.job) != 0;
  _closeHandle(handles.input);
  _closeHandle(handles.output);
  try {
    for (var i = 0; i < 60 && _wait(handles.process, 0) == 258; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    if (!killed || _wait(handles.process, 0) != 0) {
      throw const WorkToolFailure('本机 DSH 未能正常停止。');
    }
  } finally {
    _closeHandle(handles.process);
  }
}

final _regGetValue = DynamicLibrary.open('$_system\\advapi32.dll')
    .lookupFunction<
      Int32 Function(IntPtr, _Wide, _Wide, Uint32, _CountPtr, _Ptr, _CountPtr),
      int Function(int, _Wide, _Wide, int, _CountPtr, _Ptr, _CountPtr)
    >('RegGetValueW');

String? _registeredRoot(int hive, int view) => using((arena) {
  // 只读官方安装器的卸载项。拒绝环境变量、命令行和其他类型的值。
  final key = r'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\1bf39983-50d0-5fe0-9ef4-cece76f67c5e'
      .toNativeUtf16(allocator: arena);
  final buffer = arena<Uint16>(1024);
  final bytes = arena<Uint32>();
  String? read(String name) {
    bytes.value = 2048;
    if (_regGetValue(
          hive,
          key,
          name.toNativeUtf16(allocator: arena),
          view | 2,
          nullptr,
          buffer.cast(),
          bytes,
        ) !=
        0) {
      return null;
    }
    if (bytes.value < 2 || bytes.value.isOdd) return null;
    final value = buffer.cast<Utf16>().toDartString(
      length: bytes.value ~/ 2 - 1,
    );
    return value.contains('\x00') ? null : value;
  }

  if (read('DisplayName') != 'DeepSeek Harness' ||
      read('Publisher') !=
          'Hangzhou DeepSeek Artificial Intelligence Co., Ltd.') {
    return null;
  }
  final root = read('InstallLocation');
  if (root == null ||
      !_local(root) ||
      read('DisplayIcon') != p.join(root, 'DeepSeek Harness.exe,0')) {
    return null;
  }
  return root;
});

final _fileInfo = _kernel
    .lookupFunction<
      Int32 Function(IntPtr, Int32, _Ptr, Uint32),
      int Function(int, int, _Ptr, int)
    >('GetFileInformationByHandleEx');

// FILE_BASIC_INFO 包含 NTFS ChangeTime，FILE_STANDARD_INFO 包含实际长度。
// 列表缓存只在本进程有效，绝不作为启动授权凭据。
String _stamp(int handle) => using((arena) {
  final data = arena<Uint8>(40);
  _check(_fileInfo(handle, 0, data.cast(), 40));
  // 忽略读取本身可能更新的访问时间以及结构体尾部填充。
  final basic = base64.encode([
    ...data.asTypedList(8),
    ...(data + 16).asTypedList(20),
  ]);
  _check(_fileInfo(handle, 1, data.cast(), 24));
  return basic + base64.encode(data.asTypedList(22));
});
