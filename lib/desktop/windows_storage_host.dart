import 'dart:ffi';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'storage_root.dart';

typedef _Buf = Pointer<Void>;
typedef _Text = Pointer<Uint16>;

final class _Security extends Struct {
  @Uint32()
  external int length;
  external _Buf descriptor;
  @Int32()
  external int inherit;
}

final _kernel = DynamicLibrary.open('kernel32.dll');
final _adv = DynamicLibrary.open('advapi32.dll');
final _alloc = _kernel
    .lookupFunction<_Buf Function(Uint32, IntPtr), _Buf Function(int, int)>(
      'LocalAlloc',
    );
final _free = _kernel.lookupFunction<_Buf Function(_Buf), _Buf Function(_Buf)>(
  'LocalFree',
);
final _close = _kernel.lookupFunction<Int32 Function(_Buf), int Function(_Buf)>(
  'CloseHandle',
);

/// Win32 strings returned by Convert* use LocalFree too.
final class _Memory {
  final _blocks = <_Buf>[];

  _Buf take(int bytes) {
    final value = _alloc(0x40, bytes);
    if (value == nullptr) throw const StorageFailure('memory');
    _blocks.add(value);
    return value;
  }

  _Text text(String value) {
    final ptr = take((value.length + 1) * 2).cast<Uint16>();
    ptr.asTypedList(value.length).setAll(0, value.codeUnits);
    return ptr;
  }

  String string(_Text ptr) {
    var length = 0;
    while (ptr[length] != 0) {
      if (++length >= 32768) throw const StorageFailure('invalid-text');
    }
    return String.fromCharCodes(ptr.asTypedList(length));
  }

  String returned(Pointer<_Text> out) {
    _blocks.add(out.value.cast<Void>());
    return string(out.value);
  }
}

T _using<T>(T Function(_Memory) body) {
  final memory = _Memory();
  try {
    return body(memory);
  } finally {
    for (final ptr in memory._blocks.reversed) {
      _free(ptr);
    }
  }
}

void _require(bool success, String code) {
  if (!success) throw StorageFailure(code);
}

/// 已通过储存位置预检的目录中，原件和交付副本还会派生更长的路径。
/// 文件属性、句柄和 ACL 核对与 Dart 文件读写使用同一绝对路径。
/// 仅为规范的本地盘符路径加扩展前缀，保留普通路径原有的规范化语义。
String _inspectionPath(String path) {
  if (path.length < 248 ||
      !RegExp(r'^[A-Za-z]:\\').hasMatch(path) ||
      path != p.normalize(path) ||
      p.split(path).any((part) => part.endsWith(' ') || part.endsWith('.'))) {
    return path;
  }
  return r'\\?\' + path;
}

/// No registry or filesystem access during library import.
final class WindowsStorageHost implements StorageHost {
  WindowsStorageHost() {
    _require(Platform.isWindows, 'windows-required');
  }

  @override
  late final String userId = _using((memory) {
    final getInfo = _adv
        .lookupFunction<
          Int32 Function(IntPtr, Uint32, _Buf, Uint32, Pointer<Uint32>),
          int Function(int, int, _Buf, int, Pointer<Uint32>)
        >('GetTokenInformation');
    final sidText = _adv
        .lookupFunction<
          Int32 Function(_Buf, Pointer<_Text>),
          int Function(_Buf, Pointer<_Text>)
        >('ConvertSidToStringSidW');
    final tokenUser = memory.take(1024);
    // Current process token pseudo-handle, TokenUser.
    _require(
      getInfo(-4, 1, tokenUser, 1024, memory.take(4).cast()) != 0,
      'identity',
    );
    final out = memory.take(sizeOf<IntPtr>()).cast<_Text>();
    _require(sidText(tokenUser.cast<_Buf>().value, out) != 0, 'identity');
    return memory.returned(out);
  });

  @override
  bool redirected(String path) => _using((memory) {
    final attributes = _kernel
        .lookupFunction<Uint32 Function(_Text), int Function(_Text)>(
          'GetFileAttributesW',
        )(memory.text(_inspectionPath(path)));
    _require(attributes != 0xffffffff, 'unavailable');
    return attributes & 0x400 != 0;
  });

