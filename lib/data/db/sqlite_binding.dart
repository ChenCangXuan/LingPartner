import 'dart:ffi';
import 'dart:io';

import 'package:sqlite3/open.dart';

/// 在 Windows 上把 sqlite3 的库源固定为系统自带的 `winsqlite3.dll`。
///
/// **为什么必须在库内部绑一次**：`package:sqlite3` 首次 load 时缓存
/// DynamicLibrary 句柄，而 `flutter_test_config.dart` 的 testExecutable 与
/// 各测试文件的 import 之间存在执行顺序依赖——实测在部分测试里
/// `open.overrideFor` 生效得太晚，drift 已经拿到 PATH 里那个缺符号的
/// sqlite3.dll（LibreOffice 自带 3.29.0），报
/// `Failed to lookup symbol 'sqlite3_initialize'`。
///
/// 这里在「打开任何库之前」再绑一次：override 幂等，先绑后绑都安全。
///
/// 单独成文件的原因：目录预检（`lib/desktop/storage_root.dart`）也必须用
/// **同一条**库源绑定，但不得因此引入 drift 及其 Flutter 依赖。
void ensureSqliteLibraryBinding() {
  if (!Platform.isWindows) return;
  open.overrideFor(
    OperatingSystem.windows,
    () => DynamicLibrary.open('winsqlite3.dll'),
  );
}
