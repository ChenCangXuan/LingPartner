/// 进程级崩溃观测钩子（W5-1 第 3 笔 3a 从 lib/main.dart 下沉）。
///
/// 只做观测、不改写错误处置语义：记日志后把返回值交还安装前的上一个
/// handler，避免无条件 true 吞掉原本该由平台记录的致命错误。
library;

import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/foundation.dart'
    show FlutterError, FlutterErrorDetails, FlutterExceptionHandler, visibleForTesting;

import '../../core/logging/app_logger.dart';

bool _crashObserversInstalled = false;
FlutterExceptionHandler? _previousFlutterErrorHandler;
bool Function(Object, StackTrace)? _previousPlatformErrorHandler;

/// 安装进程级崩溃观测钩子（幂等）。
///
/// 钩子在 runZonedGuarded 之前安装，因此自身绝对不能抛异常：日志设施此时
/// 还没初始化，任何逃逸都会打断框架原有的错误处理路径。
///
/// 平台侧只做观测、不改写错误处置语义：记日志后把返回值交还安装前的上一个
/// handler；没有上一个 handler 时返回 false，交给平台 fallback（保持
/// 「从没装过 handler」时写 stderr 的原行为）。`dart:ui` 的 onError 返回
/// true 表示「已处理、不再走平台 fallback」，无条件 true 会把原本该由平台
/// 记录的致命错误静默吞掉，属行为变更，故必须透传。
void installCrashObservers() {
  if (_crashObserversInstalled) return;
  _crashObserversInstalled = true;

  _previousFlutterErrorHandler = FlutterError.onError;
  FlutterError.onError = (FlutterErrorDetails details) {
    try {
      AppLogger.instance.e(
        'FlutterError 捕获到框架异常 library=${details.library}',
        tag: LogTag.ui,
        error: details.exception,
        stackTrace: details.stack,
      );
    } catch (_) {
      // 观测失败绝不影响原有错误处理链。
    }
    final FlutterExceptionHandler? previous = _previousFlutterErrorHandler;
    if (previous != null) {
      try {
        previous(details);
      } catch (_) {
        // 上一个 handler 抛错也不能从这里逃逸。
      }
    }
  };

  _previousPlatformErrorHandler = PlatformDispatcher.instance.onError;
  PlatformDispatcher.instance.onError = (Object error, StackTrace stack) {
    try {
      AppLogger.instance.e(
        '平台未捕获异常',
        tag: LogTag.ui,
        error: error,
        stackTrace: stack,
      );
    } catch (_) {
      // 同上：观测不能变成新的崩溃源。
    }
    // dart:ui 的 PlatformDispatcher.onError 返回 true 表示「已处理、不再走
    // 平台 fallback」；无条件 true 会把原本会记录到 stderr 的致命错误吞掉，
    // 属行为变更。故这里只观测，把结果交还安装前的 handler 并透传其返回值；
    // 上一个 handler 自身抛错就吞掉并按未处理返回 false。
    final bool Function(Object, StackTrace)? previous =
        _previousPlatformErrorHandler;
    if (previous != null) {
      try {
        return previous(error, stack);
      } catch (_) {
        return false;
      }
    }
    return false;
  };
}

/// 仅供测试：还原全局 handler 并清掉安装门闩。
@visibleForTesting
void resetCrashObserversForTesting() {
  FlutterError.onError = _previousFlutterErrorHandler;
  PlatformDispatcher.instance.onError = _previousPlatformErrorHandler;
  _previousFlutterErrorHandler = null;
  _previousPlatformErrorHandler = null;
  _crashObserversInstalled = false;
}
