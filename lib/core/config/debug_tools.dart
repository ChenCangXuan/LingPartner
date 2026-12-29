/// 调试工具的开关（用户 2026-11-08 裁定）。
///
/// ## 用户原话
///
/// > 调试工具只在 Debug 内保留，且需要可从设置页开闭，也可以被你直接操控开闭。
///
/// ## 三层门
///
/// 一个调试工具要出现在产品界面上，必须同时满足：
///
/// 1. **`kDebugMode`**：release 包里代码路径不存在（编译期常量，tree-shaking 会
///    直接删掉 `if (kDebugMode)` 内的分支）。
/// 2. **设置页开关**：debug 包里也默认**关**，用户要在「设置 → 开发工具」里显式打开。
/// 3. **可被 Agent 直接操控**：本文件的 `set` 是唯一写入口，Agent 经
///    `adb shell am broadcast` 或 marionette 扩展改它，不需要用户手点。
///
/// ## 为什么不用 SharedPreferences 直接读写
///
/// 需要一个**进程内的可观测源**：浮层要跟着开关立即显示/隐藏，而不是等下次
/// 进页面读盘。`ValueNotifier` 是最小形态（本工程不引 riverpod）。
/// 落盘只是为了让开关跨重启保持。
library;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 调试工具的开关集合。
///
/// 加一项调试工具 = 加一个字段 + 一个键 + 一处 `kDebugMode` 门内的读取点。
/// **不要**给某个工具单独写一个 notifier——那会让「设置页开关」有 N 份实现。
@immutable
class DebugToolSwitches {
  const DebugToolSwitches({
    this.seatTuning = false,
    this.marionette = false,
    this.writeChainProbe = false,
  });

  /// 席位调参浮层（对话页右下角）。
  ///
  /// 修前它是 `if (kDebugMode)` 无条件显示，于是 debug 包一进对话页就有
  /// 一个橙红色的「调参」按钮压着输入框上方——用户 2026-11-08 当面指出
  /// 「不该出现在产品界面上」。
  final bool seatTuning;

  /// marionette 扩展（`dshpartner.*`）。
  final bool marionette;

  /// 写链验证入口（对话页「更多」里的开发期菜单项）。
  final bool writeChainProbe;

  DebugToolSwitches copyWith({
    bool? seatTuning,
    bool? marionette,
    bool? writeChainProbe,
  }) => DebugToolSwitches(
    seatTuning: seatTuning ?? this.seatTuning,
    marionette: marionette ?? this.marionette,
    writeChainProbe: writeChainProbe ?? this.writeChainProbe,
  );

  Map<String, bool> toMap() => <String, bool>{
    kSeatTuningKey: seatTuning,
    kMarionetteKey: marionette,
    kWriteChainProbeKey: writeChainProbe,
  };

  @override
  bool operator ==(Object other) =>
      other is DebugToolSwitches &&
      other.seatTuning == seatTuning &&
      other.marionette == marionette &&
      other.writeChainProbe == writeChainProbe;

  @override
  int get hashCode => Object.hash(seatTuning, marionette, writeChainProbe);

  // ---- 持久化键（改名会静默丢用户的开关状态）----
  static const String kSeatTuningKey = 'debug.seatTuning';
  static const String kMarionetteKey = 'debug.marionette';
  static const String kWriteChainProbeKey = 'debug.writeChainProbe';
}

/// 全局调试开关（进程内可观测源）。
///
/// **唯一写入口是 [set]**：设置页与 Agent 都经它改，不直接碰 SharedPreferences。
final ValueNotifier<DebugToolSwitches> debugToolsNotifier =
    ValueNotifier<DebugToolSwitches>(const DebugToolSwitches());

/// 调试开关的读写口。
abstract final class DebugTools {
  /// 从盘上读。**只在启动期调一次**（`main.dart` 或 App 根）。
  ///
  /// release 包里也安全：读到的值不会让任何调试工具显示，因为显示点
  /// 另有 `kDebugMode` 门。
  static Future<void> load() async {
    final SharedPreferences p = await SharedPreferences.getInstance();
    debugToolsNotifier.value = DebugToolSwitches(
      seatTuning: p.getBool(DebugToolSwitches.kSeatTuningKey) ?? false,
      marionette: p.getBool(DebugToolSwitches.kMarionetteKey) ?? false,
      writeChainProbe: p.getBool(DebugToolSwitches.kWriteChainProbeKey) ?? false,
    );
  }

  /// **唯一写入口**。同步更新内存源 + 异步落盘。
  ///
  /// 参数是「要改的那几项」，其余保持不变——这样设置页每个开关只关心自己，
  /// 不会因为 `copyWith` 写错而把别的开关冲掉。
  static Future<void> set({
    bool? seatTuning,
    bool? marionette,
    bool? writeChainProbe,
  }) async {
    final DebugToolSwitches next = debugToolsNotifier.value.copyWith(
      seatTuning: seatTuning,
      marionette: marionette,
      writeChainProbe: writeChainProbe,
    );
    debugToolsNotifier.value = next;
    final SharedPreferences p = await SharedPreferences.getInstance();
    for (final MapEntry<String, bool> e in next.toMap().entries) {
      await p.setBool(e.key, e.value);
    }
  }

  /// 当前值（供界面读，不触发重建）。
  static DebugToolSwitches get current => debugToolsNotifier.value;

  /// **Agent 直接操控入口**：`adb shell am broadcast` 或 marionette 扩展调它。
  ///
  /// 参数用 `String` 而不是枚举，是为了让 MethodChannel 与 adb 都能直接传
  /// （`'seatTuning'` / `'marionette'` / `'writeChainProbe'`）。
  /// 未知名字**静默忽略并返回 false**，不抛——一个拼错的调试命令不该让 App 崩。
  static Future<bool> setByName(String name, bool enabled) async {
    switch (name) {
      case 'seatTuning':
        await set(seatTuning: enabled);
        return true;
      case 'marionette':
        await set(marionette: enabled);
        return true;
      case 'writeChainProbe':
        await set(writeChainProbe: enabled);
        return true;
      default:
        return false;
    }
  }
}
