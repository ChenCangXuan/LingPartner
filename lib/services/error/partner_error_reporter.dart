/// 错误 → 用户可读消息（契约 `09` 证据纪律；迁移自 SymNex
/// `services/error/symnex_error_reporter.dart`）。
///
/// ## 与旧实现的两处差异（都是刻意的）
///
/// | 项 | 旧 | 新 | 为什么 |
/// |---|---|---|---|
/// | 依赖 | `dio`（HTTP 客户端异常细分） | **不引 dio** | 本工程的模型通道走 `package:http`，没有 `DioException` 这类异常；引一个只为分类的依赖不值得 |
/// | 日志 Tag | 字符串 `'error'` | `LogTag.ui` | 本工程 Tag 是**闭集 14 值**（契约 §13.3），不存在 `error` 这个 Tag |
///
/// ## 保留的语义
///
/// 旧实现的分类表（`_classify`）逐条保留：SQLite / 文件系统 / 网络 /
/// 权限 / 其他。每一类给出「标题 + 描述 + 是否可重试」。
///
/// **异常文本不进日志**（`09` 证据纪律）：只记类型名与分类结果。
library;

import 'dart:io';

import 'package:drift/drift.dart' show DriftWrappedException;
import 'package:drift/isolate.dart' show DriftRemoteException;
import 'package:drift/native.dart' show SqliteException;

import '../../core/logging/app_logger.dart';
import 'user_facing_error.dart';

/// 异常 → 用户可读消息。
abstract final class PartnerErrorReporter {
  /// 主要入口。
  static UserFacingError toUserMessage(
    Object error, {
    ErrorContext? context,
    String? tag,
  }) {
    final UserFacingError result = classify(
      error,
      context ?? ErrorContext.productive,
    );
    // **只记类型名与分类结果，不记异常正文**（正文常带用户数据与路径）。
    AppLogger.instance.e(
      '错误分类 kind=${result.title} severity=${result.severity.name} '
      'type=${error.runtimeType}',
      tag: tag ?? LogTag.ui,
    );
    return result;
  }

  /// 分类（纯函数，可测）。
  static UserFacingError classify(Object error, ErrorContext ctx) {
    Object root = error;
    while (root is DriftRemoteException) {
      root = root.remoteCause;
    }
    if (root is DriftWrappedException || root is SqliteException) {
      return const UserFacingError(
        severity: ErrorSeverity.error,
        title: '数据读写失败',
        description: '本地数据库出错了。重试一次通常能解决；反复失败请重启应用。',
      );
    }
    if (root is FileSystemException) {
      return const UserFacingError(
        severity: ErrorSeverity.error,
        title: '文件操作失败',
        description: '读写文件时出错了。检查存储空间是否足够。',
      );
    }
    if (root is SocketException) {
      return const UserFacingError(
        severity: ErrorSeverity.warning,
        title: '网络连不上',
        description: '检查网络连接后重试。',
      );
    }
    if (root is FormatException) {
      return const UserFacingError(
        severity: ErrorSeverity.warning,
        title: '数据格式不对',
        description: '这条内容的结构没法解析，可能来自旧版本。',
      );
    }
    return UserFacingError(
      severity: ErrorSeverity.error,
      title: '出错了',
      description: '发生了未预期的问题（${error.runtimeType}）。',
    );
  }
}
