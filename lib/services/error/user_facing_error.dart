/// 错误严重程度
enum ErrorSeverity { info, warning, error, critical }

/// 错误语境分级
///
/// casual: 闲聊/浏览 → 全人格化
/// productive: 创建/查询 → 半人格化
/// critical: 删除/导出 → 功能化，仅保留轻量温度
enum ErrorContext { casual, productive, critical }

/// 用户可读错误信息
///
/// 借鉴 AiFailureDiagnoser 的四元组设计（type/message/actionLabel/actionKey），
/// 扩展为通用基类。所有模块的 catch 块通过 SymnexErrorReporter 产出此对象。
class UserFacingError {
  final ErrorSeverity severity;
  final String title;
  final String description;
  final String? actionLabel;
  final String? actionKey;
  final Object? original;

  const UserFacingError({
    required this.severity,
    required this.title,
    required this.description,
    this.actionLabel,
    this.actionKey,
    this.original,
  });
}