  @override
  String volume(String path) => _using((memory) {
    final query = _kernel
        .lookupFunction<
          Int32 Function(_Text, _Text, Uint32),
          int Function(_Text, _Text, int)
        >('GetVolumeNameForVolumeMountPointW');
    final id = memory.take(256).cast<Uint16>();
    _require(query(memory.text(p.rootPrefix(path)), id, 128) != 0, 'volume');
    return memory.string(id);
  });

  @override
  int available(String path) => _using((memory) {
    final query = _kernel
        .lookupFunction<
          Int32 Function(_Text, Pointer<Uint64>, _Buf, _Buf),
          int Function(_Text, Pointer<Uint64>, _Buf, _Buf)
        >('GetDiskFreeSpaceExW');
    final free = memory.take(8).cast<Uint64>();
    _require(query(memory.text(path), free, nullptr, nullptr) != 0, 'space');
    return free.value;
  });

  String get _access => '(A;OICI;FA;;;$userId)';

  @override
  void createPrivate(Directory directory) => _using((memory) {
    final security = _adv
        .lookupFunction<
          Int32 Function(_Text, Uint32, Pointer<_Buf>, _Buf),
          int Function(_Text, int, Pointer<_Buf>, _Buf)
        >('ConvertStringSecurityDescriptorToSecurityDescriptorW');
    final create = _kernel
        .lookupFunction<
          Int32 Function(_Text, Pointer<_Security>),
          int Function(_Text, Pointer<_Security>)
        >('CreateDirectoryW');
    final descriptor = memory.take(sizeOf<IntPtr>()).cast<_Buf>();
    _require(
      security(memory.text('D:P$_access'), 1, descriptor, nullptr) != 0,
      'permissions',
    );
    memory._blocks.add(descriptor.value);
    final attrs = memory.take(sizeOf<_Security>()).cast<_Security>();
    attrs.ref
      ..length = sizeOf<_Security>()
      ..descriptor = descriptor.value;
    _require(
      create(memory.text(directory.path), attrs) != 0,
      'destination-exists-or-denied',
    );
    checkPrivate(directory);
  });

  // BY_HANDLE_FILE_INFORMATION identifies an NTFS object across drive-letter
  // changes. A byte-for-byte backup on the same volume has a different id.
  String _identity(String path, {required bool directory}) => _using((memory) {
    final open = _kernel
        .lookupFunction<
          _Buf Function(_Text, Uint32, Uint32, _Buf, Uint32, Uint32, _Buf),
          _Buf Function(_Text, int, int, _Buf, int, int, _Buf)
        >('CreateFileW');
    final query = _kernel
        .lookupFunction<
          Int32 Function(_Buf, Pointer<Uint32>),
          int Function(_Buf, Pointer<Uint32>)
        >('GetFileInformationByHandle');
    // READ_ATTRIBUTES, share read/write/delete, OPEN_EXISTING, do not follow links.
    final handle = open(
      memory.text(_inspectionPath(path)),
      0x80,
      7,
      nullptr,
      3,
      0x02200000,
      nullptr,
    );
    _require(handle.address != -1 && handle != nullptr, 'unavailable');
    try {
      final info = memory.take(52).cast<Uint32>();
      _require(query(handle, info) != 0, 'unavailable');
      _require(
        info[0] & 0x400 == 0 && (info[0] & 0x10 != 0) == directory,
        'redirected',
      );
      _require(directory || info[10] == 1, 'unsafe-file');
      _require(info[11] != 0 || info[12] != 0, 'unavailable');
      return '${info[7]}:${info[11]}:${info[12]}';
    } finally {
      _close(handle);
    }
  });

  @override
  String directoryId(Directory directory) =>
      _identity(directory.path, directory: true);

  @override
  void checkChild(FileSystemEntity item) {
    if (item is File) _identity(item.path, directory: false);
    final acl = _accessFor(item.path);
    final flags = item is Directory ? ['OICI', 'OICIID'] : ['', 'ID'];
    _require(
      flags.any(
        (flag) => [
          'D:',
          'D:AI',
          'D:P',
          'D:PAI',
        ].any((prefix) => acl == '$prefix(A;$flag;FA;;;$userId)'),
      ),
      'permissions',
    );
  }

  @override
  void checkPrivate(Directory directory) {
    final access = _accessFor(directory.path);
    _require(
      access == 'D:P$_access' || access == 'D:PAI$_access',
      'permissions',
    );
  }

