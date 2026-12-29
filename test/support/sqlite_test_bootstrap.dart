/// 测试引导：把 sqlite3 的原生库源固定为系统的 `winsqlite3.dll`。
///
/// **必须在任何 drift/sqlite3 调用之前执行。** 实测：把这段放进
/// `flutter_test_config.dart` 的 `testExecutable` 里不够——drift 的顶层
/// `NativeDatabase.memory()` 在测试文件的 `setUp` 里才构造，但
/// `package:sqlite3` 的 `open` 单例在 **import 期**就可能已经解析过默认库源，
/// 于是 override 生效得太晚，仍然命中 PATH 里那个缺符号的 sqlite3.dll
/// （LibreOffice 自带 3.29.0），报 `Failed to lookup symbol 'sqlite3_initialize'`。
///
/// 因此做成一个显式函数，在所有用到 drift 的测试文件 `main()` 第一行调用。
/// 这不是"多写一行"，是把"库源必须是哪一个"这件事从隐式搜索顺序变成显式事实。
library;

import 'dart:ffi';
import 'dart:io';

import 'package:sqlite3/open.dart';

bool _bound = false;

void bindSqliteForTests() {
  if (_bound) return;
  _bound = true;
  if (!Platform.isWindows) return;
  open.overrideFor(
    OperatingSystem.windows,
    () => DynamicLibrary.open('winsqlite3.dll'),
  );
}
