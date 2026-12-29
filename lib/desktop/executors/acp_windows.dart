part of 'acp_execution_service.dart';

// Win32 STARTUPINFOEXW、PROCESS_INFORMATION、JOBOBJECT_EXTENDED_LIMIT_INFORMATION。
// 用系统 ABI 对齐，避免手写偏移。这里只调用系统 DLL，不调用 shell 或中间脚本。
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
final _writeFile = _kernel.lookupFunction<_IoNative, _Io>('WriteFile');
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
  if (result == 0) throw const AcpFailure('launch-failed');
}

typedef _Handles = ({int job, int process, int input, int output});

_Handles _spawn(String path, String cwd, String environment) => using((arena) {
  final owned = <int>{};
  int own(int handle) {
    if (handle == 0 || handle == -1) throw const AcpFailure('launch-failed');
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
    if (bytes.value == 0) throw const AcpFailure('launch-failed');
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
          '"$path" acp'.toNativeUtf16(allocator: arena),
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
