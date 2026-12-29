/// 应用构建期版本号单一真源（与 `pubspec.yaml` 的 `version:` 行同步）。
///
/// 供发版脚本（`scripts/release_apk.py`、`scripts/bump_version.py`）与界面展示共同读取。
/// 发布构建可通过 `--dart-define=DSH_APP_VERSION=X.Y.Z+N` 覆写。
library;

import 'package:flutter/foundation.dart';

abstract final class AppVersion {
  /// 完整语义化版本号与构建号，格式 `MAJOR.MINOR.PATCH+BUILD`。
  static const String version = String.fromEnvironment(
    'DSH_APP_VERSION',
    defaultValue: '2.33.2+142',
  );

  /// 构建模式单一真源：日志头与上传元信息都从这里取。
  ///
  /// lib/app/runtime/probes.dart 里的 probes 版本仍写死同类三元表达式，
  /// 它不在本波改造范围；后续应改为读这里，避免记录与探针口径分叉。
  static const String buildMode = kReleaseMode
      ? 'release'
      : kProfileMode
          ? 'profile'
          : 'debug';

  /// 应用显示名称。
  static const String appName = 'DSHPartner';

  /// 纯版本名（不含 `+BUILD`）。
  static String get versionName {
    final List<String> parts = version.split('+');
    return parts.first;
  }

  /// 构建号（`+` 后的整数；缺失时返回 `0`）。
  static int get versionCode {
    final List<String> parts = version.split('+');
    if (parts.length < 2) return 0;
    return int.tryParse(parts[1]) ?? 0;
  }

  /// 面向用户的展示格式，例如 `1.11.0 (25)`。
  static String get displayVersion {
    final List<String> parts = version.split('+');
    return parts.length == 2 ? '${parts[0]} (${parts[1]})' : version;
  }
}