  String _accessFor(String path) => _using((memory) {
    final get = _adv
        .lookupFunction<
          Int32 Function(_Text, Uint32, _Buf, Uint32, Pointer<Uint32>),
          int Function(_Text, int, _Buf, int, Pointer<Uint32>)
        >('GetFileSecurityW');
    final convert = _adv
        .lookupFunction<
          Int32 Function(_Buf, Uint32, Uint32, Pointer<_Text>, _Buf),
          int Function(_Buf, int, int, Pointer<_Text>, _Buf)
        >('ConvertSecurityDescriptorToStringSecurityDescriptorW');
    final buffer = memory.take(65536);
    final out = memory.take(sizeOf<IntPtr>()).cast<_Text>();
    _require(
      get(
                memory.text(_inspectionPath(path)),
                5,
                buffer,
                65536,
                memory.take(4).cast(),
              ) !=
              0 &&
          convert(buffer, 1, 5, out, nullptr) != 0,
      'permissions',
    );
    final access = memory.returned(out);
    final owner = 'O:$userId';
    _require(access.startsWith(owner), 'permissions');
    return access.substring(owner.length);
  });

  @override
  void Function() acquire(String scope) => _using((memory) {
    final create = _kernel
        .lookupFunction<
          _Buf Function(_Buf, Int32, Int32, _Text),
          _Buf Function(_Buf, int, int, _Text)
        >('CreateSemaphoreW');
    final wait = _kernel
        .lookupFunction<Uint32 Function(_Buf, Uint32), int Function(_Buf, int)>(
          'WaitForSingleObject',
        );
    final handle = create(
      nullptr,
      1,
      1,
      memory.text('Global\\LingPartner-Storage-$scope'),
    );
    _require(handle != nullptr, 'busy');
    if (wait(handle, 0) != 0) {
      _close(handle);
      throw const StorageFailure('busy');
    }
    return () {
      final release = _kernel
          .lookupFunction<
            Int32 Function(_Buf, Int32, _Buf),
            int Function(_Buf, int, _Buf)
          >('ReleaseSemaphore');
      release(handle, 1, nullptr);
      _close(handle);
    };
  });

  static const _currentUser = -2147483647;
  static const _key = r'Software\LingPartner\Storage';

  @override
  String? read(String scope) => _using((memory) {
    final get = _adv
        .lookupFunction<
          Int32 Function(
            IntPtr,
            _Text,
            _Text,
            Uint32,
            _Buf,
            _Buf,
            Pointer<Uint32>,
          ),
          int Function(int, _Text, _Text, int, _Buf, _Buf, Pointer<Uint32>)
        >('RegGetValueW');
    final buffer = memory.take(65536);
    final bytes = memory.take(4).cast<Uint32>()..value = 65536;
    final status = get(
      _currentUser,
      memory.text(_key),
      memory.text(scope),
      2,
      nullptr,
      buffer,
      bytes,
    );
    if (status == 2) return null;
    _require(status == 0, 'locator');
    return memory.string(buffer.cast<Uint16>());
  });

  @override
  void publish(String scope, String record) => _using((memory) {
    final create = _adv
        .lookupFunction<
          Int32 Function(IntPtr, _Text, Pointer<_Buf>),
          int Function(int, _Text, Pointer<_Buf>)
        >('RegCreateKeyW');
    final set = _adv
        .lookupFunction<
          Int32 Function(_Buf, _Text, Uint32, Uint32, _Text, Uint32),
          int Function(_Buf, _Text, int, int, _Text, int)
        >('RegSetValueExW');
    final close = _adv.lookupFunction<Int32 Function(_Buf), int Function(_Buf)>(
      'RegCloseKey',
    );
    final flush = _adv.lookupFunction<Int32 Function(_Buf), int Function(_Buf)>(
      'RegFlushKey',
    );
    final key = memory.take(sizeOf<IntPtr>()).cast<_Buf>();
    _require(
      record.length < 32768 &&
          create(_currentUser, memory.text(_key), key) == 0,
      'locator',
    );
    try {
      _require(
        set(
                  key.value,
                  memory.text(scope),
                  0,
                  1,
                  memory.text(record),
                  (record.length + 1) * 2,
                ) ==
                0 &&
            flush(key.value) == 0,
        'locator',
      );
    } finally {
      close(key.value);
    }
  });
}
