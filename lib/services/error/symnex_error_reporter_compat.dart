/// `SymnexErrorReporter` 的兼容实现（2026-11-10）。
///
/// ## 为什么不直接 `typedef`
///
/// 另外四个类型（`SymNexTheme` / `SymNexTypography` / `SymNexTokenColors` /
/// `SymNexColors`）成员集完全一致，`typedef` 就够了。这个不同：
///
/// | 项 | `SymnexErrorReporter`（旧） | `PartnerErrorReporter`（本工程） |
/// |---|---|---|
/// | `formatDio(DioException)` | 有（引 `dio`） | **无**（本工程不引 dio） |
/// | `toUserMessage` 参数 | `context` | `context` + `tag` |
/// | 日志 Tag | 字符串 `'error'` | `LogTag.ui`（闭集 14 值，无 `error`） |
///
/// 所以这里建一个**薄适配类**：方法名与旧实现一致，内部全部转给本工程的
/// `PartnerErrorReporter`。拷入的 task 层只用到 `toUserMessage` 与
/// `formatDio`（后者仅在 dio 相关分支，本工程没有）。
///
/// ## 边界
///
/// 只服务 `lib/features/task/**`。新代码直接用 `PartnerErrorReporter`。
library;

import 'user_facing_error.dart';
import 'partner_error_reporter.dart';

/// 旧错误上报器名字的适配层。
abstract final class SymnexErrorReporter {
  /// 主入口：异常 → 用户可读消息。
  ///
  /// 参数与旧实现一致（`error` + 可选 `context` + 可选 `tag`），
  /// 内部转给 [PartnerErrorReporter.toUserMessage]。
  static UserFacingError toUserMessage(
    Object error, {
    ErrorContext? context,
    String? tag,
  }) => PartnerErrorReporter.toUserMessage(
    error,
    context: context,
    tag: tag,
  );

  /// 分类（纯函数）。
  static UserFacingError classify(Object error, ErrorContext ctx) =>
      PartnerErrorReporter.classify(error, ctx);
}
