part of 'codex_work_port.dart';

final _kernel32 = DynamicLibrary.open('kernel32.dll');

/// 用户安装目录可能是迁移后的联接点。向 Windows 查询已注册的官方包，
/// 直接使用包内 CLI，仍须通过启动前的真实路径和工作区边界检查。
String? _packagedCodex() {
  try {
    final packages = _kernel32
        .lookupFunction<
          Int32 Function(
            Pointer<Utf16>,
            Pointer<Uint32>,
            Pointer<Pointer<Utf16>>,
            Pointer<Uint32>,
            Pointer<Utf16>,
          ),
          int Function(
            Pointer<Utf16>,
            Pointer<Uint32>,
            Pointer<Pointer<Utf16>>,
            Pointer<Uint32>,
            Pointer<Utf16>,
          )
        >('GetPackagesByPackageFamily');
    final location = _kernel32
        .lookupFunction<
          Int32 Function(Pointer<Utf16>, Pointer<Uint32>, Pointer<Utf16>),
          int Function(Pointer<Utf16>, Pointer<Uint32>, Pointer<Utf16>)
        >('GetPackagePathByFullName');
    return using<String?>((arena) {
      final family = 'OpenAI.Codex_2p2nqsd0c76g0'.toNativeUtf16(
        allocator: arena,
      );
      final count = arena<Uint32>()..value = 1;
      final name = arena<Pointer<Utf16>>();
      final length = arena<Uint32>()..value = 256;
      final names = arena<Uint16>(length.value).cast<Utf16>();
      if (packages(family, count, name, length, names) != 0 ||
          count.value != 1 ||
          name.value == nullptr) {
        return null;
      }
      length.value = 32768;
      final root = arena<Uint16>(length.value).cast<Utf16>();
      if (location(name.value, length, root) != 0) return null;
      return p.join(root.toDartString(), 'app', 'resources', 'codex.exe');
    });
  } on ArgumentError {
    return null;
  }
}
